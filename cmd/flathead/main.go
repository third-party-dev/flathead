// flathead: a single static launcher with an appended payload trailer.
package main

import (
	"bytes"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"

	"flathead/internal/fexec"
	"flathead/internal/trailer"
)

var version = "0.2.0" // release version; may be overridden with -ldflags "-X main.version=..."

func main() { os.Exit(realMain(os.Args)) }

func errf(f string, a ...any) { fmt.Fprintf(os.Stderr, "flathead: "+f+"\n", a...) }

// selfPath identifies our own file via /proc/self/exe, not argv[0].
func selfPath() string {
	if p, err := os.Readlink("/proc/self/exe"); err == nil {
		return strings.TrimSuffix(p, " (deleted)")
	}
	if p, err := os.Executable(); err == nil {
		return p
	}
	return os.Args[0]
}

func realMain(argv []string) int {
	name := filepath.Base(argv[0])
	name = strings.TrimLeft(name, "-")
	self := selfPath()
	a, err := trailer.Open(self)
	if err != nil {
		errf("%v", err)
		return 1
	}
	defer a.Close()

	if strings.HasPrefix(name, "flathead") {
		return subcommand(a, self, argv[1:])
	}
	return dispatch(a, self, name, argv[1:])
}

// dispatch maps a program name to an embedded entry or busybox applet.
func dispatch(a *trailer.Archive, self, name string, args []string) int {
	if e, ok := a.Lookup(name); ok {
		switch e.Type {
		case trailer.TypeBinary, trailer.TypeBusybox:
			return execEntry(a, e, name, args)
		case trailer.TypeScript:
			if os.Getenv("FLATHEAD_RUNDIR") != "" {
				return execScript(a, self, e, args)
			}
			return runScript(a, self, name, args, runOpts{})
		default:
			errf("%s: not executable (type %s)", name, e.TypeName())
			return fexec.ExitCannotExec
		}
	}
	if _, ok := a.Busybox(); ok && applets(a, self)[name] {
		return execEntryAs(a, mustBusybox(a), name, args, false)
	}
	errf("%s: not found", name)
	return fexec.ExitNotFound
}

func mustBusybox(a *trailer.Archive) trailer.Entry { e, _ := a.Busybox(); return e }

// applets returns busybox's applet set by running `busybox --list` in a child.
func applets(a *trailer.Archive, self string) map[string]bool {
	m := map[string]bool{}
	cmd := exec.Command(self)
	cmd.Args = []string{"flathead", "busybox"}
	out, err := cmd.Output()
	if err != nil {
		return m
	}
	for _, l := range bytes.Fields(out) {
		m[string(l)] = true
	}
	return m
}

// execEntry execs a binary entry with argv[0]=name.
func execEntry(a *trailer.Archive, e trailer.Entry, name string, args []string) int {
	return execEntryAs(a, e, name, args, false)
}

// execEntryAs runs entry e (binary/busybox) with argv[0]=argv0. If keep is
// true the caller wants supervised behaviour (not used yet).
func execEntryAs(a *trailer.Archive, e trailer.Entry, argv0 string, args []string, keep bool) int {
	data, err := a.Read(e)
	if err != nil {
		errf("%v", err)
		return 1
	}
	code, err := fexec.ExecBinary(e.Name, data, append([]string{argv0}, args...), os.Environ(), nil)
	if err != nil {
		errf("%v", err)
	}
	return code
}

var _ = syscall.EINVAL
