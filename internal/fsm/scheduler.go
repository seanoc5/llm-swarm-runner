// Package fsm implements swarmd's weighted multi-repo host scheduler,
// deterministic PR state machine, cheap Gate 6 AI sanity check, and Phase 1
// bridge to existing deterministic safety scripts (ADR 0010).
package fsm

import (
	"fmt"
	"os"
	"runtime"
	"strconv"
	"strings"
	"time"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
)

// HostMetrics represents a point-in-time snapshot of host CPU load and available memory.
type HostMetrics struct {
	Load1       float64
	MemAvailMB  int
	NumCPU      int
}

// HostProbe reads current host metrics (default reads /proc/loadavg and /proc/meminfo).
type HostProbe func() (HostMetrics, error)

// LinuxHostProbe reads real load1 and MemAvailable from Linux /proc.
func LinuxHostProbe() (HostMetrics, error) {
	m := HostMetrics{NumCPU: runtime.NumCPU()}
	if raw, err := os.ReadFile("/proc/loadavg"); err == nil {
		fields := strings.Fields(string(raw))
		if len(fields) > 0 {
			m.Load1, _ = strconv.ParseFloat(fields[0], 64)
		}
	}
	if raw, err := os.ReadFile("/proc/meminfo"); err == nil {
		for _, line := range strings.Split(string(raw), "\n") {
			if strings.HasPrefix(line, "MemAvailable:") {
				fields := strings.Fields(line)
				if len(fields) >= 2 {
					kb, _ := strconv.Atoi(fields[1])
					m.MemAvailMB = kb / 1024
				}
				break
			}
		}
	}
	return m, nil
}

// AdmissionState describes currently active workers across the host.
type AdmissionState struct {
	ActiveWeight      float64
	ActivePerProject  map[string]int
	LastSpawnAt       time.Time
	ClosedIssues      map[int]bool // closed issue numbers in candidate's project (for DAG depends_on)
}

// SpawnCandidate represents a queued issue eligible to start a worker.
type SpawnCandidate struct {
	ProjectID      string
	IssueNumber    int
	ResourceWeight float64
	MaxWorkers     int
	DependsOn      []int
	Paused         bool
	Manual         bool // human-initiated (`swarm run` / UI Run): bypasses automated stagger and nightly_test_window
}

// Scheduler enforces weighted multi-repo admission caps and host health bounds.
type Scheduler struct {
	Cfg   config.AdmissionConfig
	Probe HostProbe
}

// CanAdmit returns (true, "") if candidate may spawn now, or (false, reason) otherwise.
func (s *Scheduler) CanAdmit(now time.Time, cand SpawnCandidate, state AdmissionState) (bool, string) {
	if cand.Paused {
		return false, "project_paused"
	}
	for _, dep := range cand.DependsOn {
		if !state.ClosedIssues[dep] {
			return false, fmt.Sprintf("waiting_dependency:#%d", dep)
		}
	}
	if state.ActivePerProject[cand.ProjectID] >= cand.MaxWorkers {
		return false, fmt.Sprintf("project_max_workers:%d", cand.MaxWorkers)
	}
	if state.ActiveWeight+cand.ResourceWeight > s.Cfg.MaxWeight {
		return false, fmt.Sprintf("host_max_weight:%.1f+%.1f>%.1f", state.ActiveWeight, cand.ResourceWeight, s.Cfg.MaxWeight)
	}
	if !cand.Manual {
		if s.Cfg.SpawnStaggerSecs > 0 && !state.LastSpawnAt.IsZero() {
			if now.Sub(state.LastSpawnAt) < time.Duration(s.Cfg.SpawnStaggerSecs)*time.Second {
				return false, "spawn_stagger"
			}
		}
		if s.Cfg.NightlyTestWindow != "" && inHHMMWindow(now, s.Cfg.NightlyTestWindow) {
			return false, "nightly_test_window"
		}
	}

	probe := s.Probe
	if probe == nil {
		probe = LinuxHostProbe
	}
	metrics, err := probe()
	if err == nil {
		if s.Cfg.MinMemAvailMB > 0 && metrics.MemAvailMB > 0 && metrics.MemAvailMB < s.Cfg.MinMemAvailMB {
			return false, fmt.Sprintf("low_memory:%dMB<%dMB", metrics.MemAvailMB, s.Cfg.MinMemAvailMB)
		}
		maxLoad := resolveMaxLoad(s.Cfg.MaxLoad1, metrics.NumCPU)
		if maxLoad > 0 && metrics.Load1 > maxLoad {
			return false, fmt.Sprintf("high_load:%.2f>%.2f", metrics.Load1, maxLoad)
		}
	}

	return true, ""
}

func resolveMaxLoad(spec string, numCPU int) float64 {
	if numCPU <= 0 {
		numCPU = runtime.NumCPU()
	}
	spec = strings.TrimSpace(strings.ToLower(spec))
	if spec == "" || spec == "auto" {
		return 1.5 * float64(numCPU)
	}
	v, err := strconv.ParseFloat(spec, 64)
	if err != nil {
		return 1.5 * float64(numCPU)
	}
	return v
}

func inHHMMWindow(now time.Time, window string) bool {
	parts := strings.Split(window, "-")
	if len(parts) != 2 {
		return false
	}
	startMin, ok1 := parseHHMM(parts[0])
	endMin, ok2 := parseHHMM(parts[1])
	if !ok1 || !ok2 {
		return false
	}
	cur := now.Hour()*60 + now.Minute()
	if startMin <= endMin {
		return cur >= startMin && cur < endMin
	}
	// Overnight wrap (e.g. 23:00-06:00).
	return cur >= startMin || cur < endMin
}

func parseHHMM(s string) (int, bool) {
	parts := strings.Split(strings.TrimSpace(s), ":")
	if len(parts) != 2 {
		return 0, false
	}
	h, err1 := strconv.Atoi(parts[0])
	m, err2 := strconv.Atoi(parts[1])
	if err1 != nil || err2 != nil || h < 0 || h > 23 || m < 0 || m > 59 {
		return 0, false
	}
	return h*60 + m, true
}
