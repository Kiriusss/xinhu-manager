package main

// Register only one user-selected shortcut alongside the original Ctrl+grave.
// The shortcuts belong to a consenting, connected pair. Alt+Q must remain
// available to the focused Mac app as Command+Q.
type quickKey struct {
	name, label       string
	id, modifiers, vk uintptr
}

var quickKeys = [...]quickKey{
	{"f8", "F8", 16, 0x4000, 0x77},
	{"f13", "F13", 19, 0x4000, 0x7c},
	{"ctrl-alt-f9", "Ctrl+Alt+F9", 21, 0x4003, 0x78},
	{"ctrl-alt-shift-f9", "Ctrl+Alt+Shift+F9", 20, 0x4007, 0x78},
	{"alt-f3", "Alt + F3", 17, 0x4001, 0x72},
	{"alt-f2", "Alt + F2", 18, 0x4001, 0x71},
	{"off", "关闭", 0, 0, 0},
}

func lookupShortcut(name string) quickKey {
	if name == "" {
		return quickKeys[0]
	}
	for _, key := range quickKeys {
		if key.name == name {
			return key
		}
	}
	return quickKeys[len(quickKeys)-1]
}

func (k quickKey) register(hwnd uintptr) bool {
	if k.id == 0 {
		return true
	}
	ok, _, _ := user.NewProc("RegisterHotKey").Call(hwnd, k.id, k.modifiers, k.vk)
	return ok != 0
}

func (k *quickKey) unregister(hwnd uintptr) {
	if k.id != 0 {
		user.NewProc("UnregisterHotKey").Call(hwnd, k.id)
	}
	*k = quickKey{}
}

func (h *padControl) switchHint() string {
	if h.sides.hook != 0 {
		if h.quick.id != 0 {
			return h.quick.label + " 或双侧键切屏，再按一次返回。"
		}
		return "双侧键一起按切屏，再按一次返回。"
	}
	if h.quick.id != 0 {
		return h.quick.label + " 切屏，再按一次返回。"
	}
	if h.hotkey {
		return "Ctrl + 反引号切屏，再按一次返回。"
	}
	return "点「切换屏幕」进入。切换到其他 Windows 窗口可返回。"
}
func (h *padControl) switchKey(id uintptr) bool {
	return id != 0 && id == h.quick.id || id == switchHotkey && h.hotkey
}

// Match only a registered switch and only modifiers pressed in the
// current foreground visit. Ignore MOD_NOREPEAT when comparing masks.
func (h *padControl) returnChord(key int) bool {
	if h.phase != padLive || key < 1 || key >= len(h.pressed) || h.pressed[key] {
		return false
	}
	var mods uintptr
	for i, pair := range [4][2]int{{0xa4, 0xa5}, {0xa2, 0xa3}, {0xa0, 0xa1}, {0x5b, 0x5c}} {
		if h.pressed[pair[0]] || h.pressed[pair[1]] {
			mods |= 1 << i
		}
	}
	return h.matchesSwitch(uintptr(key), mods)
}

func (h *padControl) matchesSwitch(key, mods uintptr) bool {
	return (h.hotkey && key == 0xc0 && mods == 2) ||
		(h.quick.id != 0 && key == h.quick.vk && mods == h.quick.modifiers&15)
}

func (a *app) chooseShortcut() {
	h := &a.hub
	if !h.canChangeSwitch() {
		return
	}
	labels := make([]string, len(quickKeys))
	for i, k := range quickKeys {
		labels[i] = k.label
		if k.name == "f13" {
			labels[i] += "  （推荐绑定到鼠标侧键）"
		}
		if k.id == 0 {
			labels[i] = "关闭附加切屏键"
		}
		if k.name == lookupShortcut(a.prefs.Shortcut).name {
			labels[i] = "✓  " + labels[i]
		}
	}
	sideLabel := "同时按两个原生侧键切屏"
	if a.prefs.SideChord {
		sideLabel = "✓  " + sideLabel
	}
	labels = append(labels, sideLabel)
	h.choosing = true
	idx := a.popup(h.shortcutButton, labels)
	h.choosing = false
	a.applyShortcut(idx)
	a.render()
}

func (a *app) applyShortcut(idx int) {
	h := &a.hub
	if !h.canChangeSwitch() {
		return
	}
	if idx == len(quickKeys) {
		prefs := a.prefs
		prefs.SideChord = !prefs.SideChord
		if a.persist(prefs) {
			a.syncControl()
		}
		return
	}
	if idx < 0 || idx >= len(quickKeys) {
		return
	}
	key := quickKeys[idx]
	h.inputStatus = ""
	if a.duplexReady() && (h.quick.id == 0 || h.quick.id != key.id) {
		// Do not release the previous working key until the new one is ours.
		if !key.register(a.hwnd) {
			h.inputStatus = key.label + " 已被占用，保留原来的切屏键。"
			return
		}
		h.quick.unregister(a.hwnd)
		h.quick = key
	}
	prefs := a.prefs
	prefs.Shortcut = key.name
	if a.persist(prefs) {
		a.syncControl()
	}
}
