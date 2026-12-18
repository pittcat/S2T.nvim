package main

import (
	"bufio"
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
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
)

var (
	nonceRe     = regexp.MustCompile(`^[A-Za-z0-9_-]{8,128}$`)
	challengeRe = regexp.MustCompile(`^[A-Za-z0-9_-]{8,128}$`)
	hexRe       = regexp.MustCompile(`^[0-9a-fA-F]{16,256}$`)
)

// ---------- crypto ----------
func bodySHA256(raw []byte) string {
	sum := sha256.Sum256(raw)
	return hex.EncodeToString(sum[:])
}

func authCanonical(method, path, role, nonce, ts string, raw []byte) string {
	return strings.Join([]string{
		"s2t-receiver-v2", strings.ToUpper(method), path, role, nonce, ts, bodySHA256(raw),
	}, "\n")
}

func authMAC(secret, method, path, role, nonce, ts string, raw []byte) string {
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte(authCanonical(method, path, role, nonce, ts, raw)))
	return hex.EncodeToString(mac.Sum(nil))
}

func healthProof(secret, challenge string) string {
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte("s2t-health-v2\n" + challenge))
	return hex.EncodeToString(mac.Sum(nil))
}

func connProof(secret, challenge string) string {
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte("s2t-conn-v2\n" + challenge))
	return hex.EncodeToString(mac.Sum(nil))
}

func randomHex(n int) string {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		// Fallback unlikely; use time-based bytes.
		for i := range b {
			b[i] = byte(time.Now().UnixNano() >> (uint(i) * 8))
		}
	}
	return hex.EncodeToString(b)
}

func constantTimeEqual(a, b string) bool {
	return hmac.Equal([]byte(a), []byte(b))
}

// ---------- JSON value helpers ----------
func strVal(v any) string {
	switch x := v.(type) {
	case string:
		return x
	case float64:
		return strconv.FormatFloat(x, 'f', -1, 64)
	case int:
		return strconv.Itoa(x)
	case bool:
		return strconv.FormatBool(x)
	case nil:
		return ""
	default:
		return fmt.Sprint(x)
	}
}

func intVal(v any) int {
	switch x := v.(type) {
	case float64:
		return int(x)
	case int:
		return x
	case string:
		n, _ := strconv.Atoi(x)
		return n
	default:
		return 0
	}
}

func boolVal(v any) bool {
	b, _ := v.(bool)
	return b
}

func mapVal(v any) map[string]any {
	m, _ := v.(map[string]any)
	return m
}

func targetVersionEqual(a, b any) bool {
	return strVal(a) == strVal(b)
}

// ---------- OS identity ----------
func pidAlive(pid int) bool {
	if pid <= 0 {
		return false
	}
	err := syscall.Kill(pid, 0)
	return err == nil || err == syscall.EPERM
}

func psRun(timeout time.Duration, name string, args ...string) string {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	out, err := exec.CommandContext(ctx, name, args...).Output()
	if err != nil {
		return ""
	}
	return string(out)
}

func pidUID(pid int) (int, bool) {
	out := strings.TrimSpace(psRun(1500*time.Millisecond, "/bin/ps", "-o", "uid=", "-p", strconv.Itoa(pid)))
	if out == "" {
		return 0, false
	}
	n, err := strconv.Atoi(out)
	if err != nil {
		return 0, false
	}
	return n, true
}

func psEnvIdentity(pid int) map[string]string {
	out := psRun(1500*time.Millisecond, "/bin/ps", "eww", "-p", strconv.Itoa(pid))
	wanted := map[string]bool{"CMUX_SURFACE_ID": true, "CMUX_WORKSPACE_ID": true, "CMUX_TAB_ID": true}
	found := map[string]string{}
	for _, tok := range strings.Fields(out) {
		key, value, ok := strings.Cut(tok, "=")
		if ok && wanted[key] {
			found[key] = value
		}
	}
	return found
}

func parentPID(pid int) (int, bool) {
	out := strings.TrimSpace(psRun(1500*time.Millisecond, "/bin/ps", "-o", "ppid=", "-p", strconv.Itoa(pid)))
	if out == "" {
		return 0, false
	}
	n, err := strconv.Atoi(out)
	if err != nil {
		return 0, false
	}
	return n, true
}

func lsofClientPIDs(clientPort int) []int {
	lsof := "/usr/sbin/lsof"
	if p, err := exec.LookPath("lsof"); err == nil {
		lsof = p
	}
	out := psRun(1500*time.Millisecond, lsof, "-nP", "-iTCP:"+strconv.Itoa(clientPort),
		"-sTCP:ESTABLISHED", "-Fpcu")
	type rec struct {
		pid int
		uid int
		cmd string
	}
	records := []rec{}
	var cur *rec
	flush := func() {
		if cur != nil && cur.pid > 0 {
			records = append(records, *cur)
		}
		cur = nil
	}
	for _, line := range strings.Split(out, "\n") {
		if line == "" {
			continue
		}
		kind, value := line[0], line[1:]
		switch kind {
		case 'p':
			flush()
			pid, err := strconv.Atoi(value)
			if err == nil {
				cur = &rec{pid: pid, uid: -1}
			}
		case 'u':
			if cur != nil {
				uid, err := strconv.Atoi(value)
				if err == nil {
					cur.uid = uid
				}
			}
		case 'c':
			if cur != nil {
				cur.cmd = value
			}
		}
	}
	flush()
	uid := os.Getuid()
	myPID := os.Getpid()
	var pids []int
	for _, r := range records {
		if r.pid == myPID {
			continue
		}
		if r.uid != -1 && r.uid != uid {
			continue
		}
		pids = append(pids, r.pid)
	}
	return pids
}

type Identity struct {
	PID           int    `json:"pid"`
	SessionID     string `json:"session_id"`
	SurfaceID     string `json:"surface_id"`
	WorkspaceID   string `json:"workspace_id"`
	Name          string `json:"name"`
	Cwd           string `json:"cwd"`
	ClaudeVersion string `json:"claude_version"`
}

type registryEntry struct {
	PID       int    `json:"pid"`
	SessionID string `json:"sessionId"`
	Name      string `json:"name"`
	Kind      string `json:"kind"`
	Cwd       string `json:"cwd"`
	Version   string `json:"version"`
}

func readRegistry(sessionsDir string, pid int) *registryEntry {
	path := filepath.Join(sessionsDir, fmt.Sprintf("%d.json", pid))
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var entry registryEntry
	if err := json.Unmarshal(raw, &entry); err != nil {
		return nil
	}
	if entry.PID != pid || entry.Kind != "interactive" || entry.SessionID == "" {
		return nil
	}
	return &entry
}

// ---------- Hub types ----------
type Pending struct {
	RequestID     string
	TargetVersion any
	Action        string
	Text          string
	Delivered     bool
	CreatedAt     time.Time
	Done          chan struct{}
	Response      map[string]any
}

type Session struct {
	PID                 int
	SessionID           string
	SurfaceID           string
	WorkspaceID         string
	Name                string
	Cwd                 string
	ClaudeVersion       string
	KeyID               string
	KeyAliases          []string
	Secret              string
	LegacyToken         string
	RegisteredAt        time.Time
	UpdatedAt           time.Time
	LastPoll            time.Time
	CredentialExpiresAt time.Time
	Pending             *Pending
	Waiting             bool
	Closed              bool
	Notify              chan struct{}
	Draining            bool
}

type Hub struct {
	cfg           StateConfig
	statePath     string
	testFaults    bool
	legacyCompat  bool
	managed       bool
	mu            sync.Mutex
	sessionsByKey map[string]*Session
	sessionsByPID map[int]*Session
	legacyTokens  map[string]string
	seenNonces    map[string]time.Time
	draining      bool
	faultDrops    int
	server        *httpServer
	janitorStop   chan struct{}
	janitorOnce   sync.Once
	// test hooks used only by unit tests to inject identity/liveness for concurrency tests
	testIdentityHook func(clientPort int) (*Identity, string)
	testLiveHook     func(*Session) bool
}

func newHub(cfg StateConfig, statePath string, testFaults, managed, legacyCompat bool) *Hub {
	return &Hub{
		cfg:           cfg,
		statePath:     statePath,
		testFaults:    testFaults,
		managed:       managed,
		legacyCompat:  legacyCompat,
		sessionsByKey: map[string]*Session{},
		sessionsByPID: map[int]*Session{},
		legacyTokens:  map[string]string{},
		seenNonces:    map[string]time.Time{},
		janitorStop:   make(chan struct{}),
	}
}

func (h *Hub) setServer(s *httpServer) {
	h.mu.Lock()
	h.server = s
	h.mu.Unlock()
}

func (h *Hub) notifyLocked(s *Session) {
	if s.Notify != nil {
		close(s.Notify)
	}
	s.Notify = make(chan struct{})
}

func (h *Hub) identifyClientSession(clientPort int) (*Identity, string) {
	if h.testIdentityHook != nil {
		return h.testIdentityHook(clientPort)
	}
	uid := os.Getuid()
	for _, pid := range lsofClientPIDs(clientPort) {
		if v, ok := pidUID(pid); !ok || v != uid {
			continue
		}
		seen := map[int]bool{}
		probe := pid
		for probe > 1 && !seen[probe] && len(seen) < 6 {
			seen[probe] = true
			reg := readRegistry(h.cfg.ClaudeSessionsDir, probe)
			if reg != nil && pidAlive(probe) {
				if v, ok := pidUID(probe); ok && v == uid {
					env := psEnvIdentity(probe)
					surface := env["CMUX_SURFACE_ID"]
					if surface == "" {
						return nil, "not_in_cmux"
					}
					return &Identity{
						PID:           probe,
						SessionID:     reg.SessionID,
						SurfaceID:     surface,
						WorkspaceID:   env["CMUX_WORKSPACE_ID"],
						Name:          reg.Name,
						Cwd:           reg.Cwd,
						ClaudeVersion: reg.Version,
					}, ""
				}
			}
			next, ok := parentPID(probe)
			if !ok {
				break
			}
			probe = next
		}
	}
	return nil, ""
}

func (h *Hub) envMatchesIdentity(s *Session) bool {
	env := psEnvIdentity(s.PID)
	if env["CMUX_SURFACE_ID"] != s.SurfaceID {
		return false
	}
	if s.WorkspaceID != "" && env["CMUX_WORKSPACE_ID"] != s.WorkspaceID {
		return false
	}
	return true
}

func (h *Hub) sessionLiveLocked(s *Session, now time.Time, full bool) bool {
	if s.Closed {
		return false
	}
	if h.testLiveHook != nil {
		return h.testLiveHook(s)
	}
	if !pidAlive(s.PID) {
		return false
	}
	reg := readRegistry(h.cfg.ClaudeSessionsDir, s.PID)
	if reg == nil || reg.SessionID != s.SessionID {
		return false
	}
	if now.Sub(s.LastPoll) > time.Duration(h.cfg.SessionExpiryMs)*time.Millisecond {
		return false
	}
	if full {
		if uid, ok := pidUID(s.PID); !ok || uid != os.Getuid() {
			return false
		}
		if !h.envMatchesIdentity(s) {
			return false
		}
	}
	return true
}

func channelClosed(ch chan struct{}) bool {
	if ch == nil {
		return false
	}
	select {
	case <-ch:
		return true
	default:
		return false
	}
}

func (h *Hub) removeSessionRecordLocked(s *Session, reason string) {
	if s.Closed {
		return
	}
	s.Closed = true
	for _, key := range s.KeyAliases {
		if h.sessionsByKey[key] == s {
			delete(h.sessionsByKey, key)
		}
	}
	if s.LegacyToken != "" && h.legacyTokens[s.LegacyToken] == s.KeyID {
		delete(h.legacyTokens, s.LegacyToken)
	}
	if h.sessionsByPID[s.PID] == s {
		delete(h.sessionsByPID, s.PID)
	}
	if s.Pending != nil && !channelClosed(s.Pending.Done) {
		if s.Pending.Delivered {
			s.Pending.Response = canonicalResponse(s.Pending, false, "unknown", false, "receipt_lost", "")
		} else {
			s.Pending.Response = canonicalResponse(s.Pending, false, "failed", true, reason,
				"目标会话已关闭，未确认写入")
		}
		close(s.Pending.Done)
	}
	h.notifyLocked(s)
}

// ---------- auth ----------
func (h *Hub) rememberNonce(role, nonce string, now time.Time) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	if len(h.seenNonces) > 4096 {
		cutoff := now.Add(-2 * time.Duration(h.cfg.AuthSkewMs) * time.Millisecond)
		for k, exp := range h.seenNonces {
			if exp.Before(cutoff) {
				delete(h.seenNonces, k)
			}
		}
	}
	key := role + ":" + nonce
	if existing, ok := h.seenNonces[key]; ok && !existing.Before(now) {
		return false
	}
	h.seenNonces[key] = now.Add(2 * time.Duration(h.cfg.AuthSkewMs) * time.Millisecond)
	return true
}

type authInfo struct {
	role  string
	keyID string
}

func (h *Hub) verifySigned(headers http.Header, method, path string, raw []byte, expectedRole string) (bool, *authInfo, string) {
	if headers.Get("X-S2T-Protocol") != strconv.Itoa(protocolVersion) {
		return false, nil, "auth_required"
	}
	role := strings.TrimSpace(headers.Get("X-S2T-Role"))
	if role != expectedRole {
		return false, nil, "invalid_role"
	}
	nonce := strings.TrimSpace(headers.Get("X-S2T-Nonce"))
	ts := strings.TrimSpace(headers.Get("X-S2T-Ts"))
	mac := strings.ToLower(strings.TrimSpace(headers.Get("X-S2T-Mac")))
	if !nonceRe.MatchString(nonce) || !hexRe.MatchString(mac) {
		return false, nil, "invalid_auth"
	}
	tsMs, err := strconv.ParseInt(ts, 10, 64)
	if err != nil {
		return false, nil, "invalid_auth"
	}
	nowMs := time.Now().UnixMilli()
	if int64Abs(nowMs-tsMs) > int64(h.cfg.AuthSkewMs) {
		return false, nil, "auth_expired"
	}
	keyID := ""
	switch role {
	case "control":
		if !constantTimeEqual(mac, authMAC(h.cfg.ControlToken, method, path, role, nonce, ts, raw)) {
			return false, nil, "control_auth_failed"
		}
	case "bootstrap":
		if !constantTimeEqual(mac, authMAC(h.cfg.BootstrapToken, method, path, role, nonce, ts, raw)) {
			return false, nil, "bootstrap_auth_failed"
		}
	case "session":
		keyID = strings.TrimSpace(headers.Get("X-S2T-Key"))
		if keyID == "" {
			return false, nil, "unknown_session"
		}
		h.mu.Lock()
		s := h.sessionsByKey[keyID]
		if s == nil {
			h.mu.Unlock()
			return false, nil, "unknown_session"
		}
		if s.Closed {
			h.mu.Unlock()
			return false, nil, "session_closed"
		}
		if nowMs > s.CredentialExpiresAt.UnixMilli() {
			h.mu.Unlock()
			return false, nil, "session_expired"
		}
		secret := s.Secret
		h.mu.Unlock()
		if !constantTimeEqual(mac, authMAC(secret, method, path, role, nonce, ts, raw)) {
			return false, nil, "session_auth_failed"
		}
	default:
		return false, nil, "invalid_role"
	}
	if !h.rememberNonce(role, nonce, time.Now()) {
		return false, nil, "replay_detected"
	}
	return true, &authInfo{role: role, keyID: keyID}, ""
}

func int64Abs(v int64) int64 {
	if v < 0 {
		return -v
	}
	return v
}

// ---------- registration ----------
func (h *Hub) register(bootstrapToken string, clientPort int, legacy bool) (int, map[string]any) {
	if !constantTimeEqual(bootstrapToken, h.cfg.BootstrapToken) {
		code := "bootstrap_auth_failed"
		if legacy {
			code = "invalid_bootstrap_token"
		}
		return 401, map[string]any{"ok": false, "error": code}
	}
	identity, reason := h.identifyClientSession(clientPort)
	if reason == "not_in_cmux" {
		return 403, map[string]any{"ok": false, "error": "not_in_cmux"}
	}
	if identity == nil {
		return 403, map[string]any{"ok": false, "error": "identity_unavailable"}
	}
	now := time.Now()
	h.mu.Lock()
	defer h.mu.Unlock()
	existing := h.sessionsByPID[identity.PID]
	sameIdentity := existing != nil && !existing.Closed &&
		existing.SessionID == identity.SessionID &&
		existing.SurfaceID == identity.SurfaceID &&
		existing.WorkspaceID == identity.WorkspaceID &&
		h.sessionLiveLocked(existing, now, true)
	if existing != nil && !sameIdentity {
		h.removeSessionRecordLocked(existing, "session_replaced")
	}
	keyID := randomHex(12)
	secret := randomHex(24)
	legacyToken := ""
	if legacy {
		legacyToken = randomHex(24)
	}
	var s *Session
	if sameIdentity {
		s = existing
		if legacy && s.LegacyToken != "" && h.legacyTokens[s.LegacyToken] == s.KeyID {
			delete(h.legacyTokens, s.LegacyToken)
		}
		s.KeyAliases = append(s.KeyAliases, keyID)
		s.KeyID = keyID
		s.Secret = secret
		s.CredentialExpiresAt = now.Add(time.Duration(h.cfg.CredentialTTLMs) * time.Millisecond)
		s.LastPoll = now
		s.UpdatedAt = now
		s.Name = identity.Name
		s.Cwd = identity.Cwd
		s.ClaudeVersion = identity.ClaudeVersion
		h.sessionsByKey[keyID] = s
		if legacyToken != "" {
			s.LegacyToken = legacyToken
			h.legacyTokens[legacyToken] = keyID
		}
	} else {
		s = &Session{
			PID:                 identity.PID,
			SessionID:           identity.SessionID,
			SurfaceID:           identity.SurfaceID,
			WorkspaceID:         identity.WorkspaceID,
			Name:                identity.Name,
			Cwd:                 identity.Cwd,
			ClaudeVersion:       identity.ClaudeVersion,
			KeyID:               keyID,
			KeyAliases:          []string{keyID},
			Secret:              secret,
			LegacyToken:         legacyToken,
			RegisteredAt:        now,
			UpdatedAt:           now,
			LastPoll:            now,
			CredentialExpiresAt: now.Add(time.Duration(h.cfg.CredentialTTLMs) * time.Millisecond),
			Notify:              make(chan struct{}),
		}
		h.sessionsByKey[keyID] = s
		h.sessionsByPID[identity.PID] = s
		if legacyToken != "" {
			h.legacyTokens[legacyToken] = keyID
		}
	}
	reply := map[string]any{
		"ok":                       true,
		"protocol":                 protocolVersion,
		"key_id":                   keyID,
		"session_secret":           secret,
		"credential_expires_at_ms": s.CredentialExpiresAt.UnixMilli(),
		"server_wait_max_ms":       h.cfg.ServerWaitMaxMs,
		"session_expires_ms":       h.cfg.SessionExpiryMs,
	}
	if legacy {
		reply["token"] = legacyToken
	}
	return 200, reply
}

func (h *Hub) resolveLegacyTokenLocked(token string) (string, int, map[string]any) {
	keyID, ok := h.legacyTokens[token]
	if !ok {
		return "", 401, map[string]any{"ok": false, "error": "unknown_session"}
	}
	s := h.sessionsByKey[keyID]
	if s == nil || s.Closed {
		return "", 401, map[string]any{"ok": false, "error": "session_closed"}
	}
	return keyID, 200, nil
}

// ---------- poll ----------
func (h *Hub) deliverPendingLocked(p *Pending) map[string]any {
	p.Delivered = true
	item := map[string]any{
		"request_id":     p.RequestID,
		"target_version": p.TargetVersion,
		"action":         p.Action,
		"text":           p.Text,
	}
	p.Text = ""
	return item
}

func nextNilResponse() map[string]any {
	return map[string]any{"ok": true, "next": nil}
}

func (h *Hub) poll(keyID string, waitMs int, legacy bool, disconnect <-chan struct{}) (int, map[string]any) {
	now := time.Now()
	h.mu.Lock()
	s := h.sessionsByKey[keyID]
	if s == nil {
		h.mu.Unlock()
		return 401, map[string]any{"ok": false, "error": "unknown_session"}
	}
	if s.Closed {
		h.mu.Unlock()
		return 401, map[string]any{"ok": false, "error": "session_closed"}
	}
	if !legacy && now.UnixMilli() > s.CredentialExpiresAt.UnixMilli() {
		h.mu.Unlock()
		return 401, map[string]any{"ok": false, "error": "session_expired"}
	}
	if !h.sessionLiveLocked(s, now, false) {
		h.removeSessionRecordLocked(s, "session_closed")
		h.mu.Unlock()
		return 401, map[string]any{"ok": false, "error": "session_closed"}
	}
	if s.Waiting {
		h.mu.Unlock()
		return 409, map[string]any{"ok": false, "error": "poll_in_progress"}
	}
	if legacy || waitMs <= 0 || h.cfg.ServerWaitMaxMs <= 0 {
		waitMs = 0
	} else if waitMs > h.cfg.ServerWaitMaxMs {
		waitMs = h.cfg.ServerWaitMaxMs
	}
	s.LastPoll = now
	s.UpdatedAt = now
	if s.Pending != nil && !s.Pending.Delivered {
		item := h.deliverPendingLocked(s.Pending)
		h.mu.Unlock()
		return 200, map[string]any{"ok": true, "next": item}
	}
	if s.Pending != nil && s.Pending.Delivered {
		h.mu.Unlock()
		return 200, nextNilResponse()
	}
	if waitMs <= 0 {
		h.mu.Unlock()
		return 200, nextNilResponse()
	}
	s.Waiting = true
	deadline := time.Now().Add(time.Duration(waitMs) * time.Millisecond)
	lastCheck := time.Now()
	waitingResult := func(status int, body map[string]any) (int, map[string]any) {
		if !s.Closed {
			s.Waiting = false
		}
		h.mu.Unlock()
		return status, body
	}
	for {
		if h.sessionsByKey[keyID] != s || s.Closed {
			return waitingResult(401, map[string]any{"ok": false, "error": "session_closed"})
		}
		now = time.Now()
		if time.Since(lastCheck) >= 500*time.Millisecond {
			lastCheck = now
			if !h.sessionLiveLocked(s, now, false) {
				h.removeSessionRecordLocked(s, "session_closed")
				s.Waiting = false
				h.mu.Unlock()
				return 401, map[string]any{"ok": false, "error": "session_closed"}
			}
		}
		if s.Pending != nil && !s.Pending.Delivered {
			if !h.sessionLiveLocked(s, now, true) {
				h.removeSessionRecordLocked(s, "identity_invalid")
				s.Waiting = false
				h.mu.Unlock()
				return 401, map[string]any{"ok": false, "error": "session_closed"}
			}
			item := h.deliverPendingLocked(s.Pending)
			s.Waiting = false
			h.mu.Unlock()
			return 200, map[string]any{"ok": true, "next": item}
		}
		if s.Pending != nil && s.Pending.Delivered {
			return waitingResult(200, nextNilResponse())
		}
		if s.Draining {
			s.LastPoll = time.Now()
			s.UpdatedAt = s.LastPoll
			return waitingResult(200, nextNilResponse())
		}
		remaining := time.Until(deadline)
		if remaining <= 0 {
			s.LastPoll = time.Now()
			s.UpdatedAt = s.LastPoll
			return waitingResult(200, nextNilResponse())
		}
		ch := s.Notify
		h.mu.Unlock()
		waitSlice := remaining
		if waitSlice > 250*time.Millisecond {
			waitSlice = 250 * time.Millisecond
		}
		timer := time.NewTimer(waitSlice)
		disconnected := false
		select {
		case <-ch:
		case <-timer.C:
		case <-disconnect:
			disconnected = true
		}
		if !timer.Stop() {
			select {
			case <-timer.C:
			default:
			}
		}
		h.mu.Lock()
		if disconnected {
			if h.sessionsByKey[keyID] == s && !s.Closed {
				s.Waiting = false
			}
			h.mu.Unlock()
			return 200, nextNilResponse()
		}
	}
}

// ---------- result ----------
func (h *Hub) result(keyID string, body map[string]any) (int, map[string]any) {
	h.mu.Lock()
	defer h.mu.Unlock()
	s := h.sessionsByKey[keyID]
	if s == nil {
		return 401, map[string]any{"ok": false, "error": "unknown_session"}
	}
	if s.Closed {
		return 401, map[string]any{"ok": false, "error": "session_closed"}
	}
	pending := s.Pending
	if pending == nil {
		return 200, map[string]any{"ok": false, "error": "no_pending_request"}
	}
	if !pending.Delivered {
		return 200, map[string]any{"ok": false, "error": "request_not_delivered"}
	}
	if channelClosed(pending.Done) || pending.Response != nil {
		return 200, map[string]any{"ok": true, "ignored": true, "reason": "duplicate_result"}
	}
	if strVal(body["request_id"]) != pending.RequestID ||
		!targetVersionEqual(body["target_version"], pending.TargetVersion) ||
		strVal(body["action"]) != pending.Action {
		return 400, map[string]any{"ok": false, "error": "request_mismatch"}
	}
	if h.testFaults && h.faultDrops > 0 {
		h.faultDrops--
		return 200, map[string]any{"ok": true}
	}
	ok := boolVal(body["ok"])
	status := ""
	if v, exists := body["status"]; exists && v != nil {
		status = strVal(v)
	}
	definite := true
	if v, exists := body["definite"]; exists && v != nil {
		if b, isBool := v.(bool); isBool {
			definite = b
		} else {
			definite = strVal(v) != "false" && strVal(v) != ""
		}
	} else {
		definite = status != "unknown"
	}
	code := ""
	if v, exists := body["code"]; exists && v != nil {
		code = strVal(v)
	}
	message := ""
	if v, exists := body["message"]; exists && v != nil {
		message = strVal(v)
	}
	pending.Response = canonicalResponse(pending, ok, status, definite, code, message)
	close(pending.Done)
	s.UpdatedAt = time.Now()
	return 200, map[string]any{"ok": true}
}

// ---------- control request ----------
func (h *Hub) findLiveSessionLocked(target map[string]any, now time.Time) (*Session, string) {
	sessionID, ok := target["session_id"].(string)
	if !ok || sessionID == "" {
		return nil, "invalid_target"
	}
	reqSurface := strVal(target["surface_id"])
	reqWorkspace := strVal(target["workspace_id"])
	var matchedBySurface *Session
	seen := map[*Session]bool{}
	for _, s := range h.sessionsByKey {
		if seen[s] {
			continue
		}
		seen[s] = true
		if s.Closed || !h.sessionLiveLocked(s, now, false) {
			continue
		}
		if s.SessionID != sessionID {
			continue
		}
		if reqSurface != "" && s.SurfaceID != reqSurface {
			matchedBySurface = s
			continue
		}
		if reqWorkspace != "" && s.WorkspaceID != "" && s.WorkspaceID != reqWorkspace {
			continue
		}
		return s, ""
	}
	if matchedBySurface != nil {
		return nil, "target_mismatch"
	}
	return nil, "target_unavailable"
}

func (h *Hub) controlRequest(body map[string]any, disconnect <-chan struct{}) (int, map[string]any) {
	requestID, _ := body["request_id"].(string)
	target := mapVal(body["target"])
	targetVersion, hasTV := body["target_version"]
	action := strVal(body["action"])
	text, textOK := body["text"].(string)
	if requestID == "" || target == nil || !hasTV || targetVersion == nil ||
		(action != "fill" && action != "submit") || !textOK || strings.TrimSpace(text) == "" {
		return 400, map[string]any{
			"ok": false, "status": "failed", "definite": true,
			"code": "invalid_request", "request_id": body["request_id"],
			"target_version": body["target_version"], "action": body["action"],
			"message": "接收端收到无效的请求参数",
		}
	}
	timeoutMs := 4000
	if v, ok := body["timeout_ms"]; ok {
		if n, isNum := v.(float64); isNum {
			timeoutMs = int(n)
		} else if n, err := strconv.Atoi(strVal(v)); err == nil {
			timeoutMs = n
		}
	}
	if timeoutMs < 100 {
		timeoutMs = 100
	}
	if timeoutMs > 60000 {
		timeoutMs = 60000
	}
	now := time.Now()
	h.mu.Lock()
	if h.draining {
		h.mu.Unlock()
		return 200, map[string]any{
			"ok": false, "status": "failed", "definite": true,
			"code": "hub_draining", "request_id": requestID,
			"target_version": targetVersion, "action": action,
			"message": "本地接收端正在切换或停止，未发送；请稍后重新确认",
		}
	}
	s, reason := h.findLiveSessionLocked(target, now)
	if s == nil {
		h.mu.Unlock()
		return 200, map[string]any{
			"ok": false, "status": "failed", "definite": true,
			"code": reason, "request_id": requestID,
			"target_version": targetVersion, "action": action,
			"message": "目标会话不可用或身份不匹配，已停止写入",
		}
	}
	if s.Pending != nil {
		h.mu.Unlock()
		return 200, map[string]any{
			"ok": false, "status": "failed", "definite": false,
			"code": "in_flight", "request_id": requestID,
			"target_version": targetVersion, "action": action,
			"message": "该目标已有发送中的请求",
		}
	}
	pending := &Pending{
		RequestID:     requestID,
		TargetVersion: targetVersion,
		Action:        action,
		Text:          text,
		CreatedAt:     now,
		Done:          make(chan struct{}),
	}
	s.Pending = pending
	h.notifyLocked(s)
	h.mu.Unlock()

	timeout := time.NewTimer(time.Duration(timeoutMs) * time.Millisecond)
	defer timeout.Stop()
	ticker := time.NewTicker(100 * time.Millisecond)
	defer ticker.Stop()
	finished := false
	disconnectActive := disconnect
	for !finished {
		select {
		case <-pending.Done:
			finished = true
		case <-timeout.C:
			finished = true
		case <-ticker.C:
			if disconnectActive != nil {
				select {
				case <-disconnectActive:
					h.mu.Lock()
					delivered := pending.Delivered
					h.mu.Unlock()
					if delivered {
						disconnectActive = nil
					} else {
						finished = true
					}
				default:
				}
			}
		}
	}

	h.mu.Lock()
	var response map[string]any
	if !channelClosed(pending.Done) {
		if pending.Delivered {
			response = canonicalResponse(pending, false, "unknown", false, "receipt_lost", "")
		} else {
			response = canonicalResponse(pending, false, "failed", true, "target_timeout",
				"等待目标会话接收超时，未确认写入")
		}
		pending.Response = response
		close(pending.Done)
	} else {
		response = pending.Response
	}
	if s.Pending == pending {
		s.Pending = nil
	}
	pending.Text = ""
	h.mu.Unlock()
	return 200, response
}

// ---------- status / cleanup / drain ----------
func (h *Hub) status() map[string]any {
	now := time.Now()
	h.mu.Lock()
	defer h.mu.Unlock()
	sessions := make([]map[string]any, 0)
	seen := map[*Session]bool{}
	for _, s := range h.sessionsByKey {
		if s.Closed || seen[s] {
			continue
		}
		seen[s] = true
		var pendingID any
		var pendingAction any
		pendingDelivered := false
		if s.Pending != nil {
			pendingID = s.Pending.RequestID
			pendingAction = s.Pending.Action
			pendingDelivered = s.Pending.Delivered
		}
		age := int64(0)
		if d := now.Sub(s.LastPoll); d > 0 {
			age = d.Milliseconds()
		}
		sessions = append(sessions, map[string]any{
			"pid":                s.PID,
			"session_id":         s.SessionID,
			"surface_id":         s.SurfaceID,
			"workspace_id":       s.WorkspaceID,
			"name":               s.Name,
			"live":               h.sessionLiveLocked(s, now, false),
			"registered_at":      float64(s.RegisteredAt.UnixNano()) / 1e9,
			"updated_at":         float64(s.UpdatedAt.UnixNano()) / 1e9,
			"last_poll_age_ms":   age,
			"waiting":            s.Waiting,
			"pending_request_id": pendingID,
			"pending_action":     pendingAction,
			"pending_delivered":  pendingDelivered,
		})
	}
	return map[string]any{
		"ok":                 true,
		"service":            serviceName,
		"protocol":           protocolVersion,
		"version":            hubVersion,
		"backend":            "go",
		"instance_id":        h.cfg.InstanceID,
		"managed":            h.managed,
		"draining":           h.draining,
		"pid":                os.Getpid(),
		"port":               h.cfg.Port,
		"server_wait_max_ms": h.cfg.ServerWaitMaxMs,
		"session_expiry_ms":  h.cfg.SessionExpiryMs,
		"sessions":           sessions,
	}
}

func (h *Hub) cleanupSessions() int {
	removed := 0
	h.mu.Lock()
	now := time.Now()
	seen := map[*Session]bool{}
	for _, s := range h.sessionsByKey {
		if s.Closed || seen[s] {
			continue
		}
		seen[s] = true
		if !h.sessionLiveLocked(s, now, false) {
			h.removeSessionRecordLocked(s, "session_closed")
			removed++
		}
	}
	h.mu.Unlock()
	return removed
}

func (h *Hub) startJanitor() {
	h.janitorOnce.Do(func() {
		interval := time.Duration(h.cfg.CleanupIntervalMs) * time.Millisecond
		if interval <= 0 {
			interval = time.Second
		}
		go func() {
			ticker := time.NewTicker(interval)
			defer ticker.Stop()
			for {
				select {
				case <-h.janitorStop:
					return
				case <-ticker.C:
					h.cleanupSessions()
				}
			}
		}()
	})
}

func (h *Hub) stopJanitor() {
	select {
	case <-h.janitorStop:
	default:
		close(h.janitorStop)
	}
}

func (h *Hub) beginDrain(drainMs int, delay time.Duration) {
	h.mu.Lock()
	if h.draining && h.server != nil && h.server.draining {
		h.mu.Unlock()
		return
	}
	h.draining = true
	h.mu.Unlock()
	go func() {
		if delay > 0 {
			time.Sleep(delay)
		}
		deadline := time.Now().Add(time.Duration(drainMs) * time.Millisecond)
		for time.Now().Before(deadline) {
			h.mu.Lock()
			active := false
			for _, s := range h.sessionsByKey {
				if !s.Closed && s.Pending != nil {
					active = true
				}
				h.notifyLocked(s)
			}
			h.mu.Unlock()
			if !active {
				break
			}
			time.Sleep(50 * time.Millisecond)
		}
		h.mu.Lock()
		for _, s := range h.sessionsByKey {
			if s.Closed {
				continue
			}
			s.Draining = true
			p := s.Pending
			if p != nil && !channelClosed(p.Done) {
				if p.Delivered {
					p.Response = canonicalResponse(p, false, "unknown", false, "receipt_lost", "")
				} else {
					p.Response = canonicalResponse(p, false, "failed", true, "hub_draining", "本地接收端已停止，未发送")
				}
				close(p.Done)
			}
			h.notifyLocked(s)
		}
		server := h.server
		h.mu.Unlock()
		if server != nil {
			server.shutdown()
		}
	}()
}

// ---------- canonical responses ----------
var codeMessages = map[string]string{
	"busy":                 "目标忙碌、对话进行中或等待授权，已拒绝写入",
	"draft_present":        "目标输入框已有草稿，已拒绝覆盖",
	"composer_unavailable": "目标输入框当前不可用（对话框占用或未就绪）",
	"fill_failed":          "填入失败，未确认写入",
	"fill_unverified":      "填入后校验不一致，结果未知；请先核对接收端",
	"submit_error":         "提交结果未知，请先核对接收端；禁止自动重试",
	"submit_unverified":    "提交结果未知，请先核对接收端；禁止自动重试",
	"unsupported_action":   "接收端不支持该动作",
	"receipt_lost":         "等待接收回执超时，结果未知；请先核对接收端，禁止自动重试",
	"target_timeout":       "等待目标会话接收超时，未确认写入",
	"in_flight":            "该目标已有发送中的请求，已屏蔽重复确认",
	"hub_draining":         "本地接收端正在切换或停止，未发送",
	"identity_invalid":     "目标会话身份校验失败，已停止写入",
}

func canonicalResponse(p *Pending, ok bool, status string, definite bool, code, message string) map[string]any {
	action := p.Action
	if status == "" {
		if ok {
			if action == "fill" {
				status = "filled"
			} else {
				status = "submitted"
			}
		} else if !definite {
			status = "unknown"
		} else {
			status = "failed"
		}
	}
	if ok {
		if status != "filled" && status != "submitted" {
			if action == "fill" {
				status = "filled"
			} else {
				status = "submitted"
			}
		}
		definite = true
		code = ""
	} else if !definite && status != "unknown" {
		status = "unknown"
	} else if definite && status == "unknown" {
		status = "failed"
	}
	if !ok {
		if code == "" {
			if !definite {
				code = "receipt_lost"
			} else {
				code = "rejected"
			}
		}
		if message == "" {
			if m, exists := codeMessages[code]; exists {
				message = m
			} else {
				message = "目标拒绝写入"
			}
		}
	}
	var codeVal any
	if code != "" {
		codeVal = code
	}
	var msgVal any
	if message != "" {
		msgVal = message
	}
	return map[string]any{
		"ok":             ok,
		"status":         status,
		"definite":       definite,
		"code":           codeVal,
		"message":        msgVal,
		"request_id":     p.RequestID,
		"target_version": p.TargetVersion,
		"action":         action,
	}
}

// ---------- HTTP server ----------
type httpServer struct {
	hub       *Hub
	listener  net.Listener
	closeOnce sync.Once
	draining  bool
	mu        sync.Mutex
}

func (srv *httpServer) shutdown() {
	srv.closeOnce.Do(func() {
		srv.mu.Lock()
		srv.draining = true
		srv.mu.Unlock()
		_ = srv.listener.Close()
	})
}

func (srv *httpServer) serve() error {
	for {
		conn, err := srv.listener.Accept()
		if err != nil {
			srv.mu.Lock()
			draining := srv.draining
			srv.mu.Unlock()
			if draining {
				return nil
			}
			if ne, ok := err.(net.Error); ok && ne.Temporary() {
				time.Sleep(20 * time.Millisecond)
				continue
			}
			return err
		}
		go srv.handleConn(conn)
	}
}

func writeHTTPResponse(conn net.Conn, status int, obj map[string]any) {
	body, err := json.Marshal(obj)
	if err != nil {
		body = []byte(`{"ok":false,"error":"encode_failed"}`)
	}
	text := http.StatusText(status)
	if text == "" {
		text = "Status"
	}
	head := fmt.Sprintf(
		"HTTP/1.1 %d %s\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: %d\r\nX-S2T-Protocol: %d\r\nConnection: close\r\n\r\n",
		status, text, len(body), protocolVersion)
	_, _ = conn.Write([]byte(head))
	_, _ = conn.Write(body)
}

func (srv *httpServer) handleConn(conn net.Conn) {
	defer conn.Close()
	br := bufio.NewReader(conn)
	_ = conn.SetReadDeadline(time.Now().Add(30 * time.Second))
	req, err := http.ReadRequest(br)
	if err != nil {
		return
	}
	if strings.EqualFold(req.Header.Get("Expect"), "100-continue") {
		challenge := strings.TrimSpace(req.Header.Get("X-S2T-Challenge"))
		var b strings.Builder
		b.WriteString("HTTP/1.1 100 Continue\r\n")
		b.WriteString(fmt.Sprintf("X-S2T-Protocol: %d\r\n", protocolVersion))
		if challengeRe.MatchString(challenge) {
			b.WriteString("X-S2T-Challenge: " + challenge + "\r\n")
			b.WriteString("X-S2T-Proof: " + connProof(srv.hub.cfg.ControlToken, challenge) + "\r\n")
		}
		b.WriteString("\r\n")
		_, _ = conn.Write([]byte(b.String()))
	}
	_ = conn.SetReadDeadline(time.Time{})

	// Read body with size limit.
	raw := []byte{}
	body := map[string]any{}
	if req.Body != nil {
		data, readErr := io.ReadAll(io.LimitReader(req.Body, maxBodyBytes+1))
		_ = req.Body.Close()
		if readErr != nil {
			writeHTTPResponse(conn, 400, map[string]any{"ok": false, "error": "invalid_length"})
			return
		}
		if len(data) > maxBodyBytes {
			writeHTTPResponse(conn, 400, map[string]any{"ok": false, "error": "body_too_large"})
			return
		}
		raw = data
		if len(raw) > 0 {
			if err := json.Unmarshal(raw, &body); err != nil {
				writeHTTPResponse(conn, 400, map[string]any{"ok": false, "error": "invalid_json"})
				return
			}
		}
	}

	disconnect := make(chan struct{})
	go watchDisconnect(conn, disconnect)

	port := 0
	if addr, ok := conn.RemoteAddr().(*net.TCPAddr); ok {
		port = addr.Port
	}
	status, obj := srv.route(req, raw, body, port, disconnect)
	writeHTTPResponse(conn, status, obj)
}

func watchDisconnect(conn net.Conn, ch chan struct{}) {
	defer close(ch)
	buf := make([]byte, 1)
	for {
		_, err := conn.Read(buf)
		if err != nil {
			return
		}
	}
}

func (srv *httpServer) route(req *http.Request, raw []byte, body map[string]any, clientPort int, disconnect <-chan struct{}) (int, map[string]any) {
	h := srv.hub
	path := req.URL.Path
	headers := req.Header
	signed := headers.Get("X-S2T-Protocol") == strconv.Itoa(protocolVersion)
	if req.Method == "GET" {
		if path == "/health" {
			challenge := ""
			if req.URL.Query().Has("challenge") {
				candidate := req.URL.Query().Get("challenge")
				if !challengeRe.MatchString(candidate) {
					return 400, map[string]any{"ok": false, "error": "invalid_challenge"}
				}
				challenge = candidate
			}
			reply := map[string]any{
				"ok":           true,
				"service":      serviceName,
				"protocol":     protocolVersion,
				"version":      hubVersion,
				"backend":      "go",
				"instance_id":  h.cfg.InstanceID,
				"pid":          os.Getpid(),
				"port":         h.cfg.Port,
				"managed":      h.managed,
				"draining":     h.draining,
				"capabilities": []string{"signed_auth", "long_poll", "drain", "challenge"},
			}
			if challenge != "" {
				reply["challenge"] = challenge
				reply["proof"] = healthProof(h.cfg.ControlToken, challenge)
			}
			return 200, reply
		}
		return 404, map[string]any{"ok": false, "error": "not_found"}
	}
	if req.Method != "POST" {
		return 404, map[string]any{"ok": false, "error": "not_found"}
	}
	switch path {
	case "/register":
		if signed {
			ok, _, aerr := h.verifySigned(headers, "POST", path, raw, "bootstrap")
			if !ok {
				return 401, map[string]any{"ok": false, "error": aerr}
			}
			return h.register(h.cfg.BootstrapToken, clientPort, false)
		}
		if !h.legacyCompat {
			return 401, map[string]any{"ok": false, "error": "auth_required"}
		}
		return h.register(strVal(body["bootstrap_token"]), clientPort, true)
	case "/poll":
		if signed {
			ok, info, aerr := h.verifySigned(headers, "POST", path, raw, "session")
			if !ok {
				return 401, map[string]any{"ok": false, "error": aerr}
			}
			waitMs := 0
			if v, exists := body["wait_ms"]; exists {
				if n, isNum := v.(float64); isNum {
					waitMs = int(n)
				} else if n, err := strconv.Atoi(strVal(v)); err == nil {
					waitMs = n
				}
			}
			return h.poll(info.keyID, waitMs, false, disconnect)
		}
		if !h.legacyCompat {
			return 401, map[string]any{"ok": false, "error": "auth_required"}
		}
		h.mu.Lock()
		keyID, status, errReply := h.resolveLegacyTokenLocked(strVal(body["token"]))
		h.mu.Unlock()
		if keyID == "" {
			return status, errReply
		}
		return h.poll(keyID, 0, true, disconnect)
	case "/result":
		if signed {
			ok, info, aerr := h.verifySigned(headers, "POST", path, raw, "session")
			if !ok {
				return 401, map[string]any{"ok": false, "error": aerr}
			}
			return h.result(info.keyID, body)
		}
		if !h.legacyCompat {
			return 401, map[string]any{"ok": false, "error": "auth_required"}
		}
		h.mu.Lock()
		keyID, status, errReply := h.resolveLegacyTokenLocked(strVal(body["token"]))
		h.mu.Unlock()
		if keyID == "" {
			return status, errReply
		}
		return h.result(keyID, body)
	case "/request", "/status", "/control/shutdown", "/control/fault":
		controlOK := false
		authErr := ""
		if signed {
			ok, _, errCode := h.verifySigned(headers, "POST", path, raw, "control")
			controlOK = ok
			authErr = errCode
		} else if h.legacyCompat {
			if constantTimeEqual(strings.TrimSpace(headers.Get("X-S2T-Control-Token")), h.cfg.ControlToken) {
				controlOK = true
			} else {
				authErr = "control_auth_failed"
			}
		} else {
			authErr = "auth_required"
		}
		if !controlOK {
			if authErr == "" {
				authErr = "control_auth_failed"
			}
			return 401, map[string]any{"ok": false, "error": authErr}
		}
		switch path {
		case "/request":
			return h.controlRequest(body, disconnect)
		case "/status":
			return 200, h.status()
		case "/control/shutdown":
			drainMs := 1500
			if v, exists := body["drain_ms"]; exists {
				if n, isNum := v.(float64); isNum {
					drainMs = int(n)
				} else if n, err := strconv.Atoi(strVal(v)); err == nil {
					drainMs = n
				}
			}
			if drainMs < 0 {
				drainMs = 0
			}
			if drainMs > 10000 {
				drainMs = 10000
			}
			h.beginDrain(drainMs, 50*time.Millisecond)
			return 200, map[string]any{"ok": true, "draining": true, "drain_ms": drainMs}
		case "/control/fault":
			if !h.testFaults {
				return 404, map[string]any{"ok": false, "error": "test_faults_disabled"}
			}
			h.mu.Lock()
			if boolVal(body["drop_next_result"]) {
				h.faultDrops++
			}
			n := h.faultDrops
			h.mu.Unlock()
			return 200, map[string]any{"ok": true, "drop_results": n}
		}
	}
	return 404, map[string]any{"ok": false, "error": "not_found"}
}

func probeHealth(port int, challenge string, timeout time.Duration) (map[string]any, error) {
	conn, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", port), timeout)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(timeout))
	path := "/health"
	if challenge != "" {
		path += "?challenge=" + challenge
	}
	_, err = fmt.Fprintf(conn, "GET %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n", path, port)
	if err != nil {
		return nil, err
	}
	raw, err := io.ReadAll(io.LimitReader(conn, 1<<20))
	if err != nil {
		return nil, err
	}
	idx := strings.Index(string(raw), "\r\n\r\n")
	if idx < 0 {
		return nil, fmt.Errorf("invalid response")
	}
	var obj map[string]any
	if err := json.Unmarshal(raw[idx+4:], &obj); err != nil {
		return nil, err
	}
	return obj, nil
}
