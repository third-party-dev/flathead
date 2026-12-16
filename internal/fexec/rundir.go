package fexec

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

const RunPrefix = "flathead."
const lockName = ".lock"

// RunDir is a private per-invocation directory, protected by a held flock so
// that a crash leaves a stale-but-reapable directory.
type RunDir struct {
	Path string
	lock *os.File
}

// NewRunDir creates a 0700 directory in the first usable base. If wantExec is
// true bases on noexec mounts are skipped; attempts collects why bases failed.
func NewRunDir(wantExec bool, skip func(base string) bool, attempts *[]string) (*RunDir, error) {
	for _, base := range BaseDirs() {
		if wantExec && IsNoexec(base) {
			note(attempts, "%s: mounted noexec", base)
			continue
		}
		if skip != nil && skip(base) {
			continue
		}
		d, err := mkdtemp(base)
		if err != nil {
			note(attempts, "%s: %v", base, err)
			continue
		}
		lk, err := os.OpenFile(filepath.Join(d, lockName), os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0600)
		if err == nil {
			err = syscall.Flock(int(lk.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
		}
		if err != nil {
			os.RemoveAll(d)
			note(attempts, "%s: %v", base, err)
			continue
		}
		return &RunDir{Path: d, lock: lk}, nil
	}
	return nil, errors.New("no usable temporary directory")
}

func note(a *[]string, f string, args ...any) {
	if a != nil {
		*a = append(*a, fmt.Sprintf(f, args...))
	}
}

func mkdtemp(base string) (string, error) {
	for i := 0; i < 100; i++ {
		p := filepath.Join(base, fmt.Sprintf("%s%d.%d", RunPrefix, os.Getpid(), time.Now().UnixNano()%1e9+int64(i)))
		if err := os.Mkdir(p, 0700); err == nil {
			return p, nil
		} else if !os.IsExist(err) {
			return "", err
		}
	}
	return "", errors.New("cannot create unique directory")
}

// LockFile returns the lock file so a child can inherit the flock.
func (r *RunDir) LockFile() *os.File { return r.lock }

// Remove deletes the directory and releases the lock.
func (r *RunDir) Remove() {
	if r == nil {
		return
	}
	os.RemoveAll(r.Path)
	if r.lock != nil {
		r.lock.Close()
		r.lock = nil
	}
}

// ReapStale removes flathead.* directories owned by the current user whose
// lock is no longer held. It returns the removed paths.
func ReapStale() []string {
	var gone []string
	uid := uint32(os.Geteuid())
	for _, base := range BaseDirs() {
		ents, err := os.ReadDir(base)
		if err != nil {
			continue
		}
		for _, e := range ents {
			if !e.IsDir() || !strings.HasPrefix(e.Name(), RunPrefix) {
				continue
			}
			p := filepath.Join(base, e.Name())
			var st syscall.Stat_t
			if syscall.Lstat(p, &st) != nil || st.Uid != uid {
				continue
			}
			lk, err := os.OpenFile(filepath.Join(p, lockName), os.O_RDWR|syscall.O_NOFOLLOW, 0)
			if err != nil {
				// No lock yet: a directory being created. Reap only if old.
				if os.IsNotExist(err) && time.Since(time.Unix(st.Mtim.Sec, 0)) > time.Minute {
					os.RemoveAll(p)
					gone = append(gone, p)
				}
				continue
			}
			if syscall.Flock(int(lk.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) == nil {
				os.RemoveAll(p)
				gone = append(gone, p)
			}
			lk.Close()
		}
	}
	return gone
}
