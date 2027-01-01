package desk

type Caps struct {
	Duplex      bool `json:"duplex"`
	SecurePause bool `json:"securePause,omitempty"`
	EscapeKey   bool `json:"escapeKey,omitempty"`
	EdgeSwitch  bool `json:"edgeSwitch"`
	Receive     bool `json:"receive"`
	Input       bool `json:"input"`
	Monitor     bool `json:"monitor"`
	Audio       bool `json:"audio"`
	Shot        bool `json:"shot"`
	Action      bool `json:"action"`
	Edge        Side `json:"edge"`
}

func (c Caps) Any() bool { return c.Receive || c.Input || c.Monitor || c.Audio || c.Shot || c.Action }
func (c Caps) Permits(kind string) bool {
	switch kind {
	case "monitor":
		return c.Monitor
	case "audio":
		return c.Audio
	case "shot":
		return c.Shot
	case "action":
		return c.Action
	}
	return false
}

func ActionLabel(name string) string {
	switch name {
	case "lock":
		return "锁定本机"
	case "blender":
		return "打开 Blender"
	case "ue":
		return "打开 Unreal Engine"
	case "mmd":
		return "打开 MMD"
	case "inbox":
		return "打开收件区"
	}
	return ""
}
