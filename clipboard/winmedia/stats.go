package winmedia

type sample struct {
	CPU         *float64 `json:"cpu,omitempty"`
	MemoryUsed  uint64   `json:"memoryUsedMiB,omitempty"`
	MemoryTotal uint64   `json:"memoryTotalMiB,omitempty"`
	GPU         *uint32  `json:"gpu,omitempty"`
	GPUName     string   `json:"gpuName,omitempty"`
	VRAMUsed    *uint64  `json:"vramUsedMiB,omitempty"`
	VRAMTotal   *uint64  `json:"vramTotalMiB,omitempty"`
	Power       *float64 `json:"powerW,omitempty"`
	Temp        *uint32  `json:"temperatureC,omitempty"`
	TaskEvent   string   `json:"taskEvent,omitempty"`
}

type times struct{ idle, kernel, user uint64 }

func load(prev, now times) *float64 {
	// GetSystemTimes kernel time includes idle. Omit discontinuous samples.
	if prev == (times{}) || now.kernel < prev.kernel || now.user < prev.user || now.idle < prev.idle {
		return nil
	}
	total := (now.kernel - prev.kernel) + (now.user - prev.user)
	idle := now.idle - prev.idle
	if total == 0 || idle > total {
		return nil
	}
	busy := 100 * float64(total-idle) / float64(total)
	return &busy
}
