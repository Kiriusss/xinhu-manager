package link

import (
	"context"
	"os/exec"
	"regexp"
	"strings"
	"time"
)

// wiredInterfaces is only a preference hint. If the system query fails,
// discovery continues with the ordinary interface list.
func wiredInterfaces() map[string]bool {
	ctx, cancel := context.WithTimeout(context.Background(), 750*time.Millisecond)
	defer cancel()
	cmd := exec.CommandContext(ctx, "/sbin/ifconfig", "-avm")
	cmd.Env = []string{"LC_ALL=C"}
	cmd.WaitDelay = 100 * time.Millisecond
	data, err := cmd.Output()
	if err != nil {
		return nil
	}
	return wiredFromMedia(string(data))
}

var (
	wiredBSDName = regexp.MustCompile(`^en[0-9]+$`)
	wiredMedia   = regexp.MustCompile(`(?i)(^|[ (])[0-9]+(\.[0-9]+)?[gmt]?base`)
)

// Darwin uses enN for Wi-Fi and Thunderbolt bridge members too. Require
// both the Ethernet type (-v) and a concrete Ethernet PHY mode in the
// current or supported media list (-m). An unplugged port may retain an
// IPv4 address briefly, so require an explicit active link as well.
func wiredFromMedia(data string) map[string]bool {
	result := make(map[string]bool)
	var name string
	var ethernet, phy, active bool
	for _, line := range strings.Split(data, "\n") {
		if line == "" {
			continue
		}
		if line[0] != ' ' && line[0] != '\t' {
			name = ""
			ethernet, phy, active = false, false, false
			if candidate, _, ok := strings.Cut(line, ":"); ok && wiredBSDName.MatchString(candidate) {
				name = candidate
			}
			continue
		}
		if name == "" {
			continue
		}
		line = strings.TrimSpace(line)
		switch {
		case line == "status: active":
			active = true
		case line == "type: Ethernet", line == "type: USB Ethernet":
			ethernet = true
		case strings.HasPrefix(line, "media: "), strings.HasPrefix(line, "media "):
			phy = phy || wiredMedia.MatchString(line)
		}
		if ethernet && phy && active {
			result[name] = true
			name = ""
		}
	}
	return result
}
