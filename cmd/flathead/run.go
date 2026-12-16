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
	"flathead/internal/preflight"
	"flathead/internal/trailer"
)

type runOpts struct{ dryRun, checkOnly, force, verbose bool }

func newSelfCmd(self string, args ...string) *exec.Cmd {
	cmd := exec.Command(self)
	cmd.Args = append([]string{"flathead"}, args...)
	return cmd
}

func cmdRun(a *trailer.Archive, self string, args []string) int {
	fs := newFlags("run")
	var o runOpts
	fs.BoolVar(&o.dryRun, "dry-run", false, "set FLATHEAD_DRY_RUN=1")
	fs.BoolVar(&o.checkOnly, "check-only", false, "stop after preflight")
	fs.BoolVar(&o.force, "force", false, "downgrade non-critical FAILs")
	fs.BoolVar(&o.verbose, "v", false, "print the preflight report (also FLATHEAD_VERBOSE=1)")
	fs.BoolVar(&o.verbose, "verbose", false, "same as -v")
	if fs.Parse(args) != nil || fs.NArg() < 1 {
		errf("usage: flathead run [-v] [--dry-run] [--check-only] [--force] NAME [args]")
		return 2
	}
	return runScript(a, self, fs.Arg(0), fs.Args()[1:], o)
}

// runScript is the full supervised flow of section 8.
func runScript(a *trailer.Archive, self, name string, args []string, o runOpts) int {
	e, ok := a.Lookup(name)
	if !ok {
		errf("%s: not found", name)
		return 127
	}
	if e.Type != trailer.TypeScript {
		errf("%s: not a script (type %s)", name, e.TypeName())
		return 2
	}
	data, err := a.Read(e)
	if err != nil {
		errf("%v", err)
		return 1
	}
	decl, err := preflight.ParseHeader(data)
	if err != nil {
		errf("%s: %v", name, err)
		return 2
	}
	fexec.ReapStale()

	rep := preflight.Run(preflightOptions(a, self, decl, o.force))
	// Quiet by default; always show the report when preflight fails.
	if o.verbose || os.Getenv("FLATHEAD_VERBOSE") != "" || o.checkOnly || rep.Failed() {
		printReport(rep, caWarning(readMeta(a)))
	}
	if rep.Failed() {
		errf("preflight failed; nothing was changed")
		return 2
	}
	if o.checkOnly {
		return 0
	}

	var extra []*os.File
	if decl.Exclusive {
		lk, err := fexec.AcquireLock()
		if err != nil {
			errf("%v", err)
			return 2
		}
		defer lk.Close()
		extra = append(extra, lk)
	}
	var attempts []string
	rd, err := fexec.NewRunDir(false, nil, &attempts)
	if err != nil {
		errf("%v: %s", err, strings.Join(attempts, "; "))
		return 1
	}
	defer rd.Remove()
	extra = append(extra, rd.LockFile())

	env, err := buildEnv(a, self, rd.Path, rep.Facts, o)
	if err != nil {
		errf("%v", err)
		return 1
	}
	cmd := newSelfCmd(self, append([]string{"_script", name}, args...)...)
	cmd.Env = env
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	cmd.ExtraFiles = extra
	code, err := fexec.Supervise(cmd)
	if err != nil {
		errf("%v", err)
		return fexec.ExitCannotExec
	}
	return code
}

// buildEnv prepares rundir/bin, facts and the CA bundle and returns the
// child environment.
func buildEnv(a *trailer.Archive, self, rundir string, facts map[string]string, o runOpts) ([]string, error) {
	bin := filepath.Join(rundir, "bin")
	if err := os.Mkdir(bin, 0700); err != nil {
		return nil, err
	}
	for _, e := range a.Entries {
		switch e.Type {
		case trailer.TypeBinary, trailer.TypeScript, trailer.TypeBusybox:
			if err := os.Symlink(self, filepath.Join(bin, e.Name)); err != nil {
				return nil, err
			}
		}
	}
	factsPath := filepath.Join(rundir, "facts.env")
	if err := preflight.WriteFacts(factsPath, facts); err != nil {
		return nil, err
	}
	env := []string{
		"PATH=" + bin + ":" + os.Getenv("PATH"),
		"FLATHEAD=" + self,
		"FLATHEAD_RUNDIR=" + rundir,
		"FLATHEAD_BIN=" + bin,
		"FLATHEAD_FACTS=" + factsPath,
	}
	if e, data, err := a.ReadName("cacert.pem"); err == nil && e.Type == trailer.TypeData {
		ca := filepath.Join(rundir, "cacert.pem")
		if err := os.WriteFile(ca, data, 0600); err != nil {
			return nil, err
		}
		env = append(env, "CURL_CA_BUNDLE="+ca, "SSL_CERT_FILE="+ca)
	}
	if o.dryRun {
		env = append(env, "FLATHEAD_DRY_RUN=1")
	}
	return mergeEnv(os.Environ(), env), nil
}

func mergeEnv(base, over []string) []string {
	set := map[string]bool{}
	for _, kv := range over {
		set[kv[:strings.IndexByte(kv, '=')]] = true
	}
	var out []string
	for _, kv := range base {
		if i := strings.IndexByte(kv, '='); i > 0 && set[kv[:i]] {
			continue
		}
		out = append(out, kv)
	}
	return append(out, over...)
}

// execScript runs a script entry through its interpreter, reading the script
// from a sealed memfd by path so that stdin stays free. Returns an exit code
// (only on fallback/failure; the common path replaces the process).
func execScript(a *trailer.Archive, self string, e trailer.Entry, args []string) int {
	if e.Type != trailer.TypeScript {
		errf("%s: not a script", e.Name)
		return 2
	}
	data, err := a.Read(e)
	if err != nil {
		errf("%v", err)
		return 1
	}
	interp, iarg := parseShebang(data)
	bb, haveBB := a.Busybox()
	useBB := haveBB && (interp == "" || isShellInterp(interp, iarg))

	script, cleanup, err := scriptPath(e.Name, data)
	if err != nil {
		errf("%v", err)
		return 1
	}
	defer cleanup()
	env := os.Environ()
	if useBB {
		argv := []string{"ash", script}
		code := 0
		argv = append(argv, args...)
		bdata, err := a.Read(bb)
		if err != nil {
			errf("%v", err)
			return 1
		}
		code, err = fexec.ExecBinary("busybox", bdata, argv, env, nil)
		if err != nil {
			errf("%v", err)
		}
		return code
	}
	if interp == "" {
		interp = "/bin/sh"
	}
	path, err := exec.LookPath(interp)
	if err != nil {
		errf("%s: interpreter %s not found", e.Name, interp)
		return fexec.ExitNotFound
	}
	argv := []string{interp}
	if iarg != "" {
		argv = append(argv, iarg)
	}
	argv = append(argv, script)
	argv = append(argv, args...)
	err = syscall.Exec(path, argv, env)
	errf("exec %s: %v", path, err)
	return fexec.ExitCannotExec
}

// scriptPath returns a path the interpreter can open: /proc/self/fd/N for a
// sealed memfd, else a private temp file (when /proc is missing).
func scriptPath(name string, data []byte) (string, func(), error) {
	if _, err := os.Stat("/proc/self/fd"); err == nil {
		if fd, err := fexec.NewSealedMemfd("flathead:script:"+name, data, false); err == nil {
			return fmt.Sprintf("/proc/self/fd/%d", fd), func() {}, nil
		}
	}
	dir := os.Getenv("FLATHEAD_RUNDIR")
	var rd *fexec.RunDir
	if dir == "" {
		var err error
		if rd, err = fexec.NewRunDir(false, nil, nil); err != nil {
			return "", nil, err
		}
		dir = rd.Path
	}
	p := filepath.Join(dir, "script."+name)
	if err := os.WriteFile(p, data, 0600); err != nil {
		rd.Remove()
		return "", nil, err
	}
	return p, func() {
		os.Remove(p)
		rd.Remove()
	}, nil
}

func parseShebang(data []byte) (interp, arg string) {
	if !bytes.HasPrefix(data, []byte("#!")) {
		return "", ""
	}
	line := data[2:]
	if i := bytes.IndexByte(line, '\n'); i >= 0 {
		line = line[:i]
	}
	f := strings.Fields(string(line))
	if len(f) == 0 {
		return "", ""
	}
	if len(f) > 1 {
		arg = strings.Join(f[1:], " ")
	}
	return f[0], arg
}

// isShellInterp reports whether the shebang names a shell that must be
// rewritten to the embedded busybox ash.
func isShellInterp(interp, arg string) bool {
	switch interp {
	case "/bin/sh", "/bin/ash":
		return true
	case "/usr/bin/env":
		return arg == "sh" || arg == "busybox" || arg == "ash"
	}
	return false
}
