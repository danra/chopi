package main

import (
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// testLoopbackPort is the session's port for the loopback port testLoopbackName, served on
// testServedPort.
const (
	testLoopbackPort = 23456
	testLoopbackName = "web"
	testServedPort   = 34567
)

// testLoopbackPorts is the loopback port testLoopbackName, by testLoopbackPort, with a serving dir
// of its own.
func testLoopbackPorts(t *testing.T) *loopbackPorts {
	return newLoopbackPorts(map[int]string{testLoopbackPort: testLoopbackName}, t.TempDir())
}

// fakeProcess is a process the fake process table has.
type fakeProcess struct {
	ppid  int
	start time.Time
}

// fakeProcesses is a process table holding procs, by PID.
func fakeProcesses(procs map[int]fakeProcess) processLookup {
	return func(pid int) (int, time.Time, error) {
		p, ok := procs[pid]
		if !ok {
			return 0, time.Time{}, fmt.Errorf("no process %d", pid)
		}
		return p.ppid, p.start, nil
	}
}

// fakeLoopback is the loopback port testLoopbackName, seeing the processes procs, and listeners
// listening on testServedPort, registered as served there by server, unless server is 0.
func fakeLoopback(t *testing.T, server int, procs map[int]fakeProcess, listeners ...int) *loopbackPorts {
	l := testLoopbackPorts(t)
	l.process = fakeProcesses(procs)
	l.listeners = func(_ context.Context, port int) ([]int, error) {
		if port != testServedPort {
			t.Errorf("asked for the listeners on port %d", port)
		}
		return listeners, nil
	}
	if server != 0 {
		register(t, l, server, testServedPort)
	}
	return l
}

// checkServed checks, as dial does, that a `chopi --serve` session serves testLoopbackName, but
// without the connect dial makes before checking the listeners, which
// TestDialDoesNotReachAProcessTaking... covers.
func (l *loopbackPorts) checkServed() error {
	server, port, err := liveRegistration(filepath.Join(l.servingDir, testLoopbackName), l.process)
	if err != nil {
		return err
	}
	return l.checkListeners(context.Background(), port, server)
}

// register writes the registration of testLoopbackName's server, the process server listening on
// port, in l's serving dir.
func register(t *testing.T, l *loopbackPorts, server, port int) {
	writeFile(t, filepath.Join(l.servingDir, testLoopbackName), fmt.Sprintf("%d %d\n", server, port))
}

func TestCheckServed(t *testing.T) {
	before := time.Now().Add(-time.Hour)
	after := time.Now().Add(time.Hour)
	// chopi (100) serving, the server (102) under it, by way of the sandbox (101);
	// another process (200), outside the session; and one (400) started after the registration.
	procs := map[int]fakeProcess{
		100: {1, before}, 101: {100, before}, 102: {101, before}, 200: {1, before},
		400: {1, after},
	}
	for _, c := range []struct {
		name      string
		server    int
		listeners []int
		refusal   string // "" for served
	}{
		{"served by a process under the session", 100, []int{102}, ""},
		{"served by the session's own process", 100, []int{100}, ""},
		{"no session registered", 0, []int{102}, "no `chopi --serve` session"},
		{"the registered session gone", 300, []int{102}, "is gone"},
		{"the registered PID taken by a later process", 400, []int{400}, "is gone"},
		{"nothing listening", 100, nil, "nothing listens"},
		{"a process outside the session listening", 100, []int{200}, "process 200, outside"},
		{"one of the listeners outside the session", 100, []int{102, 200}, "process 200, outside"},
	} {
		t.Run(c.name, func(t *testing.T) {
			err := fakeLoopback(t, c.server, procs, c.listeners...).checkServed()
			if c.refusal == "" {
				if err != nil {
					t.Fatalf("refused: %v", err)
				}
				return
			}
			if err == nil || !strings.Contains(err.Error(), c.refusal) {
				t.Fatalf("got %v, want a refusal saying %q", err, c.refusal)
			}
		})
	}
}

func TestCheckServedRefusesAMalformedRegistration(t *testing.T) {
	for content, refusal := range map[string]string{
		"":              "isn't a process and a port",
		"100":           "isn't a process and a port",
		"100 2000 3000": "isn't a process and a port",
		"x 2000":        "names no process",
		"1 2000":        "names no process",
		"-5 2000":       "names no process",
		"100 x":         "names no port",
		"100 0":         "names no port",
		"100 65536":     "names no port",
	} {
		l := testLoopbackPorts(t)
		writeFile(t, filepath.Join(l.servingDir, testLoopbackName), content)
		if err := l.checkServed(); err == nil || !strings.Contains(err.Error(), refusal) {
			t.Errorf("registration %q: got %v, want a refusal saying %q", content, err, refusal)
		}
	}
}

func TestProcessInfoSeesThisProcess(t *testing.T) {
	ppid, start, err := processInfo(os.Getpid())
	if err != nil {
		t.Fatal(err)
	}
	if ppid != os.Getppid() {
		t.Errorf("parent %d, want %d", ppid, os.Getppid())
	}
	if start.IsZero() || start.After(time.Now()) {
		t.Errorf("start time %v", start)
	}
}

func TestProcessInfoRefusesAProcessGone(t *testing.T) {
	pid := gonePID(t)
	if _, _, err := processInfo(pid); err == nil {
		t.Errorf("process %d, gone, has info", pid)
	}
}

func helloServer(t *testing.T) *httptest.Server {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, "hello")
	}))
	t.Cleanup(server.Close)
	return server
}

// serverPort is the port server listens on.
func serverPort(server *httptest.Server) int { return portOf(server.Listener.(*net.TCPListener)) }

func TestTCPListenersFindsThisProcess(t *testing.T) {
	server := helloServer(t)
	pids, err := tcpListeners(context.Background(), serverPort(server))
	if err != nil {
		t.Fatal(err)
	}
	if len(pids) != 1 || pids[0] != os.Getpid() {
		t.Errorf("listeners %v, want just this process, %d", pids, os.Getpid())
	}
}

func TestTCPListenersFindsNoneOnAFreePort(t *testing.T) {
	// A port most likely free.
	pids, err := tcpListeners(context.Background(), 29999)
	if err != nil {
		t.Fatal(err)
	}
	if len(pids) != 0 {
		t.Skipf("port 29999 is in use, by %v", pids)
	}
}
