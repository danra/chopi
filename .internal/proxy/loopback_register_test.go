package main

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"
)

// The processes testRegistrar sees: the chopi registering, another running, and one started after
// any registration a test writes, as one that took the PID of a chopi gone.
const (
	testChopi  = 100
	otherChopi = 200
	laterProc  = 400
)

// testRegistrar picks from the ports minPort to maxPort, all free but those in taken.
func testRegistrar(minPort, maxPort int, taken ...int) loopbackRegistrar {
	before, after := time.Now().Add(-time.Hour), time.Now().Add(time.Hour)
	return loopbackRegistrar{
		minPort: minPort, maxPort: maxPort,
		isFree: func(port int) bool { return !slices.Contains(taken, port) },
		process: fakeProcesses(map[int]fakeProcess{
			testChopi: {1, before}, otherChopi: {1, before}, laterProc: {1, after},
		}),
	}
}

// testServingDirs returns the serving dirs of two repos, in one root, with the registrations given,
// by path in the root.
func testServingDirs(t *testing.T, registrations map[string]string) (a, b string) {
	t.Helper()
	root := t.TempDir()
	a, b = filepath.Join(root, "repo-a"), filepath.Join(root, "repo-b")
	for path, content := range registrations {
		path = filepath.Join(root, path)
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			t.Fatal(err)
		}
		writeFile(t, path, content)
	}
	return a, b
}

func TestRegisterWritesTheRegistrationTheProxyReads(t *testing.T) {
	dir, _ := testServingDirs(t, nil)
	r := testRegistrar(34001, 34001)
	port, err := r.register(dir, "web", testChopi)
	if err != nil || port != 34001 {
		t.Fatalf("got port %d, %v", port, err)
	}
	server, port, err := liveRegistration(filepath.Join(dir, "web"), r.process)
	if err != nil || server != testChopi || port != 34001 {
		t.Errorf("the registration reads as process %d, port %d, %v", server, port, err)
	}
	if entries, _ := os.ReadDir(dir); len(entries) != 1 {
		t.Errorf("the serving dir holds %v, want the registration alone", entries)
	}
}

func TestRegisterRefusesANameALiveSessionServes(t *testing.T) {
	registration := fmt.Sprintf("%d 34009\n", otherChopi)
	dir, _ := testServingDirs(t, map[string]string{"repo-a/web": registration})
	_, err := testRegistrar(34001, 34003).register(dir, "web", testChopi)
	if err == nil || !strings.Contains(err.Error(), "chopi process 200 already serves it") {
		t.Errorf("got %v, want a refusal naming the process", err)
	}
	if content := readFile(t, filepath.Join(dir, "web")); content != registration {
		t.Errorf("its registration became %q", content)
	}
}

func TestRegisterTakesOverADeadRegistrationAndItsPort(t *testing.T) {
	for what, content := range map[string]string{
		"of a session gone":               "300 34001\n",
		"whose PID a later process took":  fmt.Sprintf("%d 34001\n", laterProc),
		"malformed, as if edited by hand": "nonsense",
	} {
		dir, _ := testServingDirs(t, map[string]string{"repo-a/web": content})
		if port, err := testRegistrar(34001, 34001).register(dir, "web", testChopi); err != nil || port != 34001 {
			t.Errorf("a registration %s: got port %d, %v", what, port, err)
		}
	}
}

func TestRegisterSkipsPortsRegisteredInAnyRepoOrTaken(t *testing.T) {
	registrations := map[string]string{
		"repo-a/api": fmt.Sprintf("%d 34001\n", otherChopi),
		"repo-b/web": fmt.Sprintf("%d 34002\n", otherChopi),
	}
	dir, _ := testServingDirs(t, registrations)
	if port, err := testRegistrar(34001, 34004, 34003).register(dir, "web", testChopi); err != nil || port != 34004 {
		t.Errorf("got port %d, %v, want 34004, the only one left", port, err)
	}

	dir, _ = testServingDirs(t, registrations)
	_, err := testRegistrar(34001, 34003, 34003).register(dir, "web", testChopi)
	if err == nil || !strings.Contains(err.Error(), "no free port") {
		t.Errorf("with no port left: got %v", err)
	}
	if _, err := os.Stat(filepath.Join(dir, "web")); !os.IsNotExist(err) {
		t.Errorf("with no port left, something is registered: %v", err)
	}
}

func TestRegisterWaitsForTheLockOfAllRepos(t *testing.T) {
	a, b := testServingDirs(t, nil)
	r := testRegistrar(34001, 34002)
	if _, err := r.register(a, "web", testChopi); err != nil {
		t.Fatal(err)
	}
	lock, err := lockDir(filepath.Dir(a), 0)
	if err != nil {
		t.Fatalf("the lock isn't released: %v", err)
	}
	defer lock.Close()
	if _, err := r.register(b, "web", testChopi); err == nil || !strings.Contains(err.Error(), "holds the lock") {
		t.Errorf("with the lock held: got %v, want a refusal", err)
	}
	time.AfterFunc(50*time.Millisecond, func() { lock.Close() })
	r.lockTimeout = 5 * time.Second
	if _, err := r.register(b, "web", testChopi); err != nil {
		t.Errorf("with the lock released as it waits: %v", err)
	}
}

func TestRunRegisterLoopback(t *testing.T) {
	dir, _ := testServingDirs(t, nil)
	pid := strconv.Itoa(os.Getpid())
	run := func(args ...string) (code int, stdout, stderr string) {
		var out, errOut bytes.Buffer
		code = runRegisterLoopback(args, &out, &errOut)
		return code, out.String(), errOut.String()
	}
	code, stdout, stderr := run("--serving-dir", dir, "--name", "web", "--pid", pid)
	port, err := parsePort(strings.TrimSuffix(stdout, "\n"))
	if code != 0 || err != nil || port < 30000 || port > 39999 || stderr != "" {
		t.Errorf("got exit %d, stdout %q, stderr %q, want just a port", code, stdout, stderr)
	}
	code, stdout, stderr = run("--serving-dir", dir, "--name", "web", "--pid", pid)
	if code != 1 || stdout != "" || !strings.HasPrefix(stderr, "chopi: --serve web: chopi process "+pid) {
		t.Errorf("registered again: got exit %d, stdout %q, stderr %q", code, stdout, stderr)
	}
	for _, args := range [][]string{
		{"--name", "web", "--pid", pid},
		{"--serving-dir", dir, "--name", "../web", "--pid", pid},
		{"--serving-dir", dir, "--name", "web"},
		{"--serving-dir", dir, "--name", "web", "--pid", pid, "more"},
	} {
		if code, _, _ := run(args...); code != 2 {
			t.Errorf("%q: got exit %d, want 2", args, code)
		}
	}
}

func TestRefusesConnections(t *testing.T) {
	listener, err := listenLoopback()
	if err != nil {
		t.Fatal(err)
	}
	port := portOf(listener)
	if refusesConnections(port) {
		t.Error("a port listened on refuses connections")
	}
	listener.Close()
	if !refusesConnections(port) {
		t.Error("a port no longer listened on takes connections")
	}
}
