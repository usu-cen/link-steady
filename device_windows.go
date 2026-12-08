package main

import (
	"bytes"
	"fmt"
	"log"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

// A per-worker high-resolution timer avoids rounding a 15 ms stagger up to
// another Windows scheduler tick. It does not change the system timer period.
func staggerTimer() (func(time.Duration), func()) {
	k := syscall.NewLazyDLL("kernel32.dll")
	h, _, e := k.NewProc("CreateWaitableTimerExW").Call(0, 0, 2, 0x100002)
	if h == 0 {
		log.Printf("high resolution timer unavailable: %v", e)
		return time.Sleep, func() {}
	}
	set := k.NewProc("SetWaitableTimer")
	wait := func(d time.Duration) {
		due := -int64((d + 99*time.Nanosecond) / (100 * time.Nanosecond))
		ok, _, _ := set.Call(h, uintptr(unsafe.Pointer(&due)), 0, 0, 0, 0)
		if ok == 0 {
			time.Sleep(d)
			return
		}
		syscall.WaitForSingleObject(syscall.Handle(h), syscall.INFINITE)
	}
	return wait, func() { syscall.CloseHandle(syscall.Handle(h)) }
}

func resolveScript(exeDir, name string) string {
	candidates := []string{
		filepath.Join(exeDir, "scripts", "windows", name),
		filepath.Join(exeDir, name),
	}
	for _, p := range candidates {
		if _, err := os.Stat(p); err == nil {
			return p
		}
	}
	return candidates[0]
}

func device() (func(), func() ([]byte, error), func([]byte) error, error) {
	exe, e := os.Executable()
	if e != nil {
		return nil, nil, nil, e
	}
	exeDir := filepath.Dir(exe)
	dllPath := filepath.Join(exeDir, "wintun.dll")
	if _, err := os.Stat(dllPath); err != nil {
		return nil, nil, nil, fmt.Errorf("wintun.dll not found beside executable (%s): download the official amd64 wintun.dll from https://www.wintun.net/", dllPath)
	}
	dll := syscall.NewLazyDLL(dllPath)
	create := dll.NewProc("WintunCreateAdapter")
	name, _ := syscall.UTF16PtrFromString("LinkSteady")
	typ, _ := syscall.UTF16PtrFromString("LinkSteady")
	adapter, _, e := create.Call(uintptr(unsafe.Pointer(name)), uintptr(unsafe.Pointer(typ)), 0)
	if adapter == 0 {
		return nil, nil, nil, e
	}
	closeAdapter := dll.NewProc("WintunCloseAdapter")
	s, _, e := dll.NewProc("WintunStartSession").Call(adapter, 0x400000)
	if s == 0 {
		closeAdapter.Call(adapter)
		return nil, nil, nil, e
	}
	stop := func() { dll.NewProc("WintunEndSession").Call(s); closeAdapter.Call(adapter) }
	setup := exec.Command("powershell.exe", "-NoProfile", "-ExecutionPolicy", "RemoteSigned", "-File", resolveScript(exeDir, "Configure-Routes.ps1"))
	setup.Stdout = os.Stdout
	setup.Stderr = os.Stderr
	if e := setup.Run(); e != nil {
		stop()
		return nil, nil, nil, e
	}
	recv := dll.NewProc("WintunReceivePacket")
	release := dll.NewProc("WintunReleaseReceivePacket")
	alloc := dll.NewProc("WintunAllocateSendPacket")
	send := dll.NewProc("WintunSendPacket")
	ev, _, _ := dll.NewProc("WintunGetReadWaitEvent").Call(s)
	var ring sync.RWMutex
	closing := false
	read := func() ([]byte, error) {
		for {
			ring.RLock()
			if closing {
				ring.RUnlock()
				return nil, fmt.Errorf("closed")
			}
			var n uint32
			p, _, e := recv.Call(s, uintptr(unsafe.Pointer(&n)))
			if p != 0 {
				b := append([]byte(nil), unsafe.Slice((*byte)(unsafe.Pointer(p)), n)...)
				release.Call(s, p)
				ring.RUnlock()
				return b, nil
			}
			if e != syscall.Errno(259) {
				ring.RUnlock()
				return nil, e
			}
			if _, e := syscall.WaitForSingleObject(syscall.Handle(ev), 100); e != nil {
				ring.RUnlock()
				return nil, e
			}
			ring.RUnlock()
		}
	}
	write := func(b []byte) error {
		ring.RLock()
		defer ring.RUnlock()
		if closing {
			return fmt.Errorf("closed")
		}
		p, _, e := alloc.Call(s, uintptr(len(b)))
		if p == 0 {
			return e
		}
		copy(unsafe.Slice((*byte)(unsafe.Pointer(p)), len(b)), b)
		send.Call(s, p)
		return nil
	}
	// Process teardown closes the session handle; never free an active reader's ring.
	return func() { ring.Lock(); defer ring.Unlock(); closing = true; stop() }, read, write, nil
}

// Look up the iPhone USB tether by driver description; Windows connection aliases
// can change when the phone is plugged into a different USB port.
func iphoneAdapter(primary string) string {
	var size uint32
	if err := syscall.GetAdaptersInfo(nil, &size); err != syscall.ERROR_BUFFER_OVERFLOW || size == 0 {
		return ""
	}
	buf := make([]byte, size)
	first := (*syscall.IpAdapterInfo)(unsafe.Pointer(&buf[0]))
	if syscall.GetAdaptersInfo(first, &size) != nil {
		return ""
	}
	for a := first; a != nil; a = a.Next {
		desc := string(bytes.TrimRight(a.Description[:], "\x00"))
		if !strings.HasPrefix(desc, "Apple Mobile Device Ethernet") {
			continue
		}
		nic, err := net.InterfaceByIndex(int(a.Index))
		if err == nil && nic.Name != primary && nic.Flags&net.FlagUp != 0 && a.GatewayList.IpAddress.String[0] != 0 && a.GatewayList.IpAddress.String[0] != '0' {
			return nic.Name
		}
	}
	return ""
}

func clientPaths() {
	peer, e := net.ResolveUDPAddr("udp4", *remote)
	if e != nil {
		log.Fatal(e)
	}
	type binding struct {
		index int
		ip    string
	}
	var bound [2]binding
	for {
		secondary := *usb
		if secondary == "@iphone" {
			secondary = iphoneAdapter(*wifi)
		}
		for i, name := range []string{*wifi, secondary} {
			var b binding
			nic, e := net.InterfaceByName(name)
			if e == nil && nic.Flags&net.FlagUp != 0 {
				addrs, _ := nic.Addrs()
				for _, addr := range addrs {
					ip, _, e := net.ParseCIDR(addr.String())
					if e == nil && ip.To4() != nil && !ip.IsLinkLocalUnicast() {
						b = binding{nic.Index, ip.String()}
						break
					}
				}
			}
			if b == bound[i] {
				continue
			}
			mu.Lock()
			if paths[i].sock != nil {
				paths[i].sock.Close()
			}
			paths[i] = path{}
			mu.Unlock()
			bound[i] = binding{}
			if b.ip == "" {
				continue
			}
			sock, e := net.ListenUDP("udp4", &net.UDPAddr{IP: net.ParseIP(b.ip)})
			if e != nil {
				log.Print(e)
				continue
			}
			rc, e := sock.SyscallConn()
			if e == nil {
				var opt error
				e = rc.Control(func(fd uintptr) {
					n := uint32(b.index)
					be := n>>24 | (n>>8)&0xff00 | (n<<8)&0xff0000 | n<<24
					opt = syscall.SetsockoptInt(syscall.Handle(fd), syscall.IPPROTO_IP, 31, int(be))
				})
				if e == nil {
					e = opt
				}
			}
			if e != nil {
				sock.Close()
				log.Print(e)
				continue
			}
			bound[i] = b
			mu.Lock()
			paths[i] = path{sock: sock, addr: peer}
			mu.Unlock()
			go receive(sock, i)
			fmt.Printf("path%d %s IPv4=%s ifIndex=%d\n", i, name, b.ip, b.index)
		}
		time.Sleep(time.Second)
	}
}
