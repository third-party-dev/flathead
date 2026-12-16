// Package preflight implements script headers and the baseline host checks.
package preflight

import (
	"fmt"
	"strconv"
	"strings"
)

// Decl holds a script's declared requirements.
type Decl struct {
	NeedsRoot   bool
	Hosts       []string
	MinDisk     uint64 // bytes; 0 = default
	MinDiskPath string
	NeedsInit   string
	Exclusive   bool
}

const DefaultMinDisk = 100 << 20

// ParseHeader reads `#flathead:` lines from the leading comment block.
func ParseHeader(script []byte) (Decl, error) {
	var d Decl
	for i, line := range strings.Split(string(script), "\n") {
		line = strings.TrimRight(line, "\r")
		if strings.TrimSpace(line) == "" {
			if i == 0 {
				continue
			}
			break
		}
		if !strings.HasPrefix(line, "#") {
			break
		}
		const p = "#flathead:"
		if !strings.HasPrefix(line, p) {
			continue
		}
		f := strings.Fields(line[len(p):])
		if len(f) == 0 {
			return d, fmt.Errorf("line %d: empty #flathead: directive", i+1)
		}
		key, args := f[0], f[1:]
		want := func(lo, hi int) error {
			if len(args) < lo || len(args) > hi {
				return fmt.Errorf("line %d: %s: wrong number of arguments", i+1, key)
			}
			return nil
		}
		switch key {
		case "needs-root":
			if err := want(0, 0); err != nil {
				return d, err
			}
			d.NeedsRoot = true
		case "exclusive":
			if err := want(0, 0); err != nil {
				return d, err
			}
			d.Exclusive = true
		case "needs-host":
			if err := want(1, 1); err != nil {
				return d, err
			}
			d.Hosts = append(d.Hosts, args[0])
		case "needs-init":
			if err := want(1, 1); err != nil {
				return d, err
			}
			d.NeedsInit = args[0]
		case "min-disk":
			if err := want(1, 2); err != nil {
				return d, err
			}
			n, err := ParseSize(args[0])
			if err != nil {
				return d, fmt.Errorf("line %d: %v", i+1, err)
			}
			d.MinDisk = n
			if len(args) == 2 {
				d.MinDiskPath = args[1]
			}
		default:
			return d, fmt.Errorf("line %d: unknown #flathead: key %q", i+1, key)
		}
	}
	return d, nil
}

// ParseSize parses 100, 100K, 100M, 2G (binary multiples).
func ParseSize(s string) (uint64, error) {
	mul := uint64(1)
	t := strings.ToUpper(strings.TrimSuffix(strings.ToUpper(s), "B"))
	if t != "" {
		switch t[len(t)-1] {
		case 'K':
			mul, t = 1<<10, t[:len(t)-1]
		case 'M':
			mul, t = 1<<20, t[:len(t)-1]
		case 'G':
			mul, t = 1<<30, t[:len(t)-1]
		case 'T':
			mul, t = 1<<40, t[:len(t)-1]
		}
	}
	n, err := strconv.ParseUint(t, 10, 64)
	if err != nil {
		return 0, fmt.Errorf("bad size %q", s)
	}
	return n * mul, nil
}
