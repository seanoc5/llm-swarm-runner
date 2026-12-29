// Package ghapp implements GitHub App RS256 JWT signing and single-repo
// installation token minting (ADR 0010 / C2 / C6) using only the Go standard library.
package ghapp

import (
	"bytes"
	"context"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"
)

const (
	defaultAPIBaseURL = "https://api.github.com"
	defaultCacheTTL   = 50 * time.Minute
	expirySafetyBuf   = 10 * time.Minute
)

// TokenProvider supplies a short-lived GitHub token scoped to a single repository.
type TokenProvider interface {
	TokenForRepo(ctx context.Context, repoSlug string) (string, error)
}

// Config configures a Minter.
type Config struct {
	AppID          int64
	InstallationID int64
	PrivateKeyPath string
	PrivateKeyPEM  []byte // optional override for tests
	APIBaseURL     string
	HTTPClient     *http.Client
	Now            func() time.Time
}

type cachedToken struct {
	token     string
	refreshAt time.Time
}

// Minter signs GitHub App JWTs and mints cached 1-hour installation tokens
// strictly scoped to a single repository (`repositories: [<repo>]`).
type Minter struct {
	appID          int64
	installationID int64
	key            *rsa.PrivateKey
	apiBaseURL     string
	httpClient     *http.Client
	now            func() time.Time

	mu    sync.Mutex
	cache map[string]cachedToken
}

// NewMinter constructs a fail-closed Minter, validating the RSA private key up front.
func NewMinter(cfg Config) (*Minter, error) {
	if cfg.AppID <= 0 {
		return nil, errors.New("ghapp: app_id must be > 0")
	}
	if cfg.InstallationID <= 0 {
		return nil, errors.New("ghapp: installation_id must be > 0")
	}
	pemBytes := cfg.PrivateKeyPEM
	if len(pemBytes) == 0 {
		if strings.TrimSpace(cfg.PrivateKeyPath) == "" {
			return nil, errors.New("ghapp: private_key_path is required")
		}
		var err error
		pemBytes, err = os.ReadFile(cfg.PrivateKeyPath)
		if err != nil {
			return nil, fmt.Errorf("ghapp: read private key %s: %w", cfg.PrivateKeyPath, err)
		}
	}
	key, err := parseRSAPrivateKey(pemBytes)
	if err != nil {
		return nil, fmt.Errorf("ghapp: parse private key: %w", err)
	}
	baseURL := strings.TrimRight(cfg.APIBaseURL, "/")
	if baseURL == "" {
		baseURL = defaultAPIBaseURL
	}
	client := cfg.HTTPClient
	if client == nil {
		client = &http.Client{Timeout: 15 * time.Second}
	}
	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = func() time.Time { return time.Now().UTC() }
	}
	return &Minter{
		appID:          cfg.AppID,
		installationID: cfg.InstallationID,
		key:            key,
		apiBaseURL:     baseURL,
		httpClient:     client,
		now:            nowFn,
		cache:          make(map[string]cachedToken),
	}, nil
}

// TokenForRepo returns a cached or freshly minted installation token scoped
// exclusively to the named repository ("owner/repo" or "repo").
func (m *Minter) TokenForRepo(ctx context.Context, repoSlug string) (string, error) {
	repoName := extractRepoName(repoSlug)
	if repoName == "" {
		return "", fmt.Errorf("ghapp: invalid repository slug %q", repoSlug)
	}

	now := m.now()
	m.mu.Lock()
	if entry, ok := m.cache[repoName]; ok && now.Before(entry.refreshAt) {
		m.mu.Unlock()
		return entry.token, nil
	}
	m.mu.Unlock()

	jwt, err := m.SignJWT(now)
	if err != nil {
		return "", err
	}

	reqBody, err := json.Marshal(struct {
		Repositories []string `json:"repositories"`
	}{
		Repositories: []string{repoName},
	})
	if err != nil {
		return "", err
	}

	endpoint := fmt.Sprintf("%s/app/installations/%d/access_tokens", m.apiBaseURL, m.installationID)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(reqBody))
	if err != nil {
		return "", err
	}
	req.Header.Set("Authorization", "Bearer "+jwt)
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-GitHub-Api-Version", "2022-11-28")

	resp, err := m.httpClient.Do(req)
	if err != nil {
		return "", fmt.Errorf("ghapp: request access token for %s: %w", repoName, err)
	}
	defer resp.Body.Close()

	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<16))
	if resp.StatusCode != http.StatusCreated {
		return "", fmt.Errorf("ghapp: access_tokens for %s returned HTTP %d: %s", repoName, resp.StatusCode, strings.TrimSpace(string(body)))
	}

	var parsed struct {
		Token     string `json:"token"`
		ExpiresAt string `json:"expires_at"`
	}
	if err := json.Unmarshal(body, &parsed); err != nil {
		return "", fmt.Errorf("ghapp: decode access_tokens response: %w", err)
	}
	if parsed.Token == "" {
		return "", errors.New("ghapp: GitHub returned empty installation token")
	}

	refreshAt := now.Add(defaultCacheTTL)
	if parsed.ExpiresAt != "" {
		if exp, err := time.Parse(time.RFC3339, parsed.ExpiresAt); err == nil {
			safeExp := exp.Add(-expirySafetyBuf)
			if safeExp.Before(refreshAt) {
				refreshAt = safeExp
			}
		}
	}

	m.mu.Lock()
	m.cache[repoName] = cachedToken{token: parsed.Token, refreshAt: refreshAt}
	m.mu.Unlock()
	return parsed.Token, nil
}

// SignJWT creates an RS256 GitHub App JWT valid for 9 minutes.
func (m *Minter) SignJWT(now time.Time) (string, error) {
	header := base64.RawURLEncoding.EncodeToString([]byte(`{"alg":"RS256","typ":"JWT"}`))
	claimsBytes, err := json.Marshal(struct {
		IAT int64 `json:"iat"`
		EXP int64 `json:"exp"`
		ISS int64 `json:"iss"`
	}{
		IAT: now.Add(-60 * time.Second).Unix(),
		EXP: now.Add(9 * time.Minute).Unix(),
		ISS: m.appID,
	})
	if err != nil {
		return "", err
	}
	payload := base64.RawURLEncoding.EncodeToString(claimsBytes)
	signingInput := header + "." + payload

	digest := sha256.Sum256([]byte(signingInput))
	sig, err := rsa.SignPKCS1v15(rand.Reader, m.key, crypto.SHA256, digest[:])
	if err != nil {
		return "", fmt.Errorf("ghapp: sign JWT: %w", err)
	}
	return signingInput + "." + base64.RawURLEncoding.EncodeToString(sig), nil
}

func parseRSAPrivateKey(pemBytes []byte) (*rsa.PrivateKey, error) {
	block, _ := pem.Decode(pemBytes)
	if block == nil {
		return nil, errors.New("no PEM block found")
	}
	if key, err := x509.ParsePKCS1PrivateKey(block.Bytes); err == nil {
		return key, nil
	}
	anyKey, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, fmt.Errorf("neither PKCS#1 nor PKCS#8 RSA key: %w", err)
	}
	rsaKey, ok := anyKey.(*rsa.PrivateKey)
	if !ok {
		return nil, errors.New("PEM key is not RSA")
	}
	return rsaKey, nil
}

func extractRepoName(slug string) string {
	slug = strings.TrimSpace(slug)
	if slug == "" {
		return ""
	}
	parts := strings.Split(slug, "/")
	name := parts[len(parts)-1]
	if name == "" || strings.ContainsAny(name, " \t\n") {
		return ""
	}
	return name
}
