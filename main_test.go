package main

import (
	"bytes"
	"math/rand"
	"net"
	"testing"
	"time"
)

func TestPathExpiry(t *testing.T) {
	defer func() { paths = [2]path{} }()
	for i := range paths {
		paths[i] = path{sock: &net.UDPConn{}, addr: &net.UDPAddr{Port: i + 1}, last: time.Now()}
	}
	if len(active()) != 2 {
		t.Fatal("both paths should be online")
	}
	for _, stale := range []int{1, 0} {
		paths[1-stale].last = time.Now()
		paths[stale].last = time.Now().Add(-7 * time.Second)
		remaining := active()
		if len(remaining) != 1 || remaining[0].addr != paths[1-stale].addr {
			t.Fatal("unexpected surviving path")
		}
	}
}

func TestDedupWindow(t *testing.T) {
	var w window
	seen := map[uint64]bool{}
	var top uint64
	rng := rand.New(rand.NewSource(17))
	for i := 0; i < 30000; i++ {
		n := uint64(1 + rng.Intn(16000))
		if i < 6000 {
			n = uint64(i + 1)
		}
		if i == 6000 {
			n = 6000 - 4095
		}
		want := !seen[n] && (n > top || top-n < 4096)
		if w.admit(n) != want {
			t.Fatalf("seq=%d top=%d expected=%t", n, top, want)
		}
		if want {
			seen[n] = true
			if n > top {
				top = n
			}
		}
	}
}

func TestCopyAuthentication(t *testing.T) {
	key = bytes.Repeat([]byte{7}, 32)
	role = 0
	s := makeSession(bytes.Repeat([]byte{1}, 32))
	frame := seal(s, 2, []byte("sample"))
	a, b := wrap(s, frame, 0), wrap(s, frame, 1)
	if !bytes.Equal(a[17:], b[17:]) || bytes.Equal(a[1:17], b[1:17]) {
		t.Fatal("copy framing")
	}
	role = 1
	r := makeSession(s.id)
	if !bytes.Equal(r.inMAC, s.outMAC) {
		t.Fatal("direction mismatch")
	}
}
