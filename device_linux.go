package main

import (
	"fmt"
	"syscall"
	"time"
	"unsafe"
)

func staggerTimer() (func(time.Duration), func()) { return time.Sleep, func() {} }

func device() (func(), func() ([]byte, error), func([]byte) error, error) {
	fd, e := syscall.Open("/dev/net/tun", syscall.O_RDWR|syscall.O_CLOEXEC, 0)
	if e != nil {
		return nil, nil, nil, e
	}
	var req [40]byte
	copy(req[:], "tun-linksteady")
	*(*uint16)(unsafe.Pointer(&req[16])) = 0x1001
	_, _, err := syscall.Syscall(syscall.SYS_IOCTL, uintptr(fd), 0x400454ca, uintptr(unsafe.Pointer(&req)))
	if err != 0 {
		syscall.Close(fd)
		return nil, nil, nil, fmt.Errorf("TUNSETIFF: %w", err)
	}
	buf := make([]byte, 65535)
	read := func() ([]byte, error) {
		for {
			n, err := syscall.Read(fd, buf)
			if err == syscall.EINTR {
				continue
			}
			if err != nil {
				return nil, err
			}
			return buf[:n], nil
		}
	}
	write := func(b []byte) error {
		for {
			_, err := syscall.Write(fd, b)
			if err == syscall.EINTR {
				continue
			}
			return err
		}
	}
	return func() { syscall.Close(fd) }, read, write, nil
}

func clientPaths() {}
