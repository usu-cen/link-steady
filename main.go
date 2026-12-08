package main

import (
	"bytes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"flag"
	"fmt"
	"log"
	"net"
	"os"
	"os/signal"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/crypto/chacha20poly1305"
)

var server = flag.Bool("server", false, "run as Linux relay server")
var listenAddr = flag.String("listen", ":51880", "UDP listen address in server mode")
var remote = flag.String("remote", "", "relay UDP address (host:port) in client mode")
var wifi = flag.String("wifi", "", "primary network adapter name in client mode")
var usb = flag.String("usb", "", "optional secondary adapter name (or @iphone for Apple USB tether)")
var delay = flag.Int("stagger_ms", 15, "single-path copy spacing in milliseconds (5-50)")
var copies = flag.Int("dup_count", 2, "single-path redundant copies (1-3)")
var keyFile = flag.String("key", "linksteady.key", "path to 32-byte hex PSK file")
var tracePing = flag.Bool("trace-ping", false, "log ICMP echo sequence metadata during validation")

func traceEcho(stage string, p []byte, seq uint64, copyID byte) {
	if !*tracePing || len(p) < 28 || p[9] != 1 {
		return
	}
	off := int(p[0]&15) * 4
	if off+8 > len(p) || (p[off] != 8 && p[off] != 0) {
		return
	}
	log.Printf("echo %s type=%d icmp=%d frame=%d copy=%d", stage, p[off], binary.BigEndian.Uint16(p[off+6:]), seq, copyID)
}

var key, boot []byte
var counter atomic.Uint64

func tag(k []byte, parts ...[]byte) []byte {
	m := hmac.New(sha256.New, k)
	for _, p := range parts {
		m.Write(p)
	}
	return m.Sum(nil)[:16]
}

func random(n int) []byte {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return b
}

type path struct {
	sock  *net.UDPConn
	addr  *net.UDPAddr
	last  time.Time
	rtt   time.Duration
	token uint64
	sent  time.Time
}

type link struct {
	sock *net.UDPConn
	addr *net.UDPAddr
}

type window struct {
	top    uint64
	words  [65]uint64
	epochs [65]uint64
	unique uint64
}

func (w *window) admit(n uint64) bool {
	if n == 0 || (w.top >= 4096 && n <= w.top-4096) {
		return false
	}
	block := n >> 6
	i := block % 65
	bit := uint64(1) << (n % 64)
	// Adjacent generations can share a word at the window boundary.
	if w.epochs[i] != block {
		if block < w.epochs[i] {
			return false
		}
		w.epochs[i] = block
		w.words[i] = 0
	}
	if w.words[i]&bit != 0 {
		return false
	}
	w.words[i] |= bit
	if n > w.top {
		w.top = n
	}
	w.unique++
	return true
}

type session struct {
	id            []byte
	out, in       cipher.AEAD
	outMAC, inMAC []byte
	data, ctrl    window
	seenCopies    [3]window
}

var mu sync.Mutex
var retired = map[string]bool{}
var sess *session
var paths [2]path
var dupl, resc, queueDrop, sendFail atomic.Uint64
var role byte

func makeSession(id []byte) *session {
	derive := func(dir byte, label string) []byte {
		m := hmac.New(sha256.New, key)
		m.Write([]byte("linksteady/v1/" + label))
		m.Write([]byte{dir})
		m.Write(id)
		return m.Sum(nil)
	}
	out, _ := chacha20poly1305.New(derive(role, "data"))
	in, _ := chacha20poly1305.New(derive(1-role, "data"))
	return &session{
		id:     append([]byte(nil), id...),
		out:    out,
		in:     in,
		outMAC: derive(role, "copy"),
		inMAC:  derive(1-role, "copy"),
	}
}

var dataSeq uint64

func seal(s *session, kind byte, p []byte) []byte {
	n := counter.Add(1)
	if kind == 2 {
		dataSeq++
		n = dataSeq
	}
	if n == 0 {
		panic("sequence exhausted")
	}
	h := make([]byte, 42)
	h[0] = kind
	copy(h[1:33], s.id)
	binary.BigEndian.PutUint64(h[33:41], n)
	nonce := make([]byte, 12)
	nonce[0] = kind
	copy(nonce[4:], h[33:41])
	return s.out.Seal(h, nonce, p, h)
}

func wrap(s *session, b []byte, copyID byte) []byte {
	f := make([]byte, 1, 17+len(b))
	f[0] = copyID
	f = append(f, tag(s.outMAC, f, b)...)
	return append(f, b...)
}

func write(l link, b []byte) {
	if _, err := l.sock.WriteToUDP(b, l.addr); err != nil {
		sendFail.Add(1)
	}
}

type job struct {
	l  link
	b  []byte
	at time.Time
}

var queues = [2]chan job{make(chan job, 256), make(chan job, 256)}

func worker(q chan job) {
	wait, closeTimer := staggerTimer()
	defer closeTimer()
	for j := range q {
		if t := time.Until(j.at); t > 0 {
			wait(t)
		}
		write(j.l, j.b)
	}
}

func active() []link {
	var ls []link
	for _, p := range paths {
		if p.sock != nil && p.addr != nil && time.Since(p.last) < 6*time.Second {
			ls = append(ls, link{p.sock, p.addr})
		}
	}
	return ls
}

func sendData(p []byte) {
	if !validIP(p, !*server) {
		return
	}
	mu.Lock()
	s := sess
	ls := active()
	if s == nil || len(ls) == 0 {
		mu.Unlock()
		return
	}
	b := seal(s, 2, p)
	traceEcho("tx", p, dataSeq, 0)
	n, spacing := *copies, *delay
	mu.Unlock()
	now := time.Now()
	if len(ls) == 2 {
		n = 2
	}
	for i := 1; i < n; i++ {
		at := now
		l := ls[0]
		if len(ls) == 2 {
			l = ls[1]
		} else {
			at = at.Add(time.Duration(i*spacing) * time.Millisecond)
		}
		select {
		case queues[i-1] <- job{l, wrap(s, b, byte(i)), at}:
		default:
			queueDrop.Add(1)
		}
	}
	write(ls[0], wrap(s, b, 0))
}

func hi(k byte, id []byte, idx byte) []byte {
	b := append([]byte{k, idx}, id...)
	return append(b, tag(key, b)...)
}

var tunWrite func([]byte) error

func handle(sock *net.UDPConn, a *net.UDPAddr, idx int, b []byte) {
	mu.Lock()
	defer mu.Unlock()
	if len(b) == 50 && (b[0] == 10 || b[0] == 11) && b[1] < 2 && hmac.Equal(b[34:], tag(key, b[:34])) {
		if *server && b[0] == 10 {
			id := append(append([]byte{}, b[2:18]...), boot...)
			write(link{sock, a}, hi(11, id, b[1]))
			return
		}
		if !*server && b[0] == 11 && int(b[1]) == idx && bytes.Equal(b[2:18], boot) && paths[idx].sock == sock && paths[idx].addr.String() == a.String() {
			if (sess == nil || !bytes.Equal(sess.id, b[2:34])) && !retired[string(b[2:34])] {
				if sess != nil {
					retired[string(sess.id)] = true
				}
				sess = makeSession(b[2:34])
				dataSeq = 0
			}
		}
		return
	}
	if len(b) < 75 || b[0] > 2 {
		return
	}
	body := b[17:]
	kind := body[0]
	if kind < 2 || kind > 4 {
		return
	}
	id := body[1:33]
	s := sess
	fresh := s == nil || !bytes.Equal(s.id, id)
	if fresh {
		if !*server || kind != 3 || !bytes.Equal(id[16:], boot) || retired[string(id)] {
			return
		}
		if sess != nil && len(active()) > 0 {
			return
		}
		s = makeSession(id)
	}
	if !hmac.Equal(b[1:17], tag(s.inMAC, b[:1], body)) {
		return
	}
	nonce := make([]byte, 12)
	nonce[0] = kind
	copy(nonce[4:], body[33:41])
	p, err := s.in.Open(nil, nonce, body[42:], body[:42])
	if err != nil {
		return
	}
	n := binary.BigEndian.Uint64(body[33:41])
	if kind == 3 || kind == 4 {
		if len(p) != 19 || p[0] > 1 || p[17] < 1 || p[17] > 3 || p[18] < 5 || p[18] > 50 || (*server) != (kind == 3) {
			return
		}
		i := int(p[0])
		t := binary.BigEndian.Uint64(p[1:])
		if !*server && (i != idx || paths[i].sock != sock || paths[i].token != t || paths[i].addr.String() != a.String()) {
			return
		}
		if !s.ctrl.admit(n) {
			return
		}
		if fresh {
			if sess != nil {
				retired[string(sess.id)] = true
			}
			sess = s
			dataSeq = 0
			paths = [2]path{}
		}
		if *server {
			*copies, *delay = int(p[17]), int(p[18])
			paths[i] = path{sock: sock, addr: a, last: time.Now(), rtt: time.Duration(binary.BigEndian.Uint64(p[9:17]))}
			write(link{sock, a}, wrap(s, seal(s, 4, p), 0))
		} else {
			paths[i].last = time.Now()
			paths[i].rtt = time.Since(paths[i].sent)
		}
		return
	}
	if fresh || !validIP(p, *server) {
		return
	}
	found := false
	for _, v := range paths {
		if v.sock == sock && v.addr != nil && v.addr.String() == a.String() && time.Since(v.last) < 6*time.Second {
			found = true
		}
	}
	if !found {
		return
	}
	s.seenCopies[b[0]].admit(n)
	if !s.data.admit(n) {
		dupl.Add(1)
		return
	}
	if b[0] > 0 {
		resc.Add(1)
	}
	traceEcho("rx", p, n, b[0])
	if err := tunWrite(p); err != nil {
		sendFail.Add(1)
	}
}

func validIP(p []byte, toInternet bool) bool {
	if len(p) < 20 || len(p) > 1360 || p[0]>>4 != 4 || int(p[0]&15)*4 < 20 || int(p[0]&15)*4 > len(p) || int(binary.BigEndian.Uint16(p[2:4])) != len(p) {
		return false
	}
	local := net.IPv4(10, 99, 0, 2)
	if toInternet {
		return net.IP(p[12:16]).Equal(local)
	}
	return net.IP(p[16:20]).Equal(local)
}

func receive(c *net.UDPConn, idx int) {
	b := make([]byte, 2048)
	for {
		n, a, e := c.ReadFromUDP(b)
		if e != nil {
			return
		}
		handle(c, a, idx, b[:n])
	}
}

func tick() {
	for range time.Tick(time.Second) {
		mu.Lock()
		if !*server {
			for i := range paths {
				p := &paths[i]
				if p.sock == nil {
					continue
				}
				l := link{p.sock, p.addr}
				if sess == nil || time.Since(p.last) > 5*time.Second {
					write(l, hi(10, append(append([]byte{}, boot...), make([]byte, 16)...), byte(i)))
				}
				if sess != nil {
					m := make([]byte, 19)
					m[17], m[18] = byte(*copies), byte(*delay)
					binary.BigEndian.PutUint64(m[9:], uint64(p.rtt))
					m[0] = byte(i)
					p.sent = time.Now()
					p.token = uint64(p.sent.UnixNano())
					binary.BigEndian.PutUint64(m[1:], p.token)
					write(l, wrap(sess, seal(sess, 3, m), 0))
				}
			}
		}
		mu.Unlock()
	}
}

func stats() {
	for range time.Tick(5 * time.Second) {
		mu.Lock()
		gap := uint64(0)
		var outer [3]uint64
		if sess != nil {
			gap = sess.data.top - sess.data.unique
			for i, w := range sess.seenCopies {
				outer[i] = w.top - w.unique
			}
		}
		log.Printf("active=%d rtt=[%s,%s] duplicate=%d redundant_first=%d inner_missing_est=%d copy_missing_est=%v queue_drop=%d send_fail=%d", len(active()), paths[0].rtt, paths[1].rtt, dupl.Load(), resc.Load(), gap, outer, queueDrop.Load(), sendFail.Load())
		mu.Unlock()
	}
}

func main() {
	flag.Parse()
	if *delay < 5 || *delay > 50 || *copies < 1 || *copies > 3 {
		log.Fatal("invalid redundancy settings: stagger_ms must be 5-50 and dup_count 1-3")
	}
	if !*server {
		if *remote == "" {
			log.Fatal("missing -remote relay address (host:port)")
		}
		if *wifi == "" {
			log.Fatal("missing -wifi primary network adapter name")
		}
	}
	k, e := os.ReadFile(*keyFile)
	if e != nil {
		log.Fatal(e)
	}
	key, e = hex.DecodeString(string(bytes.TrimSpace(k)))
	if e != nil || len(key) != 32 {
		log.Fatal("invalid 32-byte hex PSK")
	}
	boot = random(16)
	done := make(chan os.Signal, 1)
	signal.Notify(done, os.Interrupt)
	closeDev, readDev, writeDev, e := device()
	if e != nil {
		log.Fatal(e)
	}
	defer closeDev()
	tunWrite = writeDev
	if *server {
		role = 1
		addr, e := net.ResolveUDPAddr("udp4", *listenAddr)
		if e != nil {
			log.Fatal(e)
		}
		c, e := net.ListenUDP("udp4", addr)
		if e != nil {
			log.Print(e)
			return
		}
		defer c.Close()
		go receive(c, 0)
	} else {
		go clientPaths()
	}
	for _, q := range queues {
		go worker(q)
	}
	go tick()
	go stats()
	go func() {
		for {
			b, e := readDev()
			if e != nil {
				log.Print(e)
				done <- os.Interrupt
				return
			}
			sendData(b)
		}
	}()
	fmt.Println("link-steady ready")
	<-done
}
