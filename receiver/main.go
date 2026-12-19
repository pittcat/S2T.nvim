package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	serviceName       = "s2t-claude-receiver"
	protocolVersion   = 2
	hubVersion        = "2.1.0"
	templateVersion   = "0.3.0"
	maxBodyBytes      = 2 * 1024 * 1024
	defaultServerWait = 15000
	defaultSessionExp = 30000
	defaultCredTTL    = 300000
	defaultSkew       = 30000
)

type StateConfig struct {
	Protocol          int               `json:"protocol"`
	HubVersion        string            `json:"hub_version"`
	TemplateVersion   string            `json:"plugin_template_version"`
	InstanceID        string            `json:"instance_id"`
	Port              int               `json:"port"`
	URL               string            `json:"url"`
	BootstrapToken    string            `json:"bootstrap_token"`
	ControlToken      string            `json:"control_token"`
	ClaudeSessionsDir string            `json:"claude_sessions_dir"`
	ServerWaitMaxMs   int               `json:"server_wait_max_ms"`
	SessionExpiryMs   int               `json:"session_expiry_ms"`
	CredentialTTLMs   int               `json:"credential_ttl_ms"`
	AuthSkewMs        int               `json:"auth_skew_ms"`
	CleanupIntervalMs int               `json:"cleanup_interval_ms"`
	AgentSecrets      map[string]string `json:"agent_secrets,omitempty"`
}

func normalizeStatePath(p string) (string, error) {
	if p == "" {
		xdg := os.Getenv("XDG_DATA_HOME")
		var base string
		if xdg != "" {
			base = filepath.Join(xdg, "nvim")
		} else {
			home, err := os.UserHomeDir()
			if err != nil {
				home = "."
			}
			base = filepath.Join(home, ".local", "share", "nvim")
		}
		p = filepath.Join(base, "s2t", "claude-receiver.json")
	} else if strings.HasPrefix(p, "~") {
		home, _ := os.UserHomeDir()
		p = filepath.Join(home, strings.TrimPrefix(p, "~"))
	}
	abs, err := filepath.Abs(p)
	if err != nil {
		return p, nil
	}
	if resolved, err := filepath.EvalSymlinks(abs); err == nil {
		return resolved, nil
	}
	return abs, nil
}

func lockPath(statePath, suffix string) string {
	return filepath.Join(filepath.Dir(statePath), filepath.Base(statePath)+suffix)
}

func filePrivateOK(path string) (bool, string) {
	st, err := os.Lstat(path)
	if err != nil {
		if os.IsNotExist(err) {
			return false, "missing"
		}
		return false, "stat_failed:" + err.Error()
	}
	if st.Mode()&os.ModeSymlink != 0 {
		return false, "symlink_not_allowed"
	}
	if sys, ok := st.Sys().(*syscall.Stat_t); ok {
		if int(sys.Uid) != os.Getuid() {
			return false, "not_owned_by_current_user"
		}
	}
	if st.Mode().Perm()&0o077 != 0 {
		return false, "world_or_group_accessible"
	}
	return true, ""
}

func dirPrivateOK(path string) (bool, string) {
	st, err := os.Lstat(path)
	if err != nil {
		if os.IsNotExist(err) {
			return false, "missing"
		}
		return false, "stat_failed:" + err.Error()
	}
	if st.Mode()&os.ModeSymlink != 0 {
		return false, "symlink_not_allowed"
	}
	if !st.IsDir() {
		return false, "not_a_directory"
	}
	if sys, ok := st.Sys().(*syscall.Stat_t); ok {
		if int(sys.Uid) != os.Getuid() {
			return false, "not_owned_by_current_user"
		}
	}
	if st.Mode().Perm()&0o077 != 0 {
		return false, "world_or_group_accessible"
	}
	return true, ""
}

func writePrivate(path string, data []byte) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	_ = os.Chmod(dir, 0o700)
	tmp := path + ".tmp." + strconv.FormatInt(time.Now().UnixNano(), 10)
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	if _, err := f.Write(data); err != nil {
		f.Close()
		os.Remove(tmp)
		return err
	}
	if err := f.Sync(); err != nil {
		f.Close()
		os.Remove(tmp)
		return err
	}
	if err := f.Close(); err != nil {
		os.Remove(tmp)
		return err
	}
	_ = os.Chmod(tmp, 0o600)
	if err := os.Rename(tmp, path); err != nil {
		os.Remove(tmp)
		return err
	}
	_ = os.Chmod(path, 0o600)
	return nil
}

type fileLock struct {
	path string
	fd   int
}

func (l *fileLock) tryAcquire() bool {
	_ = os.MkdirAll(filepath.Dir(l.path), 0o700)
	_ = os.Chmod(filepath.Dir(l.path), 0o700)
	fd, err := syscall.Open(l.path, syscall.O_RDWR|syscall.O_CREAT, 0o600)
	if err != nil {
		return false
	}
	_ = syscall.Chmod(l.path, 0o600)
	if err := syscall.Flock(fd, syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		syscall.Close(fd)
		return false
	}
	_ = syscall.Ftruncate(fd, 0)
	_, _ = syscall.Write(fd, []byte(fmt.Sprintf("pid=%d\n", os.Getpid())))
	l.fd = fd
	return true
}

func (l *fileLock) release() {
	if l.fd != 0 {
		_ = syscall.Flock(l.fd, syscall.LOCK_UN)
		_ = syscall.Close(l.fd)
		l.fd = 0
	}
}

func readState(statePath string) (StateConfig, string, string) {
	var cfg StateConfig
	ok, reason := filePrivateOK(statePath)
	if !ok {
		if reason == "missing" {
			return cfg, "missing_state_file", "run setup or install first"
		}
		return cfg, "insecure_state_file", reason
	}
	dirOK, dirReason := dirPrivateOK(filepath.Dir(statePath))
	if !dirOK {
		return cfg, "insecure_state_directory", dirReason
	}
	raw, err := os.ReadFile(statePath)
	if err != nil {
		return cfg, "state_unreadable", err.Error()
	}
	if err := json.Unmarshal(raw, &cfg); err != nil {
		return cfg, "state_corrupt", err.Error()
	}
	if cfg.Port <= 0 || cfg.BootstrapToken == "" || cfg.ControlToken == "" {
		return cfg, "state_corrupt", "missing required fields; run setup first"
	}
	if cfg.ServerWaitMaxMs <= 0 {
		cfg.ServerWaitMaxMs = defaultServerWait
	}
	if cfg.SessionExpiryMs <= 0 {
		cfg.SessionExpiryMs = defaultSessionExp
	}
	if cfg.CredentialTTLMs <= 0 {
		cfg.CredentialTTLMs = defaultCredTTL
	}
	if cfg.AuthSkewMs <= 0 {
		cfg.AuthSkewMs = defaultSkew
	}
	if cfg.CleanupIntervalMs <= 0 {
		cfg.CleanupIntervalMs = 1000
	}
	if cfg.ClaudeSessionsDir == "" {
		cfg.ClaudeSessionsDir = os.Getenv("S2T_CLAUDE_SESSIONS_DIR")
	}
	if cfg.ClaudeSessionsDir == "" {
		home, _ := os.UserHomeDir()
		cfg.ClaudeSessionsDir = filepath.Join(home, ".claude", "sessions")
	}
	return cfg, "", ""
}

type runtimeInfo struct {
	PID        int    `json:"pid"`
	Port       int    `json:"port"`
	Protocol   int    `json:"protocol"`
	Version    string `json:"version"`
	Backend    string `json:"backend"`
	InstanceID string `json:"instance_id"`
	Managed    bool   `json:"managed"`
	StartedAt  string `json:"started_at"`
}

func cmdVersion() int {
	info := map[string]any{
		"ok":                      true,
		"service":                 serviceName,
		"protocol":                protocolVersion,
		"version":                 hubVersion,
		"backend":                 "go",
		"template_version":        templateVersion,
		"agent_extension_version": agentExtensionVersion,
		"capabilities":            hubCapabilities(),
		"platform":                runtime.GOOS,
		"machine":                 runtime.GOARCH,
	}
	enc := json.NewEncoder(os.Stdout)
	enc.SetEscapeHTML(false)
	_ = enc.Encode(info)
	return 0
}

// cmdSetupAgent adds, rotates or removes one agent extension's install secret in
// an existing private state file. It never touches the Claude bootstrap or control
// secrets and never prints them. The generated secret is echoed once to the caller
// (rendered into that agent's extension copy); it never enters argv or logs.
func cmdSetupAgent(args []string) int {
	fs := flag.NewFlagSet("setup-agent", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	stateArg := fs.String("state-file", "", "state file path")
	agent := fs.String("agent", "", "agent name (pi|omp)")
	remove := fs.Bool("remove", false, "remove the agent secret and disable the extension")
	ensure := fs.Bool("ensure", false, "reuse the existing agent secret instead of rotating it")
	_ = fs.Bool("json", false, "emit machine-readable JSON (default)")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	name := strings.TrimSpace(*agent)
	if name != "pi" && name != "omp" {
		return fail("invalid_agent", "agent must be pi or omp")
	}
	if *remove && *ensure {
		return fail("invalid_flags", "--ensure cannot be combined with --remove")
	}
	statePath, err := normalizeStatePath(*stateArg)
	if err != nil {
		return fail("state_unreadable", err.Error())
	}
	initLock := &fileLock{path: lockPath(statePath, ".init.lock")}
	lockDeadline := time.Now().Add(10 * time.Second)
	for !initLock.tryAcquire() {
		if time.Now().After(lockDeadline) {
			return failWithCode("lock_held", "another process is updating the state file", 3)
		}
		time.Sleep(20 * time.Millisecond)
	}
	defer initLock.release()
	if _, reason, detail := readState(statePath); reason != "" {
		return fail(reason, detail)
	}
	raw, err := os.ReadFile(statePath)
	if err != nil {
		return fail("state_unreadable", err.Error())
	}
	var doc map[string]json.RawMessage
	if err := json.Unmarshal(raw, &doc); err != nil {
		return fail("state_corrupt", "invalid_json")
	}
	secrets := map[string]string{}
	if existing, ok := doc["agent_secrets"]; ok && len(existing) > 0 {
		_ = json.Unmarshal(existing, &secrets)
	}
	secret := ""
	reused := false
	if *remove {
		delete(secrets, name)
	} else if *ensure && secrets[name] != "" {
		secret = secrets[name]
		reused = true
	} else {
		secret = randomHex(24)
		secrets[name] = secret
	}
	if !reused {
		encodedSecrets, err := json.Marshal(secrets)
		if err != nil {
			return fail("state_corrupt", err.Error())
		}
		doc["agent_secrets"] = encodedSecrets
		out, err := json.MarshalIndent(doc, "", "  ")
		if err != nil {
			return fail("state_corrupt", err.Error())
		}
		if err := writePrivate(statePath, append(out, '\n')); err != nil {
			return fail("state_write_failed", err.Error())
		}
	}
	reply := map[string]any{
		"ok":         true,
		"agent":      name,
		"state_file": statePath,
		"configured": !*remove,
		"removed":    *remove,
	}
	if secret != "" {
		reply["secret"] = secret
	}
	var url string
	var cfg StateConfig
	if json.Unmarshal(raw, &cfg) == nil {
		url = cfg.URL
	}
	if url != "" {
		reply["url"] = url
	}
	enc := json.NewEncoder(os.Stdout)
	enc.SetEscapeHTML(false)
	_ = enc.Encode(reply)
	return 0
}

func fail(reason, detail string) int {
	msg := reason
	if detail != "" {
		msg = reason + ": " + detail
	}
	fmt.Fprintf(os.Stderr, "FAIL %s\n", msg)
	return 2
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: s2t-receiver-hub <serve|setup-agent|version> [flags]")
		os.Exit(2)
	}
	sub := os.Args[1]
	if sub == "version" || sub == "--version" {
		os.Exit(cmdVersion())
	}
	if sub == "setup-agent" {
		os.Exit(cmdSetupAgent(os.Args[2:]))
	}
	if sub != "serve" {
		fmt.Fprintf(os.Stderr, "unknown subcommand: %s\n", sub)
		os.Exit(2)
	}
	fs := flag.NewFlagSet("serve", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	stateFile := fs.String("state-file", "", "state file path")
	testFaults := fs.Bool("test-faults", false, "enable test fault injection endpoint")
	managed := fs.Bool("managed", false, "spawned by S2T receiver manager")
	legacyCompat := fs.Bool("legacy-compat", false, "accept explicit legacy v1 wire authentication")
	lockWaitMs := fs.Float64("lock-wait-ms", 5000, "wait for a competing starter to become ready")
	drainMs := fs.Int("drain-ms", 1500, "graceful drain timeout on signal")
	if err := fs.Parse(os.Args[2:]); err != nil {
		os.Exit(2)
	}
	os.Exit(runServe(*stateFile, *testFaults, *managed, *legacyCompat, *lockWaitMs, *drainMs))
}

func runServe(stateArg string, testFaults, managed, legacyCompat bool, lockWaitMs float64, drainMs int) int {
	statePath, err := normalizeStatePath(stateArg)
	if err != nil {
		return fail("state_unreadable", err.Error())
	}
	cfg, reason, detail := readState(statePath)
	if reason != "" {
		return fail(reason, detail)
	}

	serveLock := &fileLock{path: lockPath(statePath, ".serve.lock")}
	deadline := time.Now().Add(time.Duration(lockWaitMs) * time.Millisecond)
	for {
		if serveLock.tryAcquire() {
			break
		}
		if verifyExistingHub(cfg.Port, cfg.ControlToken, cfg.InstanceID) {
			fmt.Printf("ALREADY_RUNNING pid=%d port=%d\n", lookupProofPID(cfg.Port, cfg.ControlToken, cfg.InstanceID), cfg.Port)
			return 0
		}
		if !time.Now().Before(deadline) {
			return failWithCode("lock_held", "another process holds the serve lock; refusing to interfere", 3)
		}
		time.Sleep(50 * time.Millisecond)
	}
	defer serveLock.release()

	ln, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", cfg.Port))
	if err != nil {
		low := strings.ToLower(err.Error())
		if strings.Contains(low, "address already in use") || errors.Is(err, syscall.EADDRINUSE) {
			return fail("port_in_use", fmt.Sprintf("127.0.0.1:%d (%v)", cfg.Port, err))
		}
		return fail("bind_failed", err.Error())
	}

	hub := newHub(cfg, statePath, testFaults, managed, legacyCompat)
	srv := &httpServer{hub: hub, listener: ln}
	hub.setServer(srv)

	rtPath := filepath.Join(filepath.Dir(statePath), filepath.Base(statePath)+".runtime.json")
	rt := runtimeInfo{
		PID:        os.Getpid(),
		Port:       cfg.Port,
		Protocol:   protocolVersion,
		Version:    hubVersion,
		Backend:    "go",
		InstanceID: cfg.InstanceID,
		Managed:    managed,
		StartedAt:  time.Now().Format(time.RFC3339),
	}
	rtBytes, _ := json.MarshalIndent(rt, "", "  ")
	if err := writePrivate(rtPath, append(rtBytes, '\n')); err != nil {
		_ = ln.Close()
		return fail("runtime_write_failed", err.Error())
	}
	cleanupRuntime := func() {
		if raw, err := os.ReadFile(rtPath); err == nil {
			var cur runtimeInfo
			if json.Unmarshal(raw, &cur) == nil && cur.PID == os.Getpid() {
				_ = os.Remove(rtPath)
			}
		}
	}
	defer cleanupRuntime()

	hub.startJanitor()
	defer hub.stopJanitor()

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGTERM, syscall.SIGINT)
	go func() {
		<-sigCh
		hub.beginDrain(drainMs, 0)
	}()

	fmt.Printf("READY 127.0.0.1:%d pid=%d protocol=%d backend=go\n", cfg.Port, os.Getpid(), protocolVersion)
	_ = srv.serve()
	return 0
}

func failWithCode(reason, detail string, code int) int {
	fmt.Fprintf(os.Stderr, "FAIL %s: %s\n", reason, detail)
	return code
}

func verifyExistingHub(port int, controlToken, instanceID string) bool {
	challenge := randomHex(16)
	h, err := probeHealth(port, challenge, 400*time.Millisecond)
	if err != nil {
		return false
	}
	if strVal(h["service"]) != serviceName || intVal(h["protocol"]) != protocolVersion || strVal(h["instance_id"]) != instanceID {
		return false
	}
	if strVal(h["challenge"]) != challenge || strVal(h["proof"]) != healthProof(controlToken, challenge) {
		return false
	}
	return true
}

func lookupProofPID(port int, controlToken, instanceID string) int {
	challenge := randomHex(16)
	h, err := probeHealth(port, challenge, 400*time.Millisecond)
	if err != nil {
		return 0
	}
	if strVal(h["proof"]) != healthProof(controlToken, challenge) {
		return 0
	}
	return intVal(h["pid"])
}

// ensure exec is referenced even if future helpers move; used by identity helpers in hub.go.
var _ = exec.Command
