// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"os"
	"runtime"
	"strings"
)

// detectWSL reports whether the process runs under the Windows Subsystem for
// Linux: GOOS is linux and either WSL_DISTRO_NAME is set or the kernel release
// mentions "microsoft" or "wsl". isWSL calls it with the real values.
func detectWSL(goos string, getenv func(string) string, readFile func(string) ([]byte, error)) bool {
	if goos != "linux" {
		return false
	}
	if getenv("WSL_DISTRO_NAME") != "" {
		return true
	}
	for _, p := range []string{"/proc/sys/kernel/osrelease", "/proc/version"} {
		data, err := readFile(p)
		if err != nil {
			continue
		}
		s := strings.ToLower(string(data))
		if strings.Contains(s, "microsoft") || strings.Contains(s, "wsl") {
			return true
		}
	}
	return false
}

// isWSL reports whether the current process runs under WSL.
func isWSL() bool {
	return detectWSL(runtime.GOOS, os.Getenv, os.ReadFile)
}

// browserCommands returns the commands to try, in order, to open url. Under
// WSL there is usually no Linux desktop, so the Windows openers (wslview, then
// PowerShell and cmd) come before xdg-open.
func browserCommands(goos string, wsl bool, url string) [][]string {
	if wsl {
		return [][]string{
			{"wslview", url},
			{"powershell.exe", "-NoProfile", "-Command", "Start-Process", url},
			{"cmd.exe", "/c", "start", "", url},
			{"xdg-open", url},
		}
	}
	switch goos {
	case "linux":
		return [][]string{{"xdg-open", url}}
	case "darwin":
		return [][]string{{"open", url}}
	case "windows":
		return [][]string{{"rundll32", "url.dll,FileProtocolHandler", url}}
	}
	return nil
}

// wslDoctorNotes returns the WSL guidance `labctl doctor` prints. WSL2
// forwards Windows' localhost ports into the distro, and a Windows browser
// resolves *.localhost itself; any other suffix needs the Windows hosts file,
// which `labctl hosts add` inside WSL does not touch. Each note is one bullet;
// a note that wraps continues on an indented line.
func wslDoctorNotes(labDir, suffix string, resolvesLocally bool) []string {
	notes := []string{
		"The web UI (labctl ui, http://localhost:3939) opens in your Windows browser as is.",
	}
	if resolvesLocally {
		notes = append(notes,
			"Lab URLs (e.g. http://grafana."+suffix+") open in your Windows browser too: it resolves\n"+
				"    *.localhost to Windows' own localhost, which WSL2 forwards into the distro. No hosts-file edits.")
	} else {
		notes = append(notes,
			"Ingress hostnames (e.g. http://grafana."+suffix+") opened in a Windows browser use the WINDOWS hosts file,\n"+
				"    not WSL's /etc/hosts. Add the same entries to C:\\Windows\\System32\\drivers\\etc\\hosts (as Administrator),\n"+
				"    or reach services from inside WSL (curl) where 'labctl hosts add' applies.",
			"If WSL keeps overwriting /etc/hosts on restart, set 'generateHosts=false' under [network] in /etc/wsl.conf.")
	}
	notes = append(notes,
		"Docker's memory comes from WSL: set memory= and processors= under [wsl2] in %UserProfile%\\.wslconfig.",
		"Closing every WSL terminal stops WSL after a short idle time, and the lab with it.\n"+
			"    Keep one terminal open while you work; 'labctl start' brings the lab back afterwards.")
	// Windows drives are mounted over a slow 9p bridge and may check files out
	// with CRLF line endings, which breaks every shell script in the lab.
	if strings.HasPrefix(labDir, "/mnt/") {
		notes = append(notes,
			"The lab is under "+labDir+", a Windows drive. Clone it on the Linux filesystem\n"+
				"    (e.g. cd ~ && git clone ...): it is much faster there and scripts keep their LF line endings.")
	}
	return notes
}
