//go:build linux

package main

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
	"unsafe"
)

func TestParseProcStatLinuxSynthetic(t *testing.T) {
	validTail := "S 2479032 2479033 2479033 34818 2479033 4194304 123 0 0 0 10 5 0 0 20 0 1 0 112233445 123456 10 0 1 1 0 0 0 0 0 0 0 0 0 0 0 17"
	cases := []struct {
		name      string
		raw       string
		wantErr   bool
		pid       int
		comm      string
		state     string
		ppid      int
		pgrp      int
		session   int
		ttyNr     uint64
		tpgid     int
		startTime uint64
	}{
		{
			name: "normal", raw: "2479033 (zsh) " + validTail,
			pid: 2479033, comm: "zsh", state: "S", ppid: 2479032, pgrp: 2479033,
			session: 2479033, ttyNr: 34818, tpgid: 2479033, startTime: 112233445,
		},
		{
			name: "comm spaces and parens", raw: "999 (weird ) ( name ) zsh) R 11 20 21 0 25 0 0 0 0 0 1 1 0 0 20 0 1 0 777 0",
			pid: 999, comm: "weird ) ( name ) zsh", state: "R", ppid: 11, pgrp: 20,
			session: 21, ttyNr: 0, tpgid: 25, startTime: 777,
		},
		{name: "missing open paren", raw: "1234 no-paren) " + validTail, wantErr: true},
		{name: "too few fields", raw: "1234 (sh) S 1 2", wantErr: true},
		{name: "bad pid", raw: "abc (sh) " + validTail, wantErr: true},
		{name: "bad numeric field", raw: "1234 (sh) S xx 2 3 4 5 " + validTail, wantErr: true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			st, err := parseProcStat(tc.raw)
			if tc.wantErr {
				if err == nil {
					t.Fatalf("expected error, got %+v", st)
				}
				return
			}
			if err != nil {
				t.Fatalf("parse error: %v", err)
			}
			if st.PID != tc.pid || st.Comm != tc.comm || st.State != tc.state ||
				st.PPID != tc.ppid || st.Pgrp != tc.pgrp || st.Session != tc.session ||
				st.TTYnr != tc.ttyNr || st.TPgid != tc.tpgid || st.StartTime != tc.startTime {
				t.Fatalf("parsed %+v", st)
			}
		})
	}

	for _, comm := range []string{"tmux", "tmux: server", "cmux", "my-cmux-helper"} {
		if !isTmuxOrCmuxComm(comm) {
			t.Fatalf("isTmuxOrCmuxComm(%q) = false", comm)
		}
	}
	for _, comm := range []string{"zsh", "bash", "node", "sshd", "pi"} {
		if isTmuxOrCmuxComm(comm) {
			t.Fatalf("isTmuxOrCmuxComm(%q) = true", comm)
		}
	}
	for _, tc := range []struct {
		st   *procStat
		want bool
	}{
		{&procStat{Pgrp: 10, TPgid: 10, State: "S"}, true},
		{&procStat{Pgrp: 10, TPgid: 11, State: "S"}, false},
		{&procStat{Pgrp: 10, TPgid: 10, State: "T"}, false},
		{&procStat{Pgrp: 10, TPgid: 10, State: "t"}, false},
		{&procStat{Pgrp: 10, TPgid: 10, State: "Z"}, false},
		{&procStat{Pgrp: 10, TPgid: 0, State: "S"}, false},
	} {
		if got := isForegroundProcStat(tc.st); got != tc.want {
			t.Fatalf("isForegroundProcStat(%+v) = %v, want %v", tc.st, got, tc.want)
		}
	}
}

func sshTestEnvWith(overrides map[string]string) []string {
	out := []string{}
	for _, kv := range os.Environ() {
		k, _, _ := strings.Cut(kv, "=")
		if _, ok := overrides[k]; !ok {
			out = append(out, kv)
		}
	}
	for k, v := range overrides {
		out = append(out, k+"="+v)
	}
	return out
}

type ttyHelperInfo struct {
	AgentPID int `json:"agent_pid"`
	BGPID    int `json:"bg_pid"`
}

func runSSHTTYLinuxHelper(role string) {
	defer os.Exit(0)
	switch role {
	case "sshd":
		selfBin := os.Getenv("S2T_SELF_BIN")
		cmd := exec.Command(selfBin, "-test.run=^TestSSHTTYLinuxRealProcAndPTY$")
		cmd.Env = sshTestEnvWith(map[string]string{"S2T_LINUX_TEST_ROLE": "session_leader"})
		cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
		cmd.Stderr = os.Stderr
		if err := cmd.Start(); err != nil {
			fmt.Fprintln(os.Stderr, "sshd helper start session leader failed:", err)
			os.Exit(3)
		}
		_ = os.WriteFile(os.Getenv("S2T_SESSION_PID_FILE"), []byte(strconv.Itoa(cmd.Process.Pid)), 0o600)
		_ = cmd.Wait()
	case "session_leader":
		slavePath := os.Getenv("S2T_PTY_SLAVE")
		f, err := os.OpenFile(slavePath, os.O_RDWR, 0)
		if err != nil {
			fmt.Fprintln(os.Stderr, "session leader open slave failed:", err)
			os.Exit(4)
		}
		defer f.Close()
		if os.Getenv("S2T_LOCAL_NO_CTYY") != "1" {
			pgrp := int32(syscall.Getpgrp())
			syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), uintptr(syscall.TIOCSPGRP), uintptr(unsafe.Pointer(&pgrp)))
		}
		argv0 := os.Getenv("S2T_AGENT_ARGV0")
		if argv0 == "" {
			argv0 = "/bin/sleep"
		}
		agent := exec.Command("/bin/sleep", "60")
		agent.Args[0] = argv0
		if err := agent.Start(); err != nil {
			fmt.Fprintln(os.Stderr, "session leader start agent failed:", err)
			os.Exit(5)
		}
		info := ttyHelperInfo{AgentPID: agent.Process.Pid}
		if os.Getenv("S2T_BG_MODE") == "1" {
			selfPath, _ := os.Executable()
			bg := exec.Command(selfPath, "-test.run=^TestSSHTTYLinuxRealProcAndPTY$")
			bg.Env = sshTestEnvWith(map[string]string{
				"S2T_LINUX_TEST_ROLE": "bg_member",
				"S2T_PTY_SLAVE":       slavePath,
				"S2T_AGENT_PID":       strconv.Itoa(agent.Process.Pid),
				"S2T_FG_TRIGGER_FILE": os.Getenv("S2T_FG_TRIGGER_FILE"),
			})
			bg.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
			if err := bg.Start(); err != nil {
				os.Exit(6)
			}
			info.BGPID = bg.Process.Pid
			pgrp := int32(info.BGPID)
			_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), uintptr(syscall.TIOCSPGRP), uintptr(unsafe.Pointer(&pgrp)))
			if errno != 0 {
				fmt.Fprintln(os.Stderr, "TIOCSPGRP to bg failed:", errno)
				os.Exit(7)
			}
		}
		infoRaw, _ := json.Marshal(info)
		_ = os.WriteFile(os.Getenv("S2T_INFO_FILE"), infoRaw, 0o600)

		sigCh := make(chan os.Signal, 4)
		signal.Notify(sigCh, syscall.SIGTERM, syscall.SIGINT, syscall.SIGHUP)
		<-sigCh
		_ = agent.Process.Kill()
	case "bg_member":
		f, err := os.OpenFile(os.Getenv("S2T_PTY_SLAVE"), os.O_RDWR, 0)
		if err != nil {
			os.Exit(8)
		}
		defer f.Close()
		agentPID, _ := strconv.Atoi(os.Getenv("S2T_AGENT_PID"))
		for {
			if _, err := os.Stat(os.Getenv("S2T_FG_TRIGGER_FILE")); err == nil {
				agentPgrp, gerr := syscall.Getpgid(agentPID)
				if gerr == nil {
					pgrp := int32(agentPgrp)
					_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), uintptr(syscall.TIOCSPGRP), uintptr(unsafe.Pointer(&pgrp)))
					if errno != 0 {
						fmt.Fprintln(os.Stderr, "bg_member TIOCSPGRP failed:", errno)
					}
					return
				}
			}
			time.Sleep(20 * time.Millisecond)
		}
	}
}

type realPTYTree struct {
	masterFd int
	ttyPath  string
	sshdPID  int
	sidPID   int
	agentPID int
	bgPID    int
	trigger  string
	done     string
}

func ioctlUint32(fd int, req uint, val *uint32) error {
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, uintptr(fd), uintptr(req), uintptr(unsafe.Pointer(val)))
	if errno != 0 {
		return errno
	}
	return nil
}

func openTestPTY(t *testing.T) (int, string) {
	t.Helper()
	master, err := syscall.Open("/dev/ptmx", syscall.O_RDWR|syscall.O_NOCTTY, 0)
	if err != nil {
		t.Fatalf("open /dev/ptmx: %v", err)
	}
	lock := uint32(0)
	if err := ioctlUint32(master, 0x40045431 /* TIOCSPTLCK */, &lock); err != nil {
		syscall.Close(master)
		t.Fatalf("TIOCSPTLCK: %v", err)
	}
	ptsNum := uint32(0)
	if err := ioctlUint32(master, 0x80045430 /* TIOCGPTN */, &ptsNum); err != nil {
		syscall.Close(master)
		t.Fatalf("TIOCGPTN: %v", err)
	}
	return master, "/dev/pts/" + strconv.FormatUint(uint64(ptsNum), 10)
}

func readSelfBinaryForSSHD(t *testing.T) string {
	t.Helper()
	selfPath, err := filepath.Abs(os.Args[0])
	if err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(selfPath)
	if err != nil {
		t.Fatalf("read self test binary: %v", err)
	}
	sshdBin := filepath.Join(t.TempDir(), "sshd")
	if err := os.WriteFile(sshdBin, data, 0o755); err != nil {
		t.Fatalf("write sshd helper binary: %v", err)
	}
	return sshdBin
}

func startFakeSSHPTTree(t *testing.T, sshdBin string, opts map[string]string) *realPTYTree {
	t.Helper()
	dir := t.TempDir()
	master, ttyPath := openTestPTY(t)
	tr := &realPTYTree{
		masterFd: master, ttyPath: ttyPath,
		trigger: filepath.Join(dir, "fg.trigger"),
		done:    filepath.Join(dir, "fg.trigger.done"),
	}

	overrides := map[string]string{
		"S2T_LINUX_TEST_ROLE":  "sshd",
		"S2T_PTY_SLAVE":        ttyPath,
		"S2T_SESSION_PID_FILE": filepath.Join(dir, "sid.pid"),
		"S2T_INFO_FILE":        filepath.Join(dir, "info.json"),
		"S2T_SELF_BIN":         sshdBin,
		"S2T_FG_TRIGGER_FILE":  tr.trigger,
		"SSH_TTY":              ttyPath,
		"SSH_CONNECTION":       "127.0.0.1 54321 127.0.0.1 22",
	}
	for k, v := range opts {
		overrides[k] = v
	}
	sshTitle := "sshd: pittcat@" + strings.TrimPrefix(ttyPath, "/dev/")
	cmd := exec.Command(sshdBin, "-test.run=^TestSSHTTYLinuxRealProcAndPTY$")
	cmd.Args[0] = sshTitle
	cmd.Env = sshTestEnvWith(overrides)
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		syscall.Close(master)
		t.Fatalf("start fake sshd helper: %v", err)
	}
	tr.sshdPID = cmd.Process.Pid

	t.Cleanup(func() {
		for _, pid := range []int{tr.agentPID, tr.bgPID, tr.sidPID, cmd.Process.Pid} {
			if pid > 1 {
				_ = syscall.Kill(pid, syscall.SIGKILL)
			}
		}
		_ = cmd.Wait()
		if tr.masterFd >= 0 {
			syscall.Close(tr.masterFd)
			tr.masterFd = -1
		}
	})

	waitUntil(t, 5*time.Second, func() bool {
		b, err := os.ReadFile(filepath.Join(dir, "sid.pid"))
		if err != nil || len(b) == 0 {
			return false
		}
		pid, err := strconv.Atoi(strings.TrimSpace(string(b)))
		if err != nil || pid <= 0 {
			return false
		}
		tr.sidPID = pid
		return true
	}, "session leader pid file")

	waitUntil(t, 5*time.Second, func() bool {
		b, err := os.ReadFile(filepath.Join(dir, "info.json"))
		if err != nil {
			return false
		}
		var info ttyHelperInfo
		if json.Unmarshal(b, &info) != nil || info.AgentPID <= 0 {
			return false
		}
		tr.agentPID = info.AgentPID
		tr.bgPID = info.BGPID
		st, serr := readProcStat(info.AgentPID)
		if serr != nil || st.TTYnr == 0 {
			return false
		}
		if info.BGPID > 0 {
			return st.TPgid == info.BGPID
		}
		return st.TPgid == st.Pgrp
	}, "agent attached to PTY foreground")

	return tr
}

func TestSSHTTYLinuxRealProcAndPTY(t *testing.T) {
	if role := os.Getenv("S2T_LINUX_TEST_ROLE"); role != "" {
		runSSHTTYLinuxHelper(role)
		return
	}
	if !sshTTYPlatformSupported() {
		t.Fatal("linux platform must report ssh_tty support")
	}
	if !hasCapability(hubCapabilities(), capSSHTTY) {
		t.Fatalf("linux hubCapabilities missing ssh_tty_v1: %v", hubCapabilities())
	}

	sshdBin := readSelfBinaryForSSHD(t)

	t.Run("real_verify_probe_and_determinism", func(t *testing.T) {
		tr := startFakeSSHPTTree(t, sshdBin, nil)
		agentStat, err := readProcStat(tr.agentPID)
		if err != nil {
			t.Fatalf("readProcStat agent: %v", err)
		}
		st, err := os.Stat(tr.ttyPath)
		if err != nil {
			t.Fatal(err)
		}
		rdev := uint64(st.Sys().(*syscall.Stat_t).Rdev)
		if agentStat.TTYnr != rdev {
			t.Fatalf("tty_nr %d != /dev/pts Rdev %d", agentStat.TTYnr, rdev)
		}
		if agentStat.Session != tr.sidPID || agentStat.PPID != tr.sidPID {
			t.Fatalf("agent session/ppid mismatch: stat=%+v sid=%d", agentStat, tr.sidPID)
		}
		foundPath, ino, foundRdev, ferr := findTTYPathByRdev(agentStat.TTYnr)
		if ferr != nil || foundPath != tr.ttyPath || foundRdev != rdev {
			t.Fatalf("findTTYPathByRdev = %q %d %d %v", foundPath, ino, foundRdev, ferr)
		}

		ok, reason, verified, ev := verifySSHTTYLocation(tr.agentPID, map[string]any{
			"type": "ssh_tty", "tty": strings.TrimPrefix(tr.ttyPath, "/dev/"), "location_id": "forged-client-value",
		})
		if !ok || reason != "" || ev == nil {
			t.Fatalf("verifySSHTTYLocation failed: ok=%v reason=%s ev=%+v", ok, reason, ev)
		}
		if len(verified) != 3 || strVal(verified["type"]) != "ssh_tty" || strVal(verified["tty"]) != tr.ttyPath {
			t.Fatalf("verified map wrong: %#v", verified)
		}
		locID := strVal(verified["location_id"])
		if len(locID) != 24 || locID == "forged-client-value" {
			t.Fatalf("location_id wrong: %q", locID)
		}
		if ev.SidPID != tr.sidPID || ev.LoginPID != tr.sshdPID ||
			ev.TTYIno != uint64(st.Sys().(*syscall.Stat_t).Ino) ||
			ev.TTYDev != rdev || ev.AgentStartTime != strconv.FormatUint(agentStat.StartTime, 10) {
			t.Fatalf("evidence fields mismatch: %+v", ev)
		}
		ok2, _, verified2, _ := verifySSHTTYLocation(tr.agentPID, map[string]any{"type": "ssh_tty"})
		if !ok2 || strVal(verified2["location_id"]) != locID {
			t.Fatalf("re-verify location_id not deterministic: %#v vs %s", verified2, locID)
		}

		p := probeSSHTTY(&Session{PID: tr.agentPID, Location: verified, SshTTY: ev})
		if !p.Observable || !p.Live || !p.Foreground {
			t.Fatalf("real probe expected live+foreground: %+v", p)
		}

		if ok, r, _, _ := verifySSHTTYLocation(tr.agentPID, map[string]any{"type": "ssh_tty", "tty": "/dev/pts/99999"}); ok || r != "identity_mismatch" {
			t.Fatalf("mismatched reported tty accepted: %v %s", ok, r)
		}
		for name, mut := range map[string]func(*sshTTYEvidence){
			"tty_ino":       func(e *sshTTYEvidence) { e.TTYIno++ },
			"agent_start":   func(e *sshTTYEvidence) { e.AgentStartTime = "1" },
			"sid_start":     func(e *sshTTYEvidence) { e.SidStartTime = "1" },
			"wrong_uid":     func(e *sshTTYEvidence) { e.UID++ },
			"wrong_login":   func(e *sshTTYEvidence) { e.LoginPID = tr.sidPID },
			"wrong_tty_dev": func(e *sshTTYEvidence) { e.TTYDev++ },
		} {
			evBad := *ev
			mut(&evBad)
			pb := probeSSHTTY(&Session{PID: tr.agentPID, Location: verified, SshTTY: &evBad})
			if !pb.Observable || pb.Live {
				t.Fatalf("%s mismatch probe = %+v, want Observable:true Live:false", name, pb)
			}
		}
		gonePID := 4194300
		if _, gerr := os.Stat("/proc/" + strconv.Itoa(gonePID)); gerr == nil {
			gonePID = 4194301
		}
		pg := probeSSHTTY(&Session{PID: gonePID, Location: verified, SshTTY: ev})
		if !pg.Observable || pg.Live {
			t.Fatalf("nonexistent pid probe = %+v", pg)
		}

		// Session leader killed -> login session gone -> probe Observable:true Live:false.
		_ = syscall.Kill(tr.sidPID, syscall.SIGKILL)
		waitUntil(t, 3*time.Second, func() bool {
			pd := probeSSHTTY(&Session{PID: tr.agentPID, Location: verified, SshTTY: ev})
			return pd.Observable && !pd.Live
		}, "dead session leader invalidates probe")
	})

	t.Run("local_shell_and_no_tty_rejected", func(t *testing.T) {
		master, ttyPath := openTestPTY(t)
		defer syscall.Close(master)
		realSelf, _ := filepath.Abs(os.Args[0])
		infoFile := filepath.Join(t.TempDir(), "info.json")
		cmd := exec.Command(realSelf, "-test.run=^TestSSHTTYLinuxRealProcAndPTY$")
		cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
		cmd.Env = sshTestEnvWith(map[string]string{
			"S2T_LINUX_TEST_ROLE": "session_leader",
			"S2T_PTY_SLAVE":       ttyPath,
			"S2T_INFO_FILE":       infoFile,
		})
		if err := cmd.Start(); err != nil {
			t.Fatalf("start local session_leader: %v", err)
		}
		defer func() {
			_ = cmd.Process.Kill()
			_ = cmd.Wait()
		}()
		var info ttyHelperInfo
		waitUntil(t, 5*time.Second, func() bool {
			b, err := os.ReadFile(infoFile)
			if err != nil || json.Unmarshal(b, &info) != nil || info.AgentPID <= 0 {
				return false
			}
			return true
		}, "local session info")
		defer func() {
			if info.AgentPID > 1 {
				_ = syscall.Kill(info.AgentPID, syscall.SIGKILL)
			}
		}()

		ok, reason, _, _ := verifySSHTTYLocation(info.AgentPID, map[string]any{"type": "ssh_tty", "tty": ttyPath})
		if ok || reason != "ssh_login_unavailable" {
			t.Fatalf("local non-SSH shell accepted: ok=%v reason=%s", ok, reason)
		}

		noTTY := exec.Command("/bin/sleep", "30")
		noTTY.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
		if err := noTTY.Start(); err != nil {
			t.Fatal(err)
		}
		defer func() {
			_ = noTTY.Process.Kill()
			_ = noTTY.Wait()
		}()
		waitUntil(t, 2*time.Second, func() bool {
			s, err := readProcStat(noTTY.Process.Pid)
			return err == nil && s.TTYnr == 0
		}, "no controlling tty stat")
		ok, reason, _, _ = verifySSHTTYLocation(noTTY.Process.Pid, map[string]any{"type": "ssh_tty", "tty": "?"})
		if ok || reason != "no_controlling_tty" {
			t.Fatalf("no controlling tty accepted: ok=%v reason=%s", ok, reason)
		}
	})

	t.Run("pty_number_reuse_new_session", func(t *testing.T) {
		reusedSameNumber := false
		for attempt := 0; attempt < 5 && !reusedSameNumber; attempt++ {
			m1, path1 := openTestPTY(t)
			s1, err := syscall.Open(path1, syscall.O_RDWR|syscall.O_NOCTTY, 0)
			if err != nil {
				syscall.Close(m1)
				continue
			}
			st1, err := os.Stat(path1)
			if err != nil {
				syscall.Close(s1)
				syscall.Close(m1)
				continue
			}
			ino1 := uint64(st1.Sys().(*syscall.Stat_t).Ino)
			rdev1 := uint64(st1.Sys().(*syscall.Stat_t).Rdev)
			if found, _, rr, ferr := findTTYPathByRdev(rdev1); ferr != nil || rr != rdev1 || found != path1 {
				t.Fatalf("tty_nr lookup while open: found=%s rdev=%d err=%v", found, rr, ferr)
			}
			syscall.Close(s1)
			syscall.Close(m1)
			// Both slave and master closed -> /dev/pts/N released -> lowest free minor reused.
			m2, path2 := openTestPTY(t)
			st2, err2 := os.Stat(path2)
			if err2 != nil {
				syscall.Close(m2)
				continue
			}
			ino2 := uint64(st2.Sys().(*syscall.Stat_t).Ino)
			rdev2 := uint64(st2.Sys().(*syscall.Stat_t).Rdev)
			if path2 == path1 {
				if rdev2 != rdev1 {
					t.Fatalf("same pts path must have same Rdev: %d vs %d", rdev1, rdev2)
				}
				// Even on devpts versions where slot inode numbers repeat, location_id still
				// changes across PTY/login recreation via session leader & agent starttime ticks.
				evA := defaultTestSSHTTYEvidence(path1, ino1)
				evA.AgentStartTime, evA.SidStartTime = "1000", "990"
				evB := defaultTestSSHTTYEvidence(path2, ino2)
				evB.AgentStartTime, evB.SidStartTime = "2500", "2490"
				if computeSSHTTYLocationID(41001, evA) == computeSSHTTYLocationID(41001, evB) {
					t.Fatalf("location_id unchanged across PTY recreation on reused pts number")
				}
				reusedSameNumber = true
			}
			syscall.Close(m2)
		}
		if !reusedSameNumber {
			t.Fatalf("expected /dev/pts/N number reuse within 5 attempts")
		}
	})

	t.Run("background_and_recovery_real", func(t *testing.T) {
		tr := startFakeSSHPTTree(t, sshdBin, map[string]string{"S2T_BG_MODE": "1"})
		st, err := readProcStat(tr.agentPID)
		if err != nil || st.TPgid != tr.bgPID || st.TPgid == st.Pgrp {
			t.Fatalf("agent not backgrounded as expected: stat=%+v err=%v", st, err)
		}
		ok, reason, _, _ := verifySSHTTYLocation(tr.agentPID, map[string]any{"type": "ssh_tty", "tty": tr.ttyPath})
		if ok || reason != "not_foreground" {
			t.Fatalf("background verify = %v %s, want not_foreground", ok, reason)
		}

		// Switch terminal foreground group back to agent's pgrp; verify recovers.
		if err := os.WriteFile(tr.trigger, []byte("1"), 0o600); err != nil {
			t.Fatal(err)
		}
		restored := false
		deadline := time.Now().Add(3 * time.Second)
		var lastStat *procStat
		for time.Now().Before(deadline) {
			if st, err := readProcStat(tr.agentPID); err == nil {
				lastStat = st
				if st.TPgid == st.Pgrp {
					restored = true
					break
				}
			}
			time.Sleep(20 * time.Millisecond)
		}
		if !restored {
			doneMsg, _ := os.ReadFile(tr.done)
			trigInfo, trigErr := os.Stat(tr.trigger)
			t.Fatalf("foreground not restored: lastStat=%+v done=%q trigStat=%v trigErr=%v", lastStat, string(doneMsg), trigInfo, trigErr)
		}
		ok, _, verified, ev := verifySSHTTYLocation(tr.agentPID, map[string]any{"type": "ssh_tty", "tty": tr.ttyPath})
		if !ok {
			t.Fatalf("verify after foreground recovery failed")
		}
		p := probeSSHTTY(&Session{PID: tr.agentPID, Location: verified, SshTTY: ev})
		if !p.Observable || !p.Live || !p.Foreground {
			t.Fatalf("probe after foreground recovery = %+v", p)
		}
	})
}

func TestSSHTTYLinuxRealHubEndToEnd(t *testing.T) {
	if os.Getenv("S2T_LINUX_TEST_ROLE") != "" {
		return
	}
	sshdBin := readSelfBinaryForSSHD(t)

	t.Run("claude_real_register_probe_delivery", func(t *testing.T) {
		tr := startFakeSSHPTTree(t, sshdBin, nil)
		dir := t.TempDir()
		cfg := StateConfig{
			Protocol: protocolVersion, InstanceID: "linux-real", BootstrapToken: "bs-secret",
			ControlToken: "ct-secret", ClaudeSessionsDir: dir, ServerWaitMaxMs: 1000,
			SessionExpiryMs: 30000, CredentialTTLMs: 60000, AuthSkewMs: 30000,
			AgentSecrets: map[string]string{"pi": "pi-real-secret"},
		}
		h := newHub(cfg, filepath.Join(dir, "state.json"), false, true, false)
		// NO testLiveHook, NO testSSHTTYVerifyHook, NO testSSHTTYProbeHook: real /proc verification.
		h.testIdentityHook = func(port int) (*Identity, string) {
			return &Identity{PID: tr.agentPID, PIDStart: "real-claude-start", SessionID: "sess-linux-real", Agent: "claude"}, ""
		}
		rawReg, _ := json.Marshal(map[string]any{
			"pid": tr.agentPID, "sessionId": "sess-linux-real", "kind": "interactive",
		})
		if err := os.WriteFile(filepath.Join(dir, strconv.Itoa(tr.agentPID)+".json"), rawReg, 0o600); err != nil {
			t.Fatal(err)
		}
		code, reg := h.register(h.cfg.BootstrapToken, 1234, false, map[string]any{
			"protocol_version": strconv.Itoa(protocolVersion),
			"template_version": templateVersion,
			"capabilities":     map[string]any{"fill": true, "submit": true},
			"location":         map[string]any{"type": "ssh_tty", "tty": tr.ttyPath},
		})
		if code != 200 {
			t.Fatalf("real register failed: %d %#v", code, reg)
		}
		loc := mapVal(reg["location"])
		if strVal(loc["type"]) != "ssh_tty" || strVal(loc["tty"]) != tr.ttyPath || strVal(loc["location_id"]) == "" {
			t.Fatalf("real register location wrong: %#v", loc)
		}
		keyID := strVal(reg["key_id"])
		s := sessionByKey(h, keyID)
		h.mu.Lock()
		liveFull := h.sessionLiveLocked(s, time.Now(), true)
		h.mu.Unlock()
		if !liveFull {
			t.Fatalf("real full liveness returned false for live Claude ssh_tty session")
		}

		target := sshTTYTarget(s, "claude")
		resCh := make(chan map[string]any, 1)
		go func() {
			_, r := sendControl(h, target, "req-linux-real-1", "real Linux PTY text", 3000)
			resCh <- r
		}()
		waitUntil(t, 2*time.Second, func() bool {
			h.mu.Lock()
			defer h.mu.Unlock()
			return s.Pending != nil
		}, "real pending")
		pcode, pbody := h.poll(keyID, 1000, false, nil)
		if pcode != 200 || mapVal(pbody["next"]) == nil || strVal(mapVal(pbody["next"])["text"]) != "real Linux PTY text" {
			t.Fatalf("real poll failed: %d %#v", pcode, pbody)
		}
		h.result(keyID, map[string]any{
			"request_id": "req-linux-real-1", "target_version": float64(1), "action": "fill",
			"ok": true, "status": "filled", "definite": true,
		})
		select {
		case r := <-resCh:
			if !boolVal(r["ok"]) || strVal(r["status"]) != "filled" {
				t.Fatalf("real control reply = %#v", r)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("real control timed out")
		}

		if err := syscall.Kill(tr.agentPID, syscall.SIGKILL); err != nil {
			t.Fatal(err)
		}
		waitUntil(t, 3*time.Second, func() bool {
			h.mu.Lock()
			defer h.mu.Unlock()
			return !h.sessionLiveLocked(s, time.Now(), false)
		}, "dead agent not live")
	})

	t.Run("pi_real_register_processMatchesAgent", func(t *testing.T) {
		tr := startFakeSSHPTTree(t, sshdBin, map[string]string{"S2T_AGENT_ARGV0": "pi"})
		dir := t.TempDir()
		cfg := StateConfig{
			Protocol: protocolVersion, InstanceID: "linux-pi", BootstrapToken: "bs-secret",
			ControlToken: "ct-secret", ClaudeSessionsDir: dir, ServerWaitMaxMs: 1000,
			SessionExpiryMs: 30000, CredentialTTLMs: 60000, AuthSkewMs: 30000,
			AgentSecrets: map[string]string{"pi": "pi-real-secret"},
		}
		h := newHub(cfg, filepath.Join(dir, "state.json"), false, true, false)
		h.testAgentIdentityHook = func(port int, agent string) (*Identity, string) {
			return &Identity{PID: tr.agentPID, PIDStart: "pi-start", Agent: "pi"}, ""
		}
		code, reg := h.registerAgent("pi", "pi-real-secret", map[string]any{
			"session_id": "sess-pi-linux", "instance_id": "inst-pi-linux",
			"client_version": "1.0.0", "extension_version": agentExtensionVersion,
			"protocol_version": agentExtensionProtocolVersion,
			"capabilities":     map[string]any{"fill": true, "submit": true},
			"location":         map[string]any{"type": "ssh_tty", "tty": tr.ttyPath},
		}, 4321)
		if code != 200 {
			t.Fatalf("pi real register failed: %d %#v", code, reg)
		}
		s := sessionByKey(h, strVal(reg["key_id"]))
		h.mu.Lock()
		liveFull := h.sessionLiveLocked(s, time.Now(), true)
		h.mu.Unlock()
		if !liveFull {
			t.Fatalf("pi real full liveness returned false (processMatchesAgent check failed)")
		}
	})
}
