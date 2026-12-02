package main

// The repo's named loopback ports (CHOPI_LOOPBACK_PORTS). The sandbox reaches them only through
// the proxy, which connects to one only while a `chopi --serve` session of the repo serves it: one
// whose process a registration names, and from which every process listening on the port it
// registered descends. Otherwise, whatever else took the port, maybe a server outside the sandbox
// that runs the code it is sent, would get the sandboxed command's requests.
//
// A session knows each name by a port of its own: the port its `--serve` session listens on,
// picked free as it starts, or else a fixed one standing for the name, which nothing listens on.
// The proxy connects a request for either to the port the registration names.
//
// The check runs as the proxy dials, for each connection, as the proxy's config can't follow a
// server starting and stopping.
//
// The session's git relay, also on loopback, the proxy connects to as it is: the proxy listens on
// it itself, so nothing else can take it.

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/stripe/smokescreen/pkg/smokescreen"
	acl "github.com/stripe/smokescreen/pkg/smokescreen/acl/v1"
	"golang.org/x/sys/unix"
)

// loopbackPorts are the repo's loopback ports, the session's port for each name, with the dir
// their servers register in: DIR/NAME holds "PID PORT", the PID of the chopi serving NAME and the
// port it listens on, written as that chopi starts serving it (see loopback_register.go), and
// removed as it ends. relay is the port of the session's git relay.
type loopbackPorts struct {
	names      map[int]string
	servingDir string
	relay      int
	// listeners returns the PIDs of the processes listening on a TCP port, on any address.
	listeners func(ctx context.Context, port int) ([]int, error)
	process   processLookup
}

// processLookup returns a process's parent and its start time, or an error if there is no such
// process.
type processLookup func(pid int) (ppid int, start time.Time, err error)

// newLoopbackPorts returns the loopback ports, names giving each port's name, with servingDir
// their registrations' dir, and relay the git relay's port.
func newLoopbackPorts(names map[int]string, servingDir string, relay int) *loopbackPorts {
	return &loopbackPorts{names: names, servingDir: servingDir, relay: relay, listeners: tcpListeners, process: processInfo}
}

// maxIdleConnsPerHost is how many idle connections to a host the proxy keeps for plain HTTP
// requests to reuse. Go's default of 2 would have a client making more requests at once, as a
// browser does, wait for the listeners' check, an lsof run, again and again. It applies to every
// host, so it is set only in a session with loopback ports.
const maxIdleConnsPerHost = 32

// useWith has conf let requests reach the loopback ports, besides what its EgressACL allows: its
// decider lets them through (allows), its ranges allow 127.0.0.1 on those ports alone, and its
// dial connects to the port a server of the repo's serves them on (dial).
func (l *loopbackPorts) useWith(conf *smokescreen.Config) error {
	conf.EgressACL = loopbackDecider{l, conf.EgressACL}
	addresses := []string{fmt.Sprintf("127.0.0.1:%d", l.relay)}
	for port := range l.names {
		addresses = append(addresses, fmt.Sprintf("127.0.0.1:%d", port))
	}
	if err := conf.SetAllowAddresses(addresses); err != nil {
		return err
	}
	conf.ProxyDialTimeout = l.dial
	if len(l.names) > 0 {
		conf.TransportMaxIdleConnsPerHost = maxIdleConnsPerHost
	}
	return nil
}

// loopbackDecider decides by rules, but for a request for one of the repo's loopback ports, which
// it lets through for the dial to decide on.
type loopbackDecider struct {
	ports *loopbackPorts
	rules acl.Decider
}

func (d loopbackDecider) Decide(args acl.DecideArgs) (acl.Decision, error) {
	if d.ports.allows(args) {
		return acl.Decision{Result: acl.Allow, Reason: "the git relay, or a loopback port of the repo's, connected to only while served"}, nil
	}
	return d.rules.Decide(args)
}

// allows reports whether args ask for a loopback port, or the relay, by 127.0.0.1 or localhost,
// which the rules would deny, as no network config allows them. Whether to connect to a loopback
// port is for the dial to decide.
func (l *loopbackPorts) allows(args acl.DecideArgs) bool {
	if args.Req == nil {
		return false
	}
	if args.Host != "127.0.0.1" && !strings.EqualFold(args.Host, "localhost") {
		return false
	}
	_, portText, err := net.SplitHostPort(args.Req.Host)
	if err != nil {
		return false
	}
	port, _ := strconv.Atoi(portText)
	_, ok := l.names[port]
	return ok || port == l.relay
}

// dial is smokescreen's dial, as it would dial without one, but for a loopback port, which it
// connects, on 127.0.0.1, to the port its name's `chopi --serve` session registered, only while
// that session serves it. address is resolved: any name that resolves to loopback gets the check
// too, whatever rule allowed it.
//
// It checks the listeners only once connected: a connection stays with the socket that listened as
// it was made, so a process taking the port once the check is done can't get it, nor the request
// sent on it.
func (l *loopbackPorts) dial(ctx context.Context, network, address string, timeout time.Duration) (net.Conn, error) {
	dialer := net.Dialer{Timeout: timeout}
	host, portText, _ := net.SplitHostPort(address)
	port, _ := strconv.Atoi(portText)
	name, ok := l.names[port]
	if !ok || !net.ParseIP(host).IsLoopback() {
		return dialer.DialContext(ctx, network, address)
	}
	server, served, err := liveRegistration(filepath.Join(l.servingDir, name), l.process)
	if err != nil {
		return nil, refusal(name, err)
	}
	conn, err := dialer.DialContext(ctx, network, net.JoinHostPort("127.0.0.1", strconv.Itoa(served)))
	if err != nil {
		return nil, err
	}
	if err := l.checkListeners(ctx, served, server); err != nil {
		conn.Close()
		return nil, refusal(name, err)
	}
	return conn, nil
}

// readRegistration returns the content of the registration at path and the time it was written,
// both of the one file (openRegular).
func readRegistration(path string) ([]byte, time.Time, error) {
	registration, st, err := openRegular(path, 0)
	if err != nil {
		return nil, time.Time{}, err
	}
	defer registration.Close()
	content, err := io.ReadAll(registration)
	return content, st.ModTime(), err
}

// refusal is the error refusing to connect to the loopback port name, because of reason.
func refusal(name string, reason error) error {
	return fmt.Errorf("chopi: not connecting to loopback port %s: %w", name, reason)
}

// liveRegistration returns the process and the port the registration at path names, if the process
// runs, as process tells, and started before the registration was written, so isn't one that took
// the PID of a session gone since. Its error says why no live session serves the name.
func liveRegistration(path string, process processLookup) (server, port int, err error) {
	content, written, err := readRegistration(path)
	if errors.Is(err, os.ErrNotExist) {
		return 0, 0, errors.New("no `chopi --serve` session of this repo serves it")
	}
	if err != nil {
		return 0, 0, fmt.Errorf("can't read who serves it: %w", err)
	}
	fields := strings.Fields(string(content))
	if len(fields) != 2 {
		return 0, 0, fmt.Errorf("its registration %s isn't a process and a port", path)
	}
	server, err = strconv.Atoi(fields[0])
	if err != nil || server <= 1 {
		return 0, 0, fmt.Errorf("its registration %s names no process", path)
	}
	port, err = parsePort(fields[1])
	if err != nil {
		return 0, 0, fmt.Errorf("its registration %s names no port", path)
	}
	if _, start, err := process(server); err != nil || start.After(written) {
		return 0, 0, errors.New("the `chopi --serve` session that served it is gone")
	}
	return server, port, nil
}

// checkListeners succeeds if something listens on port, and every process listening on it descends
// from server.
func (l *loopbackPorts) checkListeners(ctx context.Context, port, server int) error {
	pids, err := l.listeners(ctx, port)
	if err != nil {
		return fmt.Errorf("can't tell what listens on port %d: %w", port, err)
	}
	if len(pids) == 0 {
		return fmt.Errorf("its `chopi --serve` session runs, but nothing listens on port %d", port)
	}
	for _, pid := range pids {
		if !l.descends(pid, server) {
			return fmt.Errorf("process %d, outside its `chopi --serve` session, listens on port %d", pid, port)
		}
	}
	return nil
}

// maxProcessDepth bounds the walk up a process's ancestors, against a cycle a PID reused as the
// walk goes could make.
const maxProcessDepth = 256

// descends reports whether pid is ancestor, or a process under it.
func (l *loopbackPorts) descends(pid, ancestor int) bool {
	for i := 0; i < maxProcessDepth && pid > 1; i++ {
		if pid == ancestor {
			return true
		}
		ppid, _, err := l.process(pid)
		if err != nil {
			return false
		}
		pid = ppid
	}
	return false
}

// tcpListeners returns the PIDs of the processes listening on port, on any address, as lsof
// sees them: the user's own processes, so one of another user's counts as none, and the
// connection is refused. lsof stops with ctx, the dial's.
func tcpListeners(ctx context.Context, port int) ([]int, error) {
	out, err := exec.CommandContext(ctx, "/usr/sbin/lsof", "-nP", "-iTCP:"+strconv.Itoa(port), "-sTCP:LISTEN", "-Fp").Output()
	var exit *exec.ExitError
	if errors.As(err, &exit) && exit.ExitCode() == 1 && len(bytes.TrimSpace(exit.Stderr)) == 0 {
		// lsof's status when it finds nothing.
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var pids []int
	for _, line := range strings.Split(string(out), "\n") {
		value, ok := strings.CutPrefix(line, "p")
		if !ok {
			continue
		}
		pid, err := strconv.Atoi(value)
		if err != nil {
			return nil, fmt.Errorf("lsof: unexpected line %q", line)
		}
		pids = append(pids, pid)
	}
	return pids, nil
}

// processInfo returns pid's parent and start time, from the kernel. It fails if there is no such
// process, as SysctlKinfoProc does.
func processInfo(pid int) (int, time.Time, error) {
	k, err := unix.SysctlKinfoProc("kern.proc.pid", pid)
	if err != nil {
		return 0, time.Time{}, err
	}
	return int(k.Eproc.Ppid), time.Unix(k.Proc.P_starttime.Unix()), nil
}
