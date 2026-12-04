//go:build linux

package main

import (
	"errors"
	"os"
	"runtime"
	"syscall"

	"golang.org/x/sys/unix"
)

// A non-root OCI user can still receive capabilities from the provider. Clear
// them on this thread, then exec so every thread in the new Go runtime starts
// with the reduced credentials. Merely calling capset would leave other Go
// threads' credentials unchanged.
func constrainWorkerPrivileges() error {
	if os.Getuid() == 0 {
		return errors.New("worker requires a non-root UID")
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	header := unix.CapUserHeader{Version: unix.LINUX_CAPABILITY_VERSION_3}
	var current [2]unix.CapUserData
	if err := unix.Capget(&header, &current[0]); err != nil {
		return errors.New("capability query failed")
	}
	if current == [2]unix.CapUserData{} {
		return nil
	}
	if os.Getenv("GRAFTTY_POC_PRIVILEGES_DROPPED") == "1" {
		return errors.New("worker capabilities restored after exec")
	}
	var reduced [2]unix.CapUserData
	if err := unix.Capset(&header, &reduced[0]); err != nil {
		return errors.New("capability reduction failed")
	}
	executable, err := os.Executable()
	if err != nil {
		return errors.New("worker executable unavailable")
	}
	if err := syscall.Exec(executable, os.Args, append(os.Environ(), "GRAFTTY_POC_PRIVILEGES_DROPPED=1")); err != nil {
		return errors.New("unprivileged worker exec failed")
	}
	return nil
}
