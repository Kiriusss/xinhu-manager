package main

import "time"

// In-flight commands belong to the application. Dismissing and reopening
// the panel must never replay a command or interrupt model loading.
type managerJobs struct {
	busy                    uintptr
	change                  chan managerChange
	model                   modelStatus
	modelAction, modelError string
	nextModel               time.Time
	result                  chan modelResult
}

type managerChange struct {
	apps   companionApps
	notice string
}

type modelResult struct {
	status modelStatus
	err    error
}

func managerHealth() int {
	code := 0
	if !smoothBarRunning() {
		code |= 1
	}
	apps := managerApps()
	if !apps.syncOK {
		code |= 2
	}
	if !apps.imeOK {
		code |= 4
	}
	if _, err := readModelStatus(); err != nil {
		code |= 8
	}
	return code
}

func managerApps() companionApps {
	apps := readCompanionApps()
	if apps.Sync.Installed && apps.Sync.Running {
		s, err := syncCommand("status")
		if err == nil {
			apps.schedule, apps.syncOK = s, true
			switch {
			case s.Busy:
				apps.Sync.Detail = "正在检查"
			case s.Enabled:
				apps.Sync.Detail = "自动检查已开启"
			default:
				apps.Sync.Detail = "自动检查已暂停"
			}
		} else {
			apps.Sync.Detail = "控制不可用"
		}
	}
	if apps.IME.Installed {
		f, err := readIMEFlags()
		if err == nil {
			apps.flags, apps.imeOK = f, true
		}
	}
	return apps
}

func imeValue(f imeFlags, id uintptr) bool {
	switch id {
	case managerPredict:
		return f.Enabled
	case managerAuto:
		return f.Automatic
	case managerBar:
		return f.StatusBar
	case managerCorrection:
		return f.Correction
	}
	return false
}

func managerChangeRequest(id uintptr, apps companionApps, sync func(string) (syncStatus, error), change func(int, bool, bool) error) string {
	switch id {
	case managerCheck, managerSchedule:
		cmd := "check"
		if id == managerSchedule {
			cmd = "resume"
			if apps.schedule.Enabled {
				cmd = "pause"
			}
		}
		if _, err := sync(cmd); err != nil {
			return err.Error()
		}
		switch cmd {
		case "check":
			return "已发起检查"
		case "pause":
			return "自动检查已暂停"
		default:
			return "已恢复自动检查"
		}
	case managerPredict, managerAuto, managerBar, managerCorrection:
		old := imeValue(apps.flags, id)
		if err := change(int(id-managerPredict), old, !old); err != nil {
			return err.Error()
		}
		return "输入法设置已更新"
	}
	return ""
}

func (a *app) changeManagerSetting(id uintptr) {
	m, q := &a.manager, &a.quick
	if q.change != nil || !a.managerView().enabled(id) {
		return
	}
	apps := m.apps
	if id == managerPredict && !apps.flags.Enabled {
		if time.Now().After(m.confirmPredict) {
			m.confirmPredict = time.Now().Add(8 * time.Second)
			m.notice = "将向推理服务发送光标附近文字，再点一次确认"
			a.updateManager()
			return
		}
		m.confirmPredict = time.Time{}
	}
	m.pending = nil // a read from before this click cannot replace its result
	job, owner := make(chan managerChange, 1), a.hwnd
	q.change, q.busy = job, id
	m.notice = "正在应用…"
	a.updateManager()
	go func() {
		n := managerChangeRequest(id, apps, syncCommand, setIMEFlag)
		job <- managerChange{apps: managerApps(), notice: n}
		post.Call(owner, wmManagerReady, 0, 0)
	}()
}

func (a *app) startModelJob(action string) {
	q := &a.quick
	if q.result != nil {
		return
	}
	if action == "status" && time.Now().Before(q.nextModel) {
		return
	}
	job, owner, expected := make(chan modelResult, 1), a.hwnd, q.model
	target := expected.Backend
	if action == "switch" {
		target = a.manager.target
		a.manager.target = ""
	}
	q.modelAction, q.result = action, job
	if action != "status" {
		a.manager.notice = ""
		a.updateManager()
	}
	go func() {
		var r modelResult
		if action == "status" {
			r.status, r.err = readModelStatus()
		} else {
			r.status, r.err = runModelAction(action, expected, target)
		}
		job <- r
		post.Call(owner, wmManagerReady, 0, 0)
	}()
}

func (a *app) finishManagerJobs() {
	q, m := &a.quick, &a.manager
	select {
	case r := <-q.change:
		q.change, q.busy = nil, 0
		if m.hwnd != 0 {
			m.apps, m.loaded, m.notice = r.apps, true, r.notice
		}
	default:
	}
	select {
	case r := <-q.result:
		q.model, q.modelError = r.status, ""
		q.nextModel = time.Now().Add(20 * time.Second)
		if r.err != nil {
			q.modelError = r.err.Error()
			q.nextModel = time.Now().Add(5 * time.Second)
		}
		if q.modelAction != "status" && m.hwnd != 0 && r.err == nil {
			m.notice = r.status.Name + " · " + r.status.State
		}
		q.modelAction, q.result = "", nil
	default:
	}
}
