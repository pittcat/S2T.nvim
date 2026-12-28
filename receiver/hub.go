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
	"runtime"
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
	case int64:
		return int(x)
	case json.Number:
		n, _ := x.Int64()
		return int(n)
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

func validIdentityValue(v string) bool {
	if v == "" || len(v) > 128 {
		return false
	}
	for _, r := range v {
		if r <= 0x20 || r == 0x7f {
			return false
		}
	}
	return true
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
	cmd := exec.CommandContext(ctx, name, args...)
	// ps -o lstart= is locale-dependent; force the C locale so process start
	// identities match Neovim, Python and remote helpers across locales.
	cmd.Env = append(os.Environ(), "LC_ALL=C", "LC_TIME=C", "LANG=C")
	out, err := cmd.Output()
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
	var out string
	if runtime.GOOS == "darwin" {
		// macOS ps ignores the BSD "eww" environment flag; -E prints env.
		out = psRun(1500*time.Millisecond, "/bin/ps", "-E", "-ww", "-p", strconv.Itoa(pid))
	} else {
		out = psRun(1500*time.Millisecond, "/bin/ps", "eww", "-p", strconv.Itoa(pid))
	}
	wanted := map[string]bool{
		"CMUX_TUI_TERMINAL_ID": true, "CMUX_SURFACE_ID": true,
		"CMUX_WORKSPACE_ID": true, "CMUX_TAB_ID": true,
		"TMUX": true, "TMUX_PANE": true,
	}
	found := map[string]string{}
	for _, tok := range strings.Fields(out) {
		key, value, ok := strings.Cut(tok, "=")
		if ok && wanted[key] {
			found[key] = value
		}
	}
	return found
}

// cmuxSurfaceID prefers the cmux 2.x terminal id when present; classic cmux
// only sets CMUX_SURFACE_ID.
func cmuxSurfaceID(env map[string]string) string {
	if v := env["CMUX_TUI_TERMINAL_ID"]; v != "" {
		return v
	}
	return env["CMUX_SURFACE_ID"]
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

var tmuxPaneIDRe = regexp.MustCompile(`^%\d+$`)

func normalizePaneTTY(raw string) string {
	value := strings.TrimSpace(raw)
	if value == "" || value == "?" || value == "??" || value == "-" {
		return ""
	}
	if strings.HasPrefix(value, "/dev/") {
		return value
	}
	if strings.HasPrefix(value, "pts/") || strings.HasPrefix(value, "tty") {
		return "/dev/" + value
	}
	return ""
}

func processTTY(pid int) string {
	if pid <= 0 {
		return ""
	}
	out := strings.TrimSpace(psRun(1500*time.Millisecond, "/bin/ps", "-o", "tty=", "-p", strconv.Itoa(pid)))
	return normalizePaneTTY(out)
}

func psIntField(pid int, field string) int {
	if pid <= 0 {
		return 0
	}
	out := strings.TrimSpace(psRun(1500*time.Millisecond, "/bin/ps", "-o", field+"=", "-p", strconv.Itoa(pid)))
	if out == "" {
		return 0
	}
	n, err := strconv.Atoi(out)
	if err != nil || n <= 0 {
		return 0
	}
	return n
}

func processPGID(pid int) int  { return psIntField(pid, "pgid") }
func processTPGID(pid int) int { return psIntField(pid, "tpgid") }

func tmuxBinary() string {
	if override := os.Getenv("S2T_TMUX_BIN"); override != "" {
		if st, err := os.Stat(override); err == nil && !st.IsDir() {
			return override
		}
	}
	if found, err := exec.LookPath("tmux"); err == nil {
		return found
	}
	for _, candidate := range []string{"/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"} {
		if st, err := os.Stat(candidate); err == nil && !st.IsDir() {
			return candidate
		}
	}
	return ""
}

func validateTmuxSocket(path string) (bool, string) {
	if path == "" || len(path) > 256 || !strings.HasPrefix(path, "/") {
		return false, "invalid_socket"
	}
	for _, r := range path {
		if r < 32 {
			return false, "invalid_socket"
		}
	}
	st, err := os.Lstat(path)
	if err != nil {
		return false, "socket_missing"
	}
	if st.Mode()&os.ModeSymlink != 0 || st.Mode()&os.ModeSocket == 0 {
		return false, "socket_insecure"
	}
	if sys, ok := st.Sys().(*syscall.Stat_t); ok && int(sys.Uid) != os.Getuid() {
		return false, "socket_not_owned"
	}
	return true, ""
}

func runTmux(binary, socketPath string, timeout time.Duration, args ...string) (string, bool) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	full := append([]string{"-S", socketPath}, args...)
	out, err := exec.CommandContext(ctx, binary, full...).Output()
	if err != nil {
		return "", false
	}
	return string(out), true
}

func locationKey(location map[string]any) string {
	raw, err := json.Marshal(location)
	if err != nil {
		return ""
	}
	return string(raw)
}

func isTmuxLocation(location map[string]any) bool {
	return location != nil && strVal(location["type"]) == "tmux"
}

func isSSHTTYLocation(location map[string]any) bool {
	return location != nil && strVal(location["type"]) == "ssh_tty"
}

type sshTTYEvidence struct {
	TTYPath        string
	TTYDev         uint64
	TTYIno         uint64
	AgentStartTime string
	SidPID         int
	SidStartTime   string
	LoginPID       int
	LoginStartTime string
	UID            int
}

type sshTTYProbeResult struct {
	Observable bool
	Live       bool
	Foreground bool
}

func computeSSHTTYLocationID(agentPID int, ev *sshTTYEvidence) string {
	if ev == nil {
		return ""
	}
	sum := sha256.Sum256([]byte(strings.Join([]string{
		"s2t-ssh-tty-v1\n",
		ev.TTYPath,
		strconv.FormatUint(ev.TTYIno, 10),
		strconv.FormatUint(ev.TTYDev, 10),
		strconv.Itoa(ev.SidPID),
		ev.SidStartTime,
		strconv.Itoa(agentPID),
		ev.AgentStartTime,
	}, "\x00")))
	return hex.EncodeToString(sum[:])[:24]
}

// verifyTmuxLocation verifies a tmux target identity from live OS/tmux
// observation: server PID/start and socket ownership, pane TTY unique match,
// process ancestry to the pane shell and foreground process group membership.
// Environment variables are used only to locate candidates.
func verifyTmuxLocation(agentPID int, reported map[string]any) (bool, string, map[string]any, map[string]any) {
	if agentPID <= 0 || !pidAlive(agentPID) {
		return false, "identity_unavailable", nil, nil
	}
	if uid, ok := pidUID(agentPID); !ok || uid != os.Getuid() {
		return false, "identity_unavailable", nil, nil
	}
	if reported == nil || strVal(reported["type"]) != "tmux" {
		return false, "invalid_location", nil, nil
	}
	paneID := strVal(reported["pane_id"])
	if !tmuxPaneIDRe.MatchString(paneID) {
		return false, "invalid_location", nil, nil
	}
	socketPath := strVal(reported["socket"])
	if ok, reason := validateTmuxSocket(socketPath); !ok {
		return false, reason, nil, nil
	}
	env := psEnvIdentity(agentPID)
	envSocket := ""
	envServerPID := 0
	parts := strings.Split(env["TMUX"], ",")
	if len(parts) >= 3 {
		envSocket = parts[0]
		if n, err := strconv.Atoi(parts[1]); err == nil {
			envServerPID = n
		}
	}
	if envSocket != "" && envSocket != socketPath {
		return false, "location_mismatch", nil, nil
	}
	if envPane := env["TMUX_PANE"]; envPane != "" && envPane != paneID {
		return false, "location_mismatch", nil, nil
	}
	serverPID := intVal(reported["server_pid"])
	if serverPID <= 0 {
		serverPID = envServerPID
	}
	if serverPID <= 0 {
		return false, "server_unobservable", nil, nil
	}
	if envServerPID != 0 && envServerPID != serverPID {
		return false, "location_mismatch", nil, nil
	}
	if !pidAlive(serverPID) {
		return false, "server_unavailable", nil, nil
	}
	if uid, ok := pidUID(serverPID); !ok || uid != os.Getuid() {
		return false, "server_unavailable", nil, nil
	}
	serverStart := processStartID(serverPID)
	if serverStart == "" {
		return false, "server_unobservable", nil, nil
	}
	if reportedStart := strVal(reported["server_start"]); reportedStart != "" && reportedStart != serverStart {
		return false, "identity_changed", nil, nil
	}
	binary := tmuxBinary()
	if binary == "" {
		return false, "tmux_unavailable", nil, nil
	}
	out, ok := runTmux(binary, socketPath, 1500*time.Millisecond, "display-message", "-p", "#{pid}")
	if !ok {
		return false, "tmux_unavailable", nil, nil
	}
	lines := strings.Split(strings.TrimSpace(out), "\n")
	observedServer, err := strconv.Atoi(strings.TrimSpace(lines[0]))
	if err != nil {
		return false, "tmux_unavailable", nil, nil
	}
	if observedServer != serverPID {
		return false, "server_mismatch", nil, nil
	}
	out, ok = runTmux(binary, socketPath, 1500*time.Millisecond,
		"list-panes", "-a", "-F", "#{pane_id}\t#{pane_tty}\t#{session_id}\t#{window_id}\t#{pane_pid}")
	if !ok {
		return false, "tmux_unavailable", nil, nil
	}
	type paneRow struct{ id, tty, session, window, pid string }
	var panes []paneRow
	for _, line := range strings.Split(out, "\n") {
		cols := strings.Split(line, "\t")
		if len(cols) == 5 {
			panes = append(panes, paneRow{cols[0], cols[1], cols[2], cols[3], cols[4]})
		}
	}
	agentTTY := processTTY(agentPID)
	if agentTTY == "" {
		return false, "tty_unobservable", nil, nil
	}
	var matches []paneRow
	for _, row := range panes {
		if normalizePaneTTY(row.tty) == agentTTY {
			matches = append(matches, row)
		}
	}
	if len(matches) == 0 {
		return false, "pane_not_found", nil, nil
	}
	if len(matches) > 1 {
		return false, "ambiguous_pane", nil, nil
	}
	pane := matches[0]
	if pane.id != paneID {
		return false, "pane_mismatch", nil, nil
	}
	if v := strVal(reported["tmux_session_id"]); v != "" && v != pane.session {
		return false, "location_mismatch", nil, nil
	}
	if v := strVal(reported["window_id"]); v != "" && v != pane.window {
		return false, "location_mismatch", nil, nil
	}
	panePID, err := strconv.Atoi(pane.pid)
	if err != nil || panePID <= 0 {
		return false, "pane_unobservable", nil, nil
	}
	ancestors := []int{}
	seen := map[int]bool{}
	probe := agentPID
	for probe > 1 && !seen[probe] && len(seen) < 10 {
		seen[probe] = true
		ancestors = append(ancestors, probe)
		if probe == panePID {
			break
		}
		next, ok := parentPID(probe)
		if !ok {
			break
		}
		probe = next
	}
	foundPane := false
	for _, pid := range ancestors {
		if pid == panePID {
			foundPane = true
			break
		}
	}
	if !foundPane {
		return false, "ancestry_mismatch", nil, nil
	}
	tpgid := processTPGID(panePID)
	agentPGID := processPGID(agentPID)
	if tpgid <= 0 || agentPGID <= 0 {
		return false, "foreground_unobservable", nil, nil
	}
	foreground := agentPGID == tpgid
	if !foreground {
		for _, pid := range ancestors {
			if pid == tpgid {
				foreground = true
				break
			}
		}
	}
	if !foreground {
		return false, "not_foreground", nil, nil
	}
	agentStart := processStartID(agentPID)
	if agentStart == "" {
		return false, "identity_unavailable", nil, nil
	}
	location := map[string]any{
		"type":            "tmux",
		"pane_id":         pane.id,
		"tmux_session_id": pane.session,
		"window_id":       pane.window,
		"pane_tty":        agentTTY,
		"socket":          socketPath,
		"server_pid":      serverPID,
		"server_start":    serverStart,
	}
	check := map[string]any{
		"agent_pid":   agentPID,
		"agent_start": agentStart,
		"pane_pid":    panePID,
		"agent_pgid":  agentPGID,
		"tpgid":       tpgid,
	}
	return true, "", location, check
}

func tmuxLocationLive(s *Session) bool {
	if !isTmuxLocation(s.Location) {
		return true
	}
	if s.PIDStart != "" {
		if start := processStartID(s.PID); start == "" || start != s.PIDStart {
			return false
		}
	}
	ok, _, loc, _ := verifyTmuxLocation(s.PID, s.Location)
	if !ok || loc == nil {
		return false
	}
	return locationKey(loc) == locationKey(s.Location)
}

// Extension/template versions are diagnostic metadata. Incompatible mechanism
// changes must bump agentExtensionProtocolVersion so older clients are gated.
const agentExtensionVersion = "1.3.0"
const agentExtensionProtocolVersion = "2"

const capMultiAgent = "multi_agent_v1"
const capSSHTTY = "ssh_tty_v1"

// declaredActions intersects a plugin/extension's declared capabilities with
// the actions the hub can verify for that protocol. Client, extension and
// template version strings are diagnostic metadata only; compatibility is
// based on the wire protocol version and runtime capability declarations.
func declaredActions(declared map[string]any, supported []string) (map[string]bool, string) {
	actions := map[string]bool{}
	for _, a := range supported {
		if boolVal(declared[a]) {
			actions[a] = true
		}
	}
	if len(actions) == 0 {
		return actions, "no_verified_declared_action"
	}
	return actions, ""
}

func claudeRegistrationCapabilities(handshake map[string]any, legacy bool) (map[string]bool, string, string, string) {
	if legacy {
		return defaultClaudeActions(), "", "", ""
	}
	protocol := strings.TrimSpace(strVal(handshake["protocol_version"]))
	template := strings.TrimSpace(strVal(handshake["template_version"]))
	if protocol != strconv.Itoa(protocolVersion) {
		return map[string]bool{}, "protocol_version_unverified", protocol, template
	}
	actions, reason := declaredActions(mapVal(handshake["capabilities"]), []string{"fill", "submit"})
	return actions, reason, protocol, template
}

// hubCapabilities advertises protocol capabilities. Missing multi_agent_v1 keeps
// older Python hubs Claude-only: Lua only merges Hub-registered agent targets when
// this capability is present.
func hubCapabilities() []string {
	caps := []string{"signed_auth", "long_poll", "drain", "challenge", capMultiAgent, "tmux_v1"}
	if sshTTYPlatformSupported() {
		caps = append(caps, capSSHTTY)
	}
	return caps
}

func (h *Hub) identifyAgentClient(clientPort int, agent string) (*Identity, string) {
	if h.testAgentIdentityHook != nil {
		return h.testAgentIdentityHook(clientPort, agent)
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
			if processMatchesAgent(probe, agent) {
				if !pidAlive(probe) {
					break
				}
				if v, ok := pidUID(probe); !ok || v != uid {
					break
				}
				start := h.startID(probe)
				if start == "" {
					return nil, "identity_unavailable"
				}
				env := psEnvIdentity(probe)
				// Pi and OMP overwrite their process title, which hides the
				// original environment from ps. The signed extension reports its
				// own cmux env; registerAgent validates it and rejects a mismatch
				// when ps-observed env is available.
				return &Identity{
					PID:         probe,
					PIDStart:    start,
					SurfaceID:   cmuxSurfaceID(env),
					WorkspaceID: env["CMUX_WORKSPACE_ID"],
					Agent:       agent,
				}, ""
			}
			next, ok := parentPID(probe)
			if !ok {
				break
			}
			probe = next
		}
	}
	return nil, "identity_unavailable"
}

func processStartID(pid int) string {
	if pid <= 0 {
		return ""
	}
	out := strings.TrimSpace(psRun(1500*time.Millisecond, "/bin/ps", "-o", "lstart=", "-p", strconv.Itoa(pid)))
	if out == "" {
		return ""
	}
	return strings.Join(strings.Fields(out), " ")
}

func (h *Hub) startID(pid int) string {
	if h.testStartHook != nil {
		return h.testStartHook(pid)
	}
	return processStartID(pid)
}

func processArgs(pid int) string {
	if pid <= 0 {
		return ""
	}
	return strings.TrimSpace(psRun(1500*time.Millisecond, "/bin/ps", "-o", "args=", "-p", strconv.Itoa(pid)))
}

// processMatchesAgent checks the process command line for the claimed agent
// family. It is a process-identity clue combined with the per-agent install
// secret, same-UID check, start identity and cmux surface; it does not attempt
// to isolate same-UID malicious code inside a trusted extension.
func processMatchesAgent(pid int, agent string) bool {
	args := processArgs(pid)
	if args == "" {
		return false
	}
	for _, tok := range strings.Fields(args) {
		base := filepath.Base(tok)
		switch agent {
		case "omp":
			if base == "omp" || base == "omp.exe" {
				return true
			}
		case "pi":
			if base == "pi" || base == "pi.exe" {
				return true
			}
			if strings.Contains(tok, "pi-coding-agent") {
				return true
			}
		}
	}
	return false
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
	PIDStart      string `json:"-"`
	SessionID     string `json:"session_id"`
	SurfaceID     string `json:"surface_id"`
	WorkspaceID   string `json:"workspace_id"`
	Name          string `json:"name"`
	Cwd           string `json:"cwd"`
	ClaudeVersion string `json:"claude_version"`
	Agent         string `json:"-"`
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
	SessionID     string
	Generation    int64
}

// RequestRecord makes control requests idempotent by request_id: a duplicate
// looks up the original result (or waits on the same pending) and never re-queues
// text, even after a timeout.
type RequestRecord struct {
	RequestID   string
	Fingerprint string
	Pending     *Pending
	ExpiresAt   time.Time
}

type Session struct {
	PID                 int
	PIDStart            string
	Agent               string
	Generation          int64
	InstanceID          string
	ClientVersion       string
	ExtensionVersion    string
	ProtocolVersion     string
	CapabilityReason    string
	Actions             map[string]bool
	SessionID           string
	SurfaceID           string
	WorkspaceID         string
	Location            map[string]any
	LocationKey         string
	TmuxCheck           map[string]any
	SshTTY              *sshTTYEvidence `json:"-"`
	EnvObserved         bool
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
	cfg            StateConfig
	statePath      string
	testFaults     bool
	legacyCompat   bool
	managed        bool
	mu             sync.Mutex
	sessionsByKey  map[string]*Session
	sessionsByPID  map[int]*Session
	legacyTokens   map[string]string
	seenNonces     map[string]time.Time
	requests       map[string]*RequestRecord
	agentSecrets   map[string]string
	disabledAgents map[string]bool
	nextGeneration int64
	draining       bool
	faultDrops     int
	server         *httpServer
	janitorStop    chan struct{}
	janitorOnce    sync.Once
	// test hooks used only by unit tests to inject identity/liveness for concurrency tests
	testIdentityHook       func(clientPort int) (*Identity, string)
	testAgentIdentityHook  func(clientPort int, agent string) (*Identity, string)
	testBeforeRegisterLock func(agent string)
	testLiveHook           func(*Session) bool
	testStartHook          func(pid int) string
	testSSHTTYVerifyHook   func(agentPID int, reported map[string]any) (bool, string, map[string]any, *sshTTYEvidence)
	testSSHTTYProbeHook    func(s *Session) sshTTYProbeResult
}

func (h *Hub) verifySSHTTY(agentPID int, reported map[string]any) (bool, string, map[string]any, *sshTTYEvidence) {
	if h.testSSHTTYVerifyHook != nil {
		return h.testSSHTTYVerifyHook(agentPID, reported)
	}
	return verifySSHTTYLocation(agentPID, reported)
}

func (h *Hub) probeSSHTTY(s *Session) sshTTYProbeResult {
	if h.testSSHTTYProbeHook != nil {
		return h.testSSHTTYProbeHook(s)
	}
	return probeSSHTTY(s)
}

func newHub(cfg StateConfig, statePath string, testFaults, managed, legacyCompat bool) *Hub {
	secrets := map[string]string{}
	for k, v := range cfg.AgentSecrets {
		if v != "" {
			secrets[k] = v
		}
	}
	return &Hub{
		cfg:            cfg,
		statePath:      statePath,
		testFaults:     testFaults,
		managed:        managed,
		legacyCompat:   legacyCompat,
		sessionsByKey:  map[string]*Session{},
		sessionsByPID:  map[int]*Session{},
		legacyTokens:   map[string]string{},
		seenNonces:     map[string]time.Time{},
		requests:       map[string]*RequestRecord{},
		agentSecrets:   secrets,
		disabledAgents: map[string]bool{},
		janitorStop:    make(chan struct{}),
	}
}

func (h *Hub) newGenerationLocked() int64 {
	h.nextGeneration++
	return h.nextGeneration
}

func actionList(actions map[string]bool) []string {
	out := []string{}
	for _, a := range []string{"fill", "submit"} {
		if actions[a] {
			out = append(out, a)
		}
	}
	return out
}

func defaultClaudeActions() map[string]bool {
	return map[string]bool{"fill": true, "submit": true}
}

func (h *Hub) agentSecret(agent string) string {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.agentSecrets[agent]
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
					start := h.startID(probe)
					if start == "" && h.testIdentityHook == nil {
						return nil, "identity_unavailable"
					}
					return &Identity{
						PID:           probe,
						PIDStart:      start,
						SessionID:     reg.SessionID,
						SurfaceID:     cmuxSurfaceID(env),
						WorkspaceID:   env["CMUX_WORKSPACE_ID"],
						Name:          reg.Name,
						Cwd:           reg.Cwd,
						ClaudeVersion: reg.Version,
						Agent:         "claude",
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
	agent := s.Agent
	if agent == "" {
		agent = "claude"
	}
	observedSurface := cmuxSurfaceID(env)
	observedWorkspace := env["CMUX_WORKSPACE_ID"]
	if agent != "claude" && observedSurface == "" && observedWorkspace == "" && !s.EnvObserved {
		// Process-title-setting clients (Pi/OMP) hide their env from ps; the
		// surface was bound at registration over the signed extension channel
		// and the session remains bound to PID/start/UID/process identity. If
		// ps did observe env at registration, it must remain observable and
		// matching on every full re-validation.
		return true
	}
	if observedSurface != s.SurfaceID {
		return false
	}
	if s.WorkspaceID != "" && observedWorkspace != s.WorkspaceID {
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
	if isSSHTTYLocation(s.Location) {
		return h.sshTTYSessionLiveLocked(s, now, full)
	}
	if !pidAlive(s.PID) {
		return false
	}
	agent := s.Agent
	if agent == "" {
		agent = "claude"
	}
	if agent == "claude" {
		reg := readRegistry(h.cfg.ClaudeSessionsDir, s.PID)
		if reg == nil || reg.SessionID != s.SessionID {
			return false
		}
	}
	if now.Sub(s.LastPoll) > time.Duration(h.cfg.SessionExpiryMs)*time.Millisecond {
		return false
	}
	if full {
		if uid, ok := pidUID(s.PID); !ok || uid != os.Getuid() {
			return false
		}
		if s.PIDStart == "" || h.startID(s.PID) != s.PIDStart {
			return false
		}
		if isTmuxLocation(s.Location) {
			if !tmuxLocationLive(s) {
				return false
			}
		} else if !h.envMatchesIdentity(s) {
			return false
		}
		if agent != "claude" && !processMatchesAgent(s.PID, agent) {
			return false
		}
	}
	return true
}

func (h *Hub) sshTTYSessionLiveLocked(s *Session, now time.Time, full bool) bool {
	probe := h.probeSSHTTY(s)
	if !probe.Observable {
		return true
	}
	if !probe.Live {
		return false
	}
	if now.Sub(s.LastPoll) > time.Duration(h.cfg.SessionExpiryMs)*time.Millisecond {
		return false
	}
	agent := s.Agent
	if agent == "" {
		agent = "claude"
	}
	if agent == "claude" {
		reg := readRegistry(h.cfg.ClaudeSessionsDir, s.PID)
		if reg == nil || reg.SessionID != s.SessionID {
			return false
		}
	} else if full && h.testSSHTTYProbeHook == nil {
		if !processMatchesAgent(s.PID, agent) {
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
	if s.Pending != nil {
		p := s.Pending
		if !channelClosed(p.Done) {
			if p.Delivered {
				p.Response = canonicalResponse(p, false, "unknown", false, "receipt_lost", "")
			} else {
				p.Response = canonicalResponse(p, false, "failed", true, reason,
					"目标会话已关闭，未确认写入")
			}
			close(p.Done)
		}
		p.Text = ""
		s.Pending = nil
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
	role        string
	keyID       string
	agent       string
	agentSecret string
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
	agentName := ""
	agentSecretSeen := ""
	nonceRole := role
	switch role {
	case "control":
		if !constantTimeEqual(mac, authMAC(h.cfg.ControlToken, method, path, role, nonce, ts, raw)) {
			return false, nil, "control_auth_failed"
		}
	case "bootstrap":
		if !constantTimeEqual(mac, authMAC(h.cfg.BootstrapToken, method, path, role, nonce, ts, raw)) {
			return false, nil, "bootstrap_auth_failed"
		}
	case "agent":
		agentName = strings.TrimSpace(headers.Get("X-S2T-Agent"))
		if agentName != "pi" && agentName != "omp" {
			return false, nil, "invalid_agent"
		}
		secret := h.agentSecret(agentName)
		if secret == "" {
			return false, nil, "agent_not_configured"
		}
		if !constantTimeEqual(mac, authMAC(secret, method, path, role, nonce, ts, raw)) {
			return false, nil, "agent_auth_failed"
		}
		agentSecretSeen = secret
		nonceRole = "agent:" + agentName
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
	if !h.rememberNonce(nonceRole, nonce, time.Now()) {
		return false, nil, "replay_detected"
	}
	return true, &authInfo{role: role, keyID: keyID, agent: agentName, agentSecret: agentSecretSeen}, ""
}

func int64Abs(v int64) int64 {
	if v < 0 {
		return -v
	}
	return v
}

// ---------- registration ----------
func (h *Hub) register(bootstrapToken string, clientPort int, legacy bool, handshake map[string]any) (int, map[string]any) {
	if !constantTimeEqual(bootstrapToken, h.cfg.BootstrapToken) {
		code := "bootstrap_auth_failed"
		if legacy {
			code = "invalid_bootstrap_token"
		}
		return 401, map[string]any{"ok": false, "error": code}
	}
	identity, _ := h.identifyClientSession(clientPort)
	if identity == nil {
		return 403, map[string]any{"ok": false, "error": "identity_unavailable"}
	}
	if identity.PIDStart == "" {
		if h.testIdentityHook != nil {
			identity.PIDStart = "test-start-" + strconv.Itoa(identity.PID)
		} else {
			return 403, map[string]any{"ok": false, "error": "identity_unavailable"}
		}
	}
	reportedLocation := mapVal(handshake["location"])
	var location map[string]any
	var tmuxCheck map[string]any
	var sshTTYEv *sshTTYEvidence
	if isTmuxLocation(reportedLocation) {
		okLoc, locReason, verified, check := verifyTmuxLocation(identity.PID, reportedLocation)
		if !okLoc {
			return 403, map[string]any{"ok": false, "error": locReason}
		}
		location = verified
		tmuxCheck = check
		identity.SurfaceID = ""
		identity.WorkspaceID = ""
	} else if isSSHTTYLocation(reportedLocation) {
		okLoc, locReason, verified, ev := h.verifySSHTTY(identity.PID, reportedLocation)
		if !okLoc {
			return 403, map[string]any{"ok": false, "error": locReason}
		}
		if identity.SurfaceID != "" {
			return 403, map[string]any{"ok": false, "error": "location_mismatch"}
		}
		location = verified
		sshTTYEv = ev
		identity.SurfaceID = ""
		identity.WorkspaceID = ""
	} else {
		if reportedLocation != nil {
			if t := strVal(reportedLocation["type"]); t != "" && t != "cmux" {
				return 403, map[string]any{"ok": false, "error": "invalid_location"}
			}
		}
		if identity.SurfaceID == "" {
			return 403, map[string]any{"ok": false, "error": "not_in_cmux"}
		}
		if reportedLocation != nil && strVal(reportedLocation["type"]) == "cmux" {
			if v := strVal(reportedLocation["surface_id"]); v != "" && v != identity.SurfaceID {
				return 403, map[string]any{"ok": false, "error": "identity_mismatch"}
			}
			if v := strVal(reportedLocation["workspace_id"]); v != "" && v != identity.WorkspaceID {
				return 403, map[string]any{"ok": false, "error": "identity_mismatch"}
			}
		}
		location = map[string]any{
			"type": "cmux", "surface_id": identity.SurfaceID, "workspace_id": identity.WorkspaceID,
		}
	}
	locKey := locationKey(location)
	actions, capReason, clientProtocol, extensionVersion := claudeRegistrationCapabilities(handshake, legacy)
	now := time.Now()
	h.mu.Lock()
	defer h.mu.Unlock()
	existing := h.sessionsByPID[identity.PID]
	sameIdentity := existing != nil && !existing.Closed &&
		(existing.Agent == "" || existing.Agent == "claude") &&
		existing.SessionID == identity.SessionID &&
		existing.LocationKey == locKey &&
		existing.PIDStart == identity.PIDStart &&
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
		s.ExtensionVersion = extensionVersion
		s.ProtocolVersion = clientProtocol
		s.Actions = actions
		s.CapabilityReason = capReason
		s.Location = location
		s.LocationKey = locKey
		s.TmuxCheck = tmuxCheck
		s.SshTTY = sshTTYEv
		s.SurfaceID = identity.SurfaceID
		s.WorkspaceID = identity.WorkspaceID
		h.sessionsByKey[keyID] = s
		if legacyToken != "" {
			s.LegacyToken = legacyToken
			h.legacyTokens[legacyToken] = keyID
		}
	} else {
		s = &Session{
			PID:                 identity.PID,
			PIDStart:            identity.PIDStart,
			Agent:               "claude",
			Generation:          h.newGenerationLocked(),
			ExtensionVersion:    extensionVersion,
			ProtocolVersion:     clientProtocol,
			Actions:             actions,
			CapabilityReason:    capReason,
			SessionID:           identity.SessionID,
			SurfaceID:           identity.SurfaceID,
			WorkspaceID:         identity.WorkspaceID,
			Location:            location,
			LocationKey:         locKey,
			TmuxCheck:           tmuxCheck,
			SshTTY:              sshTTYEv,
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
	reply["agent"] = "claude"
	reply["generation"] = s.Generation
	reply["location"] = s.Location
	reply["actions"] = actionList(s.Actions)
	reply["capability_reason"] = s.CapabilityReason
	return 200, reply
}

// registerAgent is the independent registration entry for Pi / OMP extensions.
// The caller has already verified the per-agent install secret and the claimed
// agent header. Identity binds connection PID, process start marker, UID, cmux
// surface/workspace, native session id supplied by the in-process extension and
// a registration generation. Re-registering with a different instance/session
// invalidates the old generation and its credentials.
func (h *Hub) registerAgent(agent string, agentSecret string, body map[string]any, clientPort int) (int, map[string]any) {
	if agent != "pi" && agent != "omp" {
		return 400, map[string]any{"ok": false, "error": "invalid_agent"}
	}
	sessionID := strings.TrimSpace(strVal(body["session_id"]))
	instanceID := strings.TrimSpace(strVal(body["instance_id"]))
	clientVersion := strings.TrimSpace(strVal(body["client_version"]))
	extensionVersion := strings.TrimSpace(strVal(body["extension_version"]))
	clientProtocol := strings.TrimSpace(strVal(body["protocol_version"]))
	if sessionID == "" || instanceID == "" || clientVersion == "" || extensionVersion == "" {
		return 400, map[string]any{"ok": false, "error": "invalid_request"}
	}
	h.mu.Lock()
	disabled := h.disabledAgents[agent]
	secretConfigured := h.agentSecrets[agent] != ""
	h.mu.Unlock()
	if !secretConfigured {
		return 403, map[string]any{"ok": false, "error": "agent_not_configured"}
	}
	if disabled {
		return 403, map[string]any{"ok": false, "error": "agent_disabled"}
	}
	identity, reason := h.identifyAgentClient(clientPort, agent)
	if reason == "not_in_cmux" {
		return 403, map[string]any{"ok": false, "error": "not_in_cmux"}
	}
	if identity == nil {
		return 403, map[string]any{"ok": false, "error": "identity_unavailable"}
	}
	identity.Agent = agent
	observedSurface := identity.SurfaceID
	observedWorkspace := identity.WorkspaceID
	envObserved := observedSurface != "" || observedWorkspace != ""
	surfaceID := ""
	workspaceID := ""
	reportedLocation := mapVal(body["location"])
	var location map[string]any
	var tmuxCheck map[string]any
	var sshTTYEv *sshTTYEvidence
	if isTmuxLocation(reportedLocation) {
		okLoc, locReason, verified, check := verifyTmuxLocation(identity.PID, reportedLocation)
		if !okLoc {
			return 403, map[string]any{"ok": false, "error": locReason}
		}
		location = verified
		tmuxCheck = check
		identity.SurfaceID = ""
		identity.WorkspaceID = ""
	} else if isSSHTTYLocation(reportedLocation) {
		okLoc, locReason, verified, ev := h.verifySSHTTY(identity.PID, reportedLocation)
		if !okLoc {
			return 403, map[string]any{"ok": false, "error": locReason}
		}
		if observedSurface != "" {
			return 403, map[string]any{"ok": false, "error": "location_mismatch"}
		}
		location = verified
		sshTTYEv = ev
		tmuxCheck = nil
		surfaceID = ""
		workspaceID = ""
		observedWorkspace = ""
		envObserved = false
		identity.SurfaceID = ""
		identity.WorkspaceID = ""
	} else {
		if reportedLocation != nil {
			if t := strVal(reportedLocation["type"]); t != "" && t != "cmux" {
				return 403, map[string]any{"ok": false, "error": "invalid_location"}
			}
		}
		surfaceID = strings.TrimSpace(strVal(body["surface_id"]))
		workspaceID = strings.TrimSpace(strVal(body["workspace_id"]))
		if observedSurface != "" || observedWorkspace != "" {
			if surfaceID != "" && surfaceID != observedSurface {
				return 403, map[string]any{"ok": false, "error": "identity_mismatch"}
			}
			if workspaceID != "" && workspaceID != observedWorkspace {
				return 403, map[string]any{"ok": false, "error": "identity_mismatch"}
			}
			if surfaceID == "" {
				surfaceID = observedSurface
			}
			if workspaceID == "" {
				workspaceID = observedWorkspace
			}
		}
		if !validIdentityValue(surfaceID) || !validIdentityValue(workspaceID) {
			if surfaceID == "" || workspaceID == "" {
				return 403, map[string]any{"ok": false, "error": "not_in_cmux"}
			}
			return 400, map[string]any{"ok": false, "error": "invalid_request"}
		}
		identity.SurfaceID = surfaceID
		identity.WorkspaceID = workspaceID
		location = map[string]any{
			"type": "cmux", "surface_id": surfaceID, "workspace_id": workspaceID,
		}
	}
	locKey := locationKey(location)
	declared := mapVal(body["capabilities"])
	actions := map[string]bool{}
	capReason := ""
	if clientProtocol != agentExtensionProtocolVersion {
		capReason = "protocol_version_unverified"
	} else {
		actions, capReason = declaredActions(declared, []string{"fill", "submit"})
	}
	if h.testBeforeRegisterLock != nil {
		h.testBeforeRegisterLock(agent)
	}
	now := time.Now()
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.agentSecrets[agent] == "" || h.agentSecrets[agent] != agentSecret {
		return 403, map[string]any{"ok": false, "error": "agent_not_configured"}
	}
	if h.disabledAgents[agent] {
		return 403, map[string]any{"ok": false, "error": "agent_disabled"}
	}
	existing := h.sessionsByPID[identity.PID]
	sameIdentity := existing != nil && !existing.Closed &&
		existing.Agent == agent &&
		existing.InstanceID == instanceID &&
		existing.SessionID == sessionID &&
		existing.LocationKey == locKey &&
		existing.EnvObserved == envObserved &&
		existing.PIDStart == identity.PIDStart &&
		h.sessionLiveLocked(existing, now, true)
	if existing != nil && !sameIdentity {
		h.removeSessionRecordLocked(existing, "session_replaced")
	}
	keyID := randomHex(12)
	secret := randomHex(24)
	var s *Session
	if sameIdentity {
		s = existing
		s.KeyAliases = append(s.KeyAliases, keyID)
		s.KeyID = keyID
		s.Secret = secret
		s.CredentialExpiresAt = now.Add(time.Duration(h.cfg.CredentialTTLMs) * time.Millisecond)
		s.LastPoll = now
		s.UpdatedAt = now
		s.ClientVersion = clientVersion
		s.ExtensionVersion = extensionVersion
		s.ProtocolVersion = clientProtocol
		s.Actions = actions
		s.CapabilityReason = capReason
		s.EnvObserved = envObserved
		s.SurfaceID = identity.SurfaceID
		s.WorkspaceID = identity.WorkspaceID
		s.Location = location
		s.LocationKey = locKey
		s.TmuxCheck = tmuxCheck
		s.SshTTY = sshTTYEv
		h.sessionsByKey[keyID] = s
	} else {
		s = &Session{
			PID:                 identity.PID,
			PIDStart:            identity.PIDStart,
			Agent:               agent,
			Generation:          h.newGenerationLocked(),
			InstanceID:          instanceID,
			ClientVersion:       clientVersion,
			ExtensionVersion:    extensionVersion,
			ProtocolVersion:     clientProtocol,
			CapabilityReason:    capReason,
			Actions:             actions,
			SessionID:           sessionID,
			SurfaceID:           identity.SurfaceID,
			WorkspaceID:         identity.WorkspaceID,
			Location:            location,
			LocationKey:         locKey,
			TmuxCheck:           tmuxCheck,
			SshTTY:              sshTTYEv,
			EnvObserved:         envObserved,
			KeyID:               keyID,
			KeyAliases:          []string{keyID},
			Secret:              secret,
			RegisteredAt:        now,
			UpdatedAt:           now,
			LastPoll:            now,
			CredentialExpiresAt: now.Add(time.Duration(h.cfg.CredentialTTLMs) * time.Millisecond),
			Notify:              make(chan struct{}),
		}
		h.sessionsByKey[keyID] = s
		h.sessionsByPID[identity.PID] = s
	}
	return 200, map[string]any{
		"ok":                       true,
		"protocol":                 protocolVersion,
		"agent":                    agent,
		"generation":               s.Generation,
		"instance_id":              s.InstanceID,
		"location":                 s.Location,
		"actions":                  actionList(s.Actions),
		"capability_reason":        s.CapabilityReason,
		"key_id":                   keyID,
		"session_secret":           secret,
		"credential_expires_at_ms": s.CredentialExpiresAt.UnixMilli(),
		"server_wait_max_ms":       h.cfg.ServerWaitMaxMs,
		"session_expires_ms":       h.cfg.SessionExpiryMs,
	}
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
		"session_id":     p.SessionID,
		"generation":     p.Generation,
	}
	p.Text = ""
	return item
}

func nextNilResponse() map[string]any {
	return map[string]any{"ok": true, "next": nil}
}

// pendingDeliverableLocked returns (deliver, closeSession). When closeSession is
// false and deliver is false, the pending item stays queued without closing s.
func (h *Hub) pendingDeliverableLocked(s *Session, now time.Time) (bool, bool) {
	if isSSHTTYLocation(s.Location) {
		probe := h.probeSSHTTY(s)
		if probe.Observable && !probe.Live {
			return false, true
		}
		if !probe.Observable || !probe.Foreground {
			return false, false
		}
	}
	if !h.sessionLiveLocked(s, now, true) {
		return false, true
	}
	return true, false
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
	if s.Draining {
		h.mu.Unlock()
		return 200, nextNilResponse()
	}
	if s.Pending != nil && !s.Pending.Delivered {
		deliver, closeSess := h.pendingDeliverableLocked(s, now)
		if !deliver && closeSess {
			h.removeSessionRecordLocked(s, "identity_invalid")
			h.mu.Unlock()
			return 401, map[string]any{"ok": false, "error": "session_closed"}
		}
		if !deliver {
			h.mu.Unlock()
			return 200, nextNilResponse()
		}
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
		if s.Draining {
			s.LastPoll = time.Now()
			s.UpdatedAt = s.LastPoll
			return waitingResult(200, nextNilResponse())
		}
		if s.Pending != nil && !s.Pending.Delivered {
			deliver, closeSess := h.pendingDeliverableLocked(s, now)
			if !deliver && closeSess {
				h.removeSessionRecordLocked(s, "identity_invalid")
				s.Waiting = false
				h.mu.Unlock()
				return 401, map[string]any{"ok": false, "error": "session_closed"}
			}
			if !deliver {
				// Keep the long-poll open (bounded by deadline and timer slices)
				// instead of returning an immediate empty result that would make
				// the receiver hot-poll while backgrounded or unobservable. The
				// session stays fresh via LastPoll and pending delivers once the
				// exact same identity returns to foreground, or controlRequest
				// times out with a definite undelivered result.
				s.LastPoll = time.Now()
				s.UpdatedAt = s.LastPoll
			} else {
				item := h.deliverPendingLocked(s.Pending)
				s.Waiting = false
				h.mu.Unlock()
				return 200, map[string]any{"ok": true, "next": item}
			}
		}
		if s.Pending != nil && s.Pending.Delivered {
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
	if status == "accepted" {
		pending.Response = canonicalResponse(pending, false, "accepted", false, code, message)
	} else {
		pending.Response = canonicalResponse(pending, ok, status, definite, code, message)
	}
	pending.Text = ""
	close(pending.Done)
	s.UpdatedAt = time.Now()
	return 200, map[string]any{"ok": true}
}

// ---------- control request ----------
func requestFingerprint(target map[string]any, targetVersion any, action, text string) string {
	loc := mapVal(target["location"])
	return bodySHA256([]byte(strings.Join([]string{
		strVal(target["session_id"]),
		strVal(target["surface_id"]),
		strVal(target["workspace_id"]),
		strVal(target["agent"]),
		strVal(target["generation"]),
		strVal(loc["type"]),
		strVal(loc["location_id"]),
		strVal(loc["pane_id"]),
		locationKey(loc),
		strVal(targetVersion),
		action,
		text,
	}, "\x00")))
}

func (h *Hub) findLiveSessionLocked(target map[string]any, now time.Time) (*Session, string) {
	sessionID, ok := target["session_id"].(string)
	if !ok || sessionID == "" {
		return nil, "invalid_target"
	}
	reqSurface := strVal(target["surface_id"])
	reqWorkspace := strVal(target["workspace_id"])
	reqAgent := strVal(target["agent"])
	reqGeneration := ""
	if v, exists := target["generation"]; exists && v != nil {
		reqGeneration = strVal(v)
	}
	reqLocation := mapVal(target["location"])
	reqIsTmux := isTmuxLocation(reqLocation)
	reqIsSSHTTY := isSSHTTYLocation(reqLocation)
	if reqIsTmux {
		if strVal(reqLocation["pane_id"]) == "" || strVal(reqLocation["socket"]) == "" ||
			intVal(reqLocation["server_pid"]) <= 0 || strVal(reqLocation["server_start"]) == "" {
			return nil, "invalid_target"
		}
	}
	if reqIsSSHTTY {
		if strVal(reqLocation["location_id"]) == "" || strVal(reqLocation["tty"]) == "" {
			return nil, "invalid_target"
		}
	}
	locationMatches := func(loc map[string]any) bool {
		for _, key := range []string{"pane_id", "socket", "server_pid", "server_start"} {
			if strVal(loc[key]) != strVal(reqLocation[key]) {
				return false
			}
		}
		for _, key := range []string{"tmux_session_id", "window_id"} {
			if v := strVal(reqLocation[key]); v != "" && v != strVal(loc[key]) {
				return false
			}
		}
		return true
	}
	var matchedBySurface *Session
	mismatch := false
	seen := map[*Session]bool{}
	for _, s := range h.sessionsByKey {
		if seen[s] {
			continue
		}
		seen[s] = true
		sessIsTmux := isTmuxLocation(s.Location)
		sessIsSSHTTY := isSSHTTYLocation(s.Location)
		if s.Closed || !h.sessionLiveLocked(s, now, sessIsTmux) {
			continue
		}
		if s.SessionID != sessionID {
			continue
		}
		agent := s.Agent
		if agent == "" {
			agent = "claude"
		}
		if reqAgent != "" && agent != reqAgent {
			mismatch = true
			continue
		}
		if agent != "claude" && reqGeneration == "" {
			mismatch = true
			continue
		}
		if reqGeneration != "" && strconv.FormatInt(s.Generation, 10) != reqGeneration {
			mismatch = true
			continue
		}
		if reqIsSSHTTY {
			if !sessIsSSHTTY || reqGeneration == "" ||
				strVal(s.Location["location_id"]) != strVal(reqLocation["location_id"]) ||
				strVal(s.Location["tty"]) != strVal(reqLocation["tty"]) {
				mismatch = true
				continue
			}
			probe := h.probeSSHTTY(s)
			if !probe.Observable {
				return nil, "identity_unobservable"
			}
			if !probe.Foreground {
				return nil, "not_foreground"
			}
			return s, ""
		}
		if reqIsTmux {
			if !sessIsTmux || sessIsSSHTTY || !locationMatches(s.Location) {
				mismatch = true
				continue
			}
			return s, ""
		}
		if sessIsTmux || sessIsSSHTTY {
			mismatch = true
			continue
		}
		if reqSurface != "" && s.SurfaceID != reqSurface {
			matchedBySurface = s
			continue
		}
		if reqWorkspace != "" && s.WorkspaceID != "" && !strings.EqualFold(s.WorkspaceID, reqWorkspace) {
			continue
		}
		return s, ""
	}
	if matchedBySurface != nil || mismatch {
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
	fingerprint := requestFingerprint(target, targetVersion, action, text)
	conflict := func() (int, map[string]any) {
		return 400, map[string]any{
			"ok": false, "status": "failed", "definite": true,
			"code": "request_id_conflict", "request_id": requestID,
			"target_version": targetVersion, "action": action,
			"message": codeMessages["request_id_conflict"],
		}
	}
	inFlight := func() (int, map[string]any) {
		return 200, map[string]any{
			"ok": false, "status": "failed", "definite": false,
			"code": "in_flight", "request_id": requestID,
			"target_version": targetVersion, "action": action,
			"message": "该目标已有发送中的请求",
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
	if rec, exists := h.requests[requestID]; exists {
		if rec.ExpiresAt.After(now) {
			if rec.Fingerprint != fingerprint {
				h.mu.Unlock()
				return conflict()
			}
			pending := rec.Pending
			h.mu.Unlock()
			timer := time.NewTimer(time.Duration(timeoutMs) * time.Millisecond)
			defer timer.Stop()
			select {
			case <-pending.Done:
			case <-timer.C:
				h.mu.Lock()
				resp := pending.Response
				h.mu.Unlock()
				if resp == nil {
					return inFlight()
				}
				return 200, resp
			case <-disconnect:
				h.mu.Lock()
				resp := pending.Response
				h.mu.Unlock()
				if resp == nil {
					return inFlight()
				}
				return 200, resp
			}
			h.mu.Lock()
			resp := pending.Response
			h.mu.Unlock()
			if resp == nil {
				return inFlight()
			}
			return 200, resp
		}
		delete(h.requests, requestID)
	}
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
		msg := codeMessages[reason]
		if msg == "" {
			msg = "目标会话不可用或身份不匹配，已停止写入"
		}
		h.mu.Unlock()
		return 200, map[string]any{
			"ok": false, "status": "failed", "definite": true,
			"code": reason, "request_id": requestID,
			"target_version": targetVersion, "action": action,
			"message": msg,
		}
	}
	if !s.Actions[action] {
		h.mu.Unlock()
		return 200, map[string]any{
			"ok": false, "status": "failed", "definite": true,
			"code": "unsupported_action", "request_id": requestID,
			"target_version": targetVersion, "action": action,
			"message": codeMessages["unsupported_action"],
		}
	}
	if s.Pending != nil {
		h.mu.Unlock()
		return inFlight()
	}
	pending := &Pending{
		RequestID:     requestID,
		TargetVersion: targetVersion,
		Action:        action,
		Text:          text,
		CreatedAt:     now,
		Done:          make(chan struct{}),
		SessionID:     s.SessionID,
		Generation:    s.Generation,
	}
	rec := &RequestRecord{
		RequestID:   requestID,
		Fingerprint: fingerprint,
		Pending:     pending,
		ExpiresAt:   now.Add(10 * time.Minute),
	}
	h.requests[requestID] = rec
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
	if cur := h.requests[requestID]; cur == rec {
		rec.ExpiresAt = time.Now().Add(10 * time.Minute)
	}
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
		agent := s.Agent
		if agent == "" {
			agent = "claude"
		}
		row := map[string]any{
			"pid":                s.PID,
			"session_id":         s.SessionID,
			"surface_id":         s.SurfaceID,
			"workspace_id":       s.WorkspaceID,
			"location":           s.Location,
			"name":               s.Name,
			"cwd":                s.Cwd,
			"agent":              agent,
			"generation":         s.Generation,
			"actions":            actionList(s.Actions),
			"client_version":     s.ClientVersion,
			"extension_version":  s.ExtensionVersion,
			"protocol_version":   s.ProtocolVersion,
			"capability_reason":  s.CapabilityReason,
			"live":               h.sessionLiveLocked(s, now, false),
			"registered_at":      float64(s.RegisteredAt.UnixNano()) / 1e9,
			"updated_at":         float64(s.UpdatedAt.UnixNano()) / 1e9,
			"last_poll_age_ms":   age,
			"waiting":            s.Waiting,
			"pending_request_id": pendingID,
			"pending_action":     pendingAction,
			"pending_delivered":  pendingDelivered,
		}
		if isSSHTTYLocation(s.Location) {
			probe := h.probeSSHTTY(s)
			if probe.Observable {
				row["foreground"] = probe.Foreground
			} else {
				row["foreground"] = nil
			}
		}
		sessions = append(sessions, row)
	}
	return map[string]any{
		"ok":                 true,
		"service":            serviceName,
		"protocol":           protocolVersion,
		"version":            hubVersion,
		"backend":            "go",
		"capabilities":       hubCapabilities(),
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
	for id, rec := range h.requests {
		if !rec.ExpiresAt.After(now) && rec.Pending != nil && channelClosed(rec.Pending.Done) {
			delete(h.requests, id)
		}
	}
	h.mu.Unlock()
	return removed
}

// revokeAgent cancels every live session of one agent: undelivered pending
// requests fail definitely without delivery, delivered ones become unknown
// (receipt_lost), and old credentials are removed. Other agents are untouched.
func (h *Hub) revokeAgent(agent string, disable bool) (int, map[string]any) {
	if agent != "pi" && agent != "omp" {
		return 400, map[string]any{"ok": false, "error": "invalid_agent"}
	}
	h.mu.Lock()
	if disable {
		h.disabledAgents[agent] = true
	}
	seen := map[*Session]bool{}
	revoked := 0
	for _, s := range h.sessionsByKey {
		if s.Closed || seen[s] {
			continue
		}
		seen[s] = true
		a := s.Agent
		if a == "" {
			a = "claude"
		}
		if a != agent {
			continue
		}
		h.removeSessionRecordLocked(s, "agent_revoked")
		revoked++
	}
	h.mu.Unlock()
	return 200, map[string]any{
		"ok":               true,
		"agent":            agent,
		"revoked_sessions": revoked,
		"disabled":         disable,
	}
}

// enableAgent clears the disabled flag and reloads per-agent install secrets
// from the private state file so setup-agent can rotate a key without restart.
func (h *Hub) enableAgent(agent string) (int, map[string]any) {
	if agent != "pi" && agent != "omp" {
		return 400, map[string]any{"ok": false, "error": "invalid_agent"}
	}
	cfg, reason, detail := readState(h.statePath)
	if reason != "" {
		return 200, map[string]any{
			"ok": false, "error": reason, "detail": detail, "agent": agent,
		}
	}
	h.mu.Lock()
	secrets := map[string]string{}
	for k, v := range cfg.AgentSecrets {
		if v != "" {
			secrets[k] = v
		}
	}
	oldSecret := h.agentSecrets[agent]
	newSecret := secrets[agent]
	h.agentSecrets = secrets
	delete(h.disabledAgents, agent)
	if oldSecret != newSecret {
		// A rotated/removed install secret invalidates every live session of
		// this agent: old extension processes still hold their old in-memory
		// secret and must not keep receiving deliveries.
		seen := map[*Session]bool{}
		for _, s := range h.sessionsByKey {
			if s.Closed || seen[s] {
				continue
			}
			seen[s] = true
			a := s.Agent
			if a == "" {
				a = "claude"
			}
			if a == agent {
				h.removeSessionRecordLocked(s, "agent_revoked")
			}
		}
	}
	configured := h.agentSecrets[agent] != ""
	h.mu.Unlock()
	return 200, map[string]any{
		"ok":         true,
		"agent":      agent,
		"disabled":   false,
		"configured": configured,
	}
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
			if p != nil {
				if !channelClosed(p.Done) {
					if p.Delivered {
						p.Response = canonicalResponse(p, false, "unknown", false, "receipt_lost", "")
					} else {
						p.Response = canonicalResponse(p, false, "failed", true, "hub_draining", "本地接收端已停止，未发送")
					}
					close(p.Done)
				}
				p.Text = ""
				s.Pending = nil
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
	"busy":                  "目标忙碌、对话进行中或等待授权，已拒绝写入",
	"draft_present":         "目标输入框已有草稿，已拒绝覆盖",
	"composer_unavailable":  "目标输入框当前不可用（对话框占用或未就绪）",
	"fill_failed":           "填入失败，未确认写入",
	"fill_unverified":       "填入后校验不一致，结果未知；请先核对接收端",
	"submit_error":          "提交结果未知，请先核对接收端；禁止自动重试",
	"submit_unverified":     "提交结果未知，请先核对接收端；禁止自动重试",
	"submit_dropped":        "提交被接收端拒绝，未发送",
	"unsupported_action":    "接收端不支持该动作",
	"receipt_lost":          "等待接收回执超时，结果未知；请先核对接收端，禁止自动重试",
	"target_timeout":        "等待目标会话接收超时，未确认写入",
	"in_flight":             "该目标已有发送中的请求，已屏蔽重复确认",
	"hub_draining":          "本地接收端正在切换或停止，未发送",
	"identity_invalid":      "目标会话身份校验失败，已停止写入",
	"accepted":              "目标已受理但未确认完成，请先核对接收端；禁止自动重试",
	"agent_revoked":         "目标扩展已停用，请求未发送",
	"request_id_conflict":   "同一请求编号已用于不同的目标或正文，已拒绝",
	"not_foreground":        "目标终端当前不在前台，未写入；请切回目标终端后重试",
	"identity_unobservable": "目标身份暂时无法核实，未写入；请稍后重试",
}

func canonicalResponse(p *Pending, ok bool, status string, definite bool, code, message string) map[string]any {
	action := p.Action
	if status == "accepted" {
		if code == "" {
			code = "accepted"
		}
		if message == "" {
			message = codeMessages["accepted"]
		}
		return map[string]any{
			"ok":             false,
			"status":         "accepted",
			"definite":       false,
			"code":           code,
			"message":        message,
			"request_id":     p.RequestID,
			"target_version": p.TargetVersion,
			"action":         action,
		}
	}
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
	if ok && (status == "failed" || status == "unknown") {
		ok = false
		if status == "unknown" {
			definite = false
		} else {
			definite = true
		}
	}
	if !ok && (status == "filled" || status == "submitted" || status == "ok") {
		if definite {
			status = "failed"
		} else {
			status = "unknown"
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
	active    sync.WaitGroup
}

func (srv *httpServer) waitActive(timeout time.Duration) {
	done := make(chan struct{})
	go func() {
		srv.active.Wait()
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(timeout):
	}
}

func (srv *httpServer) shutdown() {
	srv.closeOnce.Do(func() {
		srv.mu.Lock()
		srv.draining = true
		srv.mu.Unlock()
		_ = srv.listener.Close()
		srv.waitActive(500 * time.Millisecond)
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
				srv.waitActive(500 * time.Millisecond)
				return nil
			}
			if ne, ok := err.(net.Error); ok && ne.Temporary() {
				time.Sleep(20 * time.Millisecond)
				continue
			}
			return err
		}
		srv.active.Add(1)
		go func(c net.Conn) {
			defer srv.active.Done()
			srv.handleConn(c)
		}(conn)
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
				"ok":                      true,
				"service":                 serviceName,
				"protocol":                protocolVersion,
				"version":                 hubVersion,
				"backend":                 "go",
				"template_version":        templateVersion,
				"agent_extension_version": agentExtensionVersion,
				"instance_id":             h.cfg.InstanceID,
				"pid":                     os.Getpid(),
				"port":                    h.cfg.Port,
				"managed":                 h.managed,
				"draining":                h.draining,
				"capabilities":            hubCapabilities(),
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
	case "/agents/register":
		if !signed {
			return 401, map[string]any{"ok": false, "error": "auth_required"}
		}
		agentHeader := strings.TrimSpace(headers.Get("X-S2T-Agent"))
		if agentHeader != "pi" && agentHeader != "omp" {
			return 400, map[string]any{"ok": false, "error": "invalid_agent"}
		}
		ok, info, aerr := h.verifySigned(headers, "POST", path, raw, "agent")
		if !ok {
			status := 401
			if aerr == "agent_not_configured" {
				status = 403
			}
			return status, map[string]any{"ok": false, "error": aerr}
		}
		if info == nil || info.agent != agentHeader {
			return 401, map[string]any{"ok": false, "error": "invalid_agent"}
		}
		return h.registerAgent(agentHeader, info.agentSecret, body, clientPort)
	case "/register":
		if signed {
			ok, _, aerr := h.verifySigned(headers, "POST", path, raw, "bootstrap")
			if !ok {
				return 401, map[string]any{"ok": false, "error": aerr}
			}
			return h.register(h.cfg.BootstrapToken, clientPort, false, body)
		}
		if !h.legacyCompat {
			return 401, map[string]any{"ok": false, "error": "auth_required"}
		}
		return h.register(strVal(body["bootstrap_token"]), clientPort, true, nil)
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
	case "/request", "/status", "/control/shutdown", "/control/fault",
		"/control/revoke_agent", "/control/enable_agent":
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
		case "/control/revoke_agent":
			agent := strVal(body["agent"])
			disable := true
			if v, exists := body["disable"]; exists {
				if b, isBool := v.(bool); isBool {
					disable = b
				}
			}
			return h.revokeAgent(agent, disable)
		case "/control/enable_agent":
			return h.enableAgent(strVal(body["agent"]))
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
