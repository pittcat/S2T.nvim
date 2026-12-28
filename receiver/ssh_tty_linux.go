//go:build linux

package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
)

type procStat struct {
	PID       int
	Comm      string
	State     string
	PPID      int
	Pgrp      int
	Session   int
	TTYnr     uint64
	TPgid     int
	StartTime uint64
}

var errTTYNotFound = errors.New("tty_not_found")

func sshTTYPlatformSupported() bool {
	return true
}

func parseProcStat(raw string) (*procStat, error) {
	openIdx := strings.Index(raw, "(")
	closeIdx := strings.LastIndex(raw, ")")
	if openIdx <= 0 || closeIdx <= openIdx+1 {
		return nil, errors.New("malformed proc stat")
	}
	pid, err := strconv.Atoi(strings.TrimSpace(raw[:openIdx]))
	if err != nil || pid <= 0 {
		return nil, errors.New("invalid pid in proc stat")
	}
	fields := strings.Fields(raw[closeIdx+1:])
	if len(fields) < 20 || len(fields[0]) != 1 {
		return nil, errors.New("short proc stat")
	}
	ppid, err1 := strconv.Atoi(fields[1])
	pgrp, err2 := strconv.Atoi(fields[2])
	session, err3 := strconv.Atoi(fields[3])
	ttyNrSigned, err4 := strconv.ParseInt(fields[4], 10, 64)
	tpgid, err5 := strconv.Atoi(fields[5])
	startTime, err6 := strconv.ParseUint(fields[19], 10, 64)
	if err1 != nil || err2 != nil || err3 != nil || err4 != nil || err5 != nil || err6 != nil {
		return nil, errors.New("non-numeric proc stat field")
	}
	ttyNr := uint64(0)
	if ttyNrSigned > 0 {
		ttyNr = uint64(ttyNrSigned)
	}
	return &procStat{
		PID:       pid,
		Comm:      raw[openIdx+1 : closeIdx],
		State:     fields[0],
		PPID:      ppid,
		Pgrp:      pgrp,
		Session:   session,
		TTYnr:     ttyNr,
		TPgid:     tpgid,
		StartTime: startTime,
	}, nil
}

func readProcStat(pid int) (*procStat, error) {
	if pid <= 0 {
		return nil, syscall.ESRCH
	}
	raw, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/stat")
	if err != nil {
		return nil, err
	}
	return parseProcStat(string(raw))
}

func procStatUID(pid int) (uint32, error) {
	st, err := os.Stat("/proc/" + strconv.Itoa(pid))
	if err != nil {
		return 0, err
	}
	sys, ok := st.Sys().(*syscall.Stat_t)
	if !ok {
		return 0, errors.New("no stat_t for proc dir")
	}
	return sys.Uid, nil
}

func readProcCmdline(pid int) (string, error) {
	raw, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/cmdline")
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(strings.ReplaceAll(string(raw), "\x00", " ")), nil
}

func readProcEnvironMap(pid int) (map[string]string, error) {
	raw, err := os.ReadFile(fmt.Sprintf("/proc/%d/environ", pid))
	if err != nil {
		return nil, err
	}
	out := map[string]string{}
	for _, item := range strings.Split(string(raw), "\x00") {
		if item == "" {
			continue
		}
		if k, v, ok := strings.Cut(item, "="); ok {
			out[k] = v
		}
	}
	return out, nil
}

func ttyStatIdentity(path string) (ino uint64, rdev uint64, err error) {
	st, err := os.Stat(path)
	if err != nil {
		return 0, 0, err
	}
	sys, ok := st.Sys().(*syscall.Stat_t)
	if !ok {
		return 0, 0, errors.New("missing stat_t")
	}
	return uint64(sys.Ino), uint64(sys.Rdev), nil
}

func findTTYPathByRdev(ttyNr uint64) (string, uint64, uint64, error) {
	if ttyNr == 0 {
		return "", 0, 0, errTTYNotFound
	}
	entries, err := os.ReadDir("/dev/pts")
	if err != nil {
		return "", 0, 0, err
	}
	for _, entry := range entries {
		p := "/dev/pts/" + entry.Name()
		ino, rdev, serr := ttyStatIdentity(p)
		if serr == nil && rdev == ttyNr {
			norm := normalizePaneTTY(p)
			if norm != "" && norm != "/dev/console" {
				return norm, ino, rdev, nil
			}
			return "", 0, 0, errTTYNotFound
		}
	}
	if devEntries, derr := os.ReadDir("/dev"); derr == nil {
		for _, entry := range devEntries {
			name := entry.Name()
			if !strings.HasPrefix(name, "tty") || name == "tty" || name == "console" {
				continue
			}
			p := "/dev/" + name
			ino, rdev, serr := ttyStatIdentity(p)
			if serr == nil && rdev == ttyNr {
				return normalizePaneTTY(p), ino, rdev, nil
			}
		}
	}
	return "", 0, 0, errTTYNotFound
}

func isTmuxOrCmuxComm(comm string) bool {
	return strings.HasPrefix(comm, "tmux") || strings.Contains(strings.ToLower(comm), "cmux")
}

func cmdlineFirstArgIsSSHD(cmdline string) bool {
	fields := strings.Fields(cmdline)
	if len(fields) == 0 {
		return false
	}
	base := strings.TrimSuffix(filepath.Base(fields[0]), ":")
	return base == "sshd"
}

func isForegroundProcStat(st *procStat) bool {
	return st != nil && st.TPgid > 0 && st.TPgid == st.Pgrp &&
		st.State != "T" && st.State != "t" && st.State != "Z"
}

func verifySSHTTYLocation(agentPID int, reported map[string]any) (bool, string, map[string]any, *sshTTYEvidence) {
	if agentPID <= 0 {
		return false, "invalid_location", nil, nil
	}
	if reported == nil || strVal(reported["type"]) != "ssh_tty" {
		return false, "invalid_location", nil, nil
	}
	if !pidAlive(agentPID) {
		return false, "identity_unavailable", nil, nil
	}
	agentStat, err := readProcStat(agentPID)
	if err != nil || agentStat.State == "Z" {
		return false, "identity_unavailable", nil, nil
	}
	uid, err := procStatUID(agentPID)
	if err != nil || int(uid) != os.Getuid() {
		return false, "identity_unavailable", nil, nil
	}
	if agentStat.TTYnr == 0 {
		return false, "no_controlling_tty", nil, nil
	}
	ttyPath, ttyIno, ttyRdev, err := findTTYPathByRdev(agentStat.TTYnr)
	if err != nil {
		if errors.Is(err, errTTYNotFound) {
			return false, "invalid_location", nil, nil
		}
		return false, "tty_unobservable", nil, nil
	}
	ttyPath = normalizePaneTTY(ttyPath)
	if ttyPath == "" || ttyPath == "/dev/console" {
		return false, "no_controlling_tty", nil, nil
	}
	if rawTTY, ok := reported["tty"]; ok && rawTTY != nil {
		if s := strVal(rawTTY); s != "" {
			if norm := normalizePaneTTY(s); norm == "" || norm != ttyPath {
				return false, "identity_mismatch", nil, nil
			}
		}
	}

	chain := []*procStat{agentStat}
	seen := map[int]bool{agentPID: true}
	ppid := agentStat.PPID
	for step := 1; step < 16 && ppid > 1 && !seen[ppid]; step++ {
		st, rerr := readProcStat(ppid)
		if rerr != nil {
			break
		}
		seen[ppid] = true
		chain = append(chain, st)
		ppid = st.PPID
	}
	for _, p := range chain {
		if isTmuxOrCmuxComm(p.Comm) {
			return false, "location_mismatch", nil, nil
		}
	}

	var sidProc *procStat
	for _, p := range chain {
		if p.PID == p.Session {
			sidProc = p
			break
		}
	}
	if sidProc == nil && agentStat.Session > 1 {
		if s, serr := readProcStat(agentStat.Session); serr == nil && s.PID == s.Session {
			sidProc = s
		}
	}
	if sidProc == nil || sidProc.State == "Z" {
		return false, "ssh_login_unavailable", nil, nil
	}
	if sidProc.TTYnr != agentStat.TTYnr || sidProc.TTYnr == 0 {
		return false, "location_mismatch", nil, nil
	}

	loginPID := sidProc.PPID
	if loginPID <= 1 {
		return false, "ssh_login_unavailable", nil, nil
	}
	loginStat, lerr := readProcStat(loginPID)
	if lerr != nil || loginStat.State == "Z" {
		return false, "ssh_login_unavailable", nil, nil
	}
	if isTmuxOrCmuxComm(loginStat.Comm) {
		return false, "location_mismatch", nil, nil
	}
	loginUID, uerr := procStatUID(loginPID)
	if uerr != nil || (loginUID != 0 && int(loginUID) != os.Getuid()) {
		return false, "ssh_login_unavailable", nil, nil
	}
	loginCmdline, cerr := readProcCmdline(loginPID)
	if cerr != nil {
		return false, "ssh_login_unavailable", nil, nil
	}
	isSSHD := loginStat.Comm == "sshd" || cmdlineFirstArgIsSSHD(loginCmdline)
	ttyToken := "@" + strings.TrimPrefix(ttyPath, "/dev/")
	if !isSSHD || !strings.Contains(loginCmdline, ttyToken) {
		return false, "ssh_login_unavailable", nil, nil
	}

	if env, eerr := readProcEnvironMap(sidProc.PID); eerr == nil && len(env) > 0 {
		sshTTY := env["SSH_TTY"]
		sshConn := env["SSH_CONNECTION"]
		sshClient := env["SSH_CLIENT"]
		if sshTTY != "" {
			if norm := normalizePaneTTY(sshTTY); norm == "" || norm != ttyPath {
				return false, "identity_mismatch", nil, nil
			}
		}
		if sshTTY == "" && sshConn == "" && sshClient == "" {
			return false, "ssh_login_unavailable", nil, nil
		}
	}

	if !isForegroundProcStat(agentStat) {
		return false, "not_foreground", nil, nil
	}

	ev := &sshTTYEvidence{
		TTYPath:        ttyPath,
		TTYDev:         ttyRdev,
		TTYIno:         ttyIno,
		AgentStartTime: strconv.FormatUint(agentStat.StartTime, 10),
		SidPID:         sidProc.PID,
		SidStartTime:   strconv.FormatUint(sidProc.StartTime, 10),
		LoginPID:       loginPID,
		LoginStartTime: strconv.FormatUint(loginStat.StartTime, 10),
		UID:            int(uid),
	}
	verified := map[string]any{
		"type":        "ssh_tty",
		"tty":         ttyPath,
		"location_id": computeSSHTTYLocationID(agentPID, ev),
	}
	return true, "", verified, ev
}

func probeSSHTTY(s *Session) sshTTYProbeResult {
	if s == nil || !isSSHTTYLocation(s.Location) || s.SshTTY == nil {
		return sshTTYProbeResult{Observable: true, Live: false}
	}
	ev := s.SshTTY
	agentStat, err := readProcStat(s.PID)
	if err != nil {
		if errors.Is(err, syscall.ENOENT) {
			return sshTTYProbeResult{Observable: true, Live: false}
		}
		return sshTTYProbeResult{Observable: false}
	}
	fg := isForegroundProcStat(agentStat)
	if agentStat.State == "Z" {
		return sshTTYProbeResult{Observable: true, Live: false, Foreground: false}
	}
	uid, uerr := procStatUID(s.PID)
	if uerr != nil {
		if errors.Is(uerr, syscall.ENOENT) {
			return sshTTYProbeResult{Observable: true, Live: false}
		}
		return sshTTYProbeResult{Observable: false, Foreground: fg}
	}
	if int(uid) != ev.UID || int(uid) != os.Getuid() ||
		strconv.FormatUint(agentStat.StartTime, 10) != ev.AgentStartTime {
		return sshTTYProbeResult{Observable: true, Live: false}
	}
	if agentStat.TTYnr == 0 || uint64(agentStat.TTYnr) != ev.TTYDev ||
		agentStat.Session != ev.SidPID || agentStat.Session == 0 {
		return sshTTYProbeResult{Observable: true, Live: false}
	}
	if normalizePaneTTY(strVal(s.Location["tty"])) != ev.TTYPath {
		return sshTTYProbeResult{Observable: true, Live: false}
	}
	ino, rdev, serr := ttyStatIdentity(ev.TTYPath)
	if serr != nil {
		if os.IsNotExist(serr) {
			return sshTTYProbeResult{Observable: true, Live: false}
		}
		return sshTTYProbeResult{Observable: false, Foreground: fg}
	}
	if ino != ev.TTYIno || rdev != ev.TTYDev {
		return sshTTYProbeResult{Observable: true, Live: false}
	}

	sidStat, sidErr := readProcStat(ev.SidPID)
	if sidErr != nil {
		if errors.Is(sidErr, syscall.ENOENT) {
			return sshTTYProbeResult{Observable: true, Live: false}
		}
		return sshTTYProbeResult{Observable: false, Foreground: fg}
	}
	if sidStat.State == "Z" || sidStat.PID != sidStat.Session ||
		strconv.FormatUint(sidStat.StartTime, 10) != ev.SidStartTime ||
		sidStat.TTYnr != agentStat.TTYnr {
		return sshTTYProbeResult{Observable: true, Live: false}
	}

	seen := map[int]bool{s.PID: true}
	ppid := agentStat.PPID
	loginInChain := false
	sidInChain := ev.SidPID == s.PID
	for step := 1; step < 16 && ppid > 1 && !seen[ppid]; step++ {
		st, rerr := readProcStat(ppid)
		if rerr != nil {
			if errors.Is(rerr, syscall.ENOENT) {
				return sshTTYProbeResult{Observable: true, Live: false}
			}
			return sshTTYProbeResult{Observable: false, Foreground: fg}
		}
		seen[ppid] = true
		if isTmuxOrCmuxComm(st.Comm) {
			return sshTTYProbeResult{Observable: true, Live: false}
		}
		if st.PID == ev.LoginPID {
			loginInChain = true
		}
		if st.PID == ev.SidPID {
			sidInChain = true
		}
		ppid = st.PPID
	}
	if !loginInChain || !sidInChain {
		return sshTTYProbeResult{Observable: true, Live: false}
	}

	loginStat, lerr := readProcStat(ev.LoginPID)
	if lerr != nil {
		if errors.Is(lerr, syscall.ENOENT) {
			return sshTTYProbeResult{Observable: true, Live: false}
		}
		return sshTTYProbeResult{Observable: false, Foreground: fg}
	}
	if loginStat.State == "Z" ||
		(ev.LoginStartTime != "" && strconv.FormatUint(loginStat.StartTime, 10) != ev.LoginStartTime) {
		return sshTTYProbeResult{Observable: true, Live: false}
	}
	loginCmdline, lcerr := readProcCmdline(ev.LoginPID)
	if lcerr != nil {
		if errors.Is(lcerr, syscall.ENOENT) {
			return sshTTYProbeResult{Observable: true, Live: false}
		}
		return sshTTYProbeResult{Observable: false, Foreground: fg}
	}
	if loginStat.Comm != "sshd" && !cmdlineFirstArgIsSSHD(loginCmdline) {
		return sshTTYProbeResult{Observable: true, Live: false}
	}
	ttyToken := "@" + strings.TrimPrefix(ev.TTYPath, "/dev/")
	if !strings.Contains(loginCmdline, ttyToken) {
		return sshTTYProbeResult{Observable: true, Live: false}
	}
	loginUID, luidErr := procStatUID(ev.LoginPID)
	if luidErr != nil {
		if errors.Is(luidErr, syscall.ENOENT) {
			return sshTTYProbeResult{Observable: true, Live: false}
		}
		return sshTTYProbeResult{Observable: false, Foreground: fg}
	}
	if loginUID != 0 && int(loginUID) != os.Getuid() {
		return sshTTYProbeResult{Observable: true, Live: false}
	}
	return sshTTYProbeResult{Observable: true, Live: true, Foreground: fg}
}
