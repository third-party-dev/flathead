package trailer

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"io"
	"os"
	"sort"
)

// Archive is an opened flathead file.
type Archive struct {
	Path         string
	Size         int64
	LauncherLen  int64 // bytes before the trailer (== Size when there is none)
	Version      uint32
	Entries      []Entry
	HasTrailer   bool
	f            *os.File
	trailerStart int64
}

// Open reads and validates the trailer of path. If the file has no trailer, it
// returns an Archive with HasTrailer=false and a nil error only when the error
// would be ErrNoTrailer/ErrBadMagic; callers that must distinguish use
// OpenStrict.
func Open(path string) (*Archive, error) {
	a, err := OpenStrict(path)
	if err != nil && IsNoTrailer(err) {
		// a is non-nil here: it describes the bare launcher.
		return a, nil
	}
	return a, err
}

// OpenStrict is Open but returns ErrNoTrailer/ErrBadMagic (alongside a bare
// Archive) when there is no trailer.
func OpenStrict(path string) (*Archive, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	st, err := f.Stat()
	if err != nil {
		f.Close()
		return nil, err
	}
	a := &Archive{Path: path, Size: st.Size(), LauncherLen: st.Size(), f: f}
	if st.Size() < FooterSize {
		return a, ErrNoTrailer
	}
	var foot [FooterSize]byte
	if _, err := f.ReadAt(foot[:], st.Size()-FooterSize); err != nil {
		f.Close()
		return nil, err
	}
	if string(foot[56:64]) != Magic {
		return a, ErrBadMagic
	}
	ver := binary.LittleEndian.Uint32(foot[0:])
	if ver > Version || ver == 0 {
		f.Close()
		if ver == 0 {
			return nil, fmt.Errorf("%w: version 0", ErrCorrupt)
		}
		return nil, &VersionError{Got: ver, Max: Version}
	}
	if flags := binary.LittleEndian.Uint32(foot[4:]); flags != 0 {
		f.Close()
		return nil, fmt.Errorf("%w: unknown flags %#x", ErrCorrupt, flags)
	}
	trailerLen := binary.LittleEndian.Uint64(foot[8:])
	indexOff := binary.LittleEndian.Uint64(foot[16:])
	indexLen := binary.LittleEndian.Uint64(foot[24:])
	count := binary.LittleEndian.Uint32(foot[32:])
	if trailerLen > uint64(st.Size()) || trailerLen < FooterSize+HashSize {
		f.Close()
		return nil, fmt.Errorf("%w: bad trailer length %d", ErrCorrupt, trailerLen)
	}
	// index + hash + footer must fit exactly at the end of the trailer.
	if indexOff > trailerLen || indexLen > trailerLen ||
		indexOff+indexLen+HashSize+FooterSize != trailerLen {
		f.Close()
		return nil, fmt.Errorf("%w: index bounds inconsistent", ErrCorrupt)
	}
	start := st.Size() - int64(trailerLen)
	idx := make([]byte, indexLen+HashSize)
	if _, err := f.ReadAt(idx, start+int64(indexOff)); err != nil {
		f.Close()
		return nil, fmt.Errorf("%w: reading index: %v", ErrCorrupt, err)
	}
	sum := sha256.Sum256(idx[:indexLen])
	if !bytes.Equal(sum[:], idx[indexLen:]) {
		f.Close()
		return nil, ErrIndexHash
	}
	es, err := parseIndex(idx[:indexLen], count)
	if err != nil {
		f.Close()
		return nil, err
	}
	if err := checkRanges(es, indexOff); err != nil {
		f.Close()
		return nil, err
	}
	if err := ValidateEntries(es); err != nil {
		f.Close()
		return nil, err
	}
	a.Version = ver
	a.Entries = es
	a.HasTrailer = true
	a.trailerStart = start
	a.LauncherLen = start
	return a, nil
}

func parseIndex(b []byte, count uint32) ([]Entry, error) {
	r := bytes.NewReader(b)
	var es []Entry
	for i := uint32(0); i < count; i++ {
		var nl uint16
		if err := binary.Read(r, binary.LittleEndian, &nl); err != nil {
			return nil, fmt.Errorf("%w: index truncated", ErrCorrupt)
		}
		name := make([]byte, nl)
		if _, err := io.ReadFull(r, name); err != nil {
			return nil, fmt.Errorf("%w: index truncated", ErrCorrupt)
		}
		var rec struct {
			Type   uint8
			Mode   uint16
			Offset uint64
			Length uint64
			SHA    [HashSize]byte
		}
		if err := binary.Read(r, binary.LittleEndian, &rec); err != nil {
			return nil, fmt.Errorf("%w: index truncated", ErrCorrupt)
		}
		es = append(es, Entry{Name: string(name), Type: rec.Type, Mode: rec.Mode,
			Offset: rec.Offset, Length: rec.Length, SHA256: rec.SHA})
	}
	if r.Len() != 0 {
		return nil, fmt.Errorf("%w: %d trailing bytes in index", ErrCorrupt, r.Len())
	}
	return es, nil
}

func checkRanges(es []Entry, payloadEnd uint64) error {
	type iv struct {
		off, end uint64
		name     string
	}
	var ivs []iv
	for _, e := range es {
		end := e.Offset + e.Length
		if end < e.Offset || end > payloadEnd {
			return fmt.Errorf("%w: entry %q outside payload area", ErrCorrupt, e.Name)
		}
		if e.Length > 0 {
			ivs = append(ivs, iv{e.Offset, end, e.Name})
		}
	}
	sort.Slice(ivs, func(i, j int) bool { return ivs[i].off < ivs[j].off })
	for i := 1; i < len(ivs); i++ {
		if ivs[i].off < ivs[i-1].end {
			return fmt.Errorf("%w: entries %q and %q overlap", ErrCorrupt, ivs[i-1].name, ivs[i].name)
		}
	}
	return nil
}

// Close releases the file.
func (a *Archive) Close() error {
	if a.f == nil {
		return nil
	}
	err := a.f.Close()
	a.f = nil
	return err
}

// Lookup finds an entry by name.
func (a *Archive) Lookup(name string) (Entry, bool) {
	for _, e := range a.Entries {
		if e.Name == name {
			return e, true
		}
	}
	return Entry{}, false
}

// Busybox returns the busybox entry, if present.
func (a *Archive) Busybox() (Entry, bool) { return a.Lookup(BusyboxName) }

// ReadRaw returns the stored bytes without hash verification.
func (a *Archive) ReadRaw(e Entry) ([]byte, error) {
	b := make([]byte, e.Length)
	if _, err := a.f.ReadAt(b, a.trailerStart+int64(e.Offset)); err != nil && !(err == io.EOF && len(b) == 0) {
		return nil, err
	}
	return b, nil
}

// Read returns the bytes of e after verifying their SHA-256.
func (a *Archive) Read(e Entry) ([]byte, error) {
	b, err := a.ReadRaw(e)
	if err != nil {
		return nil, err
	}
	if sha256.Sum256(b) != e.SHA256 {
		return nil, fmt.Errorf("%w: %s", ErrPayloadHash, e.Name)
	}
	return b, nil
}

// ReadName looks up and verifies an entry by name.
func (a *Archive) ReadName(name string) (Entry, []byte, error) {
	e, ok := a.Lookup(name)
	if !ok {
		return Entry{}, nil, fmt.Errorf("%w: %s", ErrNotFound, name)
	}
	b, err := a.Read(e)
	return e, b, err
}

// Launcher returns a reader over the bytes before the trailer.
func (a *Archive) Launcher() io.Reader { return io.NewSectionReader(a.f, 0, a.LauncherLen) }
