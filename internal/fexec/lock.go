package fexec

import (
	"fmt"
	"os"
	"strconv"
	"strings"
	"syscall"
)

// LockPath is the per-user lock used by `exclusive` scripts.
func LockPath() string {
	if d := os.Getenv("XDG_RUNTIME_DIR"); d != "" {
		if syscall.Access(d, 2) == nil {
			return d + "/flathead.lock"
		}
	}
	return fmt.Sprintf("/tmp/flathead-%d.lock", os.Geteuid())
}

// Holder returns the PID recorded in the lock file if the lock is currently
// held by someone else (0, false when free).
func Holder() (int, bool) {
	f, err := os.OpenFile(LockPath(), os.O_RDWR, 0)
	if err != nil {
		return 0, false
	}
	defer f.Close()
	if syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) == nil {
		return 0, false
	}
	b := make([]byte, 32)
	n, _ := f.Read(b)
	pid, _ := strconv.Atoi(strings.TrimSpace(string(b[:n])))
	return pid, true
}

// AcquireLock takes the exclusive lock, recording our PID. The returned file
// keeps the lock for as long as it (or an inherited copy) stays open.
func AcquireLock() (*os.File, error) {
	f, err := os.OpenFile(LockPath(), os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		pid, _ := Holder()
		f.Close()
		return nil, fmt.Errorf("another exclusive flathead script is running (pid %d)", pid)
	}
	f.Truncate(0)
	f.WriteAt([]byte(strconv.Itoa(os.Getpid())+"\n"), 0)
	return f, nil
}
