package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"flathead/internal/fexec"
	"flathead/internal/preflight"
	"flathead/internal/trailer"
)

// Meta is the JSON payload of the "meta.json" data entry.
type Meta struct {
	BuildTime  string     `json:"build_time"`
	Arch       string     `json:"arch"`
	CacertDate string     `json:"cacert_date,omitempty"`
	Items      []MetaItem `json:"items,omitempty"`
}
type MetaItem struct {
	Name    string `json:"name"`
	Version string `json:"version,omitempty"`
	SHA256  string `json:"sha256,omitempty"`
}

const caMaxAgeDays = 120

func readMeta(a *trailer.Archive) *Meta {
	_, b, err := a.ReadName("meta.json")
	if err != nil {
		return nil
	}
	var m Meta
	if json.Unmarshal(b, &m) != nil {
		return nil
	}
	return &m
}

func caWarning(m *Meta) string {
	if m == nil || m.CacertDate == "" {
		return ""
	}
	t, err := time.Parse("2006-01-02", m.CacertDate)
	if err != nil {
		return ""
	}
	if age := int(time.Since(t).Hours() / 24); age > caMaxAgeDays {
		return fmt.Sprintf("CA bundle is %d days old (> %d); TLS may fail for newer CAs", age, caMaxAgeDays)
	}
	return ""
}

func subcommand(a *trailer.Archive, self string, args []string) int {
	if len(args) == 0 {
		return cmdHelp(a)
	}
	cmd, rest := args[0], args[1:]
	switch cmd {
	case "-V", "--version":
		fmt.Println("flathead", version)
		return 0
	case "help", "-h", "--help":
		return cmdHelp(a)
	case "list":
		return cmdList(a)
	case "verify":
		return cmdVerify(a)
	case "busybox":
		return cmdBusybox(a, rest)
	case "embed":
		return cmdEmbed(a, self, rest)
	case "execute":
		return cmdExecute(a, rest)
	case "run":
		return cmdRun(a, self, rest)
	case "extract":
		return cmdExtract(a, rest)
	case "license":
		return cmdLicense(a, rest)
	case "stripped":
		return cmdStripped(a, rest)
	case "preflight":
		return cmdPreflight(a, self, rest)
	case "_script": // internal: child of a supervised run
		if len(rest) < 1 {
			return 2
		}
		e, ok := a.Lookup(rest[0])
		if !ok {
			errf("%s: not found", rest[0])
			return 127
		}
		return execScript(a, self, e, rest[1:])
	case "_probe": // internal: report how binaries can be executed
		return cmdProbe(a)
	}
	errf("unknown command %q (try 'flathead help')", cmd)
	return 2
}

func cmdHelp(a *trailer.Archive) int {
	tv := "none"
	if a.HasTrailer {
		tv = fmt.Sprint(a.Version)
	}
	fmt.Printf(`flathead %s (trailer version %s, %d entries)

usage: flathead COMMAND [args]

  list                          show embedded entries
  verify                        check every entry hash
  busybox [applet [args]]       list applets, or run one
  embed [-t type] [-m mode] [-l LICENSE] [-b BASE] [-o OUT] NAME FILE
                                (FILE '-' reads stdin)
                                add or replace an entry
  execute NAME [args]           exec an embedded binary
  run [--dry-run] [--check-only] [--force] NAME [args]
                                run an embedded script (preflight, supervised)
  license NAME                  print the license stored with an entry
  extract [-f] NAME DEST        write an entry to DEST ('-' = stdout)
  stripped [-f] DEST            write the launcher without its trailer
  preflight [--force]           run the baseline checks only
  --version, -V                 print the version

Invoked under another name (symlink), flathead runs the embedded entry or
busybox applet of that name.
`, version, tv, len(a.Entries))
	return 0
}

func cmdList(a *trailer.Archive) int {
	if !a.HasTrailer {
		fmt.Println("no payload trailer")
		return 0
	}
	for _, e := range a.Entries {
		fmt.Printf("%-24s %-8s %10d  %04o  %x\n", e.Name, e.TypeName(), e.Length, e.Mode, e.SHA256[:6])
	}
	if m := readMeta(a); m != nil {
		fmt.Printf("built %s for %s\n", m.BuildTime, m.Arch)
		if w := caWarning(m); w != "" {
			fmt.Println("warning:", w)
		}
	}
	return 0
}

func cmdVerify(a *trailer.Archive) int {
	bad := 0
	for _, e := range a.Entries {
		if _, err := a.Read(e); err != nil {
			fmt.Printf("FAIL %s\n", e.Name)
			bad++
		} else {
			fmt.Printf("ok   %s\n", e.Name)
		}
	}
	if bad > 0 {
		errf("%d entries failed verification", bad)
		return 1
	}
	return 0
}

func cmdBusybox(a *trailer.Archive, args []string) int {
	e, ok := a.Busybox()
	if !ok {
		errf("no busybox embedded")
		return 1
	}
	if len(args) == 0 {
		args = []string{"--list"}
	}
	return execEntryAs(a, e, "busybox", args, false)
}

func cmdExecute(a *trailer.Archive, args []string) int {
	if len(args) < 1 {
		errf("usage: flathead execute NAME [args]")
		return 2
	}
	e, ok := a.Lookup(args[0])
	if !ok {
		errf("%s: not found", args[0])
		return 127
	}
	if e.Type != trailer.TypeBinary && e.Type != trailer.TypeBusybox {
		errf("%s: not a binary (type %s)", e.Name, e.TypeName())
		return 2
	}
	return execEntryAs(a, e, args[0], args[1:], false)
}

func newFlags(name string) *flag.FlagSet {
	fs := flag.NewFlagSet("flathead "+name, flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	return fs
}

func cmdExtract(a *trailer.Archive, args []string) int {
	fs := newFlags("extract")
	force := fs.Bool("f", false, "overwrite")
	if fs.Parse(args) != nil || fs.NArg() != 2 {
		errf("usage: flathead extract [-f] NAME DEST   (DEST '-' writes to stdout)")
		return 2
	}
	e, data, err := a.ReadName(fs.Arg(0))
	if err != nil {
		errf("%v", err)
		return 1
	}
	dest := fs.Arg(1)
	if dest == "-" {
		if _, err := os.Stdout.Write(data); err != nil {
			errf("extract: %v", err)
			return 1
		}
		return 0
	}
	if st, err := os.Stat(dest); err == nil && st.IsDir() {
		dest = filepath.Join(dest, e.Name)
	}
	err = writeAtomic(dest, os.FileMode(e.Mode), *force, func(w io.Writer) error {
		_, err := w.Write(data)
		return err
	})
	if err != nil {
		errf("extract: %v", err)
		return 1
	}
	return 0
}

func cmdStripped(a *trailer.Archive, args []string) int {
	fs := newFlags("stripped")
	force := fs.Bool("f", false, "overwrite")
	if fs.Parse(args) != nil || fs.NArg() != 1 {
		errf("usage: flathead stripped [-f] DEST")
		return 2
	}
	err := writeAtomic(fs.Arg(0), 0755, *force, func(w io.Writer) error {
		_, err := io.Copy(w, a.Launcher())
		return err
	})
	if err != nil {
		errf("stripped: %v", err)
		return 1
	}
	return 0
}

func detectType(name string, data []byte) uint8 {
	switch {
	case name == trailer.BusyboxName:
		return trailer.TypeBusybox
	case bytes.HasPrefix(data, []byte("\x7fELF")):
		return trailer.TypeBinary
	case bytes.HasPrefix(data, []byte("#!")):
		return trailer.TypeScript
	}
	return trailer.TypeData
}

func cmdEmbed(a *trailer.Archive, self string, args []string) int {
	fs := newFlags("embed")
	typ := fs.String("t", "", "type: binary|script|data|busybox (default: detect)")
	mode := fs.String("m", "", "octal permission bits")
	out := fs.String("o", "", "write to OUT instead of replacing this file")
	licFile := fs.String("l", "", "license file to store with the entry (printed by 'flathead license NAME')")
	base := fs.String("b", "", "take launcher and entries from BASE (and replace it unless -o)")
	if fs.Parse(args) != nil || fs.NArg() != 2 {
		errf("usage: flathead embed [-t type] [-m mode] [-o OUT] NAME FILE")
		return 2
	}
	name, file := fs.Arg(0), fs.Arg(1)
	if *base != "" {
		b, err := trailer.Open(*base)
		if err != nil {
			errf("%v", err)
			return 1
		}
		defer b.Close()
		a = b
	}
	if err := trailer.ValidName(name); err != nil {
		errf("%v", err)
		return 2
	}
	var data []byte
	var err error
	if file == "-" {
		data, err = io.ReadAll(os.Stdin)
	} else {
		data, err = os.ReadFile(file)
	}
	if err != nil {
		errf("%v", err)
		return 1
	}
	t := detectType(name, data)
	if *typ != "" {
		if t, err = trailer.ParseType(*typ); err != nil {
			errf("%v", err)
			return 2
		}
	}
	m := uint16(0644)
	if t != trailer.TypeData {
		m = 0755
	}
	if *mode != "" {
		var v uint64
		if _, err := fmt.Sscanf(*mode, "%o", &v); err != nil || v > 07777 {
			errf("bad mode %q", *mode)
			return 2
		}
		m = uint16(v)
	}
	var items []trailer.Item
	replaced := false
	for _, e := range a.Entries {
		if e.Name == name {
			items = append(items, trailer.Item{Name: name, Type: t, Mode: m, Data: data})
			replaced = true
			continue
		}
		b, err := a.ReadRaw(e)
		if err != nil {
			errf("%v", err)
			return 1
		}
		items = append(items, trailer.Item{Name: e.Name, Type: e.Type, Mode: e.Mode, Data: b})
	}
	if !replaced {
		items = append(items, trailer.Item{Name: name, Type: t, Mode: m, Data: data})
	}
	if *licFile != "" {
		if *licFile == "-" && file == "-" {
			errf("-l - and FILE - cannot both read stdin")
			return 2
		}
		lic, err := os.ReadFile(*licFile)
		if err != nil {
			errf("%v", err)
			return 1
		}
		ln := licenseEntry(name)
		if err := trailer.ValidName(ln); err != nil {
			errf("%v", err)
			return 2
		}
		li := trailer.Item{Name: ln, Type: trailer.TypeData, Mode: 0644, Data: lic}
		found := false
		for i := range items {
			if items[i].Name == ln {
				items[i], found = li, true
			}
		}
		if !found {
			items = append(items, li)
		}
	}
	if err := trailer.ValidateEntries(entriesOf(items)); err != nil {
		errf("%v", err)
		return 2
	}
	dest := self
	if *base != "" {
		dest = *base
	}
	if *out != "" {
		dest = *out
	}
	fm := os.FileMode(0755)
	if st, err := os.Stat(dest); err == nil {
		fm = st.Mode().Perm()
	} else if st, err := os.Stat(self); err == nil {
		fm = st.Mode().Perm()
	}
	err = writeAtomic(dest, fm, true, func(w io.Writer) error {
		return trailer.Write(w, a.Launcher(), items)
	})
	if err != nil {
		errf("embed: %v", err)
		return 1
	}
	return 0
}

func entriesOf(items []trailer.Item) []trailer.Entry {
	es := make([]trailer.Entry, len(items))
	for i, it := range items {
		es[i] = trailer.Entry{Name: it.Name, Type: it.Type, SHA256: sha256.Sum256(it.Data)}
	}
	return es
}

// ---- preflight plumbing ----

func preflightOptions(a *trailer.Archive, self string, d preflight.Decl, force bool) preflight.Options {
	o := preflight.Options{Decl: d, Force: force, Euid: os.Geteuid(), PayloadArch: map[string]string{}}
	for _, e := range a.Entries {
		if e.Type == trailer.TypeBinary || e.Type == trailer.TypeBusybox {
			if b, err := a.ReadRaw(e); err == nil {
				if arch := preflight.ElfArch(b[:min(len(b), 64)]); arch != "" {
					o.PayloadArch[e.Name] = arch
				}
			}
		}
	}
	if m := readMeta(a); m != nil {
		if t, err := time.Parse(time.RFC3339, m.BuildTime); err == nil {
			o.BuildTime = t
		}
	}
	if _, ok := a.Busybox(); ok {
		o.ExecProbe = func() (string, error) { return probeExec(self) }
	}
	return o
}

func min(a, b int) int {
	if a < b {
		return a
	}
	return b
}

func probeExec(self string) (string, error) {
	cmd := newSelfCmd(self, "_probe")
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		return "", fmt.Errorf("%s", strings.TrimSpace(stderr.String()))
	}
	ls := strings.Fields(string(out))
	if len(ls) == 0 {
		return "unknown", nil
	}
	return ls[len(ls)-1], nil
}

func cmdProbe(a *trailer.Archive) int {
	e, ok := a.Busybox()
	if !ok {
		return 1
	}
	fexec.Trace = func(m string) { fmt.Println(m) }
	return execEntryAs(a, e, "busybox", []string{"true"}, false)
}

func printReport(rep *preflight.Report, extra string) {
	for _, r := range rep.Results {
		fmt.Fprintf(os.Stderr, "  %-5s %-12s %s\n", r.Status, r.Name, r.Msg)
	}
	if extra != "" {
		fmt.Fprintf(os.Stderr, "  warn  %-12s %s\n", "ca-bundle", extra)
	}
}

func cmdPreflight(a *trailer.Archive, self string, args []string) int {
	fs := newFlags("preflight")
	force := fs.Bool("force", false, "downgrade non-critical FAILs")
	if fs.Parse(args) != nil {
		return 2
	}
	rep := preflight.Run(preflightOptions(a, self, preflight.Decl{}, *force))
	printReport(rep, caWarning(readMeta(a)))
	if rep.Failed() {
		return 2
	}
	return 0
}

// licenseEntry is the name of the data entry holding NAME's license text.
// It is an ordinary entry, so the v1 trailer format is unchanged.
func licenseEntry(name string) string { return name + ".license" }

func cmdLicense(a *trailer.Archive, args []string) int {
	if len(args) != 1 {
		errf("usage: flathead license NAME")
		return 2
	}
	if _, ok := a.Lookup(args[0]); !ok {
		errf("%s: not found", args[0])
		return 127
	}
	_, data, err := a.ReadName(licenseEntry(args[0]))
	if err != nil {
		if errors.Is(err, trailer.ErrNotFound) {
			errf("%s: no license embedded", args[0])
		} else {
			errf("%v", err)
		}
		return 1
	}
	if _, err := os.Stdout.Write(data); err != nil {
		errf("license: %v", err)
		return 1
	}
	return 0
}
