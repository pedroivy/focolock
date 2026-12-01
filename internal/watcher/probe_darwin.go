package watcher

import (
	"bytes"
	"context"
	"fmt"
	"os/exec"
	"regexp"
	"strconv"
	"strings"
	"time"
)

type macProbe struct{}

func NewProbe() Probe { return macProbe{} }

func run(timeout time.Duration, name string, args ...string) (string, string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	var out, errb bytes.Buffer
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Stdout, cmd.Stderr = &out, &errb
	err := cmd.Run()
	return strings.TrimSpace(out.String()), errb.String(), err
}

var bundleRe = regexp.MustCompile(`"CFBundleIdentifier"="([^"]*)"`)

func (macProbe) FrontApp() (string, error) {
	asn, _, err := run(2*time.Second, "/usr/bin/lsappinfo", "front")
	if err != nil || asn == "" {
		return "", fmt.Errorf("lsappinfo front: %v", err)
	}
	out, _, err := run(2*time.Second, "/usr/bin/lsappinfo", "info", "-only", "bundleid", asn)
	if err != nil {
		return "", err
	}
	m := bundleRe.FindStringSubmatch(out)
	if m == nil {
		return "", fmt.Errorf("sem bundle id: %q", out)
	}
	return m[1], nil
}

func (macProbe) TabURL(bundle string, k Kind) (string, bool, error) {
	var script string
	switch k {
	case Safari:
		script = `tell application id "` + bundle + `" to return URL of front document`
	case Chromium:
		script = `tell application id "` + bundle + `" to return URL of active tab of front window`
	default:
		return "", false, fmt.Errorf("browser sem suporte")
	}
	out, stderr, err := run(3*time.Second, "/usr/bin/osascript", "-e", script)
	if err != nil {
		// -1719 (índice inválido) / -1728 (não encontrado): sem janelas.
		if strings.Contains(stderr, "-1719") || strings.Contains(stderr, "-1728") {
			return "", true, nil
		}
		// -1743: sem permissão de Automação; outros: não sabemos o site.
		return "", false, fmt.Errorf("osascript: %v: %s", err, strings.TrimSpace(stderr))
	}
	if out == "missing value" {
		return "", false, nil
	}
	return out, false, nil
}

func (macProbe) Leave(bundle string, k Kind, to string) error {
	var script string
	switch k {
	case Safari:
		script = `tell application id "` + bundle + `" to set URL of front document to "` + to + `"`
	case Chromium:
		script = `tell application id "` + bundle + `" to set URL of active tab of front window to "` + to + `"`
	default:
		return fmt.Errorf("browser sem suporte")
	}
	_, stderr, err := run(3*time.Second, "/usr/bin/osascript", "-e", script)
	if err != nil {
		return fmt.Errorf("%v: %s", err, strings.TrimSpace(stderr))
	}
	return nil
}

var idleRe = regexp.MustCompile(`"HIDIdleTime" = (\d+)`)

func (macProbe) IdleSeconds() int {
	out, _, err := run(2*time.Second, "/usr/sbin/ioreg", "-c", "IOHIDSystem", "-d", "4")
	if err != nil {
		return 0
	}
	m := idleRe.FindStringSubmatch(out)
	if m == nil {
		return 0
	}
	ns, _ := strconv.ParseInt(m[1], 10, 64)
	return int(ns / 1e9)
}
