package config

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The system-directory group: a mount that is, is inside, or contains one is refused.
func TestForbiddenMount_SystemDirs(t *testing.T) {
	cases := map[string][]string{
		"/etc":            {"/etc", "/etc/ssh", "/"},
		"/run":            {"/run", "/run/user/1000", "/run/user/1000/docker.sock", "/run/user"},
		"/var/run":        {"/var/run", "/var/run/user/1000", "/var/run/user/1000/gnupg/S.gpg-agent"},
		"/proc":           {"/proc", "/proc/1/root"},
		"/sys":            {"/sys", "/sys/fs/cgroup"},
		"/dev":            {"/dev", "/dev/shm", "/dev/mem"},
		"/boot":           {"/boot", "/boot/efi"},
		"/root":           {"/root", "/root/.ssh"},
		"/var/lib/docker": {"/var/lib/docker", "/var/lib/docker/volumes", "/var/lib", "/var"},
	}
	for group, paths := range cases {
		for _, p := range paths {
			if reason := forbiddenMount(p, "", nil); reason == "" {
				t.Errorf("group %s: mount %s should be refused", group, p)
			}
		}
	}
}

// Look-alike names must not be caught by a prefix match.
func TestForbiddenMount_SiblingNamesAccepted(t *testing.T) {
	for _, p := range []string{"/etcetera", "/running", "/devices", "/bootstrap", "/rooted", "/var/lib/dockerish", "/mnt/data"} {
		if reason := forbiddenMount(p, "", nil); reason != "" {
			t.Errorf("mount %s should be accepted, got %q", p, reason)
		}
	}
}

func TestForbiddenMount_XDGRuntimeDir(t *testing.T) {
	x := t.TempDir()
	t.Setenv("XDG_RUNTIME_DIR", x)
	for _, p := range []string{x, filepath.Join(x, "gnupg"), filepath.Dir(x)} {
		if forbiddenMount(p, "", nil) == "" {
			t.Errorf("mount %s should be refused (XDG_RUNTIME_DIR=%s)", p, x)
		}
	}
	if forbiddenMount(t.TempDir(), "", nil) != "" {
		t.Error("an unrelated temp dir must still be accepted")
	}
	// Unset: nothing extra is refused.
	t.Setenv("XDG_RUNTIME_DIR", "")
	if forbiddenMount(x, "", nil) != "" {
		t.Error("with XDG_RUNTIME_DIR unset, a temp dir is accepted")
	}
}

// swarmd's own files, taken from the host config, are off limits: the key, the state
// database, the control socket and host.yml itself.
func TestValidateExtraMounts_SwarmdOwnFiles(t *testing.T) {
	root := t.TempDir()
	stateDir := filepath.Join(root, "state")
	if err := os.MkdirAll(filepath.Join(stateDir, "sub"), 0o755); err != nil {
		t.Fatal(err)
	}
	key := filepath.Join(root, "app.pem")
	db := filepath.Join(stateDir, "swarm.db")
	hostYML := filepath.Join(root, "host.yml")
	sock := filepath.Join(stateDir, "swarmd.sock") // not created yet; still protected
	for _, f := range []string{key, db, hostYML} {
		if err := os.WriteFile(f, []byte("x"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	protected := (&HostConfig{
		StateDB:    db,
		SocketPath: sock,
		ConfigPath: hostYML,
		GitHubApp:  GitHubAppConfig{PrivateKeyPath: key},
	}).ProtectedPaths()

	// Each of these is, or contains, one of swarmd's own files.
	refused := []string{
		key,                // the private key file
		db,                 // the state database
		stateDir,           // folder holding the db and the socket
		root,               // folder holding key, host.yml and the db
		hostYML,            // host.yml itself
		filepath.Dir(root), // a folder above all of them
	}
	for _, p := range refused {
		errs := ValidateExtraMounts([]ExtraMount{{Path: p, Mode: "ro"}}, protected)
		if len(errs) == 0 {
			t.Errorf("%s: expected an own-files refusal, got none", p)
		}
	}

	// Inside a protected folder: a protected path that is itself a directory.
	dirProtected := []string{filepath.Join(stateDir)}
	if errs := ValidateExtraMounts([]ExtraMount{{Path: filepath.Join(stateDir, "sub")}}, dirProtected); len(errs) == 0 {
		t.Error("a mount inside a protected folder should be refused")
	}

	// A folder next to them with unrelated data is fine.
	data := filepath.Join(root, "data")
	if err := os.Mkdir(data, 0o755); err != nil {
		t.Fatal(err)
	}
	if errs := ValidateExtraMounts([]ExtraMount{{Path: data}}, protected); len(errs) != 0 {
		t.Errorf("ordinary sibling data folder should be accepted: %v", errs)
	}
}

// ProtectedPaths comes from the loaded config, so a relocated state dir is covered.
func TestHostConfig_ProtectedPathsFromLoadedConfig(t *testing.T) {
	dir := t.TempDir()
	hostYML := filepath.Join(dir, "host.yml")
	raw := "state_db: " + filepath.Join(dir, "st", "s.db") + "\n" +
		"socket_path: " + filepath.Join(dir, "st", "c.sock") + "\n" +
		"github_app:\n  private_key_path: " + filepath.Join(dir, "k.pem") + "\n"
	if err := os.WriteFile(hostYML, []byte(raw), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg, err := LoadHostConfig(hostYML)
	if err != nil {
		t.Fatal(err)
	}
	got := strings.Join(cfg.ProtectedPaths(), "\n")
	for _, want := range []string{
		filepath.Join(dir, "k.pem"), filepath.Join(dir, "st", "s.db"),
		filepath.Join(dir, "st", "c.sock"), hostYML,
	} {
		if !strings.Contains(got, want) {
			t.Errorf("ProtectedPaths missing %s; got\n%s", want, got)
		}
	}

	// And host.yml refuses a mount that would hand over its own folder.
	raw += "projects:\n  - path: /opt/work/x\n    extra_mounts:\n      - path: " + dir + "\n"
	if err := os.WriteFile(hostYML, []byte(raw), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := LoadHostConfig(hostYML); err == nil || !strings.Contains(err.Error(), "swarmd's own files") {
		t.Errorf("LoadHostConfig should refuse a mount containing host.yml, got %v", err)
	}
}

// A symlink that points at a forbidden place is refused, whatever it is called.
func TestValidateExtraMounts_SymlinkToForbidden(t *testing.T) {
	root := t.TempDir()
	own := filepath.Join(root, "own")
	if err := os.Mkdir(own, 0o755); err != nil {
		t.Fatal(err)
	}
	targets := map[string]string{"etc": "/etc", "own state folder": own}
	for name, target := range targets {
		if _, err := os.Stat(target); err != nil {
			t.Logf("skipping %s: %v", name, err)
			continue
		}
		link := filepath.Join(root, "link-"+strings.ReplaceAll(name, " ", "-"))
		if err := os.Symlink(target, link); err != nil {
			t.Fatal(err)
		}
		errs := ValidateExtraMounts([]ExtraMount{{Path: link}}, []string{own})
		if len(errs) == 0 || !strings.Contains(errs[0], "->") {
			t.Errorf("symlink to %s should be refused with its target named, got %v", name, errs)
		}
	}
	// A symlink to an ordinary folder is accepted.
	ok := filepath.Join(root, "ok")
	if err := os.Mkdir(ok, 0o755); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(root, "link-ok")
	if err := os.Symlink(ok, link); err != nil {
		t.Fatal(err)
	}
	if errs := ValidateExtraMounts([]ExtraMount{{Path: link}}, []string{own}); len(errs) != 0 {
		t.Errorf("symlink to an ordinary folder should be accepted: %v", errs)
	}
}

func TestForbiddenMount_GeminiCredentials(t *testing.T) {
	home := "/home/tester"
	for _, p := range []string{
		filepath.Join(home, ".gemini"),
		filepath.Join(home, ".gemini", ".env"),
		filepath.Join(home, ".gemini", "antigravity-cli", "antigravity-oauth-token"),
	} {
		if reason := forbiddenMount(p, home, nil); reason == "" {
			t.Errorf("mount %s should be refused as a home credential folder", p)
		}
	}
}

// Ordinary data folders keep working.
func TestValidateExtraMounts_OrdinaryFoldersAccepted(t *testing.T) {
	paths := []string{t.TempDir()}
	if entries, err := os.ReadDir("/mnt"); err == nil {
		for _, e := range entries {
			if e.IsDir() {
				paths = append(paths, filepath.Join("/mnt", e.Name()))
				break
			}
		}
	}
	for _, p := range paths {
		if errs := ValidateExtraMounts([]ExtraMount{{Path: p, Mode: "ro"}}, []string{"/var/lib/swarmd/swarm.db"}); len(errs) != 0 {
			t.Errorf("%s should be accepted: %v", p, errs)
		}
	}
}
