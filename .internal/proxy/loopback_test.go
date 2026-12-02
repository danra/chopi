package main

import (
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/stripe/smokescreen/pkg/smokescreen"
	acl "github.com/stripe/smokescreen/pkg/smokescreen/acl/v1"
)

// testLoopbackPort is the session's port for the loopback port testLoopbackName, served on
// testServedPort. testRelayPort is the git relay's.
const (
	testLoopbackPort = 23456
	testLoopbackName = "web"
	testServedPort   = 34567
	testRelayPort    = 24761
)

func TestLoopbackPortsAllowOnlyTheirPortsOnLoopback(t *testing.T) {
	l := testLoopbackPorts(t.TempDir())
	port, other := strconv.Itoa(testLoopbackPort), strconv.Itoa(testLoopbackPort+1)
	for _, c := range []struct {
		host, reqHost string
		want          bool
	}{
		{"127.0.0.1", "127.0.0.1:" + port, true},
		{"localhost", "localhost:" + port, true},
		{"LocalHost", "LocalHost:" + port, true},
		{"127.0.0.1", "127.0.0.1:" + strconv.Itoa(testRelayPort), true},
		{"127.0.0.1", "127.0.0.1:" + other, false},
		{"127.0.0.1", "127.0.0.1", false},
		{"example.com", "example.com:" + port, false},
	} {
		got := l.allows(acl.DecideArgs{Host: c.host, Req: &http.Request{Host: c.reqHost}})
		if got != c.want {
			t.Errorf("allows(%s, %s) = %v, want %v", c.host, c.reqHost, got, c.want)
		}
	}
}

// testLoopbackPorts is the loopback port testLoopbackName, by testLoopbackPort, served from the
// serving dir dir, with the relay on testRelayPort.
func testLoopbackPorts(dir string) *loopbackPorts {
	return newLoopbackPorts(map[int]string{testLoopbackPort: testLoopbackName}, dir, testRelayPort)
}

// fakeProcess is a process the fake process table has.
type fakeProcess struct {
	ppid  int
	start time.Time
}

// fakeProcesses is a process table holding procs, by PID.
func fakeProcesses(procs map[int]fakeProcess) func(int) (int, time.Time, error) {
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
	l := testLoopbackPorts(t.TempDir())
	l.process = fakeProcesses(procs)
	l.listeners = func(_ context.Context, port int) ([]int, error) {
		if port != testServedPort {
			t.Errorf("asked for the listeners on port %d", port)
		}
		return listeners, nil
	}
	if server != 0 {
		register(t, l.servingDir, testLoopbackName, server, testServedPort)
	}
	return l
}

// checkServed checks, as dial does, that a `chopi --serve` session serves name, but without the
// connect dial makes before checking the listeners, which TestDialDoesNotReachAProcessTaking...
// covers.
func (l *loopbackPorts) checkServed(ctx context.Context, name string) error {
	server, port, err := l.servingSession(name)
	if err != nil {
		return err
	}
	return l.checkListeners(ctx, name, port, server)
}

// register writes the registration of name's server, the process server listening on port, in
// the serving dir dir.
func register(t *testing.T, dir, name string, server, port int) {
	writeFile(t, filepath.Join(dir, name), fmt.Sprintf("%d %d\n", server, port))
}

func TestCheckServed(t *testing.T) {
	before := time.Now().Add(-time.Hour)
	after := time.Now().Add(time.Hour)
	// chopi (100) serving, the server (102) under it, by way of the sandbox (101); and another
	// process (200), outside the session.
	procs := map[int]fakeProcess{
		100: {1, before}, 101: {100, before}, 102: {101, before}, 200: {1, before},
	}
	for _, c := range []struct {
		name      string
		server    int
		procs     map[int]fakeProcess
		listeners []int
		refusal   string // "" for served
	}{
		{"served by a process under the session", 100, procs, []int{102}, ""},
		{"served by the session's own process", 100, procs, []int{100}, ""},
		{"no session registered", 0, procs, []int{102}, "no `chopi --serve` session"},
		{"the registered session gone", 300, procs, []int{102}, "is gone"},
		{"the registered PID taken by a later process", 100,
			map[int]fakeProcess{100: {1, after}, 101: {100, after}, 102: {101, after}}, []int{102}, "is gone"},
		{"nothing listening", 100, procs, nil, "nothing listens"},
		{"a process outside the session listening", 100, procs, []int{200}, "process 200, outside"},
		{"one of the listeners outside the session", 100, procs, []int{102, 200}, "process 200, outside"},
	} {
		t.Run(c.name, func(t *testing.T) {
			err := fakeLoopback(t, c.server, c.procs, c.listeners...).checkServed(context.Background(), testLoopbackName)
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
		l := testLoopbackPorts(t.TempDir())
		writeFile(t, filepath.Join(l.servingDir, testLoopbackName), content)
		if err := l.checkServed(context.Background(), testLoopbackName); err == nil || !strings.Contains(err.Error(), refusal) {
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
	cmd := exec.Command("true")
	if err := cmd.Run(); err != nil {
		t.Fatal(err)
	}
	if _, _, err := processInfo(cmd.Process.Pid); err == nil {
		t.Errorf("process %d, gone, has info", cmd.Process.Pid)
	}
}

// startServingProxy starts the proxy (startProxy) with the loopback port testLoopbackName the
// session's port, served on server's port by the process serving.
func startServingProxy(t *testing.T, server *httptest.Server, serving int) *http.Client {
	servingDir := t.TempDir()
	register(t, servingDir, testLoopbackName, serving, portOf(server.Listener.(*net.TCPListener)))
	return startProxy(t, testLoopbackPorts(servingDir))
}

// startProxy starts the proxy's smokescreen, as main does, its rules allowing nothing, with the
// loopback ports l. It returns a client using the proxy.
func startProxy(t *testing.T, l *loopbackPorts) *http.Client {
	listener, err := listenLoopback()
	if err != nil {
		t.Fatal(err)
	}
	conf := smokescreen.NewConfig()
	useListener(conf, listener)
	conf.AcceptResponseHandler = streamUnsizedResponse
	conf.AllowMissingRole = true
	rules, err := newRules(conf, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	conf.EgressACL = rules
	l.useWith(conf)
	quit := make(chan interface{})
	go smokescreen.StartWithConfig(conf, quit)
	t.Cleanup(func() { close(quit) })
	client := &http.Client{
		Transport: &http.Transport{Proxy: http.ProxyURL(&url.URL{Scheme: "http", Host: listener.Addr().String()})},
		Timeout:   5 * time.Second,
	}
	t.Cleanup(client.CloseIdleConnections)
	return client
}

func helloServer(t *testing.T) *httptest.Server {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, "hello")
	}))
	t.Cleanup(server.Close)
	return server
}

// assertRefused checks the proxy refuses to get url with client, because of why.
func assertRefused(t *testing.T, client *http.Client, url, why string) {
	t.Helper()
	if status, body := getWithStatus(t, client, url); status == http.StatusOK || strings.Contains(body, "hello") {
		t.Errorf("got %d %q through, %s", status, body, why)
	}
}

// sessionURL is the URL of the loopback port testLoopbackName, by host and the session's port.
func sessionURL(host string) string {
	return fmt.Sprintf("http://%s:%d/", host, testLoopbackPort)
}

// This process listens, so registered as the server, it serves, on the port it registered.
func TestProxyConnectsToALoopbackPortServed(t *testing.T) {
	server := helloServer(t)
	client := startServingProxy(t, server, os.Getpid())
	for _, host := range []string{"127.0.0.1", "localhost"} {
		status, body := getWithStatus(t, client, sessionURL(host))
		if status != http.StatusOK || body != "hello" {
			t.Errorf("%s: got %d %q, want the server's hello", host, status, body)
		}
	}
}

func TestProxyRefusesALoopbackPortNoSessionServes(t *testing.T) {
	client := startProxy(t, testLoopbackPorts(t.TempDir()))
	assertRefused(t, client, sessionURL("127.0.0.1"), "with no session serving")
}

// A session registered as serving, but another process listening: this one, which doesn't
// descend from the sleep registered.
func TestProxyRefusesALoopbackPortAnotherProcessListensOn(t *testing.T) {
	sleep := exec.Command("sleep", "30")
	if err := sleep.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { sleep.Process.Kill(); sleep.Wait() })
	// Registered after the sleep started, as chopi registers after it starts.
	time.Sleep(10 * time.Millisecond)
	server := helloServer(t)
	client := startServingProxy(t, server, sleep.Process.Pid)
	assertRefused(t, client, sessionURL("127.0.0.1"), "from a process outside the serving session")
}

// The relay, which the proxy itself listens on, it connects to with no registration, and with no
// loopback port named.
func TestProxyConnectsToTheRelay(t *testing.T) {
	relay := helloServer(t)
	client := startProxy(t, newLoopbackPorts(nil, "", portOf(relay.Listener.(*net.TCPListener))))
	status, body := getWithStatus(t, client, relay.URL)
	if status != http.StatusOK || body != "hello" {
		t.Errorf("got %d %q, want the relay's hello", status, body)
	}
}

// A loopback port the session has no name for stays refused, served or not: the port a name is
// served on among them, as the proxy connects to it only by the session's port for the name.
func TestProxyRefusesOtherLoopbackPorts(t *testing.T) {
	server := helloServer(t)
	other := helloServer(t)
	client := startServingProxy(t, server, os.Getpid())
	assertRefused(t, client, other.URL, "from a port not the repo's")
	assertRefused(t, client, server.URL, "from the port served, not the session's for its name")
}

func TestTCPListenersFindsThisProcess(t *testing.T) {
	server := helloServer(t)
	pids, err := tcpListeners(context.Background(), portOf(server.Listener.(*net.TCPListener)))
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

// The session's server stops right after the check finds it listening, and a process outside the
// session takes its port: the request must not reach the process that took it.
func TestDialDoesNotReachAProcessTakingThePortAfterTheCheck(t *testing.T) {
	served, err := listenLoopback()
	if err != nil {
		t.Fatal(err)
	}
	defer served.Close()
	port := portOf(served)
	before := time.Now().Add(-time.Hour)
	// chopi (100) serving, its server (102) under it; and another process (200), outside the session.
	procs := map[int]fakeProcess{100: {1, before}, 102: {100, before}, 200: {1, before}}
	l := testLoopbackPorts(t.TempDir())
	l.process = fakeProcesses(procs)
	register(t, l.servingDir, testLoopbackName, 100, port)
	var taker *net.TCPListener
	defer func() {
		if taker != nil {
			taker.Close()
		}
	}()
	l.listeners = func(context.Context, int) ([]int, error) {
		if taker != nil {
			return []int{200}, nil
		}
		// The server listens as the check asks, then stops, and the other process takes its port.
		served.Close()
		taker, err = net.ListenTCP("tcp", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1), Port: port})
		if err != nil {
			t.Fatalf("taking the port: %v", err)
		}
		return []int{102}, nil
	}

	conn, err := l.dial(context.Background(), "tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(testLoopbackPort)), time.Second)
	if err == nil {
		defer conn.Close()
		conn.Write([]byte("GET / HTTP/1.1\r\n\r\n"))
	}
	taker.SetDeadline(time.Now().Add(200 * time.Millisecond))
	if reached, err := taker.Accept(); err == nil {
		reached.Close()
		t.Fatal("the dial reached the process that took the port after the check")
	}
}
