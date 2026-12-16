// Package trailer reads and writes the flathead payload trailer.
//
// File layout (all integers little-endian):
//
//	launcher | payload blobs | index | sha256(index) | footer(64)
//
// Offsets in the index and footer are relative to the trailer start (the
// first payload byte). The exact byte layout is pinned by format_test.go.
package trailer

import (
	"errors"
	"fmt"
	"strings"
)

const (
	Version    = 1
	FooterSize = 64
	HashSize   = 32
	Magic      = "FLATHEAD"

	MaxNameLen = 255
)

// Entry types.
const (
	TypeBinary  = 1
	TypeScript  = 2
	TypeData    = 3
	TypeBusybox = 4
)

// BusyboxName is the only legal name of a TypeBusybox entry.
const BusyboxName = "busybox"

var (
	ErrNoTrailer   = errors.New("no flathead trailer (file too small)")
	ErrBadMagic    = errors.New("no flathead trailer (bad magic)")
	ErrIndexHash   = errors.New("flathead trailer corrupt: index hash mismatch")
	ErrCorrupt     = errors.New("flathead trailer corrupt")
	ErrNotFound    = errors.New("no such entry")
	ErrPayloadHash = errors.New("payload hash mismatch")
)

// IsNoTrailer reports whether err means "this file simply has no trailer".
func IsNoTrailer(err error) bool {
	return errors.Is(err, ErrNoTrailer) || errors.Is(err, ErrBadMagic)
}

// VersionError is returned for a trailer newer than this reader understands.
type VersionError struct{ Got, Max uint32 }

func (e *VersionError) Error() string {
	return fmt.Sprintf("trailer version %d is newer than this launcher supports (max %d)", e.Got, e.Max)
}

// Entry is one index record.
type Entry struct {
	Name   string
	Type   uint8
	Mode   uint16
	Offset uint64 // from trailer start
	Length uint64
	SHA256 [HashSize]byte
}

// TypeName returns a human name for the entry type.
func (e Entry) TypeName() string { return TypeString(e.Type) }

func TypeString(t uint8) string {
	switch t {
	case TypeBinary:
		return "binary"
	case TypeScript:
		return "script"
	case TypeData:
		return "data"
	case TypeBusybox:
		return "busybox"
	}
	return fmt.Sprintf("unknown(%d)", t)
}

// ParseType converts a type name to its number.
func ParseType(s string) (uint8, error) {
	switch s {
	case "binary":
		return TypeBinary, nil
	case "script":
		return TypeScript, nil
	case "data":
		return TypeData, nil
	case "busybox":
		return TypeBusybox, nil
	}
	return 0, fmt.Errorf("unknown entry type %q (want binary, script, data, busybox)", s)
}

// ValidName checks an entry name.
func ValidName(n string) error {
	switch {
	case n == "":
		return errors.New("empty entry name")
	case len(n) > MaxNameLen:
		return fmt.Errorf("entry name longer than %d bytes", MaxNameLen)
	case n == "." || n == "..":
		return fmt.Errorf("invalid entry name %q", n)
	case strings.ContainsAny(n, "/\x00"):
		return fmt.Errorf("invalid entry name %q (no '/' or NUL)", n)
	}
	return nil
}

// ValidateEntries checks names, uniqueness and the busybox rules.
func ValidateEntries(es []Entry) error {
	seen := map[string]bool{}
	nbb := 0
	for _, e := range es {
		if err := ValidName(e.Name); err != nil {
			return fmt.Errorf("%w: %v", ErrCorrupt, err)
		}
		if seen[e.Name] {
			return fmt.Errorf("%w: duplicate entry %q", ErrCorrupt, e.Name)
		}
		seen[e.Name] = true
		if e.Type == TypeBusybox {
			nbb++
			if e.Name != BusyboxName {
				return fmt.Errorf("%w: busybox entry must be named %q, got %q", ErrCorrupt, BusyboxName, e.Name)
			}
		} else if e.Name == BusyboxName && e.Type != TypeBusybox {
			// A non-busybox entry squatting on the name is allowed only as
			// data-less nonsense; reject to keep dispatch unambiguous.
			return fmt.Errorf("%w: entry name %q is reserved for the busybox type", ErrCorrupt, BusyboxName)
		}
	}
	if nbb > 1 {
		return fmt.Errorf("%w: more than one busybox entry", ErrCorrupt)
	}
	return nil
}
