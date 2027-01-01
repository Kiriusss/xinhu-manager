package winmedia

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"strings"
)

var (
	errSettings = errors.New("请在 Windows 的应用配置中检查 apps.json")
	errLaunch   = errors.New("Windows 未找到指定应用，请在本机检查应用路径")
	errCommand  = errors.New("未支持此操作")
)

type settings struct {
	Blender string   `json:"blender"`
	UE      string   `json:"ue"`
	MMD     string   `json:"mmd"`
	Watch   []string `json:"watch"`
}

var defaults = settings{Watch: []string{"blender.exe", "UnrealEditor.exe", "MikuMikuDance.exe"}}

// Only explicit local DOS paths are allowed. Separators may be typed as slash
// in the local JSON so copying a path need not involve escaping backslashes.
func localPath(s string) bool {
	if len(s) < 4 || len(s) > 1024 || s[1] != ':' || s[2] != '\\' || !(s[0] >= 'a' && s[0] <= 'z' || s[0] >= 'A' && s[0] <= 'Z') {
		return false
	}
	for _, part := range strings.Split(s[3:], "\\") {
		if part == "" || strings.HasSuffix(part, ".") || strings.TrimSpace(part) != part || strings.ContainsAny(part, "/<>:\"|?*\x00\t\r\n") {
			return false
		}
	}
	return !strings.Contains(strings.ToLower(s), "\\xinhuclipboard\\transfers\\")
}

func validProgram(key, path string) bool {
	if !localPath(path) {
		return false
	}
	name := strings.ToLower(path[strings.LastIndexByte(path, '\\')+1:])
	switch key {
	case "blender":
		return name == "blender.exe"
	case "ue":
		return name == "unrealeditor.exe"
	case "mmd":
		return name == "mikumikudance.exe" || name == "mmd.exe"
	}
	return false
}

func parseSettings(raw []byte) (settings, error) {
	var s settings
	raw = bytes.TrimSpace(bytes.TrimPrefix(raw, []byte{0xef, 0xbb, 0xbf}))
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if len(raw) == 0 || raw[0] != '{' || dec.Decode(&s) != nil || dec.Decode(new(any)) != io.EOF || len(s.Watch) > 8 {
		return settings{}, errSettings
	}
	for key, p := range map[string]*string{"blender": &s.Blender, "ue": &s.UE, "mmd": &s.MMD} {
		*p = strings.ReplaceAll(*p, "/", "\\")
		if *p != "" && !validProgram(key, *p) {
			return settings{}, errSettings
		}
	}
	seen := make(map[string]bool)
	for _, name := range s.Watch {
		n := strings.ToLower(name)
		if len(n) <= 4 || len(name) > 48 || seen[n] || !strings.HasSuffix(n, ".exe") || strings.TrimSpace(n) != n || strings.ContainsAny(n, "/\\<>:\"|?*\x00\t\r\n") {
			return settings{}, errSettings
		}
		seen[n] = true
	}
	return s, nil
}

// A process may exit after success, cancellation or failure. Never claim
// that a render succeeded or forward any process list or command line.
type taskTracker struct {
	names         []string
	seen, missing uint16
}

func (t *taskTracker) update(present uint16) string {
	gone := t.seen &^ present
	confirmed := gone & t.missing
	t.seen = (t.seen | present) &^ confirmed
	t.missing = gone &^ confirmed
	var completed []string
	for i, name := range t.names {
		if confirmed&(1<<i) != 0 {
			completed = append(completed, name)
		}
	}
	if len(completed) == 0 {
		return ""
	}
	return strings.Join(completed, "、") + " 已退出，请检查任务结果。"
}
