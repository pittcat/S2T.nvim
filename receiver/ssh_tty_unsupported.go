//go:build !linux

package main

func sshTTYPlatformSupported() bool {
	return false
}

func verifySSHTTYLocation(agentPID int, reported map[string]any) (bool, string, map[string]any, *sshTTYEvidence) {
	return false, "ssh_tty_unsupported", nil, nil
}

func probeSSHTTY(s *Session) sshTTYProbeResult {
	return sshTTYProbeResult{Observable: true, Live: false, Foreground: false}
}
