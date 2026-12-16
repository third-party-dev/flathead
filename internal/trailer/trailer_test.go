package trailer

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func build(t *testing.T, launcher string, items []Item) string {
	t.Helper()
	var b bytes.Buffer
	if err := Write(&b, strings.NewReader(launcher), items); err != nil {
		t.Fatal(err)
	}
	p := filepath.Join(t.TempDir(), "f")
	os.WriteFile(p, b.Bytes(), 0755)
	return p
}

func TestRoundTrip(t *testing.T) {
	items := []Item{{"a", TypeData, 0644, []byte("hello")}, {"busybox", TypeBusybox, 0755, []byte("\x7fELF")}, {"empty", TypeData, 0600, nil}}
	p := build(t, "LAUNCHER", items)
	a, err := OpenStrict(p)
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close()
	if a.LauncherLen != 8 || len(a.Entries) != 3 || !a.HasTrailer {
		t.Fatalf("bad archive %+v", a)
	}
	_, b, err := a.ReadName("a")
	if err != nil || string(b) != "hello" {
		t.Fatal(err, b)
	}
	if _, ok := a.Busybox(); !ok {
		t.Fatal("no busybox")
	}
	raw, _ := os.ReadFile(p)
	if string(raw[len(raw)-8:]) != Magic {
		t.Fatal("magic not last")
	}
	var l bytes.Buffer
	l.ReadFrom(a.Launcher())
	if l.String() != "LAUNCHER" {
		t.Fatal("launcher bytes")
	}
}

// Golden: pins the v1 byte layout.
func TestGolden(t *testing.T) {
	var b bytes.Buffer
	if err := WriteTrailer(&b, []Item{{"x", TypeData, 0644, []byte("hi")}}); err != nil {
		t.Fatal(err)
	}
	got := b.Bytes()
	// payload(2) + index(2+1+1+2+8+8+32=54) + hash(32) + footer(64)
	if len(got) != 2+54+32+64 {
		t.Fatalf("len %d", len(got))
	}
	foot := got[len(got)-64:]
	want := "01000000" + "00000000" + // version, flags
		"98000000" + "00000000" + // trailer_len 152
		"02000000" + "00000000" + // index_off
		"36000000" + "00000000" + // index_len 54
		"01000000" + "00000000" + // count, reserved
		strings.Repeat("00", 16) + hex.EncodeToString([]byte(Magic))
	if hex.EncodeToString(foot) != want {
		t.Fatalf("footer\n got %x\nwant %s", foot, want)
	}
	idx := got[2:56]
	h := sha256.Sum256([]byte("hi"))
	wantIdx := "0100" + "78" + "03" + "a401" + "0000000000000000" + "0200000000000000" + hex.EncodeToString(h[:])
	if hex.EncodeToString(idx) != wantIdx {
		t.Fatalf("index\n got %x\nwant %s", idx, wantIdx)
	}
}

func TestNoTrailer(t *testing.T) {
	p := filepath.Join(t.TempDir(), "f")
	os.WriteFile(p, []byte("short"), 0755)
	if _, err := OpenStrict(p); !errors.Is(err, ErrNoTrailer) {
		t.Fatal(err)
	}
	os.WriteFile(p, bytes.Repeat([]byte("x"), 200), 0755)
	if _, err := OpenStrict(p); !errors.Is(err, ErrBadMagic) {
		t.Fatal(err)
	}
	a, err := Open(p)
	if err != nil || a.HasTrailer || a.LauncherLen != 200 {
		t.Fatal(err, a)
	}
}

func mutate(t *testing.T, p string, f func([]byte) []byte) error {
	raw, _ := os.ReadFile(p)
	os.WriteFile(p, f(raw), 0755)
	_, err := OpenStrict(p)
	return err
}

func TestCorruption(t *testing.T) {
	items := []Item{{"a", TypeData, 0644, []byte("hello")}}
	mk := func() string { return build(t, "L", items) }

	// flip a byte of the index: hash mismatch
	if err := mutate(t, mk(), func(r []byte) []byte { r[len(r)-64-32-5] ^= 1; return r }); !errors.Is(err, ErrIndexHash) {
		t.Fatalf("index flip: %v", err)
	}
	// higher version
	err := mutate(t, mk(), func(r []byte) []byte { r[len(r)-64] = 9; return r })
	var ve *VersionError
	if !errors.As(err, &ve) || ve.Got != 9 || !strings.Contains(err.Error(), "9") {
		t.Fatalf("version: %v", err)
	}
	// corrupt trailer length is an error, not "no trailer"
	err = mutate(t, mk(), func(r []byte) []byte { r[len(r)-64+8] = 0xff; r[len(r)-64+9] = 0xff; return r })
	if !errors.Is(err, ErrCorrupt) || IsNoTrailer(err) {
		t.Fatalf("trailer len: %v", err)
	}
	// truncated: magic gone
	if err := mutate(t, mk(), func(r []byte) []byte { return r[:len(r)-3] }); !IsNoTrailer(err) {
		t.Fatalf("truncate: %v", err)
	}
	// payload corruption detected lazily
	p := mk()
	mutate(t, p, func(r []byte) []byte { r[1+0] ^= 1; return r })
	a, err := OpenStrict(p)
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := a.ReadName("a"); !errors.Is(err, ErrPayloadHash) {
		t.Fatalf("payload: %v", err)
	}
}

func TestInvalidEntries(t *testing.T) {
	bad := [][]Item{
		{{"../x", TypeData, 0644, nil}},
		{{"a/b", TypeData, 0644, nil}},
		{{"a\x00b", TypeData, 0644, nil}},
		{{"", TypeData, 0644, nil}},
		{{"..", TypeData, 0644, nil}},
		{{strings.Repeat("a", 256), TypeData, 0644, nil}},
		{{"a", TypeData, 0644, nil}, {"a", TypeData, 0644, nil}},
		{{"busybox", TypeBusybox, 0755, nil}, {"busybox", TypeBusybox, 0755, nil}},
		{{"bb2", TypeBusybox, 0755, nil}},
		{{"busybox", TypeBinary, 0755, nil}},
	}
	for i, it := range bad {
		if err := WriteTrailer(&bytes.Buffer{}, it); err == nil {
			t.Errorf("case %d accepted", i)
		}
	}
}

func TestOverlapAndRange(t *testing.T) {
	if err := checkRanges([]Entry{{Name: "a", Offset: 0, Length: 10}, {Name: "b", Offset: 5, Length: 10}}, 100); err == nil {
		t.Error("overlap accepted")
	}
	if err := checkRanges([]Entry{{Name: "a", Offset: 90, Length: 20}}, 100); err == nil {
		t.Error("out of range accepted")
	}
	if err := checkRanges([]Entry{{Name: "a", Offset: ^uint64(0), Length: 5}}, 100); err == nil {
		t.Error("overflow accepted")
	}
}
