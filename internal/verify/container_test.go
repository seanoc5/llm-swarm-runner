package verify

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
)

// stubDocker writes a fake docker client that appends its argv (one line per call) to
// a log file. Behavior for `run` is chosen by body (shell snippet).
func stubDocker(t *testing.T, runBody string) (bin, logPath string) {
	t.Helper()
	dir := t.TempDir()
	logPath = filepath.Join(dir, "calls.log")
	bin = filepath.Join(dir, "docker")
	script := "#!/bin/sh\necho \"$@\" >> " + logPath + "\n" +
		"if [ \"$1\" = run ]; then\n" + runBody + "\nfi\nexit 0\n"
	if err := os.WriteFile(bin, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	return bin, logPath
}

func readLog(t *testing.T, p string) []string {
	t.Helper()
	b, err := os.ReadFile(p)
	if err != nil {
		return nil
	}
	return strings.Split(strings.TrimSpace(string(b)), "\n")
}

func newRunner(bin string, profile config.SandboxProfile) *ContainerRunner {
	return &ContainerRunner{
		Profile: profile, Image: "img:1", CPUs: 2, Memory: "4g", DockerBin: bin,
	}
}

func TestRunVerifyWithRetry_NilRunnerNeverReachesHostShell(t *testing.T) {
	wt := t.TempDir()
	marker := filepath.Join(wt, "ran-on-host")
	out, err := RunVerifyWithRetry(context.Background(), wt, "touch "+marker, time.Second, 2, nil, nil)
	if !errors.Is(err, ErrNoRunner) {
		t.Fatalf("err = %v, want ErrNoRunner", err)
	}
	if out.Passed || out.Attempts != 0 || !strings.Contains(out.Output, "refusing") {
		t.Fatalf("outcome = %+v, want failed refusal with output", out)
	}
	if _, statErr := os.Stat(marker); statErr == nil {
		t.Fatal("verify.cmd ran on the host with a nil runner")
	}
}

func TestContainerRunner_ProfilesAndNoSecrets(t *testing.T) {
	cases := []struct {
		profile      config.SandboxProfile
		wantNet      string
		wantDockerFS bool
	}{
		{config.SandboxNoDooD, "--network bridge", false},
		{config.SandboxNoNet, "--network none", false},
		{config.SandboxStandard, "--network host", true},
	}
	for _, c := range cases {
		t.Run(string(c.profile), func(t *testing.T) {
			bin, logPath := stubDocker(t, "echo hello; exit 0")
			wt := t.TempDir()
			out, err := newRunner(bin, c.profile).Run(context.Background(), wt, "make test")
			if err != nil || !strings.Contains(out, "hello") {
				t.Fatalf("out=%q err=%v", out, err)
			}
			calls := readLog(t, logPath)
			if len(calls) != 1 {
				t.Fatalf("docker calls = %v, want exactly one run", calls)
			}
			line := calls[0]
			for _, want := range []string{"run --rm", c.wantNet, "--cpus 2", "--memory 4g", "img:1 bash -c make test"} {
				if !strings.Contains(line, want) {
					t.Errorf("missing %q in %q", want, line)
				}
			}
			if got := strings.Contains(line, "docker.sock"); got != c.wantDockerFS {
				t.Errorf("docker.sock present = %v, want %v: %s", got, c.wantDockerFS, line)
			}
			for _, banned := range []string{"GH_TOKEN", "GITHUB_TOKEN", "ANTHROPIC_API_KEY", ".claude"} {
				if strings.Contains(line, banned) {
					t.Errorf("verify container args carry %q: %s", banned, line)
				}
			}
		})
	}
}

func TestContainerRunner_TimeoutRemovesContainer(t *testing.T) {
	bin, logPath := stubDocker(t, "exec sleep 30")
	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel()
	out, err := newRunner(bin, config.SandboxNoNet).Run(ctx, t.TempDir(), "sleep 999")
	if err == nil {
		t.Fatal("expected an error on timeout")
	}
	calls := readLog(t, logPath)
	if len(calls) != 2 {
		t.Fatalf("docker calls = %v, want run then rm", calls)
	}
	fields := strings.Fields(calls[0])
	name := ""
	for i, f := range fields {
		if f == "--name" && i+1 < len(fields) {
			name = fields[i+1]
		}
	}
	if name == "" || calls[1] != "rm -f "+name {
		t.Fatalf("second call = %q, want %q", calls[1], "rm -f "+name)
	}
	if !strings.Contains(out, "removed") {
		t.Errorf("output should say the container was removed: %q", out)
	}
}

func TestContainerRunner_RmFailureSaysContainerMayStillRun(t *testing.T) {
	dir := t.TempDir()
	bin := filepath.Join(dir, "docker")
	script := "#!/bin/sh\nif [ \"$1\" = rm ]; then echo 'daemon gone' >&2; exit 1; fi\nexec sleep 30\n"
	if err := os.WriteFile(bin, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel()
	out, err := newRunner(bin, config.SandboxNoNet).Run(ctx, t.TempDir(), "sleep 999")
	if err == nil {
		t.Fatal("expected an error on timeout")
	}
	for _, want := range []string{"may still be running", "docker rm -f failed", "daemon gone"} {
		if !strings.Contains(out, want) {
			t.Errorf("output missing %q: %q", want, out)
		}
	}
	if strings.Contains(out, "removed") {
		t.Errorf("must not claim removal when docker rm failed: %q", out)
	}
}

func TestContainerRunner_CannotStartRefusesWithoutHostFallback(t *testing.T) {
	wt := t.TempDir()
	marker := filepath.Join(wt, "ran-on-host")

	// docker binary missing.
	r := newRunner(filepath.Join(t.TempDir(), "no-such-docker"), config.SandboxNoDooD)
	out, err := r.Run(context.Background(), wt, "touch "+marker)
	if err == nil || !strings.Contains(out, "verify refused") {
		t.Fatalf("missing docker: out=%q err=%v", out, err)
	}

	// docker daemon failure (exit 125).
	bin, _ := stubDocker(t, "echo 'cannot connect to daemon'; exit 125")
	out, err = newRunner(bin, config.SandboxNoDooD).Run(context.Background(), wt, "touch "+marker)
	if err == nil || !strings.Contains(out, "verify refused") || !strings.Contains(out, "cannot connect") {
		t.Fatalf("exit 125: out=%q err=%v", out, err)
	}

	// invalid spec (no image) never reaches docker at all.
	bin, logPath := stubDocker(t, "exit 0")
	bad := newRunner(bin, config.SandboxNoDooD)
	bad.Image = ""
	if out, err = bad.Run(context.Background(), wt, "true"); err == nil || !strings.Contains(out, "verify refused") {
		t.Fatalf("empty image: out=%q err=%v", out, err)
	}
	if calls := readLog(t, logPath); len(calls) != 0 {
		t.Fatalf("docker was invoked despite invalid spec: %v", calls)
	}
	if _, statErr := os.Stat(marker); statErr == nil {
		t.Fatal("verify.cmd ran on the host")
	}
}

func TestContainerRunner_FailureOutputFlowsThroughRetryOutcome(t *testing.T) {
	bin, _ := stubDocker(t, "echo 'FAIL TestX'; exit 1")
	out, err := RunVerifyWithRetry(context.Background(), t.TempDir(), "go test ./...", 5*time.Second, 1,
		newRunner(bin, config.SandboxNoDooD).Run, nil)
	if err != nil {
		t.Fatal(err)
	}
	if out.Passed || out.Attempts != 2 || !strings.Contains(out.Output, "FAIL TestX") {
		t.Fatalf("outcome = %+v", out)
	}
}
