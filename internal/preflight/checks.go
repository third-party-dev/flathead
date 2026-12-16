package preflight

import (
	"context"
	"fmt"
	"net"
	"os"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"

	"flathead/internal/fexec"
)

type Status int

const (
	OK Status = iota
	Warn
	Fail
)

func (s Status) String() string { return [...]string{"ok", "warn", "FAIL"}[s] }

type Result struct {
	Name   string
	Status Status
	Msg    string
	// Critical checks are not downgraded by --force.
	Critical bool
}

// Net abstracts the network for tests.
type Net interface {
	LookupIP(ctx context.Context, network, host string) ([]net.IP, error)
	Dial(ctx context.Context, network, addr string) error
}

type realNet struct{}

func (realNet) LookupIP(ctx context.Context, network, host string) ([]net.IP, error) {
	r := &net.Resolver{PreferGo: true}
	return r.LookupIP(ctx, network, host)
}
func (realNet) Dial(ctx context.Context, network, addr string) error {
	var d net.Dialer
	c, err := d.DialContext(ctx, network, addr)
	if err == nil {
		c.Close()
	}
	return err
}

// Options configures a preflight run.
type Options struct {
	Decl       Decl
	Force      bool
	RundirBase string    // where the rundir will live (for disk space); "" = first base
	BuildTime  time.Time // zero = unknown
	// PayloadArch lists machine types found in embedded ELF payloads
	// ("amd64", "arm64"); the check fails if any differs from runtime.GOARCH.
	PayloadArch map[string]string // entry name -> arch
	// ExecProbe reports how embedded binaries can be executed, e.g. "memfd" or
	// "extract:/run/..."; an error means they cannot. nil skips the check.
	ExecProbe func() (string, error)
	Net       Net
	Now       func() time.Time
	Root      string // filesystem root for /proc, /etc, /sys ("" = "/")
	Euid      int
}

// Report is the outcome of Run.
type Report struct {
	Results []Result
	Facts   map[string]string
}

// Failed reports whether any check is FAIL.
func (r *Report) Failed() bool {
	for _, x := range r.Results {
		if x.Status == Fail {
			return true
		}
	}
	return false
}

func (o *Options) path(p string) string {
	if o.Root == "" {
		return p
	}
	return o.Root + p
}

// Run executes all checks. It never changes the host.
func Run(o Options) *Report {
	if o.Net == nil {
		o.Net = realNet{}
	}
	if o.Now == nil {
		o.Now = time.Now
	}
	rep := &Report{Facts: map[string]string{}}
	add := func(name string, st Status, crit bool, f string, a ...any) {
		if st == Fail && o.Force && !crit {
			st = Warn
		}
		rep.Results = append(rep.Results, Result{name, st, fmt.Sprintf(f, a...), crit})
	}
	fact := func(k, v string) { rep.Facts[k] = v }
	euid := o.Euid

	// arch
	fact("ARCH", runtime.GOARCH)
	bad := []string{}
	for n, a := range o.PayloadArch {
		if a != runtime.GOARCH {
			bad = append(bad, fmt.Sprintf("%s is %s", n, a))
		}
	}
	sort.Strings(bad)
	if len(bad) > 0 {
		add("arch", Fail, true, "host is %s but embedded payloads differ: %s", runtime.GOARCH, strings.Join(bad, ", "))
	} else {
		add("arch", OK, true, "%s", runtime.GOARCH)
	}

	// kernel
	rel := readTrim(o.path("/proc/sys/kernel/osrelease"))
	if rel == "" {
		var u syscall.Utsname
		if syscall.Uname(&u) == nil {
			rel = cstr(u.Release[:])
		}
	}
	fact("KERNEL", rel)
	if maj, min, ok := parseKernel(rel); ok && (maj < 3 || (maj == 3 && min < 19)) {
		add("kernel", Warn, false, "%s: no execveat (needs 3.19); extract fallback will be used", rel)
	} else {
		add("kernel", OK, false, "%s", rel)
	}

	// privilege
	fact("EUID", strconv.Itoa(euid))
	if o.Decl.NeedsRoot && euid != 0 {
		add("privilege", Fail, false, "script needs root (euid is %d); re-run with sudo or su", euid)
	} else {
		add("privilege", OK, false, "euid %d", euid)
	}

	// /proc
	if _, err := os.Stat(o.path("/proc/self/fd")); err != nil {
		fact("PROC", "0")
		add("/proc", Warn, false, "/proc not mounted; scripts will be extracted to a temp file")
	} else {
		fact("PROC", "1")
		add("/proc", OK, false, "mounted")
	}

	// exec capability
	if o.ExecProbe != nil {
		m, err := o.ExecProbe()
		if err != nil {
			add("exec", Fail, true, "cannot execute embedded binaries: %v", err)
		} else {
			fact("EXEC_METHOD", m)
			add("exec", OK, true, "%s", m)
		}
	}

	// clock
	now := o.Now()
	if o.BuildTime.IsZero() {
		add("clock", OK, false, "no build timestamp to compare with")
	} else if now.Before(o.BuildTime.Add(-time.Hour)) {
		add("clock", Fail, false, "system time %s is before the build time %s; TLS will break",
			now.UTC().Format(time.RFC3339), o.BuildTime.UTC().Format(time.RFC3339))
	} else {
		add("clock", OK, false, "%s", now.UTC().Format(time.RFC3339))
	}

	// disk
	dpath := o.Decl.MinDiskPath
	if dpath == "" {
		dpath = o.RundirBase
	}
	if dpath == "" {
		if b := fexec.BaseDirs(); len(b) > 0 {
			dpath = b[0]
		} else {
			dpath = "/tmp"
		}
	}
	need := o.Decl.MinDisk
	if need == 0 {
		need = DefaultMinDisk
	}
	var sfs syscall.Statfs_t
	if err := syscall.Statfs(dpath, &sfs); err != nil {
		add("disk", Fail, false, "%s: %v", dpath, err)
	} else if free := sfs.Bavail * uint64(sfs.Bsize); free < need {
		add("disk", Fail, false, "%s has %d MiB free, need %d MiB", dpath, free>>20, need>>20)
	} else {
		add("disk", OK, false, "%s: %d MiB free", dpath, free>>20)
	}

	// memory
	if kb := memTotalKB(o.path("/proc/meminfo")); kb > 0 {
		fact("MEM_KB", strconv.FormatUint(kb, 10))
		if kb < 256<<10 {
			add("memory", Warn, false, "%d MiB total (< 256)", kb>>10)
		} else {
			add("memory", OK, false, "%d MiB", kb>>10)
		}
	}

	// DNS and connectivity
	dnsHosts := o.Decl.Hosts
	if len(dnsHosts) == 0 {
		dnsHosts = []string{"example.com"}
	}
	fams := []struct{ name, lookup, dial string }{{"IPv4", "ip4", "tcp4"}, {"IPv6", "ip6", "tcp6"}}
	famDNS := map[string]bool{}
	var dnsOK, dnsBad []string
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	for _, f := range fams {
		ok := true
		for _, h := range dnsHosts {
			cx, c := context.WithTimeout(ctx, 5*time.Second)
			ips, err := o.Net.LookupIP(cx, f.lookup, h)
			c()
			if err != nil || len(ips) == 0 {
				ok = false
			}
		}
		famDNS[f.name] = ok
		if ok {
			dnsOK = append(dnsOK, f.name)
		} else {
			dnsBad = append(dnsBad, f.name)
		}
		fact("DNS_"+strings.ToUpper(f.name), b01(ok))
	}
	famReport("DNS", dnsOK, dnsBad, add)

	if len(o.Decl.Hosts) > 0 {
		var cok, cbad []string
		for _, f := range fams {
			ok := famDNS[f.name]
			for _, h := range o.Decl.Hosts {
				if !ok {
					break
				}
				cx, c := context.WithTimeout(ctx, 5*time.Second)
				err := o.Net.Dial(cx, f.dial, net.JoinHostPort(h, "443"))
				c()
				if err != nil {
					ok = false
				}
			}
			if ok {
				cok = append(cok, f.name)
			} else {
				cbad = append(cbad, f.name)
			}
			fact("NET_"+strings.ToUpper(f.name), b01(ok))
		}
		famReport("connectivity", cok, cbad, add)
	}

	// init system
	init := detectInit(o)
	fact("INIT", init)
	switch {
	case o.Decl.NeedsInit != "" && init != o.Decl.NeedsInit:
		add("init", Fail, false, "script needs init %q, found %q", o.Decl.NeedsInit, init)
	case init == "unknown":
		add("init", Warn, false, "PID 1 is not systemd, openrc, runit or s6")
	default:
		add("init", OK, false, "%s", init)
	}

	// libc / distro (informational)
	libc := detectLibc(o)
	fact("LIBC", libc)
	add("libc", OK, false, "%s", libc)
	id, ver := osRelease(o.path("/etc/os-release"))
	fact("ID", id)
	fact("VERSION_ID", ver)
	add("distro", OK, false, "%s %s", id, ver)

	// lock
	if o.Decl.Exclusive {
		if pid, held := fexec.Holder(); held {
			add("lock", Fail, false, "an exclusive script is already running (pid %d)", pid)
		} else {
			add("lock", OK, false, "free")
		}
	}

	// MAC
	if readTrim(o.path("/sys/fs/selinux/enforce")) == "1" {
		add("selinux", Warn, false, "SELinux is enforcing; may block memfd exec")
	}
	if c := readTrim(o.path("/proc/self/attr/current")); c != "" && c != "unconfined" && !strings.HasPrefix(c, "unconfined") {
		add("apparmor", Warn, false, "confined by %q; may block memfd exec", c)
	}
	return rep
}

func famReport(name string, ok, bad []string, add func(string, Status, bool, string, ...any)) {
	switch {
	case len(ok) == 2:
		add(name, OK, false, "IPv4 and IPv6")
	case len(ok) == 1:
		add(name, Warn, false, "only %s works (%s does not)", ok[0], bad[0])
	default:
		add(name, Fail, false, "neither IPv4 nor IPv6 works")
	}
}

func b01(b bool) string {
	if b {
		return "1"
	}
	return "0"
}

func readTrim(p string) string {
	b, err := os.ReadFile(p)
	if err != nil {
		return ""
	}
	return strings.TrimSpace(strings.TrimRight(string(b), "\x00"))
}

func cstr(a []int8) string {
	var b []byte
	for _, c := range a {
		if c == 0 {
			break
		}
		b = append(b, byte(c))
	}
	return string(b)
}

func parseKernel(s string) (int, int, bool) {
	p := strings.SplitN(s, ".", 3)
	if len(p) < 2 {
		return 0, 0, false
	}
	a, e1 := strconv.Atoi(p[0])
	m := p[1]
	for i, c := range m {
		if c < '0' || c > '9' {
			m = m[:i]
			break
		}
	}
	b, e2 := strconv.Atoi(m)
	return a, b, e1 == nil && e2 == nil
}

func memTotalKB(p string) uint64 {
	for _, l := range strings.Split(readTrim(p), "\n") {
		if strings.HasPrefix(l, "MemTotal:") {
			f := strings.Fields(l)
			if len(f) >= 2 {
				n, _ := strconv.ParseUint(f[1], 10, 64)
				return n
			}
		}
	}
	return 0
}

func detectInit(o Options) string {
	if _, err := os.Stat(o.path("/run/systemd/system")); err == nil {
		return "systemd"
	}
	switch c := readTrim(o.path("/proc/1/comm")); {
	case c == "systemd":
		return "systemd"
	case c == "openrc-init" || c == "openrc":
		return "openrc"
	case c == "runit" || c == "runit-init":
		return "runit"
	case strings.HasPrefix(c, "s6-svscan") || c == "s6-linux-init":
		return "s6"
	}
	if _, err := os.Stat(o.path("/run/openrc")); err == nil {
		return "openrc"
	}
	return "unknown"
}

func detectLibc(o Options) string {
	for _, d := range []string{"/lib", "/lib64", "/usr/lib", "/usr/lib64"} {
		ents, err := os.ReadDir(o.path(d))
		if err != nil {
			continue
		}
		for _, e := range ents {
			if strings.HasPrefix(e.Name(), "ld-musl-") {
				return "musl"
			}
			if strings.HasPrefix(e.Name(), "ld-linux-") {
				return "glibc"
			}
		}
	}
	return "unknown"
}

func osRelease(p string) (id, ver string) {
	for _, l := range strings.Split(readTrim(p), "\n") {
		k, v, ok := strings.Cut(l, "=")
		if !ok {
			continue
		}
		v = strings.Trim(v, `"'`)
		switch k {
		case "ID":
			id = v
		case "VERSION_ID":
			ver = v
		}
	}
	return
}

// WriteFacts renders facts as sourceable KEY='value' lines.
func WriteFacts(path string, facts map[string]string) error {
	keys := make([]string, 0, len(facts))
	for k := range facts {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	var b strings.Builder
	for _, k := range keys {
		b.WriteString(k + "='" + strings.ReplaceAll(facts[k], "'", `'\''`) + "'\n")
	}
	return os.WriteFile(path, []byte(b.String()), 0600)
}

// ElfArch returns "amd64"/"arm64" for an ELF image, or "" if not ELF / other.
func ElfArch(b []byte) string {
	if len(b) < 20 || string(b[:4]) != "\x7fELF" {
		return ""
	}
	switch uint16(b[18]) | uint16(b[19])<<8 {
	case 62:
		return "amd64"
	case 183:
		return "arm64"
	}
	return "other"
}
