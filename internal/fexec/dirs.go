package fexec

import (
	"bufio"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

// BaseDirs returns candidate temp bases in order of preference.
func BaseDirs() []string {
	uid := os.Geteuid()
	var c []string
	add := func(p string) {
		if p != "" {
			c = append(c, filepath.Clean(p))
		}
	}
	add(os.Getenv("XDG_RUNTIME_DIR"))
	add(fmt.Sprintf("/run/user/%d", uid))
	add("/run")
	add("/dev/shm")
	add(os.Getenv("TMPDIR"))
	add("/tmp")
	add("/var/tmp")
	seen := map[string]bool{}
	var out []string
	for _, d := range c {
		if seen[d] {
			continue
		}
		seen[d] = true
		if st, err := os.Stat(d); err != nil || !st.IsDir() {
			continue
		}
		if syscall.Access(d, 2) != nil { // W_OK
			continue
		}
		out = append(out, d)
	}
	return out
}

// IsNoexec reports whether dir lies on a mount flagged noexec, according to
// /proc/self/mountinfo. Unknown means false (the real exec is the final test).
func IsNoexec(dir string) bool {
	real, err := filepath.EvalSymlinks(dir)
	if err != nil {
		real = dir
	}
	f, err := os.Open("/proc/self/mountinfo")
	if err != nil {
		return false
	}
	defer f.Close()
	best, noexec := -1, false
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 64*1024), 1<<20)
	for sc.Scan() {
		fs := strings.Fields(sc.Text())
		if len(fs) < 6 {
			continue
		}
		mp := unescapeMount(fs[4])
		if real == mp || mp == "/" || strings.HasPrefix(real, strings.TrimSuffix(mp, "/")+"/") {
			if len(mp) > best {
				best = len(mp)
				noexec = false
				for _, o := range strings.Split(fs[5], ",") {
					if o == "noexec" {
						noexec = true
					}
				}
			}
		}
	}
	return noexec
}

func unescapeMount(s string) string {
	if !strings.Contains(s, "\\") {
		return s
	}
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		if s[i] == '\\' && i+4 <= len(s) {
			var v int
			if _, err := fmt.Sscanf(s[i+1:i+4], "%o", &v); err == nil {
				b.WriteByte(byte(v))
				i += 3
				continue
			}
		}
		b.WriteByte(s[i])
	}
	return b.String()
}
