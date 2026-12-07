package main

import (
	"os"
	"os/exec"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"testing"
)

// reportSession stands in for the command setsid runs: it prints its pid, its session's id, and
// the terminal's signals it was started ignoring.
func reportSession() {
	sid, err := syscall.Getsid(0)
	if err != nil {
		os.Exit(2)
	}
	report := []string{strconv.Itoa(os.Getpid()), strconv.Itoa(sid)}
	for _, sig := range []os.Signal{syscall.SIGINT, syscall.SIGQUIT} {
		if signal.Ignored(sig) {
			report = append(report, sig.String())
		}
	}
	os.Stdout.WriteString(strings.Join(report, " "))
	os.Exit(0)
}

// setsidHelper runs setsid on reportSession, from a shell running prelude first.
func setsidHelper(t *testing.T, prelude string) *exec.Cmd {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command("/bin/sh", "-c", prelude+"\n"+`exec "$0" setsid "$0"`, exe)
	cmd.Env = append(os.Environ(), "CHOPI_TEST_ROLE=setsid")
	return cmd
}

// runSetsidHelper runs setsidHelper, returning what reportSession printed.
func runSetsidHelper(t *testing.T, prelude string) (cmd *exec.Cmd, report []string) {
	cmd = setsidHelper(t, prelude)
	out, err := cmd.Output()
	if err != nil {
		t.Fatalf("run: %v", err)
	}
	report = strings.Fields(string(out))
	if len(report) < 2 {
		t.Fatalf("helper said %q", out)
	}
	return cmd, report
}

func TestSetsidRunsCommandAsSessionLeaderInItsPlace(t *testing.T) {
	cmd, fields := runSetsidHelper(t, "")
	if want := strconv.Itoa(cmd.Process.Pid); fields[0] != want {
		t.Errorf("command ran as pid %s, want setsid's own, %s", fields[0], want)
	}
	if fields[1] != fields[0] {
		t.Errorf("command is in session %s, want one of its own, %s", fields[1], fields[0])
	}
}

func TestSetsidFailsAsGroupLeader(t *testing.T) {
	cmd := setsidHelper(t, "")
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	out, err := cmd.CombinedOutput()
	if err == nil {
		t.Fatalf("ran as a group leader, saying %q; want a failure", out)
	}
	if !strings.Contains(string(out), "can't start a session") {
		t.Errorf("said %q, want why it failed", out)
	}
}

// Bash starts a background job, as chopi starts setsid, ignoring SIGINT and SIGQUIT when job
// control is off. The command must not inherit that: one a proxy starts, like an editor, could
// then not be interrupted.
func TestSetsidRestoresSignalsIgnoredForBackgroundJobs(t *testing.T) {
	_, report := runSetsidHelper(t, `trap "" INT QUIT`)
	if ignored := report[2:]; len(ignored) != 0 {
		t.Errorf("command started ignoring %v", ignored)
	}
}
