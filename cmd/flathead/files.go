package main

import (
	"bufio"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"syscall"
)

// writeAtomic writes via a temp file in dest's directory, fsyncs, sets mode
// and moves it into place. With replace=false an existing dest is an error
// (decided atomically by link(2)). The temp file is created O_EXCL|O_NOFOLLOW.
func writeAtomic(dest string, mode os.FileMode, replace bool, fn func(io.Writer) error) error {
	dir := filepath.Dir(dest)
	var f *os.File
	var tmp string
	var err error
	for i := 0; i < 50; i++ {
		tmp = filepath.Join(dir, fmt.Sprintf(".flathead-tmp.%d.%d", os.Getpid(), i))
		f, err = os.OpenFile(tmp, os.O_CREATE|os.O_EXCL|os.O_WRONLY|syscall.O_NOFOLLOW, 0600)
		if err == nil {
			break
		}
		if !os.IsExist(err) {
			return err
		}
	}
	if err != nil {
		return err
	}
	ok := false
	defer func() {
		if !ok {
			f.Close()
			os.Remove(tmp)
		}
	}()
	w := bufio.NewWriterSize(f, 1<<20)
	if err := fn(w); err != nil {
		return err
	}
	if err := w.Flush(); err != nil {
		return err
	}
	if err := f.Chmod(mode); err != nil {
		return err
	}
	if err := f.Sync(); err != nil {
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	if replace {
		if err := os.Rename(tmp, dest); err != nil {
			return err
		}
	} else {
		err := os.Link(tmp, dest)
		os.Remove(tmp)
		if err != nil {
			if os.IsExist(err) {
				return fmt.Errorf("%s exists (use -f to overwrite)", dest)
			}
			return err
		}
	}
	ok = true
	if d, err := os.Open(dir); err == nil {
		d.Sync()
		d.Close()
	}
	return nil
}
