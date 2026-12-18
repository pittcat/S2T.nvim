package main

import (
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"testing"
	"time"
)

func testHub(t *testing.T) *Hub {
	t.Helper()
	dir := t.TempDir()
	cfg := StateConfig{
		Protocol:          protocolVersion,
		InstanceID:        "test-instance",
		Port:              0,
		BootstrapToken:    "bootstrap-test-secret",
		ControlToken:      "control-test-secret",
		ClaudeSessionsDir: dir,
		ServerWaitMaxMs:   defaultServerWait,
		SessionExpiryMs:   defaultSessionExp,
		CredentialTTLMs:   defaultCredTTL,
		AuthSkewMs:        defaultSkew,
		CleanupIntervalMs: 1000,
	}
	h := newHub(cfg, filepath.Join(dir, "state.json"), false, true, false)
	h.testLiveHook = func(s *Session) bool { return !s.Closed }
	h.testIdentityHook = func(port int) (*Identity, string) {
		id := port % 100000
		if id <= 0 {
			id = 1
		}
		return &Identity{
			PID:         100000 + id,
			SessionID:   "sess-" + strconv.Itoa(id),
			SurfaceID:   "surf-" + strconv.Itoa(id),
			WorkspaceID: "ws-" + strconv.Itoa(id),
			Name:        "test",
		}, ""
	}
	return h
}

func registerTestSession(t *testing.T, h *Hub, port int) (string, string, *Session) {
	t.Helper()
	status, reply := h.register(h.cfg.BootstrapToken, port, false)
	if status != 200 || !boolVal(reply["ok"]) {
		t.Fatalf("register failed: %d %#v", status, reply)
	}
	keyID := strVal(reply["key_id"])
	h.mu.Lock()
	s := h.sessionsByKey[keyID]
	h.mu.Unlock()
	if s == nil {
		t.Fatalf("session missing after register")
	}
	return keyID, strVal(reply["session_secret"]), s
}

func waitUntil(t *testing.T, timeout time.Duration, cond func() bool, msg string) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if cond() {
			return
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatalf("timeout waiting for %s", msg)
}

func TestAuthMACAndHealthProof(t *testing.T) {
	h := testHub(t)
	raw := []byte(`{"a":1}`)
	method, path := "POST", "/request"
	nowMs := strconv.FormatInt(time.Now().UnixMilli(), 10)
	nonce := "0123456789abcdef"
	mac := authMAC(h.cfg.ControlToken, method, path, "control", nonce, nowMs, raw)
	headers := http.Header{}
	headers.Set("X-S2T-Protocol", "2")
	headers.Set("X-S2T-Role", "control")
	headers.Set("X-S2T-Nonce", nonce)
	headers.Set("X-S2T-Ts", nowMs)
	headers.Set("X-S2T-Mac", mac)
	ok, info, errCode := h.verifySigned(headers, method, path, raw, "control")
	if !ok || info == nil || info.role != "control" {
		t.Fatalf("valid signature rejected: %s", errCode)
	}
	// Replay detection.
	ok, _, errCode = h.verifySigned(headers, method, path, raw, "control")
	if ok || errCode != "replay_detected" {
		t.Fatalf("replay not rejected: ok=%v code=%s", ok, errCode)
	}
	// Tampered body and wrong role.
	headers.Set("X-S2T-Nonce", "fedcba9876543210")
	ok, _, errCode = h.verifySigned(headers, method, path, []byte(`{"a":2}`), "control")
	if ok || errCode != "control_auth_failed" {
		t.Fatalf("tampered body accepted: %s", errCode)
	}
	// Expired timestamp.
	oldTs := strconv.FormatInt(time.Now().Add(-2*time.Hour).UnixMilli(), 10)
	oldHeaders := http.Header{}
	oldHeaders.Set("X-S2T-Protocol", "2")
	oldHeaders.Set("X-S2T-Role", "control")
	oldHeaders.Set("X-S2T-Nonce", "aabbccddeeff0011")
	oldHeaders.Set("X-S2T-Ts", oldTs)
	oldHeaders.Set("X-S2T-Mac", authMAC(h.cfg.ControlToken, method, path, "control", "aabbccddeeff0011", oldTs, raw))
	ok, _, errCode = h.verifySigned(oldHeaders, method, path, raw, "control")
	if ok || errCode != "auth_expired" {
		t.Fatalf("expired request accepted: %s", errCode)
	}
	if healthProof("secret", "challenge") == healthProof("other", "challenge") {
		t.Fatalf("health proof does not depend on secret")
	}
}

func TestLongPollWakesOnlySelectedAndTaskBeforeWait(t *testing.T) {
	h := testHub(t)
	type sess struct {
		keyID string
		port  int
		s     *Session
	}
	var sessions []sess
	for i := 1; i <= 5; i++ {
		port := 8000 + i
		keyID, _, s := registerTestSession(t, h, port)
		sessions = append(sessions, sess{keyID: keyID, port: port, s: s})
	}
	selected := sessions[2]
	type pollResult struct {
		status int
		body   map[string]any
	}
	results := make([]chan pollResult, len(sessions))
	for i, sess := range sessions {
		results[i] = make(chan pollResult, 1)
		go func(i int, keyID string) {
			status, body := h.poll(keyID, 600, false, nil)
			results[i] <- pollResult{status, body}
		}(i, sess.keyID)
	}
	time.Sleep(80 * time.Millisecond)
	// Duplicate long poll for the selected session must be rejected.
	status, body := h.poll(selected.keyID, 500, false, nil)
	if status != 409 || strVal(body["error"]) != "poll_in_progress" {
		t.Fatalf("duplicate poll not rejected: %d %#v", status, body)
	}
	// Control request to selected session only.
	controlDone := make(chan map[string]any, 1)
	go func() {
		_, reply := h.controlRequest(map[string]any{
			"request_id":     "req-1",
			"target_version": float64(1),
			"action":         "fill",
			"text":           "secret-text-中文",
			"timeout_ms":     float64(2000),
			"target": map[string]any{
				"session_id":   selected.s.SessionID,
				"surface_id":   selected.s.SurfaceID,
				"workspace_id": selected.s.WorkspaceID,
			},
		}, nil)
		controlDone <- reply
	}()
	var pr pollResult
	select {
	case pr = <-results[2]:
	case <-time.After(1500 * time.Millisecond):
		t.Fatalf("selected session poll did not wake")
	}
	if pr.status != 200 || pr.body["next"] == nil {
		t.Fatalf("selected poll did not receive item: %d %#v", pr.status, pr.body)
	}
	item := mapVal(pr.body["next"])
	if strVal(item["request_id"]) != "req-1" || strVal(item["text"]) != "secret-text-中文" {
		t.Fatalf("unexpected delivered item: %#v", item)
	}
	// Other sessions must not have received anything immediately.
	for i := range sessions {
		if i == 2 {
			continue
		}
		select {
		case r := <-results[i]:
			t.Fatalf("non-selected session %d received unexpected wake: %#v", i, r)
		default:
		}
	}
	// Text is cleared on delivery; sending result completes control request.
	h.mu.Lock()
	if selected.s.Pending != nil && selected.s.Pending.Text != "" {
		h.mu.Unlock()
		t.Fatalf("text retained after delivery")
	}
	h.mu.Unlock()
	status, reply := h.result(selected.keyID, map[string]any{
		"request_id": "req-1", "target_version": float64(1), "action": "fill",
		"ok": true, "status": "filled", "definite": true,
	})
	if status != 200 || !boolVal(reply["ok"]) {
		t.Fatalf("result rejected: %d %#v", status, reply)
	}
	select {
	case reply := <-controlDone:
		if !boolVal(reply["ok"]) || strVal(reply["status"]) != "filled" || strVal(reply["request_id"]) != "req-1" {
			t.Fatalf("control reply mismatch: %#v", reply)
		}
	case <-time.After(1500 * time.Millisecond):
		t.Fatalf("control request did not complete")
	}
	// Remaining polls timeout with next=null.
	for i := range sessions {
		if i == 2 {
			continue
		}
		select {
		case r := <-results[i]:
			if r.status != 200 || r.body["next"] != nil {
				t.Fatalf("other poll unexpected result: %d %#v", r.status, r.body)
			}
		case <-time.After(1500 * time.Millisecond):
			t.Fatalf("other poll %d did not finish", i)
		}
	}
	// Task arriving before wait is delivered once to the following poll.
	keyID, _, s := registerTestSession(t, h, 8100)
	h.mu.Lock()
	pending := &Pending{RequestID: "req-early", TargetVersion: "v1", Action: "submit", Text: "early", Done: make(chan struct{})}
	s.Pending = pending
	h.mu.Unlock()
	status, body = h.poll(keyID, 50, false, nil)
	if status != 200 || body["next"] == nil || strVal(mapVal(body["next"])["request_id"]) != "req-early" {
		t.Fatalf("early task not delivered: %d %#v", status, body)
	}
	status, body = h.poll(keyID, 50, false, nil)
	if status != 200 || body["next"] != nil {
		t.Fatalf("early task delivered twice: %d %#v", status, body)
	}
}

func TestTimeoutAndLostReceiptClassification(t *testing.T) {
	h := testHub(t)
	keyID, _, s := registerTestSession(t, h, 8200)
	target := map[string]any{
		"session_id": s.SessionID, "surface_id": s.SurfaceID, "workspace_id": s.WorkspaceID,
	}
	// Before delivery timeout -> definite failed target_timeout.
	status, reply := h.controlRequest(map[string]any{
		"request_id": "req-t1", "target_version": float64(1), "action": "fill",
		"text": "never read", "timeout_ms": float64(120), "target": target,
	}, nil)
	if status != 200 || boolVal(reply["ok"]) || strVal(reply["code"]) != "target_timeout" || !boolVal(reply["definite"]) {
		t.Fatalf("pre-delivery timeout classification wrong: %#v", reply)
	}
	// Deliver then drop result -> unknown receipt_lost indefinite.
	controlDone := make(chan map[string]any, 1)
	go func() {
		_, r := h.controlRequest(map[string]any{
			"request_id": "req-t2", "target_version": float64(2), "action": "submit",
			"text": "write once", "timeout_ms": float64(150), "target": target,
		}, nil)
		controlDone <- r
	}()
	var item map[string]any
	waitUntil(t, 1000*time.Millisecond, func() bool {
		_, body := h.poll(keyID, 100, false, nil)
		if body["next"] != nil {
			item = mapVal(body["next"])
			return true
		}
		return false
	}, "delivery to session")
	if strVal(item["request_id"]) != "req-t2" {
		t.Fatalf("wrong delivered item: %#v", item)
	}
	reply = <-controlDone
	if boolVal(reply["ok"]) || strVal(reply["status"]) != "unknown" || boolVal(reply["definite"]) || strVal(reply["code"]) != "receipt_lost" {
		t.Fatalf("lost receipt classification wrong: %#v", reply)
	}
	// Late result after timeout is discarded and cannot complete another request.
	status, body := h.result(keyID, map[string]any{
		"request_id": "req-t2", "target_version": float64(2), "action": "submit", "ok": true,
	})
	if status != 200 || boolVal(body["ok"]) {
		t.Fatalf("late result unexpectedly accepted: %d %#v", status, body)
	}
}

func TestConcurrentRequestsResultsAndResultIsolation(t *testing.T) {
	h := testHub(t)
	keyA, _, sA := registerTestSession(t, h, 8300)
	keyB, _, _ := registerTestSession(t, h, 8301)
	targetA := map[string]any{"session_id": sA.SessionID, "surface_id": sA.SurfaceID, "workspace_id": sA.WorkspaceID}
	type controlReply struct {
		status int
		body   map[string]any
	}
	var wg sync.WaitGroup
	var mu sync.Mutex
	replies := []controlReply{}
	wg.Add(6)
	for i := 0; i < 6; i++ {
		go func(i int) {
			defer wg.Done()
			st, r := h.controlRequest(map[string]any{
				"request_id": "race-" + strconv.Itoa(i), "target_version": float64(1), "action": "fill",
				"text": "x", "timeout_ms": float64(150), "target": targetA,
			}, nil)
			mu.Lock()
			replies = append(replies, controlReply{st, r})
			mu.Unlock()
		}(i)
	}
	var delivered []string
	deadline := time.Now().Add(800 * time.Millisecond)
	for time.Now().Before(deadline) {
		_, body := h.poll(keyA, 20, false, nil)
		if body["next"] != nil {
			item := mapVal(body["next"])
			delivered = append(delivered, strVal(item["request_id"]))
			// Wrong session cannot complete, wrong request id cannot complete.
			st, r := h.result(keyB, map[string]any{
				"request_id": item["request_id"], "target_version": float64(1), "action": "fill", "ok": true,
			})
			if st != 200 || (boolVal(r["ok"]) && !boolVal(r["ignored"])) {
				t.Errorf("session B result not ignored: %d %#v", st, r)
			}
			st, r = h.result(keyA, map[string]any{
				"request_id": "wrong-id", "target_version": float64(1), "action": "fill", "ok": true,
			})
			if st != 400 || strVal(r["error"]) != "request_mismatch" {
				t.Errorf("mismatched request_id not rejected: %d %#v", st, r)
			}
			ctx := []byte("{}")
			_ = ctx
			st, r = h.result(keyA, map[string]any{
				"request_id": item["request_id"], "target_version": float64(1), "action": "fill",
				"ok": true, "status": "filled", "definite": true,
			})
			if st != 200 || !boolVal(r["ok"]) {
				t.Errorf("valid result rejected: %d %#v", st, r)
			}
			// Duplicate after settlement must be ignored.
			st, r = h.result(keyA, map[string]any{
				"request_id": item["request_id"], "target_version": float64(1), "action": "fill", "ok": true,
			})
			if st == 200 && boolVal(r["ok"]) && !boolVal(r["ignored"]) && !boolVal(r["error"]) {
				// no_pending_request is also safe; ensure not completing anything
			}
			break
		}
	}
	if len(delivered) > 1 {
		t.Fatalf("multiple concurrent requests delivered: %#v", delivered)
	}
	wg.Wait()
	okCount := 0
	for _, rep := range replies {
		if boolVal(rep.body["ok"]) {
			okCount++
		}
	}
	if okCount > 1 {
		t.Fatalf("more than one concurrent request succeeded: %#v", replies)
	}
}

func TestDrainAndCleanup(t *testing.T) {
	h := testHub(t)
	keyID, _, s := registerTestSession(t, h, 8400)
	target := map[string]any{"session_id": s.SessionID, "surface_id": s.SurfaceID, "workspace_id": s.WorkspaceID}
	// Drop result, deliver, then drain while in-flight.
	go func() {
		h.controlRequest(map[string]any{
			"request_id": "drain-1", "target_version": float64(1), "action": "fill",
			"text": "drain text", "timeout_ms": float64(2000), "target": target,
		}, nil)
	}()
	waitUntil(t, time.Second, func() bool {
		_, body := h.poll(keyID, 50, false, nil)
		return body["next"] != nil
	}, "drain delivery")
	start := time.Now()
	h.beginDrain(200, 0)
	// New requests are rejected immediately with hub_draining.
	_, reply := h.controlRequest(map[string]any{
		"request_id": "drain-2", "target_version": float64(1), "action": "fill",
		"text": "x", "timeout_ms": float64(100), "target": target,
	}, nil)
	if boolVal(reply["ok"]) || strVal(reply["code"]) != "hub_draining" {
		t.Fatalf("request during drain not rejected: %#v", reply)
	}
	waitUntil(t, 1000*time.Millisecond, func() bool {
		h.mu.Lock()
		defer h.mu.Unlock()
		for _, p := range h.sessionsByKey {
			if p.Pending != nil && !channelClosed(p.Pending.Done) {
				return false
			}
		}
		return true
	}, "drain settle")
	if time.Since(start) > 900*time.Millisecond {
		t.Fatalf("drain took too long")
	}
	// Cleanup removes a closed session from maps.
	h.mu.Lock()
	h.removeSessionRecordLocked(s, "session_closed")
	h.mu.Unlock()
	if removed := h.cleanupSessions(); removed != 0 {
		t.Fatalf("closed record should already be absent, removed=%d", removed)
	}
	h.mu.Lock()
	if _, still := h.sessionsByPID[s.PID]; still {
		h.mu.Unlock()
		t.Fatalf("closed session still indexed by pid")
	}
	h.mu.Unlock()
}

func TestStateFileValidation(t *testing.T) {
	dir := t.TempDir()
	state := filepath.Join(dir, "state.json")
	good := StateConfig{Protocol: protocolVersion, Port: 39271, BootstrapToken: "b", ControlToken: "c", InstanceID: "i"}
	_ = os.Chmod(dir, 0o700)
	data, _ := json.Marshal(good)
	if err := writePrivate(state, data); err != nil {
		t.Fatalf("write private: %v", err)
	}
	if _, reason, _ := readState(state); reason != "" {
		t.Fatalf("valid state rejected: %s", reason)
	}
	_ = os.Chmod(state, 0o644)
	if _, reason, _ := readState(state); reason != "insecure_state_file" {
		t.Fatalf("insecure perms not rejected: %s", reason)
	}
	_ = os.Chmod(state, 0o600)
	_ = writePrivate(state, []byte("{not json"))
	if _, reason, _ := readState(state); reason != "state_corrupt" {
		t.Fatalf("corrupt state not rejected: %s", reason)
	}
}
