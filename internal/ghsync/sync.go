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
}

type RemoteIssue struct {
	Number int
	Title  string
	Body   string
	State  string
	Labels []string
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

// Snapshot pagination bounds tuned to keep GitHub GraphQL cost at 1 pt/repo
// (measured live: 50 issues * 10 labels + 30 PRs * (10 labels + 5 closing + 1 commit) = cost 1).
const (
	SnapshotIssueLimit = 50
	SnapshotPRLimit    = 30
)

const repoSnapshotQuery = `
query($owner: String!, $repo: String!) {
  repository(owner: $owner, name: $repo) {
    issues(first: 50, states: OPEN, orderBy: {field: UPDATED_AT, direction: DESC}) {
      nodes {
        number
        title
        body
        state
        labels(first: 10) { nodes { name } }
      }
    }
    pullRequests(first: 30, states: OPEN, orderBy: {field: UPDATED_AT, direction: DESC}) {
      nodes {
        number
        title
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

// FetchRepoSnapshot executes a single batched GraphQL query for open issues & PRs.
// Note: GraphQL does not support HTTP ETag (C5); conditional ETag is used on REST endpoints.
func (c *Client) FetchRepoSnapshot(ctx context.Context, owner, repo string) (*RepoSnapshot, error) {
	slug := owner + "/" + repo
	tok, err := c.tokens.TokenForRepo(ctx, slug)
	if err != nil {
		return nil, fmt.Errorf("ghsync: token for %s: %w", slug, err)
	}

	reqBody, _ := json.Marshal(map[string]any{
		"query": repoSnapshotQuery,
		"variables": map[string]string{
			"owner": owner,
			"repo":  repo,
		},
	})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.graphQLURL, bytes.NewReader(reqBody))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+tok)
	req.Header.Set("Content-Type", "application/json")

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return nil, fmt.Errorf("ghsync: graphql %s: %w", slug, err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("ghsync: graphql %s HTTP %d: %s", slug, resp.StatusCode, strings.TrimSpace(string(body)))
	}

	var gqlResp struct {
		Errors []struct {
			Message string `json:"message"`
		} `json:"errors"`
		Data struct {
			Repository struct {
				Issues struct {
					Nodes []struct {
						Number int    `json:"number"`
						Title  string `json:"title"`
						Body   string `json:"body"`
						State  string `json:"state"`
						Labels struct {
							Nodes []struct {
								Name string `json:"name"`
							} `json:"nodes"`
						} `json:"labels"`
					} `json:"nodes"`
				} `json:"issues"`
				PullRequests struct {
					Nodes []struct {
						Number         int    `json:"number"`
						Title          string `json:"title"`
						HeadRefOid     string `json:"headRefOid"`
						HeadRefName    string `json:"headRefName"`
						BaseRefName    string `json:"baseRefName"`
						IsDraft        bool   `json:"isDraft"`
						Mergeable      string `json:"mergeable"`
						ReviewDecision string `json:"reviewDecision"`
						Author         *struct {
							Login    string `json:"login"`
							TypeName string `json:"__typename"`
						} `json:"author"`
						Labels struct {
							Nodes []struct {
								Name string `json:"name"`
							} `json:"nodes"`
						} `json:"labels"`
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
					} `json:"nodes"`
				} `json:"pullRequests"`
			} `json:"repository"`
		} `json:"data"`
	}
	if err := json.Unmarshal(body, &gqlResp); err != nil {
		return nil, fmt.Errorf("ghsync: decode graphql response: %w", err)
	}
	if len(gqlResp.Errors) > 0 {
		return nil, fmt.Errorf("ghsync: graphql error: %s", gqlResp.Errors[0].Message)
	}

	snap := &RepoSnapshot{Owner: owner, Repo: repo}
	for _, n := range gqlResp.Data.Repository.Issues.Nodes {
		labels := make([]string, 0, len(n.Labels.Nodes))
		for _, l := range n.Labels.Nodes {
			labels = append(labels, l.Name)
		}
		snap.Issues = append(snap.Issues, RemoteIssue{
			Number: n.Number,
			Title:  n.Title,
			Body:   n.Body,
			State:  n.State,
			Labels: labels,
		})
	}
	for _, n := range gqlResp.Data.Repository.PullRequests.Nodes {
		labels := make([]string, 0, len(n.Labels.Nodes))
		for _, l := range n.Labels.Nodes {
			labels = append(labels, l.Name)
		}
		closing := make([]int, 0, len(n.ClosingIssuesReferences.Nodes))
		for _, c := range n.ClosingIssuesReferences.Nodes {
			closing = append(closing, c.Number)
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
			HeadSHA:        n.HeadRefOid,
			HeadRefName:    n.HeadRefName,
			BaseBranch:     n.BaseRefName,
			IsDraft:        n.IsDraft,
			Mergeable:      n.Mergeable,
			ReviewDecision: n.ReviewDecision,
			AuthorLogin:    authorLogin,
			AuthorBot:      authorBot,
			Labels:         labels,
			ClosingIssues:  closing,
			RollupState:    rollup,
		})
	}
	return snap, nil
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
