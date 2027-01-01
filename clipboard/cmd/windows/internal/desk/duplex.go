package desk

import (
	"encoding/hex"
	"encoding/json"
)

// Only the authenticated connection identifies the paired desktops. Never
// derive consent from a display name, address, raw DPAPI blob or a boolean.
func ValidPairID(id string) bool {
	if len(id) != 64 {
		return false
	}
	_, err := hex.DecodeString(id)
	return err == nil
}

func BoundTo(saved, active string) bool {
	return saved == active && ValidPairID(active)
}

// A pre-duplex Mac could consent to only one direction. Never interpret its
// legacy "input" grant as simultaneous consent to both directions.
func AllowDuplex(payload []byte) (enabled, compatible, escapeKey bool) {
	var v struct {
		Input     *bool `json:"input"`
		Duplex    bool  `json:"duplex"`
		EscapeKey bool  `json:"escapeKey"`
	}
	if json.Unmarshal(payload, &v) != nil || !v.Duplex || v.Input == nil {
		return false, false, false
	}
	return *v.Input, true, *v.Input && v.EscapeKey
}

func (c *Caps) SetDuplex(enabled bool) {
	c.Duplex = true // protocol support, independent of the user's switch
	c.Input, c.Receive, c.SecurePause = enabled, enabled, enabled
	c.EscapeKey = enabled
}

func (c Caps) DuplexReady(allowed bool) bool {
	return c.Duplex && c.Input && c.Receive && allowed
}
