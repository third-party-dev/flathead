// Package fexec runs embedded payloads: memfd exec, extract-and-exec fallback,
// supervision and run directories.
package fexec

import (
	"fmt"
	"os"
	"syscall"
	"unsafe"
)

const (
	mfdCloexec      = 0x1
	mfdAllowSealing = 0x2
	mfdExec         = 0x10

	fAddSeals = 1033
	sealSeal  = 0x1
	sealShr   = 0x2
	sealGrow  = 0x4
	sealWrite = 0x8

	atEmptyPath = 0x1000
)

func memfdCreate(name string, cloexec bool) (int, error) {
	p, err := syscall.BytePtrFromString(name)
	if err != nil {
		return -1, err
	}
	flags := uintptr(mfdAllowSealing)
	if cloexec {
		flags |= mfdCloexec
	}
	fd, _, e := syscall.Syscall(sysMemfdCreate, uintptr(unsafe.Pointer(p)), flags|mfdExec, 0)
	if e == syscall.EINVAL {
		// Kernel < 6.3 does not know MFD_EXEC: feature detection, retried once.
		fd, _, e = syscall.Syscall(sysMemfdCreate, uintptr(unsafe.Pointer(p)), flags, 0)
	}
	if e != 0 {
		return -1, e
	}
	return int(fd), nil
}

// NewSealedMemfd returns a memfd holding data, sealed against modification.
func NewSealedMemfd(name string, data []byte, cloexec bool) (int, error) {
	fd, err := memfdCreate(name, cloexec)
	if err != nil {
		return -1, fmt.Errorf("memfd_create: %w", err)
	}
	f := os.NewFile(uintptr(fd), name)
	for off := 0; off < len(data); {
		n, err := syscall.Write(fd, data[off:])
		if err != nil {
			if err == syscall.EINTR {
				continue
			}
			syscall.Close(fd)
			return -1, fmt.Errorf("write memfd: %w", err)
		}
		off += n
	}
	_ = f // keep the *os.File from being finalised closing fd early
	seals := uintptr(sealWrite | sealShr | sealGrow | sealSeal)
	if _, _, e := syscall.Syscall(syscall.SYS_FCNTL, uintptr(fd), fAddSeals, seals); e != 0 {
		syscall.Close(fd)
		return -1, fmt.Errorf("seal memfd: %w", e)
	}
	// Prevent the os.File finalizer from closing the descriptor we hand out.
	return fd, nil
}

// execveat replaces the process with the program in fd. Returns only on error.
func execveat(fd int, argv, env []string) error {
	empty, _ := syscall.BytePtrFromString("")
	a, err := syscall.SlicePtrFromStrings(argv)
	if err != nil {
		return err
	}
	e, err := syscall.SlicePtrFromStrings(env)
	if err != nil {
		return err
	}
	_, _, errno := syscall.Syscall6(sysExecveat, uintptr(fd), uintptr(unsafe.Pointer(empty)),
		uintptr(unsafe.Pointer(&a[0])), uintptr(unsafe.Pointer(&e[0])), atEmptyPath, 0)
	return errno
}

// MemfdExec writes data to a sealed memfd and execs it. It returns only on
// failure.
func MemfdExec(name string, data []byte, argv, env []string) error {
	if os.Getenv("FLATHEAD_TEST_NO_MEMFD") != "" { // test hook: simulate seccomp/noexec_sysctl
		return fmt.Errorf("memfd exec disabled by FLATHEAD_TEST_NO_MEMFD: %w", syscall.EPERM)
	}
	fd, err := NewSealedMemfd("flathead:"+name, data, true)
	if err != nil {
		return err
	}
	err = execveat(fd, argv, env)
	syscall.Close(fd)
	return fmt.Errorf("execveat: %w", err)
}
