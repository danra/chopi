package main

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"math/rand/v2"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"time"

	"golang.org/x/sys/unix"
)

// registerLoopbackCommand is the argument that registers a chopi as serving a loopback port,
// instead of running the proxy:
//
//	chopi-smokescreen register-loopback --serving-dir DIR --name NAME --pid PID
//
// It picks a port for the chopi running as PID to serve NAME on, registers both in the repo's
// serving dir DIR, for the repo's proxies to connect to (see loopback.go), and prints the port. It
// fails if a chopi still running serves NAME. The dirs of all repos share a parent.
const registerLoopbackCommand = "register-loopback"

// runRegisterLoopback runs register-loopback on args, the arguments after its name. It returns the
// exit code.
func runRegisterLoopback(args []string, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet(registerLoopbackCommand, flag.ContinueOnError)
	flags.SetOutput(stderr)
	servingDir := flags.String("serving-dir", "", "the repo's serving dir")
	name := flags.String("name", "", "the loopback port's name")
	pid := flags.Int("pid", 0, "the chopi serving it")
	if err := flags.Parse(args); err != nil {
		return 2
	}
	if *servingDir == "" || !loopbackPortName.MatchString(*name) || *pid <= 1 || flags.NArg() != 0 {
		fmt.Fprintln(stderr, "usage: chopi-smokescreen register-loopback --serving-dir DIR --name NAME --pid PID")
		return 2
	}
	port, err := newLoopbackRegistrar().register(*servingDir, *name, *pid)
	if err != nil {
		fmt.Fprintf(stderr, "chopi: --serve %s: %v\n", *name, err)
		return 1
	}
	fmt.Fprintln(stdout, port)
	return 0
}

// loopbackRegistrar registers the chopis serving loopback ports, picking their ports from minPort
// to maxPort.
type loopbackRegistrar struct {
	minPort, maxPort int
	// lockTimeout bounds the wait for another chopi registering.
	lockTimeout time.Duration
	// isFree reports whether nothing listens on a port on 127.0.0.1.
	isFree  func(port int) bool
	process processLookup
}

// newLoopbackRegistrar returns the registrar chopi uses. Its ports are below macOS's ephemeral
// range (49152-65535), where the system picks ports for outgoing connections, and above the usual
// fixed ports of dev servers. They must also stay clear of the ports that stand for names a
// session doesn't serve, from LOOPBACK_SESSION_PORT_BASE in loopback.sh.
func newLoopbackRegistrar() loopbackRegistrar {
	return loopbackRegistrar{
		minPort: 30000, maxPort: 39999,
		lockTimeout: 5 * time.Second,
		isFree:      refusesConnections,
		process:     processInfo,
	}
}

// register registers process pid as serving name in servingDir, and returns the port it picked for
// it. It fails if a live session serves name.
//
// A lock shared by all repos is held across the checks and the write, so sessions starting together
// pick different ports.
func (r loopbackRegistrar) register(servingDir, name string, pid int) (int, error) {
	if err := os.MkdirAll(servingDir, 0o700); err != nil {
		return 0, err
	}
	root := filepath.Dir(servingDir)
	lock, err := lockDir(root, r.lockTimeout)
	if err != nil {
		return 0, fmt.Errorf("can't lock %s to register it: %w", root, err)
	}
	defer lock.Close()

	path := filepath.Join(servingDir, name)
	if server, _, err := liveRegistration(path, r.process); err == nil {
		return 0, fmt.Errorf("chopi process %d already serves it", server)
	}
	port, err := r.pickPort(root)
	if err != nil {
		return 0, err
	}
	// Renamed into place, for the proxies to read a complete one.
	if err := writeAtomically(path, fmt.Sprintf("%d %d\n", pid, port), 0o600); err != nil {
		return 0, fmt.Errorf("can't register it: %w", err)
	}
	return port, nil
}

// pickPort returns a port that is free, and that no live session registered in any of the serving
// dirs in root: such a session's server may not listen yet. It is the first such port from a random
// one up, wrapping around.
func (r loopbackRegistrar) pickPort(root string) (int, error) {
	registrations, err := fs.Glob(os.DirFS(root), "*/*")
	if err != nil {
		return 0, err
	}
	registered := make(map[int]bool)
	for _, registration := range registrations {
		if _, port, err := liveRegistration(filepath.Join(root, registration), r.process); err == nil {
			registered[port] = true
		}
	}
	size := r.maxPort - r.minPort + 1
	start := rand.IntN(size)
	for i := range size {
		port := r.minPort + (start+i)%size
		if !registered[port] && r.isFree(port) {
			return port, nil
		}
	}
	return 0, errors.New("found no free port to serve it on")
}

// lockDir locks dir against other processes' lockDir, waiting up to timeout for one to release it.
// Closing the file returned releases it, as does the process's end, however it ends.
func lockDir(dir string, timeout time.Duration) (*os.File, error) {
	file, err := os.Open(dir)
	if err != nil {
		return nil, err
	}
	deadline := time.Now().Add(timeout)
	for {
		err := unix.Flock(int(file.Fd()), unix.LOCK_EX|unix.LOCK_NB)
		if err == nil {
			return file, nil
		}
		if !errors.Is(err, unix.EWOULDBLOCK) && !errors.Is(err, unix.EINTR) {
			file.Close()
			return nil, err
		}
		if time.Now().After(deadline) {
			file.Close()
			return nil, errors.New("another chopi holds the lock")
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// refusesConnections reports whether nothing accepts a connection to port on 127.0.0.1. Listening on
// it instead could succeed beside a listener on all addresses.
func refusesConnections(port int) bool {
	conn, err := net.DialTimeout("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(port)), time.Second)
	if err != nil {
		return true
	}
	conn.Close()
	return false
}
