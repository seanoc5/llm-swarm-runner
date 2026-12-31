package config

import (
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"strings"
	"testing"
)

func TestMatchProtectedPath(t *testing.T) {
	cases := []struct {
		pat, file string
		want      bool
	}{
		{"deploy/prod.yml", "deploy/prod.yml", true},
		{"deploy/prod.yml", "deploy/prod.yml.bak", false},
		{"deploy/prod.yml", "xdeploy/prod.yml", false},
		{"deploy/prod.yml", "other/deploy/prod.yml", false},
		{"infra/**", "infra/a.tf", true},
		{"infra/**", "infra/x/y/z.tf", true},
		{"infra/**", "infra2/a.tf", false},
		{"infra/**", "my-infra/a.tf", false},
		{"**/secrets.yml", "secrets.yml", true},
		{"**/secrets.yml", "a/b/secrets.yml", true},
		{"**/secrets.yml", "a/b/not-secrets.yml", false},
		{"src/*.go", "src/a.go", true},
		{"src/*.go", "src/sub/a.go", false},
		{"infra/", "infra/a.tf", true},
		{"./infra/**", "infra/a.tf", true},
		{"infra", "infra", true},
		{"infra", "infra/main.tf", true},
		{"infra", "infra/a/b.tf", true},
		{"infra", "infrastructure/x", false},
		{"infra", "docs/infra/x", false},
		{"ops/*", "ops/a", true},
		{"ops/*", "ops/a/b", true},
		{"ops/*", "ops", false},
	}
	for _, c := range cases {
		if got := MatchProtectedPath(c.pat, c.file); got != c.want {
			t.Errorf("MatchProtectedPath(%q, %q) = %v, want %v", c.pat, c.file, got, c.want)
		}
	}
}

func TestValidateProtectedPattern(t *testing.T) {
	for _, bad := range []string{"", "  ", "/etc/passwd", "a/[b", "a/../b", "a**/b", `a\b`} {
		if ValidateProtectedPattern(bad) == nil {
			t.Errorf("pattern %q should be invalid", bad)
		}
		if MatchProtectedPath(bad, "a/b") {
			t.Errorf("invalid pattern %q must never match", bad)
		}
	}
	for _, ok := range []string{"a/b", "a/**", "**/x.yml", "*.sql", "dir/"} {
		if err := ValidateProtectedPattern(ok); err != nil {
			t.Errorf("pattern %q should be valid: %v", ok, err)
		}
	}
}

func TestParseRepoConfig_InvalidProtectedPatternFails(t *testing.T) {
	raw := `
repo: seanoc5/x
governance:
  risk_floor:
    extra_protected_paths:
      - "ok/**"
      - "bad/[unclosed"
`
	_, err := ParseRepoConfig([]byte(raw), false)
	if err == nil || !strings.Contains(err.Error(), "extra_protected_paths") {
		t.Fatalf("want an extra_protected_paths error, got %v", err)
	}
}

func TestUnsupportedSettingsWarn(t *testing.T) {
	raw := `
repo: seanoc5/x
sandbox:
  gradle_limits: true
  reap_hook: "./cleanup.sh"
governance:
  rebased_green_shortcut: true
`
	rc, err := ParseRepoConfig([]byte(raw), false)
	if err != nil {
		t.Fatal(err)
	}
	got := strings.Join(rc.UnsupportedSettings(), "\n")
	for _, k := range []string{"sandbox.gradle_limits", "sandbox.reap_hook", "governance.rebased_green_shortcut"} {
		if !strings.Contains(got, k+": set but not supported yet") {
			t.Errorf("missing warning for %s in:\n%s", k, got)
		}
	}
	clean, _ := ParseRepoConfig([]byte("repo: seanoc5/x\n"), false)
	if w := clean.UnsupportedSettings(); len(w) != 0 {
		t.Errorf("defaults must not warn, got %v", w)
	}
}

// TestEveryRepoConfigFieldIsUsedOrWarned fails when a RepoConfig field is parsed
// but nothing outside internal/config reads it and it has no "not supported yet"
// warning (issue #1336: such a setting looks active but does nothing).
func TestEveryRepoConfigFieldIsUsedOrWarned(t *testing.T) {
	root := filepath.Join("..", "..")
	var src strings.Builder
	for _, dir := range []string{"cmd", "internal"} {
		_ = filepath.WalkDir(filepath.Join(root, dir), func(p string, d os.DirEntry, err error) error {
			if err != nil || d.IsDir() || !strings.HasSuffix(p, ".go") || strings.HasSuffix(p, "_test.go") {
				return nil
			}
			if strings.Contains(filepath.ToSlash(p), "internal/config/") {
				return nil
			}
			b, _ := os.ReadFile(p)
			src.Write(b)
			src.WriteByte('\n')
			return nil
		})
	}
	all := src.String()

	// Fields the runner reads through an accessor defined in this package.
	usedViaMethod := map[string]string{
		"High":               "EffectiveAutomergeHigh",
		"MaxUnattendedOAuth": "EffectiveMaxUnattendedOAuth",
	}

	var walk func(t reflect.Type, prefix string)
	walk = func(rt reflect.Type, prefix string) {
		for i := 0; i < rt.NumField(); i++ {
			f := rt.Field(i)
			tag := strings.Split(f.Tag.Get("yaml"), ",")[0]
			if tag == "" || tag == "-" {
				continue
			}
			if f.Type.Kind() == reflect.Struct {
				walk(f.Type, prefix+tag+".")
				continue
			}
			used := regexp.MustCompile(`\.` + f.Name + `\b`).MatchString(all)
			if m, ok := usedViaMethod[f.Name]; ok {
				used = strings.Contains(all, "."+m+"(")
			}
			warned := false
			for _, u := range unsupportedChecks {
				if u.field == f.Name {
					warned = true
				}
			}
			switch {
			case used && warned:
				t.Errorf("%s%s is read by the runner but still listed as not supported: remove it from unsupportedChecks", prefix, tag)
			case !used && !warned:
				t.Errorf("%s%s is parsed but never used and has no \"not supported yet\" warning", prefix, tag)
			}
		}
	}
	walk(reflect.TypeOf(RepoConfig{}), "")
}
