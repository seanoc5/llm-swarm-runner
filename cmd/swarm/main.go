// Command swarm is the local operator CLI for swarmd (status, tail, shell, resume, decide).
package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"text/tabwriter"

	"github.com/seanoc5/llm-swarm-runner/internal/control"
	"github.com/seanoc5/llm-swarm-runner/internal/sandbox"
	"github.com/seanoc5/llm-swarm-runner/internal/store"
)

func defaultSocketPath() string {
	if env := os.Getenv("SWARMD_SOCKET"); env != "" {
		return env
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".local", "share", "swarmd", "swarmd.sock")
}

func main() {
	if len(os.Args) < 2 {
		usage()
		os.Exit(2)
	}
	sub := os.Args[1]
	args := os.Args[2:]
	client := control.NewClient(defaultSocketPath())
	ctx := context.Background()

	var err error
	switch sub {
	case "status":
		err = cmdStatus(ctx, client)
	case "run":
		err = cmdRun(ctx, client, args)
	case "tail":
		err = cmdTail(ctx, client, args)
	case "shell":
		err = cmdShell(ctx, client, args)
	case "resume":
		err = cmdResume(ctx, client, args)
	case "decide":
		err = cmdDecide(ctx, client, args)
	default:
		usage()
		os.Exit(2)
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "swarm %s: %v\n", sub, err)
		os.Exit(1)
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, `Usage:
  swarm status
  swarm run <repo>#<issue>
  swarm tail <repo>#<issue> [--follow] [--raw]
  swarm shell <repo>#<issue>
  swarm resume <repo>#<issue>
  swarm decide <decision-id> <option> [--note "..."]`)
}

func parseTarget(ref string) (string, int, error) {
	parts := strings.Split(ref, "#")
	if len(parts) != 2 {
		return "", 0, fmt.Errorf("target %q must look like <repo>#<issue>", ref)
	}
	n, err := strconv.Atoi(parts[1])
	if err != nil || n <= 0 {
		return "", 0, fmt.Errorf("invalid issue number in %q", ref)
	}
	return parts[0], n, nil
}

// readCoverage renders "read N of M" for issues and PRs, flagging incremental reads and capped ones.
func readCoverage(s *store.SyncStats) string {
	if s == nil {
		return "-"
	}
	out := fmt.Sprintf("issues %d of %d, PRs %d of %d", s.IssuesRead, s.IssuesTotal, s.PRsRead, s.PRsTotal)
	if s.Capped {
		out += " (CAPPED: page cap hit)"
	} else if !s.FullRead {
		out += " (incremental)"
	}
	return out
}

func cmdStatus(ctx context.Context, client *control.Client) error {
	snap, err := client.Status(ctx)
	if err != nil {
		return err
	}
	fmt.Printf("Host: %s (%s)\n", snap.HostID, snap.Generated)
	if snap.Unattended != nil {
		fmt.Printf("Unattended: %s\n", snap.Unattended.Summary)
	}
	fmt.Println()

	tw := tabwriter.NewWriter(os.Stdout, 0, 2, 2, ' ', 0)
	fmt.Fprintln(tw, "PROJECT\tPAUSED\tLAST SYNC\tREAD (issues, PRs)")
	for _, p := range snap.Projects {
		fmt.Fprintf(tw, "%s\t%v\t%s\t%s\n", p.ID, p.Paused, p.LastSyncedAt, readCoverage(p.Sync))
	}
	_ = tw.Flush()

	if len(snap.PRs) > 0 {
		fmt.Println("\nPULL REQUESTS:")
		fmt.Fprintln(tw, "REPO#PR\tSTATE\tCI\tRISK\tHOLD\tSHA")
		for _, pr := range snap.PRs {
			sha := pr.HeadSHA
			if len(sha) > 7 {
				sha = sha[:7]
			}
			fmt.Fprintf(tw, "%s#%d\t%s\t%s\t%s\t%s\t%s\n",
				pr.ProjectID, pr.Number, pr.FSMState, pr.CIState, pr.RiskEffective, pr.HoldReason, sha)
		}
		_ = tw.Flush()
	}

	if len(snap.Decisions) > 0 {
		fmt.Println("\nOPEN DECISIONS:")
		fmt.Fprintln(tw, "ID\tPROJECT\tKIND\tREF\tOPTIONS")
		for _, d := range snap.Decisions {
			var opts []string
			for _, o := range d.Options {
				opts = append(opts, o.Key)
			}
			fmt.Fprintf(tw, "%s\t%s\t%s\t%s:%s\t%s\n",
				d.ID, d.ProjectID, d.Kind, d.RefType, d.RefID, strings.Join(opts, ","))
		}
		_ = tw.Flush()
	}

	if len(snap.Issues) > 0 {
		fmt.Println("\nISSUES:")
		fmt.Fprintln(tw, "REPO#ISSUE\tSTATE\tLABELS\tTITLE")
		for _, iss := range snap.Issues {
			title := iss.Title
			if len(title) > 65 {
				title = title[:62] + "..."
			}
			fmt.Fprintf(tw, "%s#%d\t%s\t%s\t%s\n",
				iss.ProjectID, iss.Number, iss.State, strings.Join(iss.Labels, ","), title)
		}
		_ = tw.Flush()
	}
	return nil
}

func cmdRun(ctx context.Context, client *control.Client, args []string) error {
	if len(args) != 1 {
		return fmt.Errorf("expected <repo>#<issue>")
	}
	proj, issue, err := parseTarget(args[0])
	if err != nil {
		return err
	}
	actor := os.Getenv("USER")
	if actor == "" {
		actor = "operator"
	}
	res, err := client.RunIssue(ctx, control.RunIssueRequest{
		Project: proj,
		Issue:   issue,
		Actor:   actor,
	})
	if err != nil {
		return err
	}
	fmt.Printf("Dispatched %s#%d (human-initiated). Watch with: swarm tail %s#%d --follow\n",
		res.ProjectID, res.Issue, proj, res.Issue)
	return nil
}

func cmdTail(ctx context.Context, client *control.Client, args []string) error {
	fs := flag.NewFlagSet("tail", flag.ContinueOnError)
	follow := fs.Bool("follow", false, "stream live updates")
	raw := fs.Bool("raw", false, "print raw NDJSON lines")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 1 {
		return fmt.Errorf("expected <repo>#<issue>")
	}
	proj, issue, err := parseTarget(fs.Arg(0))
	if err != nil {
		return err
	}
	return client.TailRun(ctx, proj, issue, *follow, *raw, os.Stdout)
}

func cmdShell(ctx context.Context, client *control.Client, args []string) error {
	if len(args) != 1 {
		return fmt.Errorf("expected <repo>#<issue>")
	}
	proj, issue, err := parseTarget(args[0])
	if err != nil {
		return err
	}
	info, err := client.InspectRun(ctx, proj, issue)
	if err != nil {
		return err
	}
	if info.WorktreePath == "" {
		return fmt.Errorf("no worktree path recorded for %s#%d", proj, issue)
	}
	dockerArgs := sandbox.BuildShellArgs(info.ContainerID, "llm-swarm-runner:latest", info.WorktreePath, info.Status == "running")
	cmd := exec.CommandContext(ctx, "docker", dockerArgs...)
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	return cmd.Run()
}

func cmdResume(ctx context.Context, client *control.Client, args []string) error {
	if len(args) != 1 {
		return fmt.Errorf("expected <repo>#<issue>")
	}
	proj, issue, err := parseTarget(args[0])
	if err != nil {
		return err
	}
	info, err := client.InspectRun(ctx, proj, issue)
	if err != nil {
		return err
	}
	if info.SessionID == "" {
		return fmt.Errorf("no session_id recorded for %s#%d", proj, issue)
	}
	bin := "claude"
	if info.Driver == "agy" {
		bin = "agy"
	}
	cmd := exec.CommandContext(ctx, bin, "--resume", info.SessionID)
	if info.WorktreePath != "" {
		cmd.Dir = info.WorktreePath
	}
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	return cmd.Run()
}

func cmdDecide(ctx context.Context, client *control.Client, args []string) error {
	fs := flag.NewFlagSet("decide", flag.ContinueOnError)
	note := fs.String("note", "", "optional operator note")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 2 {
		return fmt.Errorf("expected <decision-id> <option>")
	}
	actor := os.Getenv("USER")
	if actor == "" {
		actor = "operator"
	}
	res, err := client.ResolveDecision(ctx, fs.Arg(0), control.ResolveRequest{
		Option: fs.Arg(1),
		Actor:  actor,
		Note:   *note,
	})
	if err != nil {
		return err
	}
	fmt.Printf("Resolved %s (%s): status=%s command=%s\n", res.DecisionID, res.CommandType, res.Status, res.CommandID)
	return nil
}
