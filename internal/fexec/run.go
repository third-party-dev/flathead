package fexec

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
)

// Exit codes.
const (
	ExitCannotExec = 126
	ExitNotFound   = 127
)

// Trace, when non-nil, is told which method is about to be attempted.
var Trace func(method string)

func trace(m string) {
	if Trace != nil {
		Trace(m)
	}
}

// ExecBinary runs data as a program. On the memfd path the process is
// replaced and this function does not return. If memfd exec is unavailable it
// falls back to extract-and-exec under supervision and returns the exit
// status. A non-nil error means nothing could be executed (exit 126).
func ExecBinary(name string, data []byte, argv, env []string, extraFiles []*os.File) (int, error) {
	var attempts []string
	trace("memfd")
	if len(extraFiles) == 0 {
		err := MemfdExec(name, data, argv, env)
		attempts = append(attempts, "memfd: "+err.Error())
	} else {
		attempts = append(attempts, "memfd: skipped (extra files need supervision)")
	}
	return extractExec(name, data, argv, env, extraFiles, attempts)
}

// extractExec writes data to a private dir on an executable filesystem and
// runs it supervised, removing the file afterwards.
func extractExec(name string, data []byte, argv, env []string, extra []*os.File, attempts []string) (int, error) {
	bases := BaseDirs()
	for _, base := range bases {
		if IsNoexec(base) {
			attempts = append(attempts, base+": mounted noexec")
			continue
		}
		d, err := mkdtemp(base)
		if err != nil {
			attempts = append(attempts, fmt.Sprintf("%s: %v", base, err))
			continue
		}
		code, err := tryExtracted(d, name, data, argv, env, extra)
		os.RemoveAll(d)
		if err == nil {
			return code, nil
		}
		attempts = append(attempts, fmt.Sprintf("%s: %v", base, err))
	}
	return ExitCannotExec, fmt.Errorf("cannot execute %s; attempts:\n  %s", name, strings.Join(attempts, "\n  "))
}

func tryExtracted(dir, name string, data []byte, argv, env []string, extra []*os.File) (int, error) {
	trace("extract:" + dir)
	p := filepath.Join(dir, "x")
	f, err := os.OpenFile(p, os.O_CREATE|os.O_EXCL|os.O_WRONLY|syscall.O_NOFOLLOW, 0700)
	if err != nil {
		return 0, err
	}
	if _, err = f.Write(data); err == nil {
		err = f.Sync()
	}
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		return 0, err
	}
	cmd := exec.Command(p)
	cmd.Args = argv
	cmd.Env = env
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	cmd.ExtraFiles = extra
	code, err := Supervise(cmd)
	var pe *os.PathError
	if err != nil && errors.As(err, &pe) {
		if en, ok := pe.Err.(syscall.Errno); ok && (en == syscall.EACCES || en == syscall.EPERM) {
			return 0, err
		}
	}
	return code, err
}

// Supervise starts cmd, forwards termination signals to it, waits and returns
// its exit status (128+signal when killed). A non-nil error means the command
// could not be started.
func Supervise(cmd *exec.Cmd) (int, error) {
	if err := cmd.Start(); err != nil {
		return 0, err
	}
	ch := make(chan os.Signal, 8)
	signal.Notify(ch, syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP, syscall.SIGQUIT)
	defer signal.Stop(ch)
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	for {
		select {
		case s := <-ch:
			cmd.Process.Signal(s)
		case err := <-done:
			if err == nil {
				return 0, nil
			}
			var ee *exec.ExitError
			if errors.As(err, &ee) {
				if ws, ok := ee.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
					return 128 + int(ws.Signal()), nil
				}
				return ee.ExitCode(), nil
			}
			return 1, nil
		}
	}
}
