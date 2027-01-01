package winmedia

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

var (
	getTimes      = kernel.NewProc("GetSystemTimes")
	memStatus     = kernel.NewProc("GlobalMemoryStatusEx")
	sessionForPID = kernel.NewProc("ProcessIdToSessionId")
)

func cpuTimes() times {
	var t times
	ok, _, _ := getTimes.Call(uintptr(unsafe.Pointer(&t.idle)), uintptr(unsafe.Pointer(&t.kernel)), uintptr(unsafe.Pointer(&t.user)))
	if ok == 0 {
		return times{}
	}
	return t
}

func (s *sample) memory() {
	var m struct {
		Size, Percent    uint32
		Total, Available uint64
		Other            [5]uint64
	}
	m.Size = uint32(unsafe.Sizeof(m))
	ok, _, _ := memStatus.Call(uintptr(unsafe.Pointer(&m)))
	if ok != 0 && m.Available <= m.Total {
		s.MemoryTotal = m.Total >> 20
		s.MemoryUsed = (m.Total - m.Available) >> 20
	}
}

func session(pid uint32) (uint32, bool) {
	var id uint32
	ok, _, _ := sessionForPID.Call(uintptr(pid), uintptr(unsafe.Pointer(&id)))
	return id, ok != 0
}

func (t *taskTracker) poll() string {
	if len(t.names) == 0 {
		return ""
	}
	current, ok := session(uint32(os.Getpid()))
	if !ok {
		return ""
	}
	h, err := syscall.CreateToolhelp32Snapshot(syscall.TH32CS_SNAPPROCESS, 0)
	if err != nil {
		return ""
	}
	defer syscall.CloseHandle(h)
	var entry syscall.ProcessEntry32
	entry.Size = uint32(unsafe.Sizeof(entry))
	var mask uint16
	for err = syscall.Process32First(h, &entry); err == nil; err = syscall.Process32Next(h, &entry) {
		name := syscall.UTF16ToString(entry.ExeFile[:])
		for i, n := range t.names {
			if strings.EqualFold(name, n) {
				id, ok := session(entry.ProcessID)
				if !ok {
					return ""
				}
				if id == current {
					mask |= 1 << i
				}
			}
		}
	}
	if err != syscall.ERROR_NO_MORE_FILES {
		return ""
	}
	return t.update(mask)
}

// NVML is optional. Only load a system driver from its documented absolute
// location, and only for an active monitoring session. Every query may be
// unsupported independently on a consumer GPU.
type nvml struct {
	dll    *syscall.DLL
	close  *syscall.Proc
	device uintptr
	name   string
}

func nvidia() *nvml {
	for _, dir := range []string{windowsDirectory("GetSystemDirectoryW"), filepath.Join(programFiles(), "NVIDIA Corporation", "NVSMI")} {
		if !filepath.IsAbs(dir) {
			continue
		}
		dll, err := syscall.LoadDLL(filepath.Join(dir, "nvml.dll"))
		if err != nil {
			continue
		}
		init, e1 := dll.FindProc("nvmlInit_v2")
		done, e2 := dll.FindProc("nvmlShutdown")
		get, e3 := dll.FindProc("nvmlDeviceGetHandleByIndex_v2")
		if e1 != nil || e2 != nil || e3 != nil {
			dll.Release()
			continue
		}
		if code, _, _ := init.Call(); code != 0 {
			dll.Release()
			continue
		}
		n := &nvml{dll: dll, close: done}
		if code, _, _ := get.Call(0, uintptr(unsafe.Pointer(&n.device))); code != 0 || n.device == 0 {
			n.release()
			continue
		}
		if p, e := dll.FindProc("nvmlDeviceGetName"); e == nil {
			var b [96]byte
			if code, _, _ := p.Call(n.device, uintptr(unsafe.Pointer(&b[0])), uintptr(len(b))); code == 0 {
				name, _, _ := strings.Cut(string(b[:]), "\x00")
				n.name = strings.ToValidUTF8(name, "")
			}
		}
		return n
	}
	return nil
}

func (n *nvml) release() {
	if n != nil {
		n.close.Call()
		n.dll.Release()
	}
}

func (n *nvml) sample(s *sample) {
	if n == nil {
		return
	}
	s.GPUName = n.name
	if p, e := n.dll.FindProc("nvmlDeviceGetUtilizationRates"); e == nil {
		var util [2]uint32
		if code, _, _ := p.Call(n.device, uintptr(unsafe.Pointer(&util[0]))); code == 0 && util[0] <= 100 {
			s.GPU = &util[0]
		}
	}
	if p, e := n.dll.FindProc("nvmlDeviceGetMemoryInfo"); e == nil {
		var m struct{ Total, Free, Used uint64 }
		if code, _, _ := p.Call(n.device, uintptr(unsafe.Pointer(&m))); code == 0 && m.Total > 0 && m.Used <= m.Total {
			total, used := m.Total>>20, m.Used>>20
			s.VRAMTotal, s.VRAMUsed = &total, &used
		}
	}
	if p, e := n.dll.FindProc("nvmlDeviceGetPowerUsage"); e == nil {
		var milliW uint32
		if code, _, _ := p.Call(n.device, uintptr(unsafe.Pointer(&milliW))); code == 0 {
			watts := float64(milliW) / 1000
			s.Power = &watts
		}
	}
	if p, e := n.dll.FindProc("nvmlDeviceGetTemperature"); e == nil {
		var c uint32
		if code, _, _ := p.Call(n.device, 0, uintptr(unsafe.Pointer(&c))); code == 0 {
			s.Temp = &c
		}
	}
}

// Monitor sends bounded JSON summaries. It never publishes the process
// snapshot, filenames of active projects or user identity.
func Monitor(ctx context.Context, emit func([]byte) bool) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if emit == nil {
		return errSettings
	}
	prev := cpuTimes()
	cfg, _ := readSettings()
	tasks := taskTracker{names: cfg.Watch}
	gpu := nvidia()
	defer gpu.release()
	first := time.NewTimer(250 * time.Millisecond)
	defer first.Stop()
	select {
	case <-first.C:
	case <-ctx.Done():
		return ctx.Err()
	}
	tick := time.NewTicker(2 * time.Second)
	defer tick.Stop()
	for ctx.Err() == nil {
		now := cpuTimes()
		s := sample{CPU: load(prev, now)}
		prev = now
		s.memory()
		gpu.sample(&s)
		s.TaskEvent = tasks.poll()
		b, err := json.Marshal(s)
		if err != nil {
			return err
		}
		if ctx.Err() != nil || !emit(b) {
			return ctx.Err()
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-tick.C:
		}
	}
	return ctx.Err()
}
