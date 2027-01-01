package main

import (
	"encoding/xml"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

const label = "local.mudedit.relay"

const plist = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>%s</string>
<key>ProgramArguments</key><array><string>%s</string><string>agent</string></array>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key><true/>
<key>StandardErrorPath</key><string>%s</string>
</dict></plist>
`

const unit = `[Unit]
Description=MudEdit relay agent

[Service]
ExecStart="%s" agent
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
`

func run(name string, args ...string) error {
	out, err := exec.Command(name, args...).CombinedOutput()
	if err != nil {
		return fmt.Errorf("%s: %s", name, strings.TrimSpace(string(out)))
	}
	return nil
}

func write(path, text string) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	return os.WriteFile(path, []byte(text), 0o644)
}

// install has the system run the agent from where this program is now.
func install() error {
	program, err := os.Executable()
	if err != nil {
		return err
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return err
	}
	switch runtime.GOOS {
	case "darwin":
		escaped := func(s string) string {
			var b strings.Builder
			xml.EscapeText(&b, []byte(s))
			return b.String()
		}
		path := filepath.Join(home, "Library/LaunchAgents", label+".plist")
		log := filepath.Join(home, "Library/Logs/mudedit-relay.log")
		if err := write(path, fmt.Sprintf(plist, label, escaped(program), escaped(log))); err != nil {
			return err
		}
		domain := fmt.Sprintf("gui/%d", os.Getuid())
		run("launchctl", "bootout", domain+"/"+label) // Not there the first time.
		// The old one takes a moment to go.
		for range 10 {
			if err = run("launchctl", "bootstrap", domain, path); err == nil {
				return nil
			}
			time.Sleep(300 * time.Millisecond)
		}
		return err
	case "linux":
		path := filepath.Join(home, ".config/systemd/user/mudedit-relay.service")
		if err := write(path, fmt.Sprintf(unit, strings.ReplaceAll(program, "%", "%%"))); err != nil {
			return err
		}
		return errors.Join(
			run("systemctl", "--user", "daemon-reload"),
			run("systemctl", "--user", "enable", "mudedit-relay"),
			run("systemctl", "--user", "restart", "mudedit-relay"))
	}
	return errors.New("install works on macOS and Linux only")
}
