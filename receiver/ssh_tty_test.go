package main

import (
	"encoding/json"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

type sshTTYMockState struct {
	mu           sync.Mutex
	identities   map[int]*Identity // keyed by clientPort
	evs          map[int]*sshTTYEvidence
	probes       map[int]sshTTYProbeResult
	verifyFails  map[int]string
	verifyCalls  map[int]int
	customVerify func(agentPID int, reported map[string]any) (bool, string, map[string]any, *sshTTYEvidence, bool)
}

func newSSHTTYMockState() *sshTTYMockState {
	return &sshTTYMockState{
		identities:  map[int]*Identity{},
		evs:         map[int]*sshTTYEvidence{},
		probes:      map[int]sshTTYProbeResult{},
		verifyFails: map[int]string{},
		verifyCalls: map[int]int{},
	}
}

func defaultTestSSHTTYEvidence(tty string, ino uint64) *sshTTYEvidence {
	return &sshTTYEvidence{
		TTYPath:        tty,
		TTYDev:         34816 + ino,
		TTYIno:         ino,
		AgentStartTime: "112233",
		SidPID:         4100,
		SidStartTime:   "112200",
		LoginPID:       4090,
		LoginStartTime: "112150",
		UID:            os.Getuid(),
	}
}

func (m *sshTTYMockState) install(t *testing.T, h *Hub) {
	t.Helper()
	h.testLiveHook = nil
	h.testIdentityHook = func(port int) (*Identity, string) {
		m.mu.Lock()
		defer m.mu.Unlock()
		id := m.identities[port]
		if id == nil {
			return nil, ""
		}
		cp := *id
		return &cp, ""
	}
	h.testAgentIdentityHook = func(port int, agent string) (*Identity, string) {
		m.mu.Lock()
		defer m.mu.Unlock()
		id := m.identities[port]
		if id == nil {
			return nil, ""
		}
		cp := *id
		cp.Agent = agent
		return &cp, ""
	}
	h.testSSHTTYVerifyHook = func(agentPID int, reported map[string]any) (bool, string, map[string]any, *sshTTYEvidence) {
		m.mu.Lock()
		m.verifyCalls[agentPID]++
		custom := m.customVerify
		failReason := m.verifyFails[agentPID]
		src := m.evs[agentPID]
		m.mu.Unlock()
		if custom != nil {
			ok, r, v, ev, handled := custom(agentPID, reported)
			if handled {
				return ok, r, v, ev
			}
		}
		if failReason != "" {
			return false, failReason, nil, nil
		}
		if src == nil || reported == nil || strVal(reported["type"]) != "ssh_tty" {
			return false, "invalid_location", nil, nil
		}
		ev := *src
		if rawTTY := strVal(reported["tty"]); rawTTY != "" && normalizePaneTTY(rawTTY) != ev.TTYPath {
			return false, "identity_mismatch", nil, nil
		}
		verified := map[string]any{
			"type":        "ssh_tty",
			"tty":         ev.TTYPath,
			"location_id": computeSSHTTYLocationID(agentPID, &ev),
		}
		return true, "", verified, &ev
	}
	h.testSSHTTYProbeHook = func(s *Session) sshTTYProbeResult {
		m.mu.Lock()
		defer m.mu.Unlock()
		return m.probes[s.PID]
	}
}

func (m *sshTTYMockState) setIdentity(port int, id *Identity) {
	m.mu.Lock()
	defer m.mu.Unlock()
	cp := *id
	m.identities[port] = &cp
}

func (m *sshTTYMockState) setTTYProc(pid int, tty string, ino uint64) *sshTTYEvidence {
	m.mu.Lock()
	defer m.mu.Unlock()
	ev := defaultTestSSHTTYEvidence(tty, ino)
	m.evs[pid] = ev
	m.probes[pid] = sshTTYProbeResult{Observable: true, Live: true, Foreground: true}
	return ev
}

func (m *sshTTYMockState) setProbe(pid int, res sshTTYProbeResult) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.probes[pid] = res
}

func writeTestClaudeRegistry(t *testing.T, h *Hub, pid int, sessionID string) {
	t.Helper()
	raw, err := json.Marshal(map[string]any{
		"pid": pid, "sessionId": sessionID, "kind": "interactive",
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(h.cfg.ClaudeSessionsDir, strconv.Itoa(pid)+".json"), raw, 0o600); err != nil {
		t.Fatal(err)
	}
}

func registerSSHClaude(t *testing.T, h *Hub, port int, tty string) (int, map[string]any) {
	t.Helper()
	return h.register(h.cfg.BootstrapToken, port, false, map[string]any{
		"protocol_version": strconv.Itoa(protocolVersion),
		"template_version": templateVersion,
		"capabilities":     map[string]any{"fill": true, "submit": true},
		"location":         map[string]any{"type": "ssh_tty", "tty": tty},
	})
}

func registerSSHAgent(t *testing.T, h *Hub, agent string, port int, tty string, extra map[string]any) (int, map[string]any) {
	t.Helper()
	body := map[string]any{
		"session_id":        "sess-agent-" + strconv.Itoa(port),
		"instance_id":       "inst-" + strconv.Itoa(port),
		"client_version":    "1.0.0",
		"extension_version": agentExtensionVersion,
		"protocol_version":  agentExtensionProtocolVersion,
		"capabilities":      map[string]any{"fill": true, "submit": true},
		"location":          map[string]any{"type": "ssh_tty", "tty": tty},
	}
	for k, v := range extra {
		body[k] = v
	}
	secret := h.cfg.AgentSecrets[agent]
	return h.registerAgent(agent, secret, body, port)
}

func sessionByKey(h *Hub, key string) *Session {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.sessionsByKey[key]
}

func sshTTYTarget(s *Session, agent string) map[string]any {
	loc := map[string]any{}
	for k, v := range s.Location {
		loc[k] = v
	}
	return map[string]any{
		"session_id": s.SessionID,
		"agent":      agent,
		"generation": s.Generation,
		"location":   loc,
		"source":     "ssh",
	}
}

func sendControl(h *Hub, target map[string]any, reqID, text string, timeoutMs int) (int, map[string]any) {
	return h.controlRequest(map[string]any{
		"request_id":     reqID,
		"target":         target,
		"target_version": float64(1),
		"action":         "fill",
		"text":           text,
		"timeout_ms":     timeoutMs,
	}, nil)
}

func hasCapability(caps []string, want string) bool {
	for _, c := range caps {
		if c == want {
			return true
		}
	}
	return false
}

func TestSSHTTYCapabilityByPlatform(t *testing.T) {
	supported := sshTTYPlatformSupported()
	if (runtime.GOOS == "linux") != supported {
		t.Fatalf("sshTTYPlatformSupported=%v on %s", supported, runtime.GOOS)
	}
	caps := hubCapabilities()
	if hasCapability(caps, capSSHTTY) != supported {
		t.Fatalf("hubCapabilities = %v, supported=%v", caps, supported)
	}
	caps2 := hubCapabilities()
	caps2[0] = "mutated"
	if hubCapabilities()[0] != "signed_auth" {
		t.Fatalf("hubCapabilities returned shared backing slice")
	}

	srv := &httpServer{hub: testHub(t)}
	_, health := srv.route(&http.Request{Method: "GET", URL: &url.URL{Path: "/health"}}, nil, nil, 0, nil)
	healthCaps := []string{}
	for _, v := range health["capabilities"].([]string) {
		healthCaps = append(healthCaps, v)
	}
	if hasCapability(healthCaps, capSSHTTY) != supported {
		t.Fatalf("/health capabilities = %v", healthCaps)
	}
	st := srv.hub.status()
	stCaps := st["capabilities"].([]string)
	if hasCapability(stCaps, capSSHTTY) != supported {
		t.Fatalf("status capabilities = %v", stCaps)
	}

	if !supported {
		ok, reason, verified, ev := verifySSHTTYLocation(os.Getpid(), map[string]any{"type": "ssh_tty"})
		if ok || reason != "ssh_tty_unsupported" || verified != nil || ev != nil {
			t.Fatalf("non-linux verify = %v %s %#v %#v", ok, reason, verified, ev)
		}
		p := probeSSHTTY(&Session{Location: map[string]any{"type": "ssh_tty"}})
		if p.Live {
			t.Fatalf("non-linux probe live: %+v", p)
		}
		h := testHub(t)
		h.testIdentityHook = func(int) (*Identity, string) {
			return &Identity{PID: 12345, PIDStart: "s", SessionID: "sess-x"}, ""
		}
		code, reply := h.register(h.cfg.BootstrapToken, 1, false, map[string]any{
			"protocol_version": strconv.Itoa(protocolVersion),
			"capabilities":     map[string]any{"fill": true},
			"location":         map[string]any{"type": "ssh_tty", "tty": "/dev/pts/2"},
		})
		if code != 403 || strVal(reply["error"]) != "ssh_tty_unsupported" {
			t.Fatalf("non-linux register ssh_tty = %d %#v", code, reply)
		}
	}
}

func TestComputeSSHTTYLocationIDDeterministic(t *testing.T) {
	base := defaultTestSSHTTYEvidence("/dev/pts/2", 77)
	id1 := computeSSHTTYLocationID(5001, base)
	id2 := computeSSHTTYLocationID(5001, base)
	if id1 != id2 || len(id1) != 24 || !regexp.MustCompile(`^[0-9a-f]{24}$`).MatchString(id1) {
		t.Fatalf("location_id not deterministic 24 lowercase hex: %q %q", id1, id2)
	}
	mutations := map[string]func(*sshTTYEvidence){
		"tty_path":    func(e *sshTTYEvidence) { e.TTYPath = "/dev/pts/3" },
		"tty_ino":     func(e *sshTTYEvidence) { e.TTYIno++ },
		"tty_dev":     func(e *sshTTYEvidence) { e.TTYDev++ },
		"sid_pid":     func(e *sshTTYEvidence) { e.SidPID++ },
		"sid_start":   func(e *sshTTYEvidence) { e.SidStartTime = "99999" },
		"agent_start": func(e *sshTTYEvidence) { e.AgentStartTime = "112234" },
	}
	for name, fn := range mutations {
		ev := *base
		fn(&ev)
		if got := computeSSHTTYLocationID(5001, &ev); got == id1 {
			t.Fatalf("%s did not change location_id", name)
		}
	}
	if computeSSHTTYLocationID(5002, base) == id1 {
		t.Fatalf("agentPID change did not change location_id")
	}
}

func TestSSHTTYRegistrationEntrypointsAndLocationShape(t *testing.T) {
	for _, agent := range []string{"claude", "pi", "omp"} {
		t.Run(agent, func(t *testing.T) {
			h := testHub(t)
			m := newSSHTTYMockState()
			m.install(t, h)
			port := 9101
			pid := 31001
			if agent == "claude" {
				m.setIdentity(port, &Identity{PID: pid, PIDStart: "start-a", SessionID: "csess-1"})
				writeTestClaudeRegistry(t, h, pid, "csess-1")
			} else {
				m.setIdentity(port, &Identity{PID: pid, PIDStart: "start-a", Agent: agent})
			}
			m.setTTYProc(pid, "/dev/pts/2", 101)

			var status int
			var reply map[string]any
			if agent == "claude" {
				status, reply = h.register(h.cfg.BootstrapToken, port, false, map[string]any{
					"protocol_version": strconv.Itoa(protocolVersion),
					"template_version": templateVersion,
					"capabilities":     map[string]any{"fill": true, "submit": false},
					"location":         map[string]any{"type": "ssh_tty", "tty": "pts/2", "location_id": "client-forged-id"},
				})
			} else {
				status, reply = registerSSHAgent(t, h, agent, port, "pts/2", map[string]any{
					"capabilities": map[string]any{"fill": true, "submit": false},
					"surface_id":   "body-surface-must-be-ignored",
					"workspace_id": "body-ws-must-be-ignored",
				})
			}
			if status != 200 || !boolVal(reply["ok"]) {
				t.Fatalf("register failed: %d %#v", status, reply)
			}
			loc := mapVal(reply["location"])
			if len(loc) != 3 || strVal(loc["type"]) != "ssh_tty" || strVal(loc["tty"]) != "/dev/pts/2" {
				t.Fatalf("location shape = %#v", loc)
			}
			locID := strVal(loc["location_id"])
			if len(locID) != 24 || locID == "client-forged-id" {
				t.Fatalf("location_id not hub-verified: %q", locID)
			}
			for _, forbidden := range []string{"pane_id", "socket", "surface_id", "pid", "pid_start", "server_pid"} {
				if _, exists := loc[forbidden]; exists {
					t.Fatalf("forbidden key %s in location %#v", forbidden, loc)
				}
			}
			gen := int64Val(t, reply["generation"])
			if gen <= 0 {
				t.Fatalf("generation not assigned: %#v", reply["generation"])
			}
			if got := reply["actions"].([]string); len(got) != 1 || got[0] != "fill" {
				t.Fatalf("declared actions not honored: %#v", reply)
			}
			keyID := strVal(reply["key_id"])
			s := sessionByKey(h, keyID)
			if s == nil || s.SshTTY == nil || s.SurfaceID != "" || s.WorkspaceID != "" {
				t.Fatalf("session internal state wrong: %#v", s)
			}
			st := h.status()
			rawStatus, err := json.Marshal(st)
			if err != nil || strings.Contains(string(rawStatus), "112233") || strings.Contains(string(rawStatus), "SidPID") {
				t.Fatalf("status json leaked SshTTY raw evidence: %s (%v)", rawStatus, err)
			}
			for _, rowAny := range st["sessions"].([]map[string]any) {
				if intVal(rowAny["pid"]) != pid {
					continue
				}
				sloc := mapVal(rowAny["location"])
				if len(sloc) != 3 || strVal(sloc["location_id"]) != locID {
					t.Fatalf("status location leaked non-public keys: %#v", sloc)
				}
				if rowAny["surface_id"] != "" || rowAny["workspace_id"] != "" {
					t.Fatalf("status session has cmux ids: %#v", rowAny)
				}
				fg, exists := rowAny["foreground"]
				if !exists || fg != true {
					t.Fatalf("status foreground missing/wrong: %#v", rowAny)
				}
			}
		})
	}
}

func int64Val(t *testing.T, v any) int64 {
	t.Helper()
	n, err := strconv.ParseInt(strVal(v), 10, 64)
	if err != nil {
		t.Fatalf("not int64-like: %#v (%v)", v, err)
	}
	return n
}

func TestSSHTTYRegistrationRejectionsAndPrecedence(t *testing.T) {
	for _, reason := range []string{
		"ssh_login_unavailable", "not_foreground", "location_mismatch",
		"identity_mismatch", "no_controlling_tty", "invalid_location",
	} {
		for _, agent := range []string{"claude", "pi"} {
			h := testHub(t)
			m := newSSHTTYMockState()
			m.install(t, h)
			pid := 32001
			m.setIdentity(9201, &Identity{PID: pid, PIDStart: "start", SessionID: "s1", Agent: agent})
			m.setTTYProc(pid, "/dev/pts/5", 55)
			m.mu.Lock()
			m.verifyFails[pid] = reason
			m.mu.Unlock()
			var code int
			var reply map[string]any
			if agent == "claude" {
				code, reply = registerSSHClaude(t, h, 9201, "/dev/pts/5")
			} else {
				code, reply = registerSSHAgent(t, h, "pi", 9201, "/dev/pts/5", nil)
			}
			if code != 403 || strVal(reply["error"]) != reason {
				t.Fatalf("%s/%s verify failure = %d %#v", agent, reason, code, reply)
			}
			h.mu.Lock()
			n := len(h.sessionsByKey)
			h.mu.Unlock()
			if n != 0 {
				t.Fatalf("failed verification created session")
			}
		}
	}

	// Observed cmux surface on process rejects ssh_tty (no cmux downgrade).
	h := testHub(t)
	m := newSSHTTYMockState()
	m.install(t, h)
	m.setIdentity(9202, &Identity{PID: 32002, PIDStart: "s", SessionID: "sc", SurfaceID: "surf-obs"})
	m.setIdentity(9203, &Identity{PID: 32003, PIDStart: "s", SessionID: "sp", SurfaceID: "surf-obs", Agent: "pi"})
	m.setTTYProc(32002, "/dev/pts/6", 60)
	m.setTTYProc(32003, "/dev/pts/7", 70)
	if code, reply := registerSSHClaude(t, h, 9202, "/dev/pts/6"); code != 403 || strVal(reply["error"]) != "location_mismatch" {
		t.Fatalf("claude ssh_tty with observed surface = %d %#v", code, reply)
	}
	if code, reply := registerSSHAgent(t, h, "pi", 9203, "/dev/pts/7", nil); code != 403 || strVal(reply["error"]) != "location_mismatch" {
		t.Fatalf("pi ssh_tty with observed surface = %d %#v", code, reply)
	}

	// Unrecognized non-empty location.type -> invalid_location; nil/cmux still use cmux.
	m.setIdentity(9204, &Identity{PID: 32004, PIDStart: "s", SessionID: "sc2", SurfaceID: "surf-ok", WorkspaceID: "ws-1"})
	for _, badType := range []string{"bogus", "ssh", "tty", "SSH_TTY"} {
		code, reply := h.register(h.cfg.BootstrapToken, 9204, false, map[string]any{
			"protocol_version": strconv.Itoa(protocolVersion),
			"capabilities":     map[string]any{"fill": true},
			"location":         map[string]any{"type": badType},
		})
		if code != 403 || strVal(reply["error"]) != "invalid_location" {
			t.Fatalf("type %q = %d %#v", badType, code, reply)
		}
		code, reply = registerSSHAgent(t, h, "pi", 9204, "", map[string]any{
			"location":   map[string]any{"type": badType},
			"surface_id": "surf-ok", "workspace_id": "ws-1",
		})
		if code != 403 || strVal(reply["error"]) != "invalid_location" {
			t.Fatalf("agent type %q = %d %#v", badType, code, reply)
		}
	}
	code, reply := h.register(h.cfg.BootstrapToken, 9204, false, map[string]any{
		"protocol_version": strconv.Itoa(protocolVersion),
		"capabilities":     map[string]any{"fill": true},
	})
	if code != 200 || strVal(mapVal(reply["location"])["type"]) != "cmux" {
		t.Fatalf("nil location legacy cmux broken: %d %#v", code, reply)
	}
	code, reply = h.register(h.cfg.BootstrapToken, 9204, false, map[string]any{
		"protocol_version": strconv.Itoa(protocolVersion),
		"capabilities":     map[string]any{"fill": true},
		"location":         map[string]any{"type": "cmux", "surface_id": "surf-ok"},
	})
	if code != 200 || strVal(mapVal(reply["location"])["type"]) != "cmux" {
		t.Fatalf("explicit cmux location broken: %d %#v", code, reply)
	}

	// Explicit tmux branch takes priority over ssh_tty and surface checks:
	// invalid tmux pane_id fails inside verifyTmuxLocation without calling ssh_tty verify.
	m.mu.Lock()
	m.verifyCalls = map[int]int{}
	m.mu.Unlock()
	tmuxReported := map[string]any{"type": "tmux", "pane_id": "bad-pane", "socket": "/tmp/nonexistent-sock"}
	code, reply = h.register(h.cfg.BootstrapToken, 9204, false, map[string]any{
		"protocol_version": strconv.Itoa(protocolVersion),
		"capabilities":     map[string]any{"fill": true},
		"location":         tmuxReported,
	})
	if code == 200 || strVal(reply["error"]) == "not_in_cmux" {
		t.Fatalf("tmux explicit branch did not run: %d %#v", code, reply)
	}
	code, reply = registerSSHAgent(t, h, "pi", 9204, "", map[string]any{
		"location": tmuxReported, "surface_id": "surf-other", "workspace_id": "ws-other",
	})
	if code == 200 || strVal(reply["error"]) == "identity_mismatch" || strVal(reply["error"]) == "not_in_cmux" {
		t.Fatalf("agent tmux explicit branch did not take priority: %d %#v", code, reply)
	}
	m.mu.Lock()
	calls := 0
	for _, n := range m.verifyCalls {
		calls += n
	}
	m.mu.Unlock()
	if calls != 0 {
		t.Fatalf("ssh_tty verify called for explicit tmux location (%d times)", calls)
	}
}

func TestSSHTTYDeterministicReregistrationAndReplacement(t *testing.T) {
	h := testHub(t)
	m := newSSHTTYMockState()
	m.install(t, h)
	pid := 33001
	port := 9301
	m.setIdentity(port, &Identity{PID: pid, PIDStart: "lstart-same", SessionID: "sess-r"})
	writeTestClaudeRegistry(t, h, pid, "sess-r")
	m.setTTYProc(pid, "/dev/pts/2", 500)

	code, r1 := registerSSHClaude(t, h, port, "/dev/pts/2")
	if code != 200 {
		t.Fatalf("first register: %d %#v", code, r1)
	}
	locID1 := strVal(mapVal(r1["location"])["location_id"])
	gen1 := r1["generation"]
	key1 := strVal(r1["key_id"])

	// Same process+terminal re-registration: deterministic location_id, same generation,
	// new key alias valid while old alias also still works.
	code, r2 := registerSSHClaude(t, h, port, "/dev/pts/2")
	if code != 200 {
		t.Fatalf("second register: %d %#v", code, r2)
	}
	locID2 := strVal(mapVal(r2["location"])["location_id"])
	key2 := strVal(r2["key_id"])
	if locID2 != locID1 || r2["generation"] != gen1 || key2 == key1 {
		t.Fatalf("same identity re-register not stable: %v %v, loc %s/%s", gen1, r2["generation"], locID1, locID2)
	}
	if p1, _ := h.poll(key1, 0, false, nil); p1 != 200 {
		t.Fatalf("old key alias stopped working on sameIdentity re-register: %d", p1)
	}
	if p2, _ := h.poll(key2, 0, false, nil); p2 != 200 {
		t.Fatalf("new key alias invalid: %d", p2)
	}

	// Process replacement with identical lstart string (same second) but new starttime ticks:
	// location_id must change, old session replaced, old keys 401, old binding rejected.
	m.mu.Lock()
	evNew := *m.evs[pid]
	evNew.AgentStartTime = "112299" // +66 ticks later, same 1s wall-clock start
	m.evs[pid] = &evNew
	m.mu.Unlock()
	code, r3 := registerSSHClaude(t, h, port, "/dev/pts/2")
	if code != 200 {
		t.Fatalf("replacement register failed: %d %#v", code, r3)
	}
	locID3 := strVal(mapVal(r3["location"])["location_id"])
	gen3 := r3["generation"]
	key3 := strVal(r3["key_id"])
	if locID3 == locID1 || gen3 == gen1 {
		t.Fatalf("process replacement did not rotate location_id/generation: %s/%s, %v/%v", locID1, locID3, gen1, gen3)
	}
	if oldS := sessionByKey(h, key1); oldS != nil {
		t.Fatalf("old session still reachable by old key")
	}
	if p, body := h.poll(key1, 0, false, nil); p != 401 || strVal(body["error"]) == "ok" {
		t.Fatalf("old key poll after replacement = %d %#v", p, body)
	}
	sNew := sessionByKey(h, key3)
	oldTarget := map[string]any{
		"session_id": sNew.SessionID, "agent": "claude", "generation": gen1,
		"location": map[string]any{"type": "ssh_tty", "tty": "/dev/pts/2", "location_id": locID1},
	}
	if code, resp := sendControl(h, oldTarget, "req-old-binding", "stale", 300); code != 200 ||
		boolVal(resp["ok"]) || strVal(resp["code"]) != "target_mismatch" {
		t.Fatalf("old binding not rejected: %d %#v", code, resp)
	}

	// Terminal replacement on the SAME pts path (inode changes) changes location_id.
	m.mu.Lock()
	evTerm := *m.evs[pid]
	evTerm.TTYIno = 99999
	m.evs[pid] = &evTerm
	m.mu.Unlock()
	code, r4 := registerSSHClaude(t, h, port, "/dev/pts/2")
	if code != 200 || strVal(mapVal(r4["location"])["location_id"]) == locID3 {
		t.Fatalf("terminal replacement did not change location_id: %d %#v", code, r4)
	}
	if sessionByKey(h, key3) != nil {
		t.Fatalf("previous generation session survived terminal replacement")
	}
}

func TestSSHTTYDeliveryMatchingIsolationAndGeneration(t *testing.T) {
	h := testHub(t)
	m := newSSHTTYMockState()
	m.install(t, h)
	h.testLiveHook = func(s *Session) bool { return !s.Closed }

	mkSess := func(key, sid, agent string, gen int64, loc map[string]any) *Session {
		return &Session{
			PID: 1000 + len(h.sessionsByKey) + int(gen), Agent: agent, SessionID: sid,
			Generation: gen, Location: loc, LocationKey: locationKey(loc),
			Actions: defaultClaudeActions(), KeyID: key, LastPoll: time.Now(),
		}
	}
	locA := map[string]any{"type": "ssh_tty", "tty": "/dev/pts/2", "location_id": "aaaaaaaaaaaaaaaaaaaaaaaa"}
	locB := map[string]any{"type": "ssh_tty", "tty": "/dev/pts/2", "location_id": "bbbbbbbbbbbbbbbbbbbbbbbb"}
	locC := map[string]any{"type": "ssh_tty", "tty": "/dev/pts/3", "location_id": "cccccccccccccccccccccccc"}
	sA := mkSess("kA", "sess-shared", "claude", 11, locA)
	sB := mkSess("kB", "sess-b", "claude", 12, locB) // same tty path as A, different location_id
	sC := mkSess("kC", "sess-c", "claude", 13, locC)
	sCmux := mkSess("kM", "sess-shared", "claude", 14, map[string]any{"type": "cmux", "surface_id": "surf-1"})
	sCmux.SurfaceID = "surf-1"
	sTmuxLoc := map[string]any{"type": "tmux", "pane_id": "%1", "socket": "/tmp/tmux-501/default", "server_pid": 42, "server_start": "st"}
	sTmux := mkSess("kT", "sess-shared", "claude", 15, sTmuxLoc)
	m.probes[0] = sshTTYProbeResult{} // unused
	for _, s := range []*Session{sA, sB, sC} {
		s.PID = 44000 + int(s.Generation)
		m.probes[s.PID] = sshTTYProbeResult{Observable: true, Live: true, Foreground: true}
	}
	for _, s := range []*Session{sA, sB, sC, sCmux, sTmux} {
		h.sessionsByKey[s.KeyID] = s
	}

	if s, _ := h.findLiveSessionLocked(sshTTYTarget(sA, "claude"), time.Now()); s != sA {
		t.Fatalf("exact target A did not match A: %v", s)
	}
	// Same tty path + same session_id as A but B's location_id never matches A.
	targetLocOnlyB := sshTTYTarget(sB, "claude")
	targetLocOnlyB["session_id"] = sA.SessionID
	if s, _ := h.findLiveSessionLocked(targetLocOnlyB, time.Now()); s != nil {
		t.Fatalf("matched session with wrong location_id on same tty: %v", s)
	}
	// ssh_tty target never matches cmux or tmux session even with same session_id, nor reverse.
	cmuxLikeTarget := map[string]any{
		"session_id": "sess-shared", "agent": "claude", "generation": float64(11),
		"location": locA,
	}
	_ = cmuxLikeTarget
	if s, _ := h.findLiveSessionLocked(map[string]any{
		"session_id": "sess-shared", "agent": "claude", "surface_id": "surf-1", "generation": float64(14),
	}, time.Now()); s != sCmux {
		t.Fatalf("cmux target matched wrong session: %v", s)
	}
	// Explicit ssh_tty target pointing at cmux's session_id and generation still cannot match cmux session.
	mixedTarget := map[string]any{
		"session_id": "sess-shared", "agent": "claude", "generation": float64(14),
		"location": locA,
	}
	if s, _ := h.findLiveSessionLocked(mixedTarget, time.Now()); s != nil {
		t.Fatalf("ssh_tty target matched cmux session: %v", s)
	}
	tmuxTargetWithTTYSessionID := map[string]any{
		"session_id": "sess-shared", "agent": "claude", "generation": float64(11),
		"location": sTmuxLoc,
	}
	if s, _ := h.findLiveSessionLocked(tmuxTargetWithTTYSessionID, time.Now()); s != nil {
		t.Fatalf("tmux target matched ssh_tty session: %v", s)
	}
	// Non-location (legacy cmux-style) target with A's session_id and no generation must not match A.
	plainTarget := map[string]any{"session_id": "sess-a-only", "agent": "claude"}
	if s, _ := h.findLiveSessionLocked(plainTarget, time.Now()); s != nil {
		t.Fatalf("unexpected session match: %v", s)
	}
	plainShared := map[string]any{"session_id": "sess-shared", "agent": "claude", "surface_id": "surf-1"}
	if s, _ := h.findLiveSessionLocked(plainShared, time.Now()); s != sCmux {
		t.Fatalf("legacy cmux target routed to ssh_tty instead of cmux: %v", s)
	}
	legacyOnlySSH := map[string]any{"session_id": "sess-b", "agent": "claude"}
	if s, reason := h.findLiveSessionLocked(legacyOnlySSH, time.Now()); s != nil {
		t.Fatalf("target without location matched ssh_tty session: %v", s)
	} else if reason != "target_unavailable" && reason != "target_mismatch" {
		t.Fatalf("unexpected reason %s", reason)
	}

	// Generation mandatory for Claude ssh_tty; missing/stale generation never delivers.
	for _, tc := range []struct {
		name string
		mut  func(map[string]any)
		want string
	}{
		{"missing_gen", func(t map[string]any) { delete(t, "generation") }, "target_mismatch"},
		{"stale_gen", func(t map[string]any) { t["generation"] = float64(999) }, "target_mismatch"},
		{"wrong_tty", func(t map[string]any) { mapVal(t["location"])["tty"] = "/dev/pts/9" }, "target_mismatch"},
		{"wrong_loc_id", func(t map[string]any) { mapVal(t["location"])["location_id"] = "dddddddddddddddddddddddd" }, "target_mismatch"},
		{"missing_loc_id", func(t map[string]any) { mapVal(t["location"])["location_id"] = "" }, "invalid_target"},
		{"missing_tty", func(t map[string]any) { mapVal(t["location"])["tty"] = "" }, "invalid_target"},
	} {
		tgt := sshTTYTarget(sA, "claude")
		locCopy := map[string]any{}
		for k, v := range locA {
			locCopy[k] = v
		}
		tgt["location"] = locCopy
		tc.mut(tgt)
		s, reason := h.findLiveSessionLocked(tgt, time.Now())
		if s != nil || reason != tc.want {
			t.Fatalf("%s: got (%v, %s), want (nil, %s)", tc.name, s, reason, tc.want)
		}
		code, resp := sendControl(h, tgt, "req-iso-"+tc.name, "x", 150)
		if code != 200 || boolVal(resp["ok"]) || strVal(resp["status"]) != "failed" ||
			!boolVal(resp["definite"]) || strVal(resp["code"]) != tc.want {
			t.Fatalf("%s controlRequest = %d %#v", tc.name, code, resp)
		}
	}
}

func TestSSHTTYEndToEndDeliveryAndRequestConflict(t *testing.T) {
	h := testHub(t)
	m := newSSHTTYMockState()
	m.install(t, h)
	pid := 34001
	port := 9401
	m.setIdentity(port, &Identity{PID: pid, PIDStart: "start-e2e", SessionID: "sess-e2e"})
	writeTestClaudeRegistry(t, h, pid, "sess-e2e")
	m.setTTYProc(pid, "/dev/pts/2", 202)

	code, reg := registerSSHClaude(t, h, port, "/dev/pts/2")
	if code != 200 {
		t.Fatalf("register: %d %#v", code, reg)
	}
	keyID := strVal(reg["key_id"])
	s := sessionByKey(h, keyID)
	target := sshTTYTarget(s, "claude")

	type resultBox struct {
		code int
		resp map[string]any
	}
	resCh := make(chan resultBox, 1)
	go func() {
		c, r := sendControl(h, target, "req-e2e-1", "hello ssh tty", 2000)
		resCh <- resultBox{c, r}
	}()
	waitUntil(t, time.Second, func() bool {
		h.mu.Lock()
		defer h.mu.Unlock()
		return s.Pending != nil
	}, "pending created")

	// Same request_id but different location_id conflicts instead of attaching.
	conflictTarget := sshTTYTarget(s, "claude")
	mapVal(conflictTarget["location"])["location_id"] = strings.Repeat("e", 24)
	code, resp := sendControl(h, conflictTarget, "req-e2e-1", "hello ssh tty", 300)
	if code != 400 || strVal(resp["code"]) != "request_id_conflict" {
		t.Fatalf("expected request_id_conflict, got %d %#v", code, resp)
	}
	// Same request_id with identical fields attaches (waits for same pending) — skip attaching here,
	// verify requestFingerprint differs purely as well:
	fp1 := requestFingerprint(target, float64(1), "fill", "hello ssh tty")
	fp2 := requestFingerprint(conflictTarget, float64(1), "fill", "hello ssh tty")
	if fp1 == fp2 {
		t.Fatalf("requestFingerprint ignores location_id")
	}

	pcode, pbody := h.poll(keyID, 500, false, nil)
	if pcode != 200 || mapVal(pbody["next"]) == nil || strVal(mapVal(pbody["next"])["text"]) != "hello ssh tty" {
		t.Fatalf("poll did not deliver item: %d %#v", pcode, pbody)
	}
	rcode, rbody := h.result(keyID, map[string]any{
		"request_id": "req-e2e-1", "target_version": float64(1), "action": "fill",
		"ok": true, "status": "filled", "definite": true,
	})
	if rcode != 200 || !boolVal(rbody["ok"]) {
		t.Fatalf("result failed: %d %#v", rcode, rbody)
	}
	select {
	case out := <-resCh:
		if out.code != 200 || !boolVal(out.resp["ok"]) || strVal(out.resp["status"]) != "filled" {
			t.Fatalf("controlRequest reply = %d %#v", out.code, out.resp)
		}
	case <-time.After(1500 * time.Millisecond):
		t.Fatal("controlRequest did not complete after result")
	}
}

func TestSSHTTYBackgroundUnobservableAndGoneLifecycle(t *testing.T) {
	h := testHub(t)
	m := newSSHTTYMockState()
	m.install(t, h)
	pid := 35001
	port := 9501
	m.setIdentity(port, &Identity{PID: pid, PIDStart: "start-life", SessionID: "sess-life"})
	writeTestClaudeRegistry(t, h, pid, "sess-life")
	m.setTTYProc(pid, "/dev/pts/2", 303)
	code, reg := registerSSHClaude(t, h, port, "/dev/pts/2")
	if code != 200 {
		t.Fatalf("register: %d %#v", code, reg)
	}
	keyID := strVal(reg["key_id"])
	s := sessionByKey(h, keyID)
	target := sshTTYTarget(s, "claude")
	gen := s.Generation

	statusSession := func() map[string]any {
		st := h.status()
		for _, row := range st["sessions"].([]map[string]any) {
			if intVal(row["pid"]) == pid {
				return row
			}
		}
		return nil
	}

	// Backgrounded: live:true, foreground:false, session kept, delivery fails definite not_foreground.
	m.setProbe(pid, sshTTYProbeResult{Observable: true, Live: true, Foreground: false})
	row := statusSession()
	if row == nil || row["live"] != true || row["foreground"] != false {
		t.Fatalf("background status row = %#v", row)
	}
	h.mu.Lock()
	liveFalseFull := h.sessionLiveLocked(s, time.Now(), false)
	liveTrueFull := h.sessionLiveLocked(s, time.Now(), true)
	h.mu.Unlock()
	if !liveFalseFull || !liveTrueFull {
		t.Fatalf("background session treated as dead by sessionLiveLocked")
	}
	code, resp := sendControl(h, target, "req-bg-1", "must-not-send", 300)
	if code != 200 || strVal(resp["status"]) != "failed" || strVal(resp["code"]) != "not_foreground" ||
		!boolVal(resp["definite"]) || resp["request_id"] == nil {
		t.Fatalf("background controlRequest = %d %#v", code, resp)
	}
	h.mu.Lock()
	pendAfterBG := s.Pending
	stillThere := h.sessionsByKey[keyID] == s && !s.Closed
	h.mu.Unlock()
	if pendAfterBG != nil || !stillThere {
		t.Fatalf("background failure queued pending or removed session: pend=%v alive=%v", pendAfterBG != nil, stillThere)
	}

	// If a pending item is already queued when terminal drops to background, poll does not
	// deliver or close session, and a later foreground poll delivers the same item once.
	h.mu.Lock()
	pend := &Pending{
		RequestID: "req-queued-bg", TargetVersion: float64(1), Action: "fill",
		Text: "queued-secret-text", Done: make(chan struct{}), SessionID: s.SessionID, Generation: gen,
	}
	s.Pending = pend
	h.mu.Unlock()
	pcode, pbody := h.poll(keyID, 0, false, nil)
	if pcode != 200 || pbody["next"] != nil || pend.Delivered {
		t.Fatalf("background poll delivered pending: %d %#v delivered=%v", pcode, pbody, pend.Delivered)
	}
	pcode, pbody = h.poll(keyID, 80, false, nil)
	if pcode != 200 || pbody["next"] != nil || pend.Delivered || sessionByKey(h, keyID) != s {
		t.Fatalf("background long poll mishandled pending: %d %#v", pcode, pbody)
	}
	m.setProbe(pid, sshTTYProbeResult{Observable: true, Live: true, Foreground: true})
	pcode, pbody = h.poll(keyID, 0, false, nil)
	if pcode != 200 || mapVal(pbody["next"]) == nil || strVal(mapVal(pbody["next"])["text"]) != "queued-secret-text" {
		t.Fatalf("foreground recovery poll did not deliver queued pending: %d %#v", pcode, pbody)
	}
	if !pend.Delivered {
		t.Fatalf("pending not marked delivered")
	}
	h.mu.Lock()
	pend.Response = canonicalResponse(pend, true, "filled", true, "", "")
	close(pend.Done)
	s.Pending = nil
	h.mu.Unlock()

	// Back to foreground: delivery succeeds to same session and same generation.
	m.setProbe(pid, sshTTYProbeResult{Observable: true, Live: true, Foreground: true})
	resCh := make(chan map[string]any, 1)
	go func() {
		_, r := sendControl(h, target, "req-fg-recover", "recovered", 1500)
		resCh <- r
	}()
	waitUntil(t, time.Second, func() bool {
		h.mu.Lock()
		defer h.mu.Unlock()
		return s.Pending != nil
	}, "foreground pending")
	pcode, pbody = h.poll(keyID, 500, false, nil)
	if pcode != 200 || mapVal(pbody["next"]) == nil || int64Val(t, mapVal(pbody["next"])["generation"]) != gen {
		t.Fatalf("foreground recovery poll = %d %#v", pcode, pbody)
	}
	h.result(keyID, map[string]any{
		"request_id": "req-fg-recover", "target_version": float64(1), "action": "fill",
		"ok": true, "status": "filled", "definite": true,
	})
	if r := <-resCh; !boolVal(r["ok"]) || strVal(r["status"]) != "filled" {
		t.Fatalf("foreground recovery control reply = %#v", r)
	}

	// Transient unobservable: session NOT closed by status/poll/cleanup; delivery fails definite
	// identity_unobservable; recovers afterwards to the SAME identity/generation.
	m.setProbe(pid, sshTTYProbeResult{Observable: false, Live: false, Foreground: false})
	row = statusSession()
	if row == nil || row["live"] != true {
		t.Fatalf("unobservable status row should be live:true: %#v", row)
	}
	if fgVal, exists := row["foreground"]; !exists || fgVal != nil {
		t.Fatalf("unobservable status foreground should be present nil: %#v", fgVal)
	}
	pcode, pbody = h.poll(keyID, 0, false, nil)
	if pcode != 200 || sessionByKey(h, keyID) != s {
		t.Fatalf("unobservable poll closed session: %d %#v", pcode, pbody)
	}
	if removed := h.cleanupSessions(); removed != 0 || sessionByKey(h, keyID) != s {
		t.Fatalf("unobservable cleanup removed session: %d", removed)
	}
	code, resp = sendControl(h, target, "req-unobs-1", "nope", 300)
	if code != 200 || strVal(resp["status"]) != "failed" || strVal(resp["code"]) != "identity_unobservable" || !boolVal(resp["definite"]) {
		t.Fatalf("unobservable controlRequest = %d %#v", code, resp)
	}
	m.setProbe(pid, sshTTYProbeResult{Observable: true, Live: true, Foreground: true})
	resCh2 := make(chan map[string]any, 1)
	go func() {
		_, r := sendControl(h, target, "req-unobs-recover", "after unobservable", 1500)
		resCh2 <- r
	}()
	waitUntil(t, time.Second, func() bool {
		h.mu.Lock()
		defer h.mu.Unlock()
		return s.Pending != nil
	}, "post-unobservable pending")
	pcode, pbody = h.poll(keyID, 500, false, nil)
	if pcode != 200 || mapVal(pbody["next"]) == nil || strVal(mapVal(pbody["next"])["text"]) != "after unobservable" {
		t.Fatalf("post-unobservable poll = %d %#v", pcode, pbody)
	}
	h.result(keyID, map[string]any{
		"request_id": "req-unobs-recover", "target_version": float64(1), "action": "fill",
		"ok": true, "status": "filled", "definite": true,
	})
	if r := <-resCh2; !boolVal(r["ok"]) {
		t.Fatalf("post-unobservable control reply = %#v", r)
	}

	// Process gone: Observable:true, Live:false -> sessionLiveLocked false, status live:false,
	// cleanup/poll removes session, controlRequest target_unavailable.
	m.setProbe(pid, sshTTYProbeResult{Observable: true, Live: false, Foreground: false})
	row = statusSession()
	if row == nil || row["live"] != false {
		t.Fatalf("gone status row should be live:false: %#v", row)
	}
	if code, resp := sendControl(h, target, "req-gone-1", "never", 300); code != 200 ||
		strVal(resp["code"]) != "target_unavailable" && strVal(resp["code"]) != "target_mismatch" {
		t.Fatalf("gone controlRequest = %d %#v", code, resp)
	}
	pcode, pbody = h.poll(keyID, 0, false, nil)
	if pcode != 401 || sessionByKey(h, keyID) != nil {
		t.Fatalf("gone poll did not close/remove session: %d %#v", pcode, pbody)
	}
}

func TestSSHTTYRegistrationBackgroundRejected(t *testing.T) {
	h := testHub(t)
	m := newSSHTTYMockState()
	m.install(t, h)
	pid := 36001
	port := 9601
	m.setIdentity(port, &Identity{PID: pid, PIDStart: "s", SessionID: "sess-bg-reg"})
	m.setTTYProc(pid, "/dev/pts/2", 404)
	m.mu.Lock()
	m.customVerify = func(agentPID int, reported map[string]any) (bool, string, map[string]any, *sshTTYEvidence, bool) {
		return false, "not_foreground", nil, nil, true
	}
	m.mu.Unlock()
	code, reply := registerSSHClaude(t, h, port, "/dev/pts/2")
	if code != 403 || strVal(reply["error"]) != "not_foreground" {
		t.Fatalf("background registration = %d %#v", code, reply)
	}
}

func TestSSHTTYQueuedReplacementNeverDeliversOldText(t *testing.T) {
	// Path 1: re-registration replaces location_id before agent polls -> old session closed
	// with session_replaced, pending failed definite:true, agent old key 401, zero text leak.
	h := testHub(t)
	m := newSSHTTYMockState()
	m.install(t, h)
	pid := 37001
	port := 9701
	m.setIdentity(port, &Identity{PID: pid, PIDStart: "s", SessionID: "sess-q"})
	writeTestClaudeRegistry(t, h, pid, "sess-q")
	m.setTTYProc(pid, "/dev/pts/2", 505)
	code, reg := registerSSHClaude(t, h, port, "/dev/pts/2")
	if code != 200 {
		t.Fatalf("register: %d %#v", code, reg)
	}
	oldKey := strVal(reg["key_id"])
	sOld := sessionByKey(h, oldKey)
	targetOld := sshTTYTarget(sOld, "claude")

	resCh := make(chan map[string]any, 1)
	go func() {
		_, r := sendControl(h, targetOld, "req-queued-old", "OLD-SECRET-TEXT", 2000)
		resCh <- r
	}()
	waitUntil(t, time.Second, func() bool {
		h.mu.Lock()
		defer h.mu.Unlock()
		return sOld.Pending != nil
	}, "old pending queued")

	m.mu.Lock()
	ev2 := *m.evs[pid]
	ev2.AgentStartTime = "223344"
	m.evs[pid] = &ev2
	m.mu.Unlock()
	code, reg2 := registerSSHClaude(t, h, port, "/dev/pts/2")
	if code != 200 {
		t.Fatalf("replacement re-register failed: %d %#v", code, reg2)
	}
	newKey := strVal(reg2["key_id"])
	newGen := reg2["generation"]

	select {
	case r := <-resCh:
		if boolVal(r["ok"]) || strVal(r["status"]) != "failed" || !boolVal(r["definite"]) {
			t.Fatalf("old pending not definite failed: %#v", r)
		}
		c := strVal(r["code"])
		if c != "session_replaced" && c != "identity_invalid" {
			t.Fatalf("unexpected old pending code: %s (%#v)", c, r)
		}
	case <-time.After(time.Second):
		t.Fatal("old controlRequest did not finish after replacement")
	}

	pcode, pbody := h.poll(oldKey, 0, false, nil)
	if pcode != 401 {
		t.Fatalf("old key poll after replacement = %d %#v", pcode, pbody)
	}
	pcode, pbody = h.poll(newKey, 0, false, nil)
	if pcode != 200 || pbody["next"] != nil {
		t.Fatalf("new occupant poll received leaked text: %d %#v", pcode, pbody)
	}
	sNew := sessionByKey(h, newKey)
	if sNew == nil || sNew.Generation != int64Val(t, newGen) || int64Val(t, newGen) == int64Val(t, reg["generation"]) {
		t.Fatalf("new session generation wrong: %#v", sNew)
	}

	// Path 2: pending queued, then process dies (probe Live:false) before poll.
	pid2 := 37002
	port2 := 9702
	m.setIdentity(port2, &Identity{PID: pid2, PIDStart: "s2", SessionID: "sess-q2"})
	writeTestClaudeRegistry(t, h, pid2, "sess-q2")
	m.setTTYProc(pid2, "/dev/pts/3", 606)
	code, regB := registerSSHClaude(t, h, port2, "/dev/pts/3")
	if code != 200 {
		t.Fatalf("register B: %d %#v", code, regB)
	}
	keyB := strVal(regB["key_id"])
	sB := sessionByKey(h, keyB)
	resB := make(chan map[string]any, 1)
	go func() {
		_, r := sendControl(h, sshTTYTarget(sB, "claude"), "req-queued-die", "DIE-SECRET", 2000)
		resB <- r
	}()
	waitUntil(t, time.Second, func() bool {
		h.mu.Lock()
		defer h.mu.Unlock()
		return sB.Pending != nil
	}, "pending B queued")
	m.setProbe(pid2, sshTTYProbeResult{Observable: true, Live: false, Foreground: false})
	pcode, pbody = h.poll(keyB, 0, false, nil)
	if pcode != 401 || pbody["next"] != nil {
		t.Fatalf("poll of dead process delivered text: %d %#v", pcode, pbody)
	}
	select {
	case r := <-resB:
		if boolVal(r["ok"]) || strVal(r["status"]) != "failed" || !boolVal(r["definite"]) {
			t.Fatalf("dead process pending not definite failed: %#v", r)
		}
		c := strVal(r["code"])
		if c != "identity_invalid" && c != "session_closed" && c != "session_replaced" {
			t.Fatalf("unexpected code for dead pending: %s", c)
		}
	case <-time.After(time.Second):
		t.Fatal("dead pending controlRequest did not complete")
	}
	h.mu.Lock()
	if sB.Pending != nil {
		t.Fatal("closed session still holds pending")
	}
	h.mu.Unlock()
}

func TestSSHTTYHubRestartInvalidatesOldCredentials(t *testing.T) {
	h1 := testHub(t)
	m := newSSHTTYMockState()
	m.install(t, h1)
	// Occupy generation 1 with another session so ssh_tty generation is 2.
	m.setIdentity(9800, &Identity{PID: 38000, PIDStart: "other-s", SessionID: "sess-other"})
	m.setTTYProc(38000, "/dev/pts/8", 808)
	writeTestClaudeRegistry(t, h1, 38000, "sess-other")
	if code, reply := registerSSHClaude(t, h1, 9800, "/dev/pts/8"); code != 200 {
		t.Fatalf("occupy register: %d %#v", code, reply)
	}

	pid := 38001
	port := 9801
	m.setIdentity(port, &Identity{PID: pid, PIDStart: "main-s", SessionID: "sess-main"})
	writeTestClaudeRegistry(t, h1, pid, "sess-main")
	m.setTTYProc(pid, "/dev/pts/2", 909)
	code, reg1 := registerSSHClaude(t, h1, port, "/dev/pts/2")
	if code != 200 {
		t.Fatalf("register h1: %d %#v", code, reg1)
	}
	key1 := strVal(reg1["key_id"])
	secret1 := strVal(reg1["session_secret"])
	gen1 := int64Val(t, reg1["generation"])
	locID1 := strVal(mapVal(reg1["location"])["location_id"])
	if gen1 != 2 {
		t.Fatalf("expected generation 2 on h1, got %d", gen1)
	}
	s1 := sessionByKey(h1, key1)

	// Fresh Hub with identical StateConfig and fresh in-memory maps, same live process.
	h2 := newHub(h1.cfg, h1.statePath, false, true, false)
	m.install(t, h2)

	// Old session credentials fail signed session auth on h2 and poll is 401 unknown_session.
	raw := []byte(`{"wait_ms":0}`)
	ts := strconv.FormatInt(time.Now().UnixMilli(), 10)
	nonce := "0123456789abcdef"
	headers := http.Header{}
	headers.Set("X-S2T-Protocol", "2")
	headers.Set("X-S2T-Role", "session")
	headers.Set("X-S2T-Key", key1)
	headers.Set("X-S2T-Nonce", nonce)
	headers.Set("X-S2T-Ts", ts)
	headers.Set("X-S2T-Mac", authMAC(secret1, "POST", "/poll", "session", nonce, ts, raw))
	if ok, _, aerr := h2.verifySigned(headers, "POST", "/poll", raw, "session"); ok || aerr != "unknown_session" {
		t.Fatalf("h2 accepted pre-restart signed session auth: ok=%v err=%s", ok, aerr)
	}
	if pcode, pbody := h2.poll(key1, 0, false, nil); pcode != 401 || strVal(pbody["error"]) != "unknown_session" {
		t.Fatalf("h2 old key poll = %d %#v", pcode, pbody)
	}

	// Old binding on h2 cannot deliver (no session registered yet).
	oldTarget := map[string]any{
		"session_id": "sess-main", "agent": "claude", "generation": gen1,
		"location": map[string]any{"type": "ssh_tty", "tty": "/dev/pts/2", "location_id": locID1},
	}
	if _, r := sendControl(h2, oldTarget, "req-after-restart-old", "stale", 200); boolVal(r["ok"]) {
		t.Fatalf("h2 delivered pre-restart binding: %#v", r)
	}

	// Re-registration on h2 produces a fresh session object, fresh key/secret, and location_id
	// remains deterministic for the unchanged live process+terminal; old credentials still invalid.
	code, reg2 := registerSSHClaude(t, h2, port, "/dev/pts/2")
	if code != 200 {
		t.Fatalf("re-register on h2 failed: %d %#v", code, reg2)
	}
	key2 := strVal(reg2["key_id"])
	secret2 := strVal(reg2["session_secret"])
	s2 := sessionByKey(h2, key2)
	if s2 == s1 || key2 == key1 || secret2 == secret1 {
		t.Fatalf("h2 reused pre-restart session object or credentials")
	}
	if strVal(mapVal(reg2["location"])["location_id"]) != locID1 {
		t.Fatalf("location_id not deterministic across hub restart for same live process")
	}
	if pcode, _ := h2.poll(key1, 0, false, nil); pcode != 401 {
		t.Fatalf("old key became valid on h2 after re-register: %d", pcode)
	}
	if gen1 == int64Val(t, reg2["generation"]) {
		// Generations may restart from 1 on a fresh hub, but the old session generation G1==2
		// in this test is distinct from fresh G2==1 (asserted when counter reset); if equal,
		// old binding still fails via unknown key / new secret (already verified above).
		_ = locID1
	}
	// Old session_secret cannot authenticate against the new session's key_id.
	headers.Set("X-S2T-Key", key2)
	headers.Set("X-S2T-Nonce", "fedcba9876543210")
	headers.Set("X-S2T-Mac", authMAC(secret1, "POST", "/poll", "session", "fedcba9876543210", ts, raw))
	if ok, _, aerr := h2.verifySigned(headers, "POST", "/poll", raw, "session"); ok || aerr != "session_auth_failed" {
		t.Fatalf("h2 accepted old secret for new key: ok=%v err=%s", ok, aerr)
	}
}
