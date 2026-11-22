package main

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestParseOptionsSplitsChopisFlagsFromSmokescreens(t *testing.T) {
	opts, err := parseOptions([]string{"--dir", "/d", "--parent", "42", "--relay-log", "/l",
		"--network", "/n", "--relay-config", "/r", "--add-network", "/an",
		"--network-template", "/t", "--", "--config-file", "/c"})
	if err != nil {
		t.Fatal(err)
	}
	if opts.dir != "/d" || opts.parent != 42 || opts.relayLog != "/l" ||
		opts.network != "/n" || opts.relayConfig != "/r" || opts.addNetwork != "/an" ||
		opts.networkTemplate != "/t" {
		t.Errorf("parsed %+v", opts)
	}
	if !slices.Equal(opts.smokeArgs, []string{"--config-file", "/c"}) {
		t.Errorf("smokescreen's flags %q", opts.smokeArgs)
	}
}

func TestParseOptionsTakesLoopbackPortsByName(t *testing.T) {
	opts, err := parseOptions(append(slices.Clone(requiredFlags), "--serving-dir", "/s",
		"--loopback-port", "web=24001", "--loopback-port", "marimo=34567", "--"))
	if err != nil {
		t.Fatal(err)
	}
	if opts.servingDir != "/s" || len(opts.loopbackPorts) != 2 ||
		opts.loopbackPorts[24001] != "web" || opts.loopbackPorts[34567] != "marimo" {
		t.Errorf("parsed %+v", opts)
	}
}

// requiredFlags are chopi's flags parseOptions requires, each with a value.
var requiredFlags = []string{"--dir", "/d", "--parent", "42", "--relay-log", "/l",
	"--network", "/n", "--relay-config", "/r", "--add-network", "/an",
	"--network-template", "/t"}

func TestParseOptionsRefuses(t *testing.T) {
	// Each of chopi's flags left out in turn.
	for i := 0; i < len(requiredFlags); i += 2 {
		args := append(slices.Clone(requiredFlags[:i]), requiredFlags[i+2:]...)
		if _, err := parseOptions(append(args, "--")); err == nil {
			t.Errorf("accepted without %s", requiredFlags[i])
		}
	}
	for _, args := range [][]string{
		requiredFlags, // no smokescreen flags
		append(slices.Clone(requiredFlags), "--bogus", "1", "--"), // unknown
		{"--dir", "/d", "--parent", "x", "--relay-log", "/l", "--network", "/n",
			"--add-network", "/an", "--relay-config", "/r", "--"}, // not a pid
		{"--dir", "/d", "--parent", "-1", "--relay-log", "/l", "--network", "/n",
			"--add-network", "/an", "--relay-config", "/r", "--"}, // not a pid
		{"--dir"}, // no value
		append(slices.Clone(requiredFlags), "--loopback-port", "web=24001", "--"), // ports, but no serving dir
		append(slices.Clone(requiredFlags), "--serving-dir", "/s", "--"),          // a serving dir, but no ports
		append(slices.Clone(requiredFlags), "--serving-dir", "/s", "--loopback-port", "web=24001",
			"--loopback-port", "api=24001", "--"), // a port given two names
	} {
		if _, err := parseOptions(args); err == nil {
			t.Errorf("%q: accepted", args)
		}
	}
	for _, port := range []string{"24001", "=24001", "web=", "web=x", "web=0", "web=65536", "../web=24001", "a/b=24001", "Web=24001"} {
		args := append(slices.Clone(requiredFlags), "--serving-dir", "/s", "--loopback-port", port, "--")
		if _, err := parseOptions(args); err == nil {
			t.Errorf("--loopback-port %q: accepted", port)
		}
	}
}

func TestTakeEnvTakesTheSetOnesOut(t *testing.T) {
	t.Setenv("CHOPI_TEST_SET", "v")
	t.Setenv("CHOPI_TEST_EMPTY", "")
	os.Unsetenv("CHOPI_TEST_UNSET")
	got := takeEnv("CHOPI_TEST_SET", "CHOPI_TEST_EMPTY", "CHOPI_TEST_UNSET")
	if !slices.Equal(got, []string{"CHOPI_TEST_SET=v", "CHOPI_TEST_EMPTY="}) {
		t.Errorf("took %q", got)
	}
	for _, name := range []string{"CHOPI_TEST_SET", "CHOPI_TEST_EMPTY"} {
		if _, set := os.LookupEnv(name); set {
			t.Errorf("%s left in the environment", name)
		}
	}
}

// The render of the relays' config gets the GitHub allowlist as arguments, one per entry, and runs
// with its own env.
func TestRelayConfigRendersWithItsEnv(t *testing.T) {
	dir := t.TempDir()
	cmd := filepath.Join(dir, "render")
	writeFile(t, cmd, "#!/bin/sh\necho note >&2\nfor e; do printf '[%s]' \"$e\"; done\nprintf ':%s' \"$CHOPI_TEST_TOKEN\"\n")
	os.Chmod(cmd, 0o755)
	config, notes, err := relayConfig{cmd: cmd,
		env: []string{"CHOPI_TEST_TOKEN=t"}}.render(context.Background(), []string{"o/r", "o/*", "p/r"})
	if err != nil || string(config) != "[o/r][o/*][p/r]:t" || notes != "note" {
		t.Errorf("rendered %q, notes %q, err %v", config, notes, err)
	}
}

func TestRelayConfigSaysWhyItFailed(t *testing.T) {
	cmd := filepath.Join(t.TempDir(), "render")
	writeFile(t, cmd, "#!/bin/sh\necho partial\necho 'no token' >&2\nexit 1\n")
	os.Chmod(cmd, 0o755)
	config, notes, err := relayConfig{cmd: cmd}.render(context.Background(), nil)
	if err == nil || !strings.Contains(err.Error(), "no token") || config != nil || notes != "" {
		t.Errorf("rendered %q, notes %q, err %v: want no config, and why", config, notes, err)
	}
}

func TestRelayConfigRenderStopsWithItsChildren(t *testing.T) {
	cmd, pidFile := stuckRender(t)
	ctx, cancel := context.WithCancel(context.Background())
	rendered := make(chan error, 1)
	go func() {
		_, _, err := relayConfig{cmd: cmd}.render(ctx, nil)
		rendered <- err
	}()
	pid := awaitPid(t, pidFile)
	cancel()
	select {
	case err := <-rendered:
		if err == nil {
			t.Error("a cancelled render succeeded")
		}
	case <-time.After(renderCancelGrace + 3*time.Second):
		t.Fatal("the render outlived its cancel")
	}
	if !pidGone(pid) {
		syscall.Kill(pid, syscall.SIGKILL)
		t.Fatal("the render's child outlived its cancel")
	}
}

func TestStopAllStopsAReloadsRender(t *testing.T) {
	cmd, pidFile := stuckRender(t)
	s := newRelaySupervisor(nil, filepath.Join(t.TempDir(), "log"), relayConfig{cmd: cmd})
	reloaded := make(chan error, 1)
	go func() { reloaded <- s.reload(context.Background(), nil) }()
	pid := awaitPid(t, pidFile)
	s.stopAll()
	// Checked at once, not waited for: stopAll returns only once the render's group is gone.
	if syscall.Kill(pid, 0) == nil {
		syscall.Kill(pid, syscall.SIGKILL)
		t.Fatal("the render's child outlived stopAll")
	}
	if err := <-reloaded; err == nil {
		t.Error("a reload stopped as it rendered succeeded")
	}
	if err := s.reload(context.Background(), nil); err == nil {
		t.Error("a reload after stopAll succeeded")
	}
}

// stuckRender writes a render command whose child waits as gh would at a keychain prompt, holding
// the output pipe, and writes its pid to pidFile.
func stuckRender(t *testing.T) (cmd, pidFile string) {
	dir := t.TempDir()
	cmd, pidFile = filepath.Join(dir, "render"), filepath.Join(dir, "pid")
	writeFile(t, cmd, "#!/bin/sh\nsleep 30 &\necho $! >'"+pidFile+"'\nwait\n")
	os.Chmod(cmd, 0o755)
	return cmd, pidFile
}

// awaitPid returns the pid a stuckRender command writes to pidFile once its child has started.
func awaitPid(t *testing.T, pidFile string) int {
	t.Helper()
	var pid int
	for deadline := time.Now().Add(5 * time.Second); pid == 0; time.Sleep(10 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("the render's child never started")
		}
		got, _ := os.ReadFile(pidFile)
		fmt.Sscan(string(got), &pid)
	}
	return pid
}

func TestOutputSinceIsTheRestOnOneLine(t *testing.T) {
	path := filepath.Join(t.TempDir(), "log")
	writeFile(t, path, "old\nnew line\n  and more\n")
	if got := outputSince(path, 4); got != "new line and more" {
		t.Errorf("got %q", got)
	}
	if got := outputSince(filepath.Join(t.TempDir(), "missing"), 0); got != "" {
		t.Errorf("got %q from no file", got)
	}
}

func TestWatchExitCancelsOnceTheProcessExits(t *testing.T) {
	child := exec.Command("sleep", "30")
	if err := child.Start(); err != nil {
		t.Fatal(err)
	}
	exited, err := watchExit(context.Background(), child.Process.Pid)
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-exited.Done():
		t.Fatal("cancelled while the process runs")
	case <-time.After(100 * time.Millisecond):
	}
	child.Process.Kill()
	select {
	case <-exited.Done():
	case <-time.After(5 * time.Second):
		t.Fatal("not cancelled after the process exited")
	}
	child.Wait()
}

func TestWatchExitCancelsForAProcessAlreadyGone(t *testing.T) {
	child := exec.Command("true")
	if err := child.Run(); err != nil {
		t.Fatal(err)
	}
	exited, err := watchExit(context.Background(), child.Process.Pid)
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-exited.Done():
	case <-time.After(5 * time.Second):
		t.Fatal("not cancelled for a process already gone")
	}
}

func TestReportPortsWritesThemAndNothingElse(t *testing.T) {
	dir := t.TempDir()
	if err := reportPorts(filepath.Join(dir, portsFileName), ports{proxy: 24760, relay: 24761}); err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile(filepath.Join(dir, portsFileName))
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != "proxy 24760\nrelay 24761\n" {
		t.Errorf("ports file holds %q", got)
	}
	entries, _ := os.ReadDir(dir)
	if len(entries) != 1 {
		t.Errorf("dir holds %d entries, want just the ports file: the temporary must not be left behind", len(entries))
	}
}

func TestListenAPIRelayExplainsASocketPathTooLong(t *testing.T) {
	sock := "/" + strings.Repeat("d", maxSocketPath)
	_, err := listenAPIRelay(sock)
	if err == nil || !strings.Contains(err.Error(), "past the 103 macOS allows") {
		t.Errorf("got %v, want the length limit named: bind itself only says \"invalid argument\"", err)
	}
}
