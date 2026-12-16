package trailer

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"io"
)

// Item is an entry to be written, with its bytes.
type Item struct {
	Name string
	Type uint8
	Mode uint16
	Data []byte
}

// Write writes launcher bytes followed by a complete trailer holding items.
// Items are laid out in the given order.
func Write(w io.Writer, launcher io.Reader, items []Item) error {
	if launcher != nil {
		if _, err := io.Copy(w, launcher); err != nil {
			return err
		}
	}
	return WriteTrailer(w, items)
}

// WriteTrailer writes only the trailer.
func WriteTrailer(w io.Writer, items []Item) error {
	es := make([]Entry, len(items))
	var off uint64
	for i, it := range items {
		es[i] = Entry{Name: it.Name, Type: it.Type, Mode: it.Mode, Offset: off,
			Length: uint64(len(it.Data)), SHA256: sha256.Sum256(it.Data)}
		off += uint64(len(it.Data))
	}
	if err := ValidateEntries(es); err != nil {
		return err
	}
	for _, e := range es {
		if e.Mode > 07777 {
			return fmt.Errorf("entry %q: bad mode %#o", e.Name, e.Mode)
		}
	}
	for _, it := range items {
		if _, err := w.Write(it.Data); err != nil {
			return err
		}
	}
	var idx bytes.Buffer
	for _, e := range es {
		binary.Write(&idx, binary.LittleEndian, uint16(len(e.Name)))
		idx.WriteString(e.Name)
		binary.Write(&idx, binary.LittleEndian, e.Type)
		binary.Write(&idx, binary.LittleEndian, e.Mode)
		binary.Write(&idx, binary.LittleEndian, e.Offset)
		binary.Write(&idx, binary.LittleEndian, e.Length)
		idx.Write(e.SHA256[:])
	}
	indexLen := uint64(idx.Len())
	sum := sha256.Sum256(idx.Bytes())
	if _, err := w.Write(idx.Bytes()); err != nil {
		return err
	}
	if _, err := w.Write(sum[:]); err != nil {
		return err
	}
	var foot [FooterSize]byte
	binary.LittleEndian.PutUint32(foot[0:], Version)
	binary.LittleEndian.PutUint64(foot[8:], off+indexLen+HashSize+FooterSize)
	binary.LittleEndian.PutUint64(foot[16:], off)
	binary.LittleEndian.PutUint64(foot[24:], indexLen)
	binary.LittleEndian.PutUint32(foot[32:], uint32(len(es)))
	copy(foot[56:], Magic)
	_, err := w.Write(foot[:])
	return err
}
