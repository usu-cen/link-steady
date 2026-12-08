package main

import (
	"bufio"
	"crypto/rand"
	"crypto/subtle"
	"embed"
	"encoding/base64"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"math"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

//go:embed ui/*
var web embed.FS

type M = map[string]any

var root string
var kernel = syscall.NewLazyDLL("kernel32.dll")

func hidden(c *exec.Cmd) *exec.Cmd {
	c.SysProcAttr = &syscall.SysProcAttr{HideWindow: true, CreationFlags: 0x08000000}
	return c
}

func resolveScript(file string) string {
	candidates := []string{
		filepath.Join(root, "scripts", "windows", file),
		filepath.Join(root, file),
	}
	for _, p := range candidates {
		if _, err := os.Stat(p); err == nil {
			return p
		}
	}
	return candidates[0]
}

func ps(file string, args ...string) *exec.Cmd {
	base := []string{"-NoProfile", "-NoLogo", "-NonInteractive", "-ExecutionPolicy", "RemoteSigned", "-File", resolveScript(file)}
	c := exec.Command(filepath.Join(os.Getenv("SystemRoot"), "System32", "WindowsPowerShell", "v1.0", "powershell.exe"), append(base, args...)...)
	c.Dir = root
	return hidden(c)
}

type bridge struct {
	mu  sync.Mutex
	cmd *exec.Cmd
	in  io.WriteCloser
	out *bufio.Reader
}

func (b *bridge) call(req M) (M, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.cmd == nil {
		c := ps("App-Bridge.ps1")
		in, e := c.StdinPipe()
		if e != nil {
			return nil, e
		}
		out, e := c.StdoutPipe()
		if e != nil {
			return nil, e
		}
		if e = c.Start(); e != nil {
			return nil, e
		}
		b.cmd = c
		b.in = in
		b.out = bufio.NewReader(out)
	}
	reset := func() { b.in.Close(); b.cmd.Process.Kill(); b.cmd.Wait(); b.cmd = nil }
	if e := json.NewEncoder(b.in).Encode(req); e != nil {
		reset()
		return nil, e
	}
	line, e := b.out.ReadBytes('\n')
	if e != nil {
		reset()
		return nil, e
	}
	var res struct {
		Data  M
		Error string
	}
	if e = json.Unmarshal(line, &res); e != nil {
		return nil, e
	}
	if res.Error != "" {
		return nil, errors.New(res.Error)
	}
	return res.Data, nil
}

type metric struct {
	Time                                   int64
	Active                                 int
	RTT                                    [2]float64
	Dup, Rescue, Inner, Copy0, Queue, Fail int64
}

var rx = regexp.MustCompile(`active=(\d+) rtt=\[([^,]+),([^\]]+)\] duplicate=(\d+) redundant_first=(\d+) inner_missing_est=(\d+) copy_missing_est=\[(\d+) \d+ \d+\] queue_drop=(\d+) send_fail=(\d+)`)
var hitRx = regexp.MustCompile(`\[缓存命中\]\s+(.+?)\s+\(([^)]+)\)\s+命中(已生效网段|待生效网段)\s+(\S+)`)

func parse(line string) (*metric, bool) {
	a := rx.FindStringSubmatch(line)
	if a == nil {
		return nil, false
	}
	num := func(i int) int64 { n, _ := strconv.ParseInt(a[i], 10, 64); return n }
	m := &metric{Time: time.Now().UnixMilli(), Active: int(num(1)), Dup: num(4), Rescue: num(5), Inner: num(6), Copy0: num(7), Queue: num(8), Fail: num(9)}
	for i := 0; i < 2; i++ {
		d, e := time.ParseDuration(a[i+2])
		if e != nil {
			return nil, false
		}
		m.RTT[i] = float64(d) / 1e6
	}
	return m, true
}

type point struct {
	ID int64 `json:"id"`
	T  int64 `json:"t"`
	V  M     `json:"v"`
}

type desk struct {
	mu, actions sync.Mutex
	br          bridge
	host, token string
	system      M
	child       *exec.Cmd
	done        chan struct{}
	live        M
	last        *metric
	history     []point
	events      []M
	hits        map[string]M
	lastHit     M
	serial, rev int64
	viewers     int
	visited     bool
	empty       time.Time
	quit        chan struct{}
	once        sync.Once
}

func (d *desk) log(kind, msg string) {
	d.events = append(d.events, M{"time": time.Now().UnixMilli(), "kind": kind, "text": msg})
	if len(d.events) > 100 {
		d.events = d.events[len(d.events)-100:]
	}
	d.rev++
}

func (d *desk) point(t int64, v M) {
	d.serial++
	d.history = append(d.history, point{d.serial, t, v})
	for len(d.history) > 0 && (d.history[0].T < t-1800000 || len(d.history) > 800) {
		d.history = d.history[1:]
	}
	d.rev++
}

func (d *desk) refresh() error {
	d.mu.Lock()
	wifi, _ := d.live["wifi"].(string)
	d.mu.Unlock()
	s, e := d.br.call(M{"op": "state", "monitorWifi": wifi})
	if e != nil {
		return e
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	d.system = s
	w, _ := s["wifi"].(map[string]any)
	d.point(time.Now().UnixMilli(), M{"signal": w["signal"], "rssi": w["rssi"]})
	return nil
}

func (d *desk) line(line string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if m, ok := parse(line); ok {
		v := M{}
		for i, key := range []string{"r0", "r1"} {
			if m.RTT[i] > 0 && m.Active > 0 {
				v[key] = m.RTT[i]
			}
		}
		if p := d.last; p != nil {
			dt := float64(m.Time-p.Time) / 1000
			if dt > 0 && dt < 15 && m.Dup >= p.Dup && m.Rescue >= p.Rescue {
				v["dup"] = float64(m.Dup-p.Dup) / dt
				v["rescue"] = m.Rescue - p.Rescue
				v["outer"] = m.Copy0 - p.Copy0
				v["inner"] = m.Inner - p.Inner
				if m.RTT[0] > 0 && p.RTT[0] > 0 {
					v["jitter"] = math.Abs(m.RTT[0] - p.RTT[0])
				}
			}
			if p.Active != m.Active {
				d.log("链路", fmt.Sprintf("在线路径 %d → %d", p.Active, m.Active))
			}
		}
		d.last = m
		d.point(m.Time, v)
		return
	}
	if line = strings.TrimSpace(line); line != "" {
		kind := "运行"
		if strings.Contains(line, "缓存命中") {
			kind = "命中"
			if m := hitRx.FindStringSubmatch(line); m != nil {
				h := M{"time": time.Now().UnixMilli(), "process": m[1], "addr": m[2], "active": m[3] == "已生效网段", "prefix": m[4]}
				if d.hits == nil {
					d.hits = map[string]M{}
				}
				d.hits[m[4]] = h
				d.lastHit = h
			}
		} else if strings.Contains(line, "自动学习") {
			kind = "学习"
		} else if strings.Contains(line, "错误") || strings.Contains(line, "失败") || strings.Contains(line, "Error") {
			kind = "告警"
		}
		if len([]rune(line)) > 500 {
			line = string([]rune(line)[:500])
		}
		d.log(kind, line)
	}
}

type confirmErr string

func (e confirmErr) Error() string { return string(e) }

func configMode(sys M) string {
	if cfg, ok := sys["config"].(map[string]any); ok {
		if mode, ok := cfg["auto_apply_mode"].(string); ok {
			return mode
		}
	}
	return ""
}

func (d *desk) checkStart(confirmed bool) (bool, error) {
	if d.child != nil || d.system["external"] == true || d.system["tun"] == true {
		return false, errors.New("已有隧道或同名网卡正在运行")
	}
	if d.system["conflict"] == true {
		if name, ok := d.system["conflictName"].(string); ok && name != "" {
			return false, fmt.Errorf("请先关闭冲突的 TUN 网卡：%s", name)
		}
		return false, errors.New("请先关闭冲突的 TUN 网卡")
	}
	targets, _ := d.system["targets"].([]any)
	mode := configMode(d.system)
	if len(targets) > 0 && mode != "immediate" && !confirmed {
		return false, confirmErr("检测到受监测进程正在运行。此时启动隧道会切换出口 IP，活跃连接可能触发短暂重连。是否仍要立即启动？")
	}
	return mode == "immediate" || confirmed || len(targets) > 0, nil
}

func (d *desk) start(confirmed bool) error {
	if e := d.refresh(); e != nil {
		return e
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	allowActive, e := d.checkStart(confirmed)
	if e != nil {
		return e
	}
	args := []string{"-Launch"}
	if allowActive {
		args = append(args, "-AllowActive")
	}
	c := ps("App-Bridge.ps1", args...)
	c.SysProcAttr = &syscall.SysProcAttr{HideWindow: true, CreationFlags: 0x10}
	out, e := c.StdoutPipe()
	if e != nil {
		return e
	}
	c.Stderr = c.Stdout
	if e = c.Start(); e != nil {
		return e
	}
	d.child = c
	done := make(chan struct{})
	d.done = done
	d.last = nil
	d.hits = map[string]M{}
	d.lastHit = nil
	d.live, _ = d.system["config"].(map[string]any)
	targets, _ := d.system["targets"].([]any)
	if len(targets) > 0 {
		d.log("控制", "正在启动隧道（目标进程运行中）")
	} else {
		d.log("控制", "正在启动隧道")
	}
	go func() {
		s := bufio.NewScanner(out)
		s.Buffer(make([]byte, 4096), 1024*1024)
		for s.Scan() {
			d.line(s.Text())
		}
		e := c.Wait()
		d.mu.Lock()
		d.child = nil
		d.last = nil
		d.live = nil
		d.point(time.Now().UnixMilli(), M{"break": true})
		msg := "隧道已停止"
		if e != nil {
			msg += " · " + e.Error()
		}
		d.log("控制", msg)
		close(done)
		d.mu.Unlock()
		d.refresh()
	}()
	return nil
}

func signalConsole(pid int) error {
	kernel.NewProc("FreeConsole").Call()
	r, _, e := kernel.NewProc("AttachConsole").Call(uintptr(pid))
	if r == 0 {
		return e
	}
	kernel.NewProc("SetConsoleCtrlHandler").Call(0, 1)
	r, _, e = kernel.NewProc("GenerateConsoleCtrlEvent").Call(0, 0)
	if r == 0 {
		return e
	}
	time.Sleep(400 * time.Millisecond)
	return nil
}

func (d *desk) stop() error {
	d.mu.Lock()
	c, done := d.child, d.done
	d.mu.Unlock()
	if c == nil {
		return nil
	}
	exe, _ := os.Executable()
	if e := hidden(exec.Command(exe, "-signal", strconv.Itoa(c.Process.Pid))).Run(); e != nil {
		return fmt.Errorf("发送 Ctrl+C 失败：%w", e)
	}
	select {
	case <-done:
		return nil
	case <-time.After(22 * time.Second):
		return errors.New("清理仍未完成，请查看运行事件")
	}
}

func (d *desk) snapshot(after int64) M {
	d.mu.Lock()
	defer d.mu.Unlock()
	i := len(d.history)
	for i > 0 && d.history[i-1].ID > after {
		i--
	}
	hits := M{}
	for k, v := range d.hits {
		hits[k] = v
	}
	return M{"system": d.system, "owned": d.child != nil, "live": d.live, "metric": d.last, "points": append([]point{}, d.history[i:]...), "events": append([]M{}, d.events...), "hits": hits, "lastHit": d.lastHit, "rev": d.rev, "serial": d.serial}
}

func (d *desk) access(r *http.Request) bool {
	t := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	return subtle.ConstantTimeCompare([]byte(t), []byte(d.token)) == 1
}

func (d *desk) serve(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Referrer-Policy", "no-referrer")
	w.Header().Set("Content-Security-Policy", "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'")
	if r.Host != d.host {
		http.Error(w, "host", 403)
		return
	}
	if !strings.HasPrefix(r.URL.Path, "/api/") {
		sub, _ := fs.Sub(web, "ui")
		http.FileServer(http.FS(sub)).ServeHTTP(w, r)
		return
	}
	if !d.access(r) {
		http.Error(w, "unauthorized", 401)
		return
	}
	if o := r.Header.Get("Origin"); o != "" && o != "http://"+d.host {
		http.Error(w, "origin", 403)
		return
	}
	switch r.URL.Path {
	case "/api/state":
		if r.Method != "GET" {
			http.Error(w, "method", 405)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(d.snapshot(0))
	case "/api/events":
		if r.Method != "GET" {
			http.Error(w, "method", 405)
			return
		}
		fl, ok := w.(http.Flusher)
		if !ok {
			return
		}
		w.Header().Set("Content-Type", "text/event-stream")
		d.mu.Lock()
		d.viewers++
		d.visited = true
		d.mu.Unlock()
		defer func() { d.mu.Lock(); d.viewers--; d.empty = time.Now(); d.mu.Unlock() }()
		after := int64(0)
		rev := int64(-1)
		tick := time.NewTicker(time.Second)
		defer tick.Stop()
		for {
			d.mu.Lock()
			cur := d.rev
			d.mu.Unlock()
			if cur != rev {
				p := d.snapshot(after)
				after = p["serial"].(int64)
				rev = p["rev"].(int64)
				b, _ := json.Marshal(p)
				if _, e := fmt.Fprintf(w, "data: %s\n\n", b); e != nil {
					return
				}
				fl.Flush()
			}
			select {
			case <-r.Context().Done():
				return
			case <-d.quit:
				return
			case <-tick.C:
			}
		}
	case "/api/action":
		if r.Method != "POST" || r.Header.Get("Content-Type") != "application/json" {
			http.Error(w, "method/type", 405)
			return
		}
		var req M
		if e := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16384)).Decode(&req); e != nil {
			http.Error(w, "json", 400)
			return
		}
		d.actions.Lock()
		defer d.actions.Unlock()
		op, _ := req["op"].(string)
		var e error
		var reply M
		if op == "stop" || op == "exit" {
			g, err := d.br.call(M{"op": "targets"})
			if err != nil {
				http.Error(w, err.Error(), 503)
				return
			}
			d.mu.Lock()
			owned := d.child != nil
			d.mu.Unlock()
			if a, _ := g["targets"].([]any); owned && len(a) > 0 && req["confirmed"] != true {
				http.Error(w, "检测到受监测进程正在运行，此时停止隧道会导致出口 IP 变化并可能触发重连，是否仍要停止？", 409)
				return
			}
		} else if op == "apply" {
			d.mu.Lock()
			mode := configMode(d.system)
			d.mu.Unlock()
			if mode != "immediate" && req["confirmed"] != true {
				g, err := d.br.call(M{"op": "targets"})
				if err != nil {
					http.Error(w, err.Error(), 503)
					return
				}
				if a, _ := g["targets"].([]any); len(a) > 0 {
					http.Error(w, "检测到受监测进程正在运行。将待生效网段热写入路由表可能导致活跃连接短暂重连，是否立即应用？", 409)
					return
				}
			}
		}
		switch op {
		case "start":
			e = d.start(req["confirmed"] == true)
		case "stop", "exit":
			e = d.stop()
		case "refresh":
			e = d.refresh()
		case "folder":
			c := exec.Command(filepath.Join(os.Getenv("SystemRoot"), "explorer.exe"), root)
			e = c.Start()
			if e == nil {
				go c.Wait()
			}
		case "apply":
			reply, e = d.br.call(req)
			if e == nil {
				n, _ := reply["count"].(float64)
				d.mu.Lock()
				if n > 0 {
					d.log("学习", fmt.Sprintf("手动热生效 %d 个网段", int(n)))
				} else {
					d.log("学习", "手动热生效：当前无待应用网段")
				}
				d.mu.Unlock()
				e = d.refresh()
			}
		case "config", "cleanup", "add", "delete":
			_, e = d.br.call(req)
			if e == nil {
				e = d.refresh()
			}
		default:
			e = errors.New("未知操作")
		}
		if e != nil {
			var ce confirmErr
			if errors.As(e, &ce) {
				http.Error(w, ce.Error(), 409)
				return
			}
			http.Error(w, e.Error(), 400)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		if reply != nil {
			json.NewEncoder(w).Encode(reply)
		} else {
			fmt.Fprint(w, `{"ok":true}`)
		}
		if op == "exit" {
			d.once.Do(func() { close(d.quit) })
		}
	default:
		http.NotFound(w, r)
	}
}

func browser(url string) {
	for _, b := range []string{"Microsoft/Edge/Application/msedge.exe", "Google/Chrome/Application/chrome.exe"} {
		for _, env := range []string{"ProgramFiles(x86)", "ProgramFiles", "LOCALAPPDATA"} {
			p := filepath.Join(os.Getenv(env), filepath.FromSlash(b))
			if _, e := os.Stat(p); e == nil {
				c := exec.Command(p, "--app="+url, "--window-size=1240,840", "--user-data-dir="+filepath.Join(os.Getenv("LOCALAPPDATA"), "LinkSteady", "DeskBrowser"), "--no-first-run", "--disable-extensions")
				if c.Start() == nil {
					go c.Wait()
					return
				}
			}
		}
	}
	c := hidden(exec.Command("rundll32.exe", "url.dll,FileProtocolHandler", url))
	c.Start()
}

func message(text string, flags uintptr) uintptr {
	a, _ := syscall.UTF16PtrFromString(text)
	b, _ := syscall.UTF16PtrFromString("LinkSteady")
	r, _, _ := syscall.NewLazyDLL("user32.dll").NewProc("MessageBoxW").Call(0, uintptr(unsafe.Pointer(a)), uintptr(unsafe.Pointer(b)), flags)
	return r
}

func run() error {
	sig := flag.Int("signal", 0, "signal dedicated tunnel console")
	headless := flag.Bool("headless", false, "start without app window")
	flag.Parse()
	if *sig != 0 {
		return signalConsole(*sig)
	}
	exe, e := os.Executable()
	if e != nil {
		return e
	}
	root = filepath.Dir(exe)
	dir := filepath.Join(os.Getenv("LOCALAPPDATA"), "LinkSteady")
	if e = os.MkdirAll(dir, 0700); e != nil {
		return e
	}
	file := filepath.Join(dir, "desk-session.json")
	name, _ := syscall.UTF16PtrFromString("Local\\LinkSteadyDesk")
	h, _, me := kernel.NewProc("CreateMutexW").Call(0, 0, uintptr(unsafe.Pointer(name)))
	if h == 0 {
		return me
	}
	defer syscall.CloseHandle(syscall.Handle(h))
	if me == syscall.Errno(183) {
		var s map[string]string
		b, e := os.ReadFile(file)
		if e == nil {
			json.Unmarshal(b, &s)
			if strings.HasPrefix(s["url"], "http://127.0.0.1:") {
				browser(s["url"])
				return nil
			}
		}
		return errors.New("LinkSteady 正在启动")
	}
	l, e := net.Listen("tcp4", "127.0.0.1:0")
	if e != nil {
		return e
	}
	defer l.Close()
	buf := make([]byte, 32)
	if _, e = rand.Read(buf); e != nil {
		return e
	}
	d := &desk{token: base64.RawURLEncoding.EncodeToString(buf), host: l.Addr().String(), quit: make(chan struct{}), system: M{}, empty: time.Now()}
	url := "http://" + d.host + "/#token=" + d.token
	if e = d.refresh(); e != nil {
		return e
	}
	s, _ := json.Marshal(map[string]string{"url": url})
	if e = os.WriteFile(file, s, 0600); e != nil {
		return e
	}
	defer os.Remove(file)
	srv := &http.Server{Handler: http.HandlerFunc(d.serve), ReadHeaderTimeout: 5 * time.Second}
	go srv.Serve(l)
	if !*headless {
		browser(url)
	}
	go func() {
		for {
			select {
			case <-d.quit:
				return
			case <-time.After(8 * time.Second):
				if e := d.refresh(); e != nil {
					d.mu.Lock()
					d.log("告警", e.Error())
					d.mu.Unlock()
				}
			}
		}
	}()
	for {
		select {
		case <-d.quit:
			return nil
		case <-time.After(2 * time.Second):
			d.mu.Lock()
			gone := d.viewers == 0 && ((d.visited && time.Since(d.empty) > 12*time.Second) || (!d.visited && time.Since(d.empty) > 2*time.Minute))
			owned := d.child != nil
			d.mu.Unlock()
			if gone && !*headless {
				d.actions.Lock()
				d.mu.Lock()
				gone = d.viewers == 0
				d.mu.Unlock()
				if !gone {
					d.actions.Unlock()
					continue
				}
				if owned {
					g, e := d.br.call(M{"op": "targets"})
					targets, _ := g["targets"].([]any)
					if e != nil || len(targets) > 0 {
						if message("受监测进程可能仍在运行。停止隧道并退出？选择“否”重新打开窗口。", 0x134) != 6 {
							d.mu.Lock()
							d.empty = time.Now()
							d.mu.Unlock()
							browser(url)
							d.actions.Unlock()
							continue
						}
					}
				}
				e := d.stop()
				d.actions.Unlock()
				if e != nil {
					message(e.Error(), 16)
					browser(url)
					continue
				}
				return nil
			}
		}
	}
}

func main() {
	if e := run(); e != nil {
		fmt.Fprintln(os.Stderr, e)
		if len(os.Args) == 1 {
			message(e.Error(), 16)
		}
		os.Exit(1)
	}
}
