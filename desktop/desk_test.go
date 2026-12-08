package main

import (
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestMetrics(t *testing.T) {
	m, ok := parse("2026/01/01 active=1 rtt=[11.123ms,0s] duplicate=24 redundant_first=3 inner_missing_est=1 copy_missing_est=[4 2 0] queue_drop=0 send_fail=0")
	if !ok || m.RTT[0] != 11.123 || m.Dup != 24 || m.Copy0 != 4 {
		t.Fatal(m)
	}
	d := desk{}
	d.last = &metric{Time: time.Now().UnixMilli() - 5000, Dup: 4, Rescue: 1, RTT: [2]float64{10, 0}}
	d.line("active=1 rtt=[12ms,0s] duplicate=14 redundant_first=2 inner_missing_est=0 copy_missing_est=[1 0 0] queue_drop=0 send_fail=0")
	v := d.history[0].V
	if v["dup"].(float64) < 1.95 || v["rescue"].(int64) != 1 || v["jitter"].(float64) != 2 {
		t.Fatal(v)
	}
}

func TestAPIIsolation(t *testing.T) {
	d := desk{host: "127.0.0.1:1234", token: "secret"}
	for _, v := range []struct {
		host, auth, origin string
		want               int
	}{{d.host, "", "", 401}, {"badhost", "Bearer secret", "", 403}, {d.host, "Bearer secret", "http://other", 403}, {d.host, "Bearer secret", "", 200}} {
		r := httptest.NewRequest(http.MethodGet, "http://"+v.host+"/api/state", strings.NewReader(""))
		r.Header.Set("Authorization", v.auth)
		r.Header.Set("Origin", v.origin)
		w := httptest.NewRecorder()
		d.serve(w, r)
		if w.Code != v.want {
			t.Fatal(w.Code, v.want)
		}
	}
}

func TestEmbeddedUI(t *testing.T) {
	html, err := web.ReadFile("ui/index.html")
	if err != nil || !strings.Contains(string(html), `id="applyRoutes"`) || !strings.Contains(string(html), `id="relayAddr"`) {
		t.Fatalf("missing expected controls in embedded index.html: %v", err)
	}
	js, err := web.ReadFile("ui/app.js")
	if err != nil || !strings.Contains(string(js), `applyRoutes:'apply'`) || !strings.Contains(string(js), `bezierCurveTo`) {
		t.Fatalf("missing apply action or smooth spline in embedded app.js: %v", err)
	}
	if strings.Contains(string(js), "s.conflict||s.tun||s.targets?.length") {
		t.Fatal("playback button must not be disabled when target processes are running")
	}
}

func TestCacheHitTracking(t *testing.T) {
	d := desk{}
	d.line("[缓存命中] rtc-client (198.51.100.42:26391) 命中已生效网段 198.51.100.0/24")
	snap := d.snapshot(0)
	ev, _ := snap["events"].([]M)
	if len(ev) != 1 || ev[0]["kind"] != "命中" {
		t.Fatalf("expected 命中 event, got %#v", ev)
	}
	lh, _ := snap["lastHit"].(M)
	if lh == nil || lh["prefix"] != "198.51.100.0/24" || lh["active"] != true || lh["process"] != "rtc-client" {
		t.Fatalf("unexpected lastHit: %#v", lh)
	}
	hits, _ := snap["hits"].(M)
	if hits["198.51.100.0/24"] == nil {
		t.Fatalf("expected prefix in hits map: %#v", hits)
	}
}

func TestStartActiveSessionPolicy(t *testing.T) {
	d := desk{system: M{
		"targets": []any{"rtc-client"},
		"config":  M{"auto_apply_mode": "immediate"},
	}}
	allow, err := d.checkStart(false)
	if err != nil || !allow {
		t.Fatalf("expected immediate mode to allow active start without confirm, got allow=%v err=%v", allow, err)
	}
	d.system["config"] = M{"auto_apply_mode": "after_session"}
	allow, err = d.checkStart(false)
	var ce confirmErr
	if !errors.As(err, &ce) || allow {
		t.Fatalf("expected after_session mode to ask confirmErr, got allow=%v err=%v", allow, err)
	}
	allow, err = d.checkStart(true)
	if err != nil || !allow {
		t.Fatalf("expected confirmed after_session start to succeed, got allow=%v err=%v", allow, err)
	}
	d.system["conflict"] = true
	d.system["conflictName"] = "OtherVPN"
	if _, err := d.checkStart(true); err == nil || errors.As(err, &ce) {
		t.Fatalf("expected hard error on TUN conflict, got %v", err)
	}
}
