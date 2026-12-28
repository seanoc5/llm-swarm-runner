package control

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

// Client speaks to swarmd over a local Unix-domain socket (or loopback HTTP).
type Client struct {
	baseURL    string
	httpClient *http.Client
}

// NewClient connects to either a Unix socket path (e.g. "/home/sean/.local/share/swarmd/swarmd.sock")
// or an HTTP URL ("http://127.0.0.1:7777").
func NewClient(endpoint string) *Client {
	if strings.HasPrefix(endpoint, "http://") || strings.HasPrefix(endpoint, "https://") {
		return &Client{
			baseURL:    strings.TrimRight(endpoint, "/"),
			httpClient: &http.Client{Timeout: 30 * time.Second},
		}
	}
	sockPath := strings.TrimPrefix(endpoint, "unix://")
	tr := &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "unix", sockPath)
		},
	}
	return &Client{
		baseURL:    "http://swarmd.local",
		httpClient: &http.Client{Transport: tr},
	}
}

func (c *Client) Status(ctx context.Context) (*StatusSnapshot, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.baseURL+"/v1/status", nil)
	if err != nil {
		return nil, err
	}
	resp, err := c.httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return nil, fmt.Errorf("status HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(b)))
	}
	var snap StatusSnapshot
	if err := json.NewDecoder(resp.Body).Decode(&snap); err != nil {
		return nil, err
	}
	return &snap, nil
}

func (c *Client) InspectRun(ctx context.Context, project string, issue int) (*RunInspect, error) {
	u := fmt.Sprintf("%s/v1/runs/inspect?project=%s&issue=%d", c.baseURL, url.QueryEscape(project), issue)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
	if err != nil {
		return nil, err
	}
	resp, err := c.httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return nil, fmt.Errorf("inspect HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(b)))
	}
	var info RunInspect
	if err := json.NewDecoder(resp.Body).Decode(&info); err != nil {
		return nil, err
	}
	return &info, nil
}

func (c *Client) TailRun(ctx context.Context, project string, issue int, follow, raw bool, out io.Writer) error {
	q := url.Values{}
	q.Set("project", project)
	q.Set("issue", strconv.Itoa(issue))
	if follow {
		q.Set("follow", "1")
	}
	if raw {
		q.Set("raw", "1")
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.baseURL+"/v1/runs/tail?"+q.Encode(), nil)
	if err != nil {
		return err
	}
	resp, err := c.httpClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return fmt.Errorf("tail HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(b)))
	}
	_, err = io.Copy(out, resp.Body)
	return err
}

func (c *Client) ResolveDecision(ctx context.Context, decisionID string, body ResolveRequest) (*ResolveResponse, error) {
	raw, _ := json.Marshal(body)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost,
		c.baseURL+"/v1/decisions/"+url.PathEscape(decisionID)+"/resolve",
		bytes.NewReader(raw))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := c.httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	respBytes, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<16))
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("resolve HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(respBytes)))
	}
	var out ResolveResponse
	if err := json.Unmarshal(respBytes, &out); err != nil {
		return nil, err
	}
	return &out, nil
}

func (c *Client) RunIssue(ctx context.Context, reqBody RunIssueRequest) (*RunIssueResponse, error) {
	raw, _ := json.Marshal(reqBody)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.baseURL+"/v1/issues/run", bytes.NewReader(raw))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := c.httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	respBytes, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<16))
	var out RunIssueResponse
	_ = json.Unmarshal(respBytes, &out)
	if resp.StatusCode != http.StatusOK {
		if out.Reason != "" {
			return &out, fmt.Errorf("run refused: %s", out.Reason)
		}
		return nil, fmt.Errorf("run HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(respBytes)))
	}
	return &out, nil
}
