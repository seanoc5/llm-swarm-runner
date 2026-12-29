package ghapp

import (
	"context"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func generateTestRSAKey(t *testing.T) (*rsa.PrivateKey, []byte) {
	t.Helper()
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatalf("generate RSA key: %v", err)
	}
	pemBytes := pem.EncodeToMemory(&pem.Block{
		Type:  "RSA PRIVATE KEY",
		Bytes: x509.MarshalPKCS1PrivateKey(key),
	})
	return key, pemBytes
}

func verifyJWT(t *testing.T, pub *rsa.PublicKey, token string) {
	t.Helper()
	parts := strings.Split(token, ".")
	if len(parts) != 3 {
		t.Fatalf("expected 3 JWT segments, got %d", len(parts))
	}
	sig, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil {
		t.Fatalf("decode JWT sig: %v", err)
	}
	digest := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	if err := rsa.VerifyPKCS1v15(pub, crypto.SHA256, digest[:], sig); err != nil {
		t.Fatalf("JWT signature verification failed: %v", err)
	}
}

func TestMinter_SingleRepoScopeCachingAndRefresh(t *testing.T) {
	key, pemBytes := generateTestRSAKey(t)
	var calls atomic.Int32
	now := time.Date(2026, 12, 28, 6, 0, 0, 0, time.UTC)

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/app/installations/999/access_tokens" {
			t.Errorf("unexpected path %s", r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
			return
		}
		auth := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
		verifyJWT(t, &key.PublicKey, auth)

		var req struct {
			Repositories []string `json:"repositories"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			t.Errorf("decode body: %v", err)
		}
		if len(req.Repositories) != 1 || req.Repositories[0] != "publicdocs-harvest-py" {
			t.Errorf("expected single-repo scope [publicdocs-harvest-py], got %v", req.Repositories)
		}

		n := calls.Add(1)
		w.WriteHeader(http.StatusCreated)
		_ = json.NewEncoder(w).Encode(map[string]any{
			"token":      fmt.Sprintf("ghs_token_%d", n),
			"expires_at": now.Add(time.Hour).Format(time.RFC3339),
		})
	}))
	defer srv.Close()

	minter, err := NewMinter(Config{
		AppID:          12345,
		InstallationID: 999,
		PrivateKeyPEM:  pemBytes,
		APIBaseURL:     srv.URL,
		Now:            func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}

	ctx := context.Background()
	tok1, err := minter.TokenForRepo(ctx, "seanoc5/publicdocs-harvest-py")
	if err != nil || tok1 != "ghs_token_1" {
		t.Fatalf("first mint got (%q, %v)", tok1, err)
	}

	// Within 50m TTL: must hit cache without calling GitHub again.
	now = now.Add(30 * time.Minute)
	tok2, err := minter.TokenForRepo(ctx, "seanoc5/publicdocs-harvest-py")
	if err != nil || tok2 != "ghs_token_1" || calls.Load() != 1 {
		t.Fatalf("cached mint got (%q, %v), calls=%d", tok2, err, calls.Load())
	}

	// Past 50m TTL: must refresh.
	now = now.Add(25 * time.Minute)
	tok3, err := minter.TokenForRepo(ctx, "seanoc5/publicdocs-harvest-py")
	if err != nil || tok3 != "ghs_token_2" || calls.Load() != 2 {
		t.Fatalf("refreshed mint got (%q, %v), calls=%d", tok3, err, calls.Load())
	}
}

func TestMinter_FailClosedOnBadKeyOrHTTPError(t *testing.T) {
	if _, err := NewMinter(Config{AppID: 1, InstallationID: 1, PrivateKeyPEM: []byte("not-a-pem")}); err == nil {
		t.Fatalf("expected error on invalid PEM")
	}

	_, pemBytes := generateTestRSAKey(t)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusForbidden)
		_, _ = w.Write([]byte(`{"message":"Resource not accessible by integration"}`))
	}))
	defer srv.Close()

	minter, err := NewMinter(Config{
		AppID:          1,
		InstallationID: 2,
		PrivateKeyPEM:  pemBytes,
		APIBaseURL:     srv.URL,
	})
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	if _, err := minter.TokenForRepo(context.Background(), "seanoc5/foo"); err == nil {
		t.Fatalf("expected error on HTTP 403")
	}
}
