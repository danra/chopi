package main

import (
	"os"
	"os/exec"
	"os/signal"
	"syscall"
)

// setsidCommand is the argument that runs a command in a session of its own instead of the proxy:
//
//	chopi-smokescreen setsid COMMAND [ARG...]
//
// chopi starts its session's proxy with this, taking it off the terminal (see session-proxy.sh).
//
// COMMAND replaces this process, keeping its pid, for the caller to wait on and signal as its
// background job. A process leading its process group can't start a session, so this fails if
// started with job control on, which puts each job in a group of its own, led by the job. Without
// job control, the shell starts a background job ignoring SIGINT and SIGQUIT, which COMMAND gets
// back the default handling of.
const setsidCommand = "setsid"

// runSetsid runs setsid on args, the arguments after its name. It returns only to fail.
func runSetsid(args []string) {
	if len(args) == 0 {
		fail("usage: chopi-smokescreen %s COMMAND [ARG...]", setsidCommand)
	}
	path, err := exec.LookPath(args[0])
	if err != nil {
		fail("%v", err)
	}
	if _, err := syscall.Setsid(); err != nil {
		fail("can't start a session: %v", err)
	}
	// Ignored signals stay ignored across exec, caught ones go back to the default: catching them
	// hands COMMAND the default.
	signal.Notify(make(chan os.Signal, 1), syscall.SIGINT, syscall.SIGQUIT)
	err = syscall.Exec(path, args, syscall.Environ())
	fail("can't run %s: %v", args[0], err)
}
