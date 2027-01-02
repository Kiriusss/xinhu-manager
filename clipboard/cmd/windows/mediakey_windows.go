package main

import (
	"context"
	"syscall"
	"time"
	"unsafe"

	"xinhu/clipboard/cmd/windows/internal/desk"
	"xinhu/clipboard/winmedia"
)

const (
	wmLocalMedia    = 0x8006
	localMediaTimer = 26
	vkScrollLock    = 0x91
	mediaOwner      = "Local\\WheelFn.ATK.U2.1" // shared with standalone WheelFn
)

type mediaKeyPacket struct {
	vk, scan, flags, stamp uint32
	extra                  uintptr
}

// All state is confined to the existing UI thread. The media control is
// independent of pairing, remote permissions and both native X buttons.
type localMedia struct {
	owner                                          syscall.Handle
	keyHook, wheelHook, keyCallback, wheelCallback uintptr
	key                                            desk.MediaKey
	pending                                        desk.MediaTap
	at                                             time.Time
	steps                                          int
	route                                          *mediaRoute
	indicator                                      mediaIndicator
}

type mediaRoute struct {
	cmd, window uintptr
	at          time.Time
	cancel      context.CancelFunc
	done        chan bool
}

func (m *localMedia) cancelRoute() {
	if m.route != nil {
		m.route.cancel()
		m.route = nil
	}
}

var (
	setMediaHook   = user.NewProc("SetWindowsHookExW")
	dropMediaHook  = user.NewProc("UnhookWindowsHookEx")
	mediaSetTimer  = user.NewProc("SetTimer")
	mediaKillTimer = user.NewProc("KillTimer")
)

func claimMediaKey(name string) syscall.Handle {
	h, _, err := kernel.NewProc("CreateMutexW").Call(0, 0, uintptr(unsafe.Pointer(str(name))))
	if h != 0 && err == syscall.ERROR_ALREADY_EXISTS {
		syscall.CloseHandle(syscall.Handle(h))
		return 0
	}
	return syscall.Handle(h)
}

func (a *app) startMediaKey() string {
	m := &a.local
	if m.keyHook != 0 {
		return ""
	}
	if !a.hub.sessionsOK || a.locked || a.suspended {
		return "当前 Windows 会话不可用，暂时无法启用媒体侧键。"
	}
	if m.owner = claimMediaKey(mediaOwner); m.owner == 0 {
		return "媒体侧键已被占用。如果正在运行 WheelFn，请先从托盘退出独立版，再开启此项。"
	}
	if m.keyCallback == 0 {
		m.keyCallback = syscall.NewCallback(a.mediaKeyProc)
		m.wheelCallback = syscall.NewCallback(a.mediaWheelProc)
	}
	m.keyHook, _, _ = setMediaHook.Call(13, m.keyCallback, a.instance, 0)
	if m.keyHook == 0 {
		a.stopMediaKey()
		return "无法启用媒体侧键。"
	}
	return ""
}

func (a *app) cancelMediaKey() {
	m := &a.local
	m.cancelRoute()
	a.clearIndicator()
	if m.wheelHook != 0 {
		dropMediaHook.Call(m.wheelHook)
		m.wheelHook = 0
	}
	if a.hwnd != 0 {
		mediaKillTimer.Call(a.hwnd, localMediaTimer)
	}
	m.key, m.pending, m.steps = desk.MediaKey{}, desk.MediaTap{}, 0
}

func (a *app) stopMediaKey() {
	a.cancelMediaKey()
	m := &a.local
	if m.keyHook != 0 {
		dropMediaHook.Call(m.keyHook)
		m.keyHook = 0
	}
	if m.owner != 0 {
		syscall.CloseHandle(m.owner)
		m.owner = 0
	}
}

func (a *app) toggleMediaKey() {
	p := a.prefs
	if a.local.keyHook == 0 {
		if dialog(a.hwnd, "启用本机媒体侧键？\r\n\r\n请将鼠标下侧键绑定为 Scroll Lock。键盘上的同名按键也会被占用。\r\n\r\n单击播放或暂停，双击下一首，三击上一首。优先控制已开启 SMTC 的网易云音乐，否则跟随 Windows 当前播放器。\r\n\r\n点按时短暂显示歌名、歌手和封面。按住并滚动调节系统音量。识别到游戏时只调音量。", 0x124) != 6 {
			return
		}
		if why := a.startMediaKey(); why != "" {
			dialog(a.hwnd, why, 0x30)
			return
		}
		p.MediaKey = true
	} else {
		a.stopMediaKey()
		p.MediaKey = false
	}
	a.persist(p)
}

func (a *app) mediaKeyReady() bool {
	return a.local.keyHook != 0 && !a.locked && !a.suspended && a.hub.phase == padOff && !a.hub.receiver.Running()
}

func (a *app) mediaKeyProc(code, msg uintptr, p *mediaKeyPacket) uintptr {
	// Ignore injected input (including a remote keyboard). No other key is
	// captured, stored or sent. Only the local Scroll Lock binding is consumed.
	if code == 0 && p != nil && p.vk == vkScrollLock && p.flags&0x12 == 0 && a.local.keyHook != 0 {
		if a.mediaKeyReady() {
			a.mediaKeyEvent(msg == 0x100 || msg == 0x104)
		} else {
			a.cancelMediaKey()
		}
		return 1
	}
	r, _, _ := nextMouseHook.Call(0, code, msg, uintptr(unsafe.Pointer(p)))
	return r
}

func (a *app) mediaKeyEvent(down bool) {
	m := &a.local
	now := time.Now()
	if down && m.wheelHook == 0 {
		// Avoid a permanent mouse hook on high-polling-rate gaming mice.
		m.wheelHook, _, _ = setMediaHook.Call(14, m.wheelCallback, a.instance, 0)
		if m.wheelHook == 0 {
			a.cancelMediaKey()
			return
		}
	}
	window, _, _ := foreground.Call()
	a.scheduleMediaKey(now, m.key.Key(now, window, down))
}

func (a *app) mediaWheelProc(code, msg uintptr, p *mouseHookPacket) uintptr {
	m := &a.local
	if code == 0 && msg == 0x20a && p != nil && p.flags&3 == 0 && m.wheelHook != 0 && a.mediaKeyReady() {
		if steps, ok := m.key.Wheel(time.Now(), int(int16(p.data>>16))); ok {
			if steps != 0 {
				m.steps = max(-100, min(100, m.steps+steps))
				post.Call(a.hwnd, wmLocalMedia, 0, 0)
			}
			return 1
		}
		// The idle limit may have elapsed just before the timer was delivered.
		a.cancelMediaKey()
	}
	r, _, _ := nextMouseHook.Call(0, code, msg, uintptr(unsafe.Pointer(p)))
	return r
}

func (a *app) scheduleMediaKey(now time.Time, ready desk.MediaTap) {
	m := &a.local
	if !m.key.Held() && m.wheelHook != 0 {
		dropMediaHook.Call(m.wheelHook)
		m.wheelHook = 0
	}
	mediaKillTimer.Call(a.hwnd, localMediaTimer)
	if wait := m.key.Wait(now); wait > 0 {
		ms := (wait + time.Millisecond - 1) / time.Millisecond
		if ok, _, _ := mediaSetTimer.Call(a.hwnd, localMediaTimer, uintptr(ms), 0); ok == 0 {
			a.cancelMediaKey()
			return
		}
	}
	if ready.Count != 0 {
		m.pending, m.at = ready, now
		post.Call(a.hwnd, wmLocalMedia, 0, 0)
	}
}

func mediaTapCommand(n int) uintptr {
	switch n {
	case 1:
		return 14 // APPCOMMAND_MEDIA_PLAY_PAUSE
	case 2:
		return 11 // APPCOMMAND_MEDIA_NEXTTRACK
	case 3:
		return 12 // APPCOMMAND_MEDIA_PREVIOUSTRACK
	}
	return 0
}

// Resolve the player off the hook/UI thread. The worker only sees immutable
// values. Each gesture owns its own reply channel so a late result cannot
// reach the system player after a screen switch, lock or newer gesture.
func (a *app) startMediaRoute(cmd, window uintptr, at time.Time) {
	a.local.cancelRoute()
	ctx, cancel := context.WithDeadline(context.Background(), at.Add(time.Second))
	r := &mediaRoute{cmd: cmd, window: window, at: at, cancel: cancel, done: make(chan bool, 1)}
	a.local.route = r
	hwnd := a.hwnd
	go func() {
		defer cancel()
		matched := winmedia.ControlCloudMusic(ctx, cmd, func() bool { return mediaDesktop(window) })
		r.done <- matched
		post.Call(hwnd, wmLocalMedia, 0, 0)
	}()
}

func (m *localMedia) completedRoute(now time.Time) (cmd, window uintptr, cloud bool) {
	r := m.route
	if r == nil {
		return 0, 0, false
	}
	select {
	case matched := <-r.done:
		m.cancelRoute()
		if now.Sub(r.at) < time.Second {
			return r.cmd, r.window, matched
		}
	default:
	}
	return 0, 0, false
}

// WM_LOCALMEDIA is only a wakeup. Command ids never come from the message
// or the paired computer. Volume always stays on the system output.
func (a *app) dispatchMediaKey() {
	m := &a.local
	tap, at, steps := m.pending, m.at, m.steps
	m.pending, m.steps = desk.MediaTap{}, 0
	if !a.mediaKeyReady() {
		m.cancelRoute()
		a.clearIndicator()
		return
	}
	if cmd, window, cloud := m.completedRoute(time.Now()); cmd != 0 && mediaDesktop(window) && a.mediaKeyReady() {
		if !cloud {
			defProc.Call(a.hwnd, 0x319, a.hwnd, cmd<<16)
		}
		a.requestIndicator(window, cmd, cloud)
	}
	if steps != 0 {
		cmd := uintptr(10) // APPCOMMAND_VOLUME_UP
		if steps < 0 {
			cmd, steps = 9, -steps
		}
		for range steps {
			defProc.Call(a.hwnd, 0x319, a.hwnd, cmd<<16)
		}
		window, _, _ := foreground.Call()
		a.requestIndicator(window, cmd, false)
	}
	if cmd := mediaTapCommand(tap.Count); cmd != 0 && time.Since(at) < time.Second && mediaDesktop(tap.Window) && a.mediaKeyReady() {
		m.indicator.cancelRead()
		a.startMediaRoute(cmd, tap.Window, at)
	}
}
