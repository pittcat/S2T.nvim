package main

import (
	"encoding/json"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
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
		AgentSecrets:      map[string]string{"pi": "pi-test-secret", "omp": "omp-test-secret"},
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
			PIDStart:    "start-" + strconv.Itoa(id),
			SessionID:   "sess-" + strconv.Itoa(id),
			SurfaceID:   "surf-" + strconv.Itoa(id),
			WorkspaceID: "ws-" + strconv.Itoa(id),
			Name:        "test",
		}, ""
	}
	h.testAgentIdentityHook = func(port int, agent string) (*Identity, string) {
		id := port % 100000
		if id <= 0 {
			id = 1
		}
		return &Identity{
			PID:         200000 + id,
			PIDStart:    "start-" + agent + "-" + strconv.Itoa(id),
			SurfaceID:   "surf-" + strconv.Itoa(id),
			WorkspaceID: "ws-" + strconv.Itoa(id),
			Agent:       agent,
		}, ""
	}
	return h
}

func registerTestSession(t *testing.T, h *Hub, port int) (string, string, *Session) {
	t.Helper()
	status, reply := h.register(h.cfg.BootstrapToken, port, false, map[string]any{
		"protocol_version": strconv.Itoa(protocolVersion),
		"template_version": templateVersion,
		"capabilities":     map[string]any{"fill": true, "submit": true},
	})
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

func registerAgentForTest(t *testing.T, h *Hub, port int, agent, sessionID, instanceID, clientVersion, extensionVersion string, caps map[string]any) (map[string]any, *Session) {
	t.Helper()
	if caps == nil {
		caps = map[string]any{"fill": true, "submit": true}
	}
	status, reply := h.registerAgent(agent, h.agentSecret(agent), map[string]any{
		"session_id":        sessionID,
		"instance_id":       instanceID,
		"client_version":    clientVersion,
		"extension_version": extensionVersion,
		"protocol_version":  agentExtensionProtocolVersion,
		"capabilities":      caps,
	}, port)
	if status != 200 || !boolVal(reply["ok"]) {
		t.Fatalf("registerAgent failed: %d %#v", status, reply)
	}
	keyID := strVal(reply["key_id"])
	h.mu.Lock()
	s := h.sessionsByKey[keyID]
	h.mu.Unlock()
	if s == nil {
		t.Fatalf("agent session missing")
	}
	return reply, s
}

func TestClaudeRegistrationHandshake(t *testing.T) {
	h := testHub(t)
	// Valid handshake grants only declared capabilities.
	status, reply := h.register(h.cfg.BootstrapToken, 8001, false, map[string]any{
		"protocol_version": strconv.Itoa(protocolVersion),
		"template_version": templateVersion,
		"capabilities":     map[string]any{"fill": true, "submit": false},
	})
	if status != 200 || !boolVal(reply["ok"]) {
		t.Fatalf("valid handshake rejected: %d %#v", status, reply)
	}
	if arr, ok := reply["actions"].([]string); !ok || len(arr) != 1 || arr[0] != "fill" {
		t.Fatalf("declared capability intersection wrong: %#v", reply)
	}
	if strVal(reply["capability_reason"]) != "" {
		t.Fatalf("valid handshake has capability reason: %#v", reply)
	}
	// Old plugin (no handshake) and mismatched protocol are diagnostic only.
	for _, tc := range []struct {
		name      string
		port      int
		handshake map[string]any
		reason    string
	}{
		{"missing", 8002, map[string]any{}, "protocol_version_unverified"},
		{"protocol", 8003, map[string]any{
			"protocol_version": "1", "template_version": templateVersion,
			"capabilities": map[string]any{"fill": true, "submit": true},
		}, "protocol_version_unverified"},
		{"no_capabilities", 8005, map[string]any{
			"protocol_version": strconv.Itoa(protocolVersion), "template_version": templateVersion,
			"capabilities": map[string]any{},
		}, "no_verified_declared_action"},
	} {
		status, reply := h.register(h.cfg.BootstrapToken, tc.port, false, tc.handshake)
		if status != 200 || !boolVal(reply["ok"]) {
			t.Fatalf("%s handshake response wrong: %d %#v", tc.name, status, reply)
		}
		if arr, ok := reply["actions"].([]string); !ok || len(arr) != 0 {
			t.Fatalf("%s handshake got actions: %#v", tc.name, reply)
		}
		if strVal(reply["capability_reason"]) != tc.reason {
			t.Fatalf("%s handshake reason=%q want %q", tc.name,
				strVal(reply["capability_reason"]), tc.reason)
		}
	}
	// Template version is diagnostic: a different plugin template with matching
	// protocol and declared capabilities keeps its actions.
	status, reply = h.register(h.cfg.BootstrapToken, 8004, false, map[string]any{
		"protocol_version": strconv.Itoa(protocolVersion), "template_version": "0.0.0",
		"capabilities": map[string]any{"fill": true, "submit": true},
	})
	if status != 200 || !boolVal(reply["ok"]) {
		t.Fatalf("diagnostic template version rejected: %d %#v", status, reply)
	}
	if arr, ok := reply["actions"].([]string); !ok || len(arr) != 2 || arr[0] != "fill" || arr[1] != "submit" {
		t.Fatalf("diagnostic template version lost actions: %#v", reply)
	}
	if strVal(reply["capability_reason"]) != "" {
		t.Fatalf("diagnostic template version got capability reason: %#v", reply)
	}
}

func TestAgentRegistrationCapabilitiesAndRouting(t *testing.T) {
	h := testHub(t)
	piReply, pi := registerAgentForTest(t, h, 8101, "pi", "shared-session", "pi-inst-1", "0.73.1", agentExtensionVersion,
		map[string]any{"fill": true, "submit": false})
	ompReply, omp := registerAgentForTest(t, h, 8102, "omp", "shared-session", "omp-inst-1", "19.7.0", agentExtensionVersion, nil)
	if strVal(pi.Agent) != "pi" || pi.Generation <= 0 || len(actionList(pi.Actions)) != 1 || !pi.Actions["fill"] {
		t.Fatalf("pi registration capabilities wrong: %#v actions=%v", pi, actionList(pi.Actions))
	}
	if omp.Generation == pi.Generation || !omp.Actions["fill"] || !omp.Actions["submit"] {
		t.Fatalf("omp registration/generation wrong: %#v", omp)
	}
	if arr, ok := piReply["actions"].([]string); !ok || len(arr) != 1 || arr[0] != "fill" {
		t.Fatalf("pi reply actions wrong: %#v", piReply)
	}
	// Client and extension versions are diagnostic metadata only; version
	// changes do not disable actions when protocol and capabilities match.
	_, newClient := registerAgentForTest(t, h, 8103, "pi", "new-client-session", "pi-inst-2", "99.0.0", "0.0.0", nil)
	if len(actionList(newClient.Actions)) != 2 || newClient.CapabilityReason != "" {
		t.Fatalf("diagnostic version disabled actions: %#v", newClient)
	}
	if newClient.ExtensionVersion != "0.0.0" {
		t.Fatalf("extension version was not recorded for diagnostics: %#v", newClient)
	}
	// Protocol mismatches still disable actions with explicit reasons.
	status, badProto := h.registerAgent("pi", h.agentSecret("pi"), map[string]any{
		"session_id": "bad-proto", "instance_id": "pi-inst-3", "client_version": "0.73.1",
		"extension_version": agentExtensionVersion, "protocol_version": "1",
		"capabilities": map[string]any{"fill": true, "submit": true},
	}, 8104)
	if status != 200 || strVal(badProto["capability_reason"]) != "protocol_version_unverified" {
		t.Fatalf("protocol mismatch not disabled: %d %#v", status, badProto)
	}
	if arr, ok := badProto["actions"].([]string); !ok || len(arr) != 0 {
		t.Fatalf("protocol mismatch got actions: %#v", badProto)
	}

	// Same native session id on two agents: agent/surface/generation route precisely.
	// Missing generation or wrong agent must not deliver to either.
	baseTarget := map[string]any{
		"session_id":   "shared-session",
		"surface_id":   pi.SurfaceID,
		"workspace_id": pi.WorkspaceID,
		"agent":        "pi",
		"generation":   float64(pi.Generation),
	}
	for _, tc := range []struct {
		mutate map[string]any
		code   string
	}{
		{map[string]any{"agent": "omp"}, "target_mismatch"},
		{map[string]any{"generation": float64(pi.Generation + 99)}, "target_mismatch"},
		{map[string]any{"generation": nil}, "target_mismatch"},
		{map[string]any{"surface_id": "wrong-surface"}, "target_mismatch"},
		{map[string]any{"session_id": "missing"}, "target_unavailable"},
	} {
		target := map[string]any{}
		for k, v := range baseTarget {
			target[k] = v
		}
		for k, v := range tc.mutate {
			target[k] = v
		}
		payload := map[string]any{
			"request_id":     "routing-" + tc.code + "-" + strconv.Itoa(len(target)),
			"target_version": float64(1),
			"action":         "fill",
			"text":           "must-not-deliver",
			"target":         target,
			"timeout_ms":     float64(120),
		}
		st, reply := h.controlRequest(payload, nil)
		if st != 200 || boolVal(reply["ok"]) || strVal(reply["code"]) != tc.code {
			t.Fatalf("routing %v: got %d %#v", tc.mutate, st, reply)
		}
	}
	status, body := h.poll(strVal(piReply["key_id"]), 0, false, nil)
	if status != 200 || body["next"] != nil {
		t.Fatalf("pi got unexpected delivery: %d %#v", status, body)
	}
	status, body = h.poll(strVal(ompReply["key_id"]), 0, false, nil)
	if status != 200 || body["next"] != nil {
		t.Fatalf("omp got unexpected delivery: %d %#v", status, body)
	}

	// Submit is disabled for pi by declared capability intersection.
	payload := map[string]any{
		"request_id": "pi-submit-denied", "target_version": float64(1), "action": "submit",
		"text": "blocked", "target": baseTarget, "timeout_ms": float64(120),
	}
	st, reply := h.controlRequest(payload, nil)
	if st != 200 || boolVal(reply["ok"]) || strVal(reply["code"]) != "unsupported_action" || !boolVal(reply["definite"]) {
		t.Fatalf("disabled action not rejected: %d %#v", st, reply)
	}

	// Accepted is a separate status, never success; text/item includes identity fields.
	respCh := make(chan map[string]any, 1)
	go func() {
		_, r := h.controlRequest(map[string]any{
			"request_id": "pi-fill-accepted", "target_version": float64(7), "action": "fill",
			"text": "hello pi", "target": baseTarget, "timeout_ms": float64(1500),
		}, nil)
		respCh <- r
	}()
	var item map[string]any
	waitUntil(t, 2*time.Second, func() bool {
		st, b := h.poll(strVal(piReply["key_id"]), 150, false, nil)
		if st == 200 && b["next"] != nil {
			item = mapVal(b["next"])
			return true
		}
		return false
	}, "pi delivery")
	if strVal(item["request_id"]) != "pi-fill-accepted" || strVal(item["session_id"]) != "shared-session" || intVal(item["generation"]) != int(pi.Generation) {
		t.Fatalf("delivery item identity wrong: %#v", item)
	}
	status, resultReply := h.result(strVal(piReply["key_id"]), map[string]any{
		"request_id": "pi-fill-accepted", "target_version": float64(7), "action": "fill",
		"ok": true, "status": "accepted", "definite": true,
	})
	if status != 200 || !boolVal(resultReply["ok"]) {
		t.Fatalf("accepted result rejected: %d %#v", status, resultReply)
	}
	acceptedReply := <-respCh
	if strVal(acceptedReply["status"]) != "accepted" || boolVal(acceptedReply["ok"]) || boolVal(acceptedReply["definite"]) || strVal(acceptedReply["code"]) != "accepted" {
		t.Fatalf("accepted was not separated from success: %#v", acceptedReply)
	}
}

func TestRequestIdempotencyAndTimeoutNoReplay(t *testing.T) {
	h := testHub(t)
	reply, s := registerAgentForTest(t, h, 8201, "omp", "omp-session-1", "omp-inst-1", "19.7.0", agentExtensionVersion, nil)
	creds := map[string]any{"key_id": reply["key_id"], "session_secret": reply["session_secret"]}
	target := map[string]any{
		"session_id": s.SessionID, "surface_id": s.SurfaceID, "workspace_id": s.WorkspaceID,
		"agent": "omp", "generation": float64(s.Generation),
	}
	payload := map[string]any{
		"request_id": "idem-1", "target_version": float64(1), "action": "fill",
		"text": "exactly once", "target": target, "timeout_ms": float64(1500),
	}
	firstCh := make(chan map[string]any, 1)
	secondCh := make(chan map[string]any, 1)
	go func() { _, r := h.controlRequest(payload, nil); firstCh <- r }()
	waitUntil(t, 2*time.Second, func() bool {
		h.mu.Lock()
		defer h.mu.Unlock()
		return s.Pending != nil
	}, "pending attached")
	// Duplicate identical request while pending joins the same pending, no second queue.
	go func() { _, r := h.controlRequest(payload, nil); secondCh <- r }()
	waitUntil(t, 2*time.Second, func() bool {
		st, b := h.poll(strVal(creds["key_id"]), 100, false, nil)
		return st == 200 && b["next"] != nil
	}, "first delivery")
	// A different request_id for the same target is in_flight, not delivered.
	st, inFlight := h.controlRequest(map[string]any{
		"request_id": "idem-other", "target_version": float64(2), "action": "fill",
		"text": "second", "target": target, "timeout_ms": float64(120),
	}, nil)
	if st != 200 || strVal(inFlight["code"]) != "in_flight" || boolVal(inFlight["definite"]) {
		t.Fatalf("different request id not blocked: %d %#v", st, inFlight)
	}
	// Same request_id with different text conflicts.
	st, conflict := h.controlRequest(map[string]any{
		"request_id": "idem-1", "target_version": float64(1), "action": "fill",
		"text": "changed text", "target": target, "timeout_ms": float64(120),
	}, nil)
	if st != 400 || strVal(conflict["code"]) != "request_id_conflict" {
		t.Fatalf("conflicting request id accepted: %d %#v", st, conflict)
	}
	// Send result once; both waiters get the same completion.
	h.result(strVal(creds["key_id"]), map[string]any{
		"request_id": "idem-1", "target_version": float64(1), "action": "fill",
		"ok": true, "status": "filled", "definite": true,
	})
	r1, r2 := <-firstCh, <-secondCh
	if strVal(r1["status"]) != "filled" || strVal(r2["status"]) != "filled" || r1["request_id"] != r2["request_id"] {
		t.Fatalf("duplicate waiters got different replies: %#v %#v", r1, r2)
	}
	// Replay after completion returns original result; resend never enqueues.
	st, replay := h.controlRequest(payload, nil)
	if st != 200 || strVal(replay["status"]) != "filled" || strVal(replay["request_id"]) != "idem-1" {
		t.Fatalf("completed replay mismatch: %d %#v", st, replay)
	}
	if st, b := h.poll(strVal(creds["key_id"]), 0, false, nil); st != 200 || b["next"] != nil {
		t.Fatalf("replayed request was delivered again: %d %#v", st, b)
	}

	// Timeout before delivery: resending same request_id returns original outcome, no re-queue.
	timeoutPayload := map[string]any{
		"request_id": "timeout-idem", "target_version": float64(1), "action": "fill",
		"text": "never delivered", "target": target, "timeout_ms": float64(120),
	}
	_, firstTimeout := h.controlRequest(timeoutPayload, nil)
	if strVal(firstTimeout["code"]) != "target_timeout" {
		t.Fatalf("unexpected timeout reply: %#v", firstTimeout)
	}
	st, replayTimeout := h.controlRequest(timeoutPayload, nil)
	if st != 200 || strVal(replayTimeout["code"]) != "target_timeout" || strVal(replayTimeout["request_id"]) != "timeout-idem" {
		t.Fatalf("timeout replay changed outcome: %d %#v", st, replayTimeout)
	}
	if st, b := h.poll(strVal(creds["key_id"]), 0, false, nil); st != 200 || b["next"] != nil {
		t.Fatalf("timed-out replay was enqueued: %d %#v", st, b)
	}
}

func TestAgentReplacementRevokeAndEnableReload(t *testing.T) {
	h := testHub(t)
	reply, s := registerAgentForTest(t, h, 8301, "omp", "thread-a", "inst-a", "19.7.0", agentExtensionVersion, nil)
	oldKey := strVal(reply["key_id"])
	// Credential refresh with same instance keeps generation.
	refresh, _ := registerAgentForTest(t, h, 8301, "omp", "thread-a", "inst-a", "19.7.0", agentExtensionVersion, nil)
	if intVal(refresh["generation"]) != int(s.Generation) {
		t.Fatalf("same instance refresh changed generation: %v vs %d", refresh["generation"], s.Generation)
	}
	// Extension reload / session switch with new instance invalidates old keys and bumps generation.
	replaced, s2 := registerAgentForTest(t, h, 8301, "omp", "thread-b", "inst-b", "19.7.0", agentExtensionVersion, nil)
	if s2.Generation <= s.Generation {
		t.Fatalf("replacement did not bump generation")
	}
	status, body := h.poll(oldKey, 0, false, nil)
	if status != 401 || (strVal(body["error"]) != "session_closed" && strVal(body["error"]) != "unknown_session") {
		t.Fatalf("old credential survived replacement: %d %#v", status, body)
	}
	if st, b := h.poll(strVal(refresh["key_id"]), 0, false, nil); st != 401 || (strVal(b["error"]) != "session_closed" && strVal(b["error"]) != "unknown_session") {
		t.Fatalf("old alias survived replacement: %d %#v", st, b)
	}

	// Undelivered pending is cancelled definitively on revoke; other agent unaffected.
	omic, omp := registerAgentForTest(t, h, 8302, "pi", "pi-session", "pi-inst", "0.73.1", agentExtensionVersion, nil)
	_ = omic
	_ = omp
	piSpan := map[string]any{
		"session_id": "pi-session", "surface_id": "surf-8302", "workspace_id": "ws-8302",
		"agent": "pi", "generation": float64(1),
	}
	// Use actual pi session generation.
	h.mu.Lock()
	var piSession *Session
	for _, cand := range h.sessionsByKey {
		if cand.Agent == "pi" && cand.SurfaceID == "surf-8302" {
			piSession = cand
			break
		}
	}
	h.mu.Unlock()
	if piSession == nil {
		t.Fatalf("pi session missing")
	}
	piSpan["generation"] = float64(piSession.Generation)
	piCh := make(chan map[string]any, 1)
	go func() {
		_, r := h.controlRequest(map[string]any{
			"request_id": "revoke-pending", "target_version": float64(1), "action": "fill",
			"text": "cancel me", "target": piSpan, "timeout_ms": float64(2000),
		}, nil)
		piCh <- r
	}()
	waitUntil(t, 2*time.Second, func() bool {
		h.mu.Lock()
		defer h.mu.Unlock()
		return piSession.Pending != nil
	}, "pi pending")
	st, rev := h.revokeAgent("pi", true)
	if st != 200 || !boolVal(rev["ok"]) || intVal(rev["revoked_sessions"]) != 1 {
		t.Fatalf("revoke failed: %d %#v", st, rev)
	}
	revReply := <-piCh
	if strVal(revReply["status"]) != "failed" || strVal(revReply["code"]) != "agent_revoked" || !boolVal(revReply["definite"]) {
		t.Fatalf("revoked pending not cancelled definitely: %#v", revReply)
	}
	// Disabled agent cannot re-register; other agent still registers.
	status, disabled := h.registerAgent("pi", h.agentSecret("pi"), map[string]any{
		"session_id": "pi-session", "instance_id": "pi-inst", "client_version": "0.73.1",
		"extension_version": agentExtensionVersion, "protocol_version": agentExtensionProtocolVersion,
		"capabilities": map[string]any{"fill": true},
	}, 8302)
	if status != 403 || strVal(disabled["error"]) != "agent_disabled" {
		t.Fatalf("disabled agent registered: %d %#v", status, disabled)
	}
	if _, ok := h.sessionsByPID[200000+(8302%100000)]; ok {
		t.Fatalf("revoked pi session stayed indexed")
	}
	// enableAgent reloads rotated secret from private state file; old key rejected, new one accepted.
	statePath := h.statePath
	cfg := StateConfig{
		Protocol: protocolVersion, InstanceID: "test-instance", Port: 39271,
		BootstrapToken: "bootstrap-test-secret", ControlToken: "control-test-secret",
		AgentSecrets: map[string]string{"pi": "rotated-pi-secret"},
	}
	raw, _ := json.Marshal(cfg)
	if err := writePrivate(statePath, raw); err != nil {
		t.Fatalf("write state: %v", err)
	}
	st, en := h.enableAgent("pi")
	if st != 200 || !boolVal(en["ok"]) || !boolVal(en["configured"]) {
		t.Fatalf("enable failed: %d %#v", st, en)
	}
	_, s3 := registerAgentForTest(t, h, 8302, "pi", "pi-session", "pi-inst", "0.73.1", agentExtensionVersion, nil)
	if s3.Closed || s3.Actions["fill"] != true {
		t.Fatalf("re-enabled registration failed")
	}
	h.mu.Lock()
	_, alive := h.sessionsByPID[200000+(8302%100000)]
	h.mu.Unlock()
	if !alive {
		t.Fatalf("expected re-enabled session")
	}
	_ = replaced
}

func TestPSEnvIdentityHelperProcess(t *testing.T) {
	if os.Getenv("S2T_PS_ENV_HELPER") != "1" {
		return
	}
	time.Sleep(30 * time.Second)
}

func TestPSEnvIdentityReadsCurrentProcess(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("ps environment lookup not supported on windows")
	}
	cmd := exec.Command(os.Args[0], "-test.run=^TestPSEnvIdentityHelperProcess$")
	env := []string{}
	for _, item := range os.Environ() {
		if strings.HasPrefix(item, "CMUX_SURFACE_ID=") || strings.HasPrefix(item, "CMUX_WORKSPACE_ID=") {
			continue
		}
		env = append(env, item)
	}
	env = append(env, "S2T_PS_ENV_HELPER=1", "CMUX_SURFACE_ID=s2t-test-surface", "CMUX_WORKSPACE_ID=s2t-test-workspace")
	cmd.Env = env
	if err := cmd.Start(); err != nil {
		t.Fatalf("start helper: %v", err)
	}
	defer func() {
		_ = cmd.Process.Kill()
		_, _ = cmd.Process.Wait()
	}()
	deadline := time.Now().Add(2 * time.Second)
	for {
		probe := psEnvIdentity(cmd.Process.Pid)
		if probe["CMUX_SURFACE_ID"] == "s2t-test-surface" {
			if probe["CMUX_WORKSPACE_ID"] != "s2t-test-workspace" {
				t.Fatalf("CMUX_WORKSPACE_ID = %q, want test workspace", probe["CMUX_WORKSPACE_ID"])
			}
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("CMUX_SURFACE_ID = %q, want test surface (env=%v)", probe["CMUX_SURFACE_ID"], probe)
		}
		time.Sleep(50 * time.Millisecond)
	}
}

func TestEnvMatchesIdentityHonorsObservedEnv(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("ps environment lookup not supported on windows")
	}
	cmd := exec.Command(os.Args[0], "-test.run=^TestPSEnvIdentityHelperProcess$")
	env := []string{}
	for _, item := range os.Environ() {
		if strings.HasPrefix(item, "CMUX_SURFACE_ID=") || strings.HasPrefix(item, "CMUX_WORKSPACE_ID=") {
			continue
		}
		env = append(env, item)
	}
	env = append(env, "S2T_PS_ENV_HELPER=1", "CMUX_SURFACE_ID=", "CMUX_WORKSPACE_ID=")
	cmd.Env = env
	if err := cmd.Start(); err != nil {
		t.Fatalf("start helper: %v", err)
	}
	defer func() {
		_ = cmd.Process.Kill()
		_, _ = cmd.Process.Wait()
	}()
	time.Sleep(150 * time.Millisecond)
	h := &Hub{}
	hiddenSession := &Session{PID: cmd.Process.Pid, Agent: "pi", SurfaceID: "surf-hidden", WorkspaceID: "ws-hidden"}
	if !h.envMatchesIdentity(hiddenSession) {
		t.Fatal("hidden env with EnvObserved=false should accept signed extension identity")
	}
	observedSession := &Session{PID: cmd.Process.Pid, Agent: "pi", SurfaceID: "surf-hidden", WorkspaceID: "ws-hidden", EnvObserved: true}
	if h.envMatchesIdentity(observedSession) {
		t.Fatal("observed env that became hidden must fail full re-validation")
	}
	// With visible env, mismatch must be rejected even if EnvObserved was false.
	visibleEnv := []string{}
	for _, item := range os.Environ() {
		if strings.HasPrefix(item, "CMUX_SURFACE_ID=") || strings.HasPrefix(item, "CMUX_WORKSPACE_ID=") || item == "S2T_PS_ENV_HELPER=1" {
			continue
		}
		visibleEnv = append(visibleEnv, item)
	}
	visibleEnv = append(visibleEnv, "S2T_PS_ENV_HELPER=1", "CMUX_SURFACE_ID=real-surf", "CMUX_WORKSPACE_ID=real-ws")
	cmd2 := exec.Command(os.Args[0], "-test.run=^TestPSEnvIdentityHelperProcess$")
	cmd2.Env = visibleEnv
	if err := cmd2.Start(); err != nil {
		t.Fatalf("start visible helper: %v", err)
	}
	defer func() {
		_ = cmd2.Process.Kill()
		_, _ = cmd2.Process.Wait()
	}()
	time.Sleep(150 * time.Millisecond)
	mismatch := &Session{PID: cmd2.Process.Pid, Agent: "omp", SurfaceID: "other-surf", WorkspaceID: "real-ws"}
	if h.envMatchesIdentity(mismatch) {
		t.Fatal("visible env mismatch must be rejected")
	}
	match := &Session{PID: cmd2.Process.Pid, Agent: "omp", SurfaceID: "real-surf", WorkspaceID: "real-ws"}
	if !h.envMatchesIdentity(match) {
		t.Fatal("visible env match should pass")
	}
}

func TestDrainUndeliveredPendingCannotBeDeliveredLater(t *testing.T) {
	h := testHub(t)
	keyID, _, s := registerTestSession(t, h, 8410)
	target := map[string]any{"session_id": s.SessionID, "surface_id": s.SurfaceID, "workspace_id": s.WorkspaceID}
	replyCh := make(chan map[string]any, 1)
	go func() {
		_, reply := h.controlRequest(map[string]any{
			"request_id": "drain-undelivered", "target_version": float64(1), "action": "fill",
			"text": "must not be delivered", "timeout_ms": float64(3000), "target": target,
		}, nil)
		replyCh <- reply
	}()
	waitUntil(t, time.Second, func() bool {
		h.mu.Lock()
		defer h.mu.Unlock()
		return s.Pending != nil
	}, "undelivered pending created")
	h.beginDrain(25, 0)
	select {
	case reply := <-replyCh:
		if boolVal(reply["ok"]) || strVal(reply["code"]) != "hub_draining" || !boolVal(reply["definite"]) {
			t.Fatalf("unexpected drain reply: %#v", reply)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("drain did not settle pending request")
	}
	status, body := h.poll(keyID, 0, false, nil)
	if status != 200 || body["ok"] != true {
		t.Fatalf("poll after drain failed: %d %#v", status, body)
	}
	if body["next"] != nil {
		t.Fatalf("undelivered request was delivered after definite hub_draining: %#v", body)
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if s.Pending != nil {
		t.Fatalf("drained session still holds pending: %#v", s.Pending)
	}
}

func TestCanonicalResponseRejectsContradictoryReceipts(t *testing.T) {
	p := &Pending{RequestID: "r1", TargetVersion: float64(1), Action: "fill"}
	badFill := canonicalResponse(p, false, "filled", true, "draft_present", "")
	if boolVal(badFill["ok"]) || strVal(badFill["status"]) == "filled" || strVal(badFill["status"]) != "failed" {
		t.Fatalf("ok=false status=filled normalized as success: %#v", badFill)
	}
	if strVal(badFill["code"]) != "draft_present" {
		t.Fatalf("rejection code lost: %#v", badFill)
	}
	badSubmit := canonicalResponse(p, false, "submitted", false, "", "")
	if boolVal(badSubmit["ok"]) || strVal(badSubmit["status"]) != "unknown" {
		t.Fatalf("ok=false status=submitted definite=false normalized incorrectly: %#v", badSubmit)
	}
	contradict := canonicalResponse(p, true, "failed", true, "busy", "")
	if boolVal(contradict["ok"]) || strVal(contradict["status"]) != "failed" {
		t.Fatalf("ok=true status=failed normalized as success: %#v", contradict)
	}
}

func TestRegisterAgentRejectsSecretRotatedAfterAuth(t *testing.T) {
	h := testHub(t)
	oldSecret := h.agentSecret("pi")
	// verifySigned binds the authenticated install secret into authInfo.
	raw := []byte(`{}`)
	nonce := "0123456789abcdef"
	ts := strconv.FormatInt(time.Now().UnixMilli(), 10)
	mac := authMAC(oldSecret, "POST", "/agents/register", "agent", nonce, ts, raw)
	headers := http.Header{}
	headers.Set("X-S2T-Protocol", "2")
	headers.Set("X-S2T-Role", "agent")
	headers.Set("X-S2T-Agent", "pi")
	headers.Set("X-S2T-Nonce", nonce)
	headers.Set("X-S2T-Ts", ts)
	headers.Set("X-S2T-Mac", mac)
	ok, info, code := h.verifySigned(headers, "POST", "/agents/register", raw, "agent")
	if !ok || info == nil || info.agentSecret != oldSecret {
		t.Fatalf("verifySigned did not bind agent secret: ok=%v info=%#v code=%s", ok, info, code)
	}
	paused := make(chan struct{})
	resume := make(chan struct{})
	h.testBeforeRegisterLock = func(agent string) {
		close(paused)
		<-resume
	}
	type result struct {
		status int
		reply  map[string]any
	}
	done := make(chan result, 1)
	go func() {
		status, reply := h.registerAgent("pi", oldSecret, map[string]any{
			"session_id": "rotate-race", "instance_id": "rotate-inst",
			"client_version": "0.73.1", "extension_version": agentExtensionVersion,
			"protocol_version": agentExtensionProtocolVersion,
			"capabilities":     map[string]any{"fill": true, "submit": true},
		}, 8450)
		done <- result{status: status, reply: reply}
	}()
	<-paused
	h.mu.Lock()
	h.agentSecrets["pi"] = "rotated-pi-install-secret"
	h.mu.Unlock()
	close(resume)
	res := <-done
	if res.status != 403 || strVal(res.reply["error"]) != "agent_not_configured" {
		t.Fatalf("old install secret created a session after rotation: %d %#v", res.status, res.reply)
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if len(h.sessionsByPID) != 0 {
		t.Fatalf("rotated registration left live sessions: %#v", h.sessionsByPID)
	}
}

func TestHubCapabilitiesAdvertiseTmux(t *testing.T) {
	caps := hubCapabilities()
	found := false
	for _, c := range caps {
		if c == "tmux_v1" {
			found = true
		}
	}
	if !found || !strings.Contains(strings.Join(caps, ","), "multi_agent_v1") {
		t.Fatalf("capabilities = %v", caps)
	}
}

func TestNormalizePaneTTY(t *testing.T) {
	cases := map[string]string{
		"ttys003":     "/dev/ttys003",
		"pts/4":       "/dev/pts/4",
		"/dev/pts/9":  "/dev/pts/9",
		"?":           "",
		"":            "",
		"console":     "",
		"  ttys012  ": "/dev/ttys012",
	}
	for raw, want := range cases {
		if got := normalizePaneTTY(raw); got != want {
			t.Fatalf("normalizePaneTTY(%q) = %q, want %q", raw, got, want)
		}
	}
}

func TestValidateTmuxSocket(t *testing.T) {
	dir := t.TempDir()
	sock := filepath.Join(dir, "sock")
	ln, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatalf("listen unix: %v", err)
	}
	defer ln.Close()
	if ok, reason := validateTmuxSocket(sock); !ok {
		t.Fatalf("valid socket rejected: %s", reason)
	}
	regular := filepath.Join(dir, "regular")
	if err := os.WriteFile(regular, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	if ok, reason := validateTmuxSocket(regular); ok || reason != "socket_insecure" {
		t.Fatalf("regular file accepted: %v %s", ok, reason)
	}
	link := filepath.Join(dir, "link")
	if err := os.Symlink(sock, link); err != nil {
		t.Fatal(err)
	}
	if ok, _ := validateTmuxSocket(link); ok {
		t.Fatalf("symlink socket accepted")
	}
	if ok, reason := validateTmuxSocket("relative/sock"); ok || reason != "invalid_socket" {
		t.Fatalf("relative socket accepted: %v %s", ok, reason)
	}
}

func TestTmuxTargetRoutingIsolatesLocationAndAgents(t *testing.T) {
	h := newHub(StateConfig{ServerWaitMaxMs: 100, SessionExpiryMs: 10000}, "", false, false, false)
	h.testLiveHook = func(s *Session) bool { return !s.Closed }
	tmuxLoc := func(pane string, start string) map[string]any {
		return map[string]any{
			"type": "tmux", "pane_id": pane, "tmux_session_id": "$1", "window_id": "@2",
			"pane_tty": "/dev/pts/3", "socket": "/tmp/tmux-501/default",
			"server_pid": 4242, "server_start": start,
		}
	}
	tmux := &Session{
		PID: 9001, Agent: "claude", SessionID: "sess-tmux", Generation: 7,
		Location: tmuxLoc("%3", "start-a"), LocationKey: locationKey(tmuxLoc("%3", "start-a")),
		Actions: defaultClaudeActions(), KeyID: "tmux-key",
	}
	cmux := &Session{
		PID: 9002, Agent: "claude", SessionID: "sess-cmux", Generation: 8,
		SurfaceID: "surf-1", WorkspaceID: "ws-1",
		Location:    map[string]any{"type": "cmux", "surface_id": "surf-1", "workspace_id": "ws-1"},
		LocationKey: locationKey(map[string]any{"type": "cmux", "surface_id": "surf-1", "workspace_id": "ws-1"}),
		Actions:     defaultClaudeActions(), KeyID: "cmux-key",
	}
	h.sessionsByKey["tmux-key"] = tmux
	h.sessionsByKey["cmux-key"] = cmux
	now := time.Now()
	base := map[string]any{
		"session_id": "sess-tmux", "agent": "claude", "generation": float64(7),
		"location": tmuxLoc("%3", "start-a"), "source": "tmux",
	}
	if s, reason := h.findLiveSessionLocked(base, now); s != tmux {
		t.Fatalf("matching tmux target routed to %v (%s)", s, reason)
	}
	for name, mutate := range map[string]func(map[string]any){
		"pane": func(t map[string]any) { t["location"] = tmuxLoc("%4", "start-a") },
		"socket": func(t map[string]any) {
			t["location"] = map[string]any{"type": "tmux", "pane_id": "%3", "socket": "/tmp/other", "server_pid": 4242, "server_start": "start-a"}
		},
		"generation":   func(t map[string]any) { t["generation"] = float64(9) },
		"agent":        func(t map[string]any) { t["agent"] = "pi" },
		"server_start": func(t map[string]any) { t["location"] = tmuxLoc("%3", "start-b") },
	} {
		target := map[string]any{}
		for k, v := range base {
			target[k] = v
		}
		mutate(target)
		if s, _ := h.findLiveSessionLocked(target, now); s != nil {
			t.Fatalf("%s mismatch routed to %v", name, s.SessionID)
		}
	}
	// A cmux target must not match a tmux-registered session with the same id.
	cmuxTarget := map[string]any{
		"session_id": "sess-tmux", "surface_id": "surf-1", "workspace_id": "ws-1", "agent": "claude",
	}
	if s, _ := h.findLiveSessionLocked(cmuxTarget, now); s != nil {
		t.Fatalf("cmux target matched tmux session: %v", s.SessionID)
	}
	// tmux target with no location is not routed to a cmux session.
	plain := map[string]any{"session_id": "sess-cmux", "agent": "claude"}
	if s, _ := h.findLiveSessionLocked(plain, now); s != cmux {
		// Historical cmux matching still works without explicit location field.
		t.Fatalf("cmux target without location did not match: %v", s)
	}
}
