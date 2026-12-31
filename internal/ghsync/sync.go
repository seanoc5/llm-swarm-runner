// Package ghsync implements swarmd's offline-capable GitHub sync:
//   - Batched GraphQL for open issues & PR snapshots (~1 point per repo per tick)
//   - Conditional REST with ETag (If-None-Match / 304) for per-check commit status
//     details needed by Gate 13 and rebased-green (ADR 0010 / C5).
package ghsync

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/seanoc5/llm-swarm-runner/internal/ghapp"
)

const (
	defaultGraphQLURL  = "https://api.github.com/graphql"
	defaultRESTBaseURL = "https://api.github.com"
)

// RepoSnapshot is the batched GraphQL view of a repository's open issues and PRs.
type RepoSnapshot struct {
	Owner        string
	Repo         string
	Issues       []RemoteIssue
	PullRequests []RemotePR

	// Read coverage (issue #1310). *Total is GitHub's open count at read time; *Complete is
	// true only when the whole list was read (so absence means closed); *Capped is true when
	// the page cap stopped the read.
	IssuesTotal    int
	PRsTotal       int
	IssuesComplete bool
	PRsComplete    bool
	IssuesCapped   bool
	PRsCapped      bool
}

type RemoteIssue struct {
	Number int
	Title  string
	State  string
	Labels []string

	UpdatedAt time.Time
}

type RemotePR struct {
	Number          int
	Title           string
	HeadSHA         string
	BaseBranch      string
	IsDraft         bool
	Mergeable       string // MERGEABLE | CONFLICTING | UNKNOWN
	Labels          []string
	ClosingIssues   []int
	RollupState     string // SUCCESS | FAILURE | PENDING | ERROR | ""
	HeadRefName     string
	AuthorLogin     string
	AuthorBot       bool
	ReviewDecision  string
	UpdatedAt       time.Time
}

type CheckRun struct {
	Name       string `json:"name"`
	Status     string `json:"status"`     // queued | in_progress | completed
	Conclusion string `json:"conclusion"` // success | failure | neutral | cancelled | skipped | timed_out | action_required | ""
}

type CheckRunsResult struct {
	NotModified bool
	ETag        string
	CheckRuns   []CheckRun
	CIState     string // GREEN | RED | PENDING | NONE
}

// Client speaks GitHub GraphQL (batched) and REST (conditional ETag).
type Client struct {
	tokens      ghapp.TokenProvider
	graphQLURL  string
	restBaseURL string
	httpClient  *http.Client
}

// NewClient constructs a GitHub sync client.
func NewClient(tokens ghapp.TokenProvider, apiBaseURL string, httpClient *http.Client) *Client {
	rest := strings.TrimRight(apiBaseURL, "/")
	if rest == "" {
		rest = defaultRESTBaseURL
	}
	gql := rest + "/graphql"
	if rest == defaultRESTBaseURL {
		gql = defaultGraphQLURL
	}
	if httpClient == nil {
		httpClient = &http.Client{Timeout: 20 * time.Second}
	}
	return &Client{
		tokens:      tokens,
		graphQLURL:  gql,
		restBaseURL: rest,
		httpClient:  httpClient,
	}
}

// Snapshot pagination: 100 nodes per GraphQL page, at most DefaultMaxPages pages
// per list (issue #1310). A list that needs more pages is returned truncated and
// flagged (IssuesCapped / PRsCapped) so callers never treat it as complete.
const (
	SnapshotPageSize = 100
	DefaultMaxPages  = 5
)

// SnapshotOptions controls how much of a repo FetchRepoSnapshot reads.
type SnapshotOptions struct {
	// Full reads every open issue (up to MaxPages pages) regardless of Since.
	Full bool
	// Since is used for incremental issue reads when Full is false: paging stops at the
	// first issue last updated before Since (issues are read newest-updated first).
	// A zero Since reads like Full but still never marks the result complete early.
	// Open PRs are always read in full: CI/rollup changes do not bump a PR's updatedAt,
	// so an incremental PR read would leave PRs waiting on CI unstepped.
	Since time.Time
	// MaxPages overrides DefaultMaxPages (<= 0 means default).
	MaxPages int
}

const issuesPageQuery = `
query($owner: String!, $repo: String!, $cursor: String) {
  repository(owner: $owner, name: $repo) {
    issues(first: 100, after: $cursor, states: OPEN, orderBy: {field: UPDATED_AT, direction: DESC}) {
      totalCount
      pageInfo { hasNextPage endCursor }
      nodes {
        number
        title
        state
        updatedAt
        labels(first: 10) { nodes { name } }
      }
    }
  }
}
`

const pullRequestsPageQuery = `
query($owner: String!, $repo: String!, $cursor: String) {
  repository(owner: $owner, name: $repo) {
    pullRequests(first: 100, after: $cursor, states: OPEN, orderBy: {field: UPDATED_AT, direction: DESC}) {
      totalCount
      pageInfo { hasNextPage endCursor }
      nodes {
        number
        title
        updatedAt
        headRefOid
        headRefName
        baseRefName
        isDraft
        mergeable
        reviewDecision
        author { login __typename }
        labels(first: 10) { nodes { name } }
        closingIssuesReferences(first: 5) { nodes { number } }
        commits(last: 1) {
          nodes {
            commit {
              statusCheckRollup { state }
            }
          }
        }
      }
    }
  }
}
`

type gqlPageInfo struct {
	HasNextPage bool   `json:"hasNextPage"`
	EndCursor   string `json:"endCursor"`
}

type gqlLabels struct {
	Nodes []struct {
		Name string `json:"name"`
	} `json:"nodes"`
}

func (l gqlLabels) names() []string {
	out := make([]string, 0, len(l.Nodes))
	for _, n := range l.Nodes {
		out = append(out, n.Name)
	}
	return out
}

type gqlIssueNode struct {
	Number    int       `json:"number"`
	Title     string    `json:"title"`
	State     string    `json:"state"`
	UpdatedAt time.Time `json:"updatedAt"`
	Labels    gqlLabels `json:"labels"`
}

type gqlPRNode struct {
	Number         int       `json:"number"`
	Title          string    `json:"title"`
	UpdatedAt      time.Time `json:"updatedAt"`
	HeadRefOid     string    `json:"headRefOid"`
	HeadRefName    string    `json:"headRefName"`
	BaseRefName    string    `json:"baseRefName"`
	IsDraft        bool      `json:"isDraft"`
	Mergeable      string    `json:"mergeable"`
	ReviewDecision string    `json:"reviewDecision"`
	Author         *struct {
		Login    string `json:"login"`
		TypeName string `json:"__typename"`
	} `json:"author"`
	Labels                  gqlLabels `json:"labels"`
	ClosingIssuesReferences struct {
		Nodes []struct {
			Number int `json:"number"`
		} `json:"nodes"`
	} `json:"closingIssuesReferences"`
	Commits struct {
		Nodes []struct {
			Commit struct {
				StatusCheckRollup *struct {
					State string `json:"state"`
				} `json:"statusCheckRollup"`
			} `json:"commit"`
		} `json:"nodes"`
	} `json:"commits"`
}

// graphQL posts one query and decodes the response's data object into out.
func (c *Client) graphQL(ctx context.Context, slug, tok, query string, vars map[string]any, out any) error {
	reqBody, _ := json.Marshal(map[string]any{"query": query, "variables": vars})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.graphQLURL, bytes.NewReader(reqBody))
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+tok)
	req.Header.Set("Content-Type", "application/json")

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return fmt.Errorf("ghsync: graphql %s: %w", slug, err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("ghsync: graphql %s HTTP %d: %s", slug, resp.StatusCode, strings.TrimSpace(string(body)))
	}
	var env struct {
		Errors []struct {
			Message string `json:"message"`
		} `json:"errors"`
		Data json.RawMessage `json:"data"`
	}
	if err := json.Unmarshal(body, &env); err != nil {
		return fmt.Errorf("ghsync: decode graphql response: %w", err)
	}
	if len(env.Errors) > 0 {
		return fmt.Errorf("ghsync: graphql error: %s", env.Errors[0].Message)
	}
	if err := json.Unmarshal(env.Data, out); err != nil {
		return fmt.Errorf("ghsync: decode graphql data: %w", err)
	}
	return nil
}

// FetchRepoSnapshot reads a repo's open issues and PRs with cursor paging (100 per page,
// at most opts.MaxPages pages per list). IssuesComplete / PRsComplete are true only when
// the whole list was read and the node count matches GitHub's totalCount, so callers can
// safely treat anything absent from a complete list as closed.
// Note: GraphQL does not support HTTP ETag (C5); conditional ETag is used on REST endpoints.
func (c *Client) FetchRepoSnapshot(ctx context.Context, owner, repo string, opts SnapshotOptions) (*RepoSnapshot, error) {
	slug := owner + "/" + repo
	tok, err := c.tokens.TokenForRepo(ctx, slug)
	if err != nil {
		return nil, fmt.Errorf("ghsync: token for %s: %w", slug, err)
	}
	maxPages := opts.MaxPages
	if maxPages <= 0 {
		maxPages = DefaultMaxPages
	}
	snap := &RepoSnapshot{Owner: owner, Repo: repo}

	// Issues: newest-updated first; incremental reads stop at the first issue older than Since.
	seenIssue := make(map[int]bool)
	var cursor any
	for page := 0; page < maxPages; page++ {
		var resp struct {
			Repository struct {
				Issues struct {
					TotalCount int            `json:"totalCount"`
					PageInfo   gqlPageInfo    `json:"pageInfo"`
					Nodes      []gqlIssueNode `json:"nodes"`
				} `json:"issues"`
			} `json:"repository"`
		}
		vars := map[string]any{"owner": owner, "repo": repo, "cursor": cursor}
		if err := c.graphQL(ctx, slug, tok, issuesPageQuery, vars, &resp); err != nil {
			return nil, err
		}
		is := resp.Repository.Issues
		snap.IssuesTotal = is.TotalCount
		stop := false
		for _, n := range is.Nodes {
			if !opts.Full && !opts.Since.IsZero() && !n.UpdatedAt.IsZero() && n.UpdatedAt.Before(opts.Since) {
				stop = true
				break
			}
			if seenIssue[n.Number] {
				continue
			}
			seenIssue[n.Number] = true
			snap.Issues = append(snap.Issues, RemoteIssue{
				Number: n.Number, Title: n.Title, State: n.State, UpdatedAt: n.UpdatedAt, Labels: n.Labels.names(),
			})
		}
		if stop {
			break
		}
		if !is.PageInfo.HasNextPage || is.PageInfo.EndCursor == "" {
			snap.IssuesComplete = len(snap.Issues) >= is.TotalCount
			break
		}
		cursor = is.PageInfo.EndCursor
		if page == maxPages-1 {
			snap.IssuesCapped = true
		}
	}

	// Pull requests: always read in full (see SnapshotOptions.Since).
	seenPR := make(map[int]bool)
	cursor = nil
	for page := 0; page < maxPages; page++ {
		var resp struct {
			Repository struct {
				PullRequests struct {
					TotalCount int         `json:"totalCount"`
					PageInfo   gqlPageInfo `json:"pageInfo"`
					Nodes      []gqlPRNode `json:"nodes"`
				} `json:"pullRequests"`
			} `json:"repository"`
		}
		vars := map[string]any{"owner": owner, "repo": repo, "cursor": cursor}
		if err := c.graphQL(ctx, slug, tok, pullRequestsPageQuery, vars, &resp); err != nil {
			return nil, err
		}
		prs := resp.Repository.PullRequests
		snap.PRsTotal = prs.TotalCount
		for _, n := range prs.Nodes {
			if seenPR[n.Number] {
				continue
			}
			seenPR[n.Number] = true
			closing := make([]int, 0, len(n.ClosingIssuesReferences.Nodes))
			for _, ci := range n.ClosingIssuesReferences.Nodes {
				closing = append(closing, ci.Number)
			}
			rollup := ""
			if len(n.Commits.Nodes) > 0 && n.Commits.Nodes[0].Commit.StatusCheckRollup != nil {
				rollup = n.Commits.Nodes[0].Commit.StatusCheckRollup.State
			}
			authorLogin := ""
			authorBot := false
			if n.Author != nil {
				authorLogin = n.Author.Login
				authorBot = n.Author.TypeName == "Bot" || strings.HasSuffix(authorLogin, "[bot]")
			}
			snap.PullRequests = append(snap.PullRequests, RemotePR{
				Number:         n.Number,
				Title:          n.Title,
				UpdatedAt:      n.UpdatedAt,
				HeadSHA:        n.HeadRefOid,
				HeadRefName:    n.HeadRefName,
				BaseBranch:     n.BaseRefName,
				IsDraft:        n.IsDraft,
				Mergeable:      n.Mergeable,
				ReviewDecision: n.ReviewDecision,
				AuthorLogin:    authorLogin,
				AuthorBot:      authorBot,
				Labels:         n.Labels.names(),
				ClosingIssues:  closing,
				RollupState:    rollup,
			})
		}
		if !prs.PageInfo.HasNextPage || prs.PageInfo.EndCursor == "" {
			snap.PRsComplete = len(snap.PullRequests) >= prs.TotalCount
			break
		}
		cursor = prs.PageInfo.EndCursor
		if page == maxPages-1 {
			snap.PRsCapped = true
		}
	}
	return snap, nil
}

// IssueIsOpen asks GitHub (REST, 1 call) whether one issue is currently open. Used to
// confirm an issue before dispatching a worker, since incremental reads cannot see closures.
// HTTP 404 and 410 mean the issue is gone and report (false, nil); any other failure is an error.
func (c *Client) IssueIsOpen(ctx context.Context, owner, repo string, number int) (bool, error) {
	slug := owner + "/" + repo
	tok, err := c.tokens.TokenForRepo(ctx, slug)
	if err != nil {
		return false, fmt.Errorf("ghsync: token for %s: %w", slug, err)
	}
	endpoint := fmt.Sprintf("%s/repos/%s/%s/issues/%d", c.restBaseURL, owner, repo, number)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return false, err
	}
	req.Header.Set("Authorization", "Bearer "+tok)
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("X-GitHub-Api-Version", "2022-11-28")
	resp, err := c.httpClient.Do(req)
	if err != nil {
		return false, fmt.Errorf("ghsync: issue %s#%d: %w", slug, number, err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode == http.StatusNotFound || resp.StatusCode == http.StatusGone {
		return false, nil // deleted or transferred: not open, so callers mark it closed
	}
	if resp.StatusCode != http.StatusOK {
		return false, fmt.Errorf("ghsync: issue %s#%d HTTP %d: %s", slug, number, resp.StatusCode, strings.TrimSpace(string(body)))
	}
	// The answer may come from another repo: a transferred issue answers 301 to the new
	// repo, and so does every issue when the configured repo itself was renamed or moved.
	// Tell the two apart by asking whether the configured repo now resolves to that repo.
	// GitHub's redirects point at numeric-id URLs (/repositories/<id>/issues/N) that carry
	// no owner/name, so the body's repository_url is the source of truth and the redirect
	// path is only a fallback.
	redirected := resp.Request != nil && resp.Request.URL != nil &&
		!strings.EqualFold(resp.Request.URL.Path, req.URL.Path)
	var out struct {
		State         string `json:"state"`
		RepositoryURL string `json:"repository_url"`
	}
	if err := json.Unmarshal(body, &out); err != nil {
		return false, fmt.Errorf("ghsync: decode issue %s#%d: %w", slug, number, err)
	}
	answeredBy := repoSlugFromPath(out.RepositoryURL)
	if answeredBy == "" && redirected {
		answeredBy = repoSlugFromPath(resp.Request.URL.Path)
		if answeredBy == "" {
			return false, fmt.Errorf("ghsync: issue %s#%d redirected to %q with no repository_url naming the repo", slug, number, resp.Request.URL.Path)
		}
	}
	if answeredBy != "" && !strings.EqualFold(answeredBy, slug) {
		same, err := c.repoResolvesTo(ctx, tok, slug, answeredBy)
		if err != nil {
			return false, fmt.Errorf("ghsync: issue %s#%d answered by %s, cannot tell rename from transfer: %w", slug, number, answeredBy, err)
		}
		if !same {
			return false, nil // really transferred: not open here
		}
	}
	return strings.EqualFold(out.State, "open"), nil
}

// repoSlugFromPath extracts "owner/repo" from a REST path like /repos/owner/repo/issues/N
// (an optional proxy prefix before /repos is tolerated). It returns "" when absent.
func repoSlugFromPath(path string) string {
	i := strings.Index(path, "/repos/")
	if i < 0 {
		return ""
	}
	parts := strings.Split(strings.Trim(path[i+len("/repos/"):], "/"), "/")
	if len(parts) < 2 || parts[0] == "" || parts[1] == "" {
		return ""
	}
	return parts[0] + "/" + parts[1]
}

// repoResolvesTo reports whether GET /repos/<slug> (following redirects) lands on the repo
// named want, i.e. slug is a renamed or moved name for it. Any failure is an error.
func (c *Client) repoResolvesTo(ctx context.Context, tok, slug, want string) (bool, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.restBaseURL+"/repos/"+slug, nil)
	if err != nil {
		return false, err
	}
	req.Header.Set("Authorization", "Bearer "+tok)
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("X-GitHub-Api-Version", "2022-11-28")
	resp, err := c.httpClient.Do(req)
	if err != nil {
		return false, err
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode != http.StatusOK {
		return false, fmt.Errorf("repo %s HTTP %d: %s", slug, resp.StatusCode, strings.TrimSpace(string(body)))
	}
	var repo struct {
		FullName string `json:"full_name"`
	}
	if err := json.Unmarshal(body, &repo); err != nil {
		return false, fmt.Errorf("decode repo %s: %w", slug, err)
	}
	if repo.FullName == "" {
		return false, fmt.Errorf("repo %s: no full_name in answer", slug)
	}
	return strings.EqualFold(repo.FullName, want), nil
}

// FetchCheckRuns queries per-check commit status via REST with conditional ETag.
// On HTTP 304 Not Modified, NotModified is true and zero rate-limit points are spent.
func (c *Client) FetchCheckRuns(ctx context.Context, owner, repo, sha, etag string) (*CheckRunsResult, error) {
	slug := owner + "/" + repo
	tok, err := c.tokens.TokenForRepo(ctx, slug)
	if err != nil {
		return nil, fmt.Errorf("ghsync: token for %s: %w", slug, err)
	}
	endpoint := fmt.Sprintf("%s/repos/%s/%s/commits/%s/check-runs?per_page=100", c.restBaseURL, owner, repo, sha)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+tok)
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("X-GitHub-Api-Version", "2022-11-28")
	if etag != "" {
		req.Header.Set("If-None-Match", etag)
	}

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return nil, fmt.Errorf("ghsync: check-runs %s@%s: %w", slug, sha, err)
	}
	defer resp.Body.Close()

	if resp.StatusCode == http.StatusNotModified {
		return &CheckRunsResult{NotModified: true, ETag: etag}, nil
	}
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 2<<20))
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("ghsync: check-runs %s@%s HTTP %d: %s", slug, sha, resp.StatusCode, strings.TrimSpace(string(body)))
	}

	var parsed struct {
		CheckRuns []CheckRun `json:"check_runs"`
	}
	if err := json.Unmarshal(body, &parsed); err != nil {
		return nil, fmt.Errorf("ghsync: decode check-runs: %w", err)
	}

	return &CheckRunsResult{
		ETag:      resp.Header.Get("ETag"),
		CheckRuns: parsed.CheckRuns,
		CIState:   SummarizeCheckRuns(parsed.CheckRuns),
	}, nil
}

// SummarizeCheckRuns converts per-check results into GREEN / RED / PENDING / NONE.
func SummarizeCheckRuns(runs []CheckRun) string {
	if len(runs) == 0 {
		return "NONE"
	}
	hasPending := false
	for _, r := range runs {
		if r.Status != "completed" {
			hasPending = true
			continue
		}
		switch r.Conclusion {
		case "success", "neutral", "skipped":
		default:
			return "RED"
		}
	}
	if hasPending {
		return "PENDING"
	}
	return "GREEN"
}

// CreateIssue opens a follow-up GitHub issue via REST.
func (c *Client) CreateIssue(ctx context.Context, owner, repo, title, body string, labels []string) (int, error) {
	slug := owner + "/" + repo
	tok, err := c.tokens.TokenForRepo(ctx, slug)
	if err != nil {
		return 0, err
	}
	payload, _ := json.Marshal(map[string]any{
		"title":  title,
		"body":   body,
		"labels": labels,
	})
	endpoint := fmt.Sprintf("%s/repos/%s/%s/issues", c.restBaseURL, owner, repo)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(payload))
	if err != nil {
		return 0, err
	}
	req.Header.Set("Authorization", "Bearer "+tok)
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("Content-Type", "application/json")

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	respBody, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<16))
	if resp.StatusCode != http.StatusCreated {
		return 0, fmt.Errorf("ghsync: create issue HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(respBody)))
	}
	var out struct {
		Number int `json:"number"`
	}
	if err := json.Unmarshal(respBody, &out); err != nil {
		return 0, err
	}
	return out.Number, nil
}

// AddLabels applies GitHub labels (e.g. swarm-hold:review) to an issue or PR.
func (c *Client) AddLabels(ctx context.Context, owner, repo string, number int, labels []string) error {
	slug := owner + "/" + repo
	tok, err := c.tokens.TokenForRepo(ctx, slug)
	if err != nil {
		return err
	}
	payload, _ := json.Marshal(map[string]any{"labels": labels})
	endpoint := fmt.Sprintf("%s/repos/%s/%s/issues/%d/labels", c.restBaseURL, owner, repo, number)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(payload))
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+tok)
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("Content-Type", "application/json")

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		respBody, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<16))
		return fmt.Errorf("ghsync: add labels HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(respBody)))
	}
	return nil
}

// CreatePullRequest opens a pull request via REST and returns its PR number and HTML URL.
func (c *Client) CreatePullRequest(ctx context.Context, owner, repo, title, head, base, body string) (int, string, error) {
	slug := owner + "/" + repo
	tok, err := c.tokens.TokenForRepo(ctx, slug)
	if err != nil {
		return 0, "", err
	}
	payload, _ := json.Marshal(map[string]any{
		"title": title,
		"head":  head,
		"base":  base,
		"body":  body,
	})
	endpoint := fmt.Sprintf("%s/repos/%s/%s/pulls", c.restBaseURL, owner, repo)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(payload))
	if err != nil {
		return 0, "", err
	}
	req.Header.Set("Authorization", "Bearer "+tok)
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("Content-Type", "application/json")

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return 0, "", err
	}
	defer resp.Body.Close()
	respBody, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<16))
	if resp.StatusCode != http.StatusCreated {
		return 0, "", fmt.Errorf("ghsync: create PR HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(respBody)))
	}
	var out struct {
		Number  int    `json:"number"`
		HTMLURL string `json:"html_url"`
	}
	if err := json.Unmarshal(respBody, &out); err != nil {
		return 0, "", err
	}
	return out.Number, out.HTMLURL, nil
}

// PostIssueComment posts a comment on an issue or PR (used for dedicated SWARM_FACTS_V1 JSON comments).
func (c *Client) PostIssueComment(ctx context.Context, owner, repo string, number int, body string) error {
	slug := owner + "/" + repo
	tok, err := c.tokens.TokenForRepo(ctx, slug)
	if err != nil {
		return err
	}
	payload, _ := json.Marshal(map[string]any{"body": body})
	endpoint := fmt.Sprintf("%s/repos/%s/%s/issues/%d/comments", c.restBaseURL, owner, repo, number)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(payload))
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+tok)
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("Content-Type", "application/json")

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		respBody, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<16))
		return fmt.Errorf("ghsync: post comment HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(respBody)))
	}
	return nil
}
