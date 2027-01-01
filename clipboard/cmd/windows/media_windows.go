package main

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"time"

	"xinhu/clipboard/cmd/windows/internal/desk"
	"xinhu/clipboard/link"
	"xinhu/clipboard/winmedia"
)

// Consent, session identity, jobs and UI fields belong to the window thread.
// Worker goroutines only send immutable data on the session-bound channel.
type mediaJob struct {
	kind   string
	cancel context.CancelFunc
}
type mediaResult struct {
	job *mediaJob
	err error
}

func (a *app) mediaSummary() string {
	names := []string{}
	for _, v := range []struct{ k, description string }{{"audio", "系统声音"}, {"monitor", "硬件监控"}, {"shot", "截图"}, {"action", "快捷操作"}} {
		if a.hub.workers[v.k] != nil {
			names = append(names, v.description)
		}
	}
	if len(names) == 0 {
		return ""
	}
	return "进行中 · " + strings.Join(names, "、")
}

func (a *app) requestMedia(kind string, data []byte) {
	h := &a.hub
	switch kind {
	case "subscribe":
		var requested struct {
			Monitor bool `json:"monitor"`
			Audio   bool `json:"audio"`
		}
		if json.Unmarshal(data, &requested) != nil {
			requested.Monitor = false
			requested.Audio = false
		}
		for k, on := range map[string]bool{"audio": requested.Audio, "monitor": requested.Monitor} {
			if on && h.caps.Permits(k) {
				a.startMedia(k, "")
			} else {
				a.stopMedia(k)
			}
		}
	case "capture":
		if !h.caps.Shot || string(data) != "primary" {
			return
		}
		if h.workers["shot"] != nil || time.Since(h.lastShot) < time.Second {
			a.bridge("response", []byte("shot:请等待上一次截图完成后再试。"))
			return
		}
		h.lastShot = time.Now()
		a.startMedia("shot", "")
	case "action":
		name := string(data)
		label := desk.ActionLabel(name)
		if !h.caps.Action || label == "" || h.requesting || h.workers["action"] != nil || time.Since(h.lastAction) < time.Second {
			return
		}
		a.returnInput(true)
		h.requesting = true
		defer func() { h.requesting = false; h.lastAction = time.Now(); a.syncControl(); a.render() }()
		session := a.state.Session
		a.leaveControl(nil)
		// MessageBox pumps native messages. Re-check the original session,
		// lock, pause and permission after the local user answers.
		result := dialog(a.hwnd, "已配对的 Mac 请求在此电脑上"+label+"。是否允许本次操作？", 0x124)
		if !a.sharingAllowed() || session != a.state.Session || !h.caps.Action {
			return
		}
		if result != 6 {
			a.bridge("response", []byte("Windows 已取消此次操作。"))
			return
		}
		a.startMedia("action", name)
	}
	a.render()
}

func (a *app) stopMedia(kind string) {
	if job := a.hub.workers[kind]; job != nil {
		job.cancel()
		delete(a.hub.workers, kind)
	}
}

func (a *app) startMedia(kind, action string) {
	h := &a.hub
	if h.workers[kind] != nil || !a.sharingAllowed() || !h.caps.Permits(kind) {
		return
	}
	ctx, cancel := context.WithCancel(a.root)
	job := &mediaJob{kind: kind, cancel: cancel}
	h.workers[kind] = job
	session, hwnd, commands, done := a.state.Session, a.hwnd, a.commands, h.complete
	go func() {
		emit := func(k string, data []byte) bool {
			if ctx.Err() != nil {
				return false
			}
			// Transient audio or metric congestion can drop one sample.
			// Reserve room for local keyboard, state and disconnect messages.
			if (k == "pcm" || k == "stats") && len(commands) > cap(commands)/2 {
				return true
			}
			select {
			case commands <- link.Command{Op: "bridge", Session: session, Kind: k, Data: data}:
				return true
			case <-ctx.Done():
				return false
			default:
				return k == "pcm" || k == "stats"
			}
		}
		var err error
		switch kind {
		case "shot":
			var png []byte
			png, err = winmedia.Screenshot(ctx)
			if err == nil && !emit("screenshot", png) {
				err = errors.New("发送繁忙，请重新请求截图。")
			}
		case "monitor":
			err = winmedia.Monitor(ctx, func(data []byte) bool { return emit("stats", data) })
		case "audio":
			err = winmedia.Audio(ctx, func(data []byte) bool { return emit("pcm", data) })
		case "action":
			err = winmedia.Action(ctx, action)
		}
		if ctx.Err() != nil {
			return
		}
		select {
		case done <- mediaResult{job, err}:
			post.Call(hwnd, wmMedia, 0, 0)
		case <-ctx.Done():
		}
	}()
}

func (a *app) finishMedia() {
	select {
	case result := <-a.hub.complete:
		kind := result.job.kind
		if a.hub.workers[kind] != result.job {
			return
		}
		a.stopMedia(kind)
		if !a.sharingAllowed() || !a.hub.caps.Permits(kind) {
			return
		}
		if result.err != nil {
			a.clipStatus = result.err.Error()
			message := a.clipStatus
			if kind != "action" {
				message = kind + ":" + message
			}
			a.bridge("response", []byte(message))
		} else if kind == "action" {
			a.bridge("response", []byte("Windows 已执行本次操作。"))
		} else if kind == "shot" {
			a.clipStatus = "已按 Mac 请求截取 Windows 主屏。"
		}
		a.render()
	default:
	}
}
