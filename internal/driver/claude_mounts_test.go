package driver

import (
	"context"
	"slices"
	"testing"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
)

// RunSpec.ExtraMounts / PassEnv must reach the real `docker run` argument list.
func TestDefaultDockerCommand_ExtraMountsAndPassEnv(t *testing.T) {
	dir := t.TempDir()
	cmd, err := defaultDockerCommand(context.Background(), RunSpec{
		WorktreePath:   "/tmp/wt-1",
		SandboxProfile: config.SandboxNoDooD,
		Image:          "img",
		ExtraMounts:    []config.ExtraMount{{Path: dir, Mode: "ro"}},
		PassEnv:        []string{"FAND_DB_URL"},
	}, []string{"claude", "-p", "hi"})
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Contains(cmd.Args, dir+":"+dir+":ro") {
		t.Errorf("extra mount missing from docker args: %v", cmd.Args)
	}
	i := slices.Index(cmd.Args, "FAND_DB_URL")
	if i < 1 || cmd.Args[i-1] != "-e" {
		t.Errorf("env_allow name missing from docker args: %v", cmd.Args)
	}
}
