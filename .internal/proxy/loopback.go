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

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// loopbackPorts are the repo's loopback ports, the session's port for each name, with the dir
// their servers register in: DIR/NAME holds "PID PORT", the PID of the chopi serving NAME and the
// port it listens on, written as that chopi starts serving it, and removed as it ends.
type loopbackPorts struct {
	names      map[int]string
	servingDir string
	// listeners returns the PIDs of the processes listening on a TCP port, on any address.
	listeners func(ctx context.Context, port int) ([]int, error)
	process   processLookup
}

// processLookup returns a process's parent and its start time, or an error if there is no such
// process.
type processLookup func(pid int) (ppid int, start time.Time, err error)

// newLoopbackPorts returns the loopback ports, names giving each port's name, with servingDir
// their registrations' dir.
func newLoopbackPorts(names map[int]string, servingDir string) *loopbackPorts {
	return &loopbackPorts{names: names, servingDir: servingDir, listeners: tcpListeners, process: processInfo}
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
