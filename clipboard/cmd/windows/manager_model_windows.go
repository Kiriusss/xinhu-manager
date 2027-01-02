package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

type modelStatus struct {
	Backend, Name, State     string
	Port                     int
	Ready, Stopped, Conflict bool
}

var modelBackends = map[string]struct {
	name string
	port int
}{
	"LlamaCpp":          {"Qwen4 llama.cpp", 9931},
	"Strata":            {"Qwen4 STRATA", 9932},
	"StrataAbliterated": {"Qwen4 STRATA SC117", 9933},
	"Glimmer":           {"Glimmer 1.5", 9934},
	"GlimmerUncensored": {"Glimmer 1.5 破甲版", 9935},
}

var (
	errModelConfig  = errors.New("未配置本机模型服务")
	errModelScript  = errors.New("模型脚本校验失败")
	errModelStatus  = errors.New("无法确认模型状态")
	errModelChanged = errors.New("模型状态已变，请刷新")
)

type modelConfig struct {
	Path, SHA256 string
}

// Local opt-in only. Neither a sync message nor the UI can select a file.
// Keep the verified file open without write/delete sharing until the child exits.
func verifiedModelFile(configPath string) (*os.File, error) {
	if !companionFile(configPath) {
		return nil, errModelConfig
	}
	cfgFile, err := os.Open(configPath)
	if err != nil {
		return nil, errModelConfig
	}
	defer cfgFile.Close()
	raw, err := io.ReadAll(io.LimitReader(cfgFile, 4097))
	var cfg modelConfig
	if err != nil || len(raw) > 4096 || json.Unmarshal(bytes.TrimPrefix(raw, []byte{0xef, 0xbb, 0xbf}), &cfg) != nil ||
		!strings.EqualFold(filepath.Base(cfg.Path), "Model-Service.ps1") || len(cfg.SHA256) != 64 || !companionFile(cfg.Path) {
		return nil, errModelScript
	}
	h, err := syscall.CreateFile(str(cfg.Path), syscall.GENERIC_READ, syscall.FILE_SHARE_READ, nil, syscall.OPEN_EXISTING, syscall.FILE_ATTRIBUTE_NORMAL, 0)
	if err != nil {
		return nil, errModelScript
	}
	f := os.NewFile(uintptr(h), cfg.Path)
	digest := sha256.New()
	n, err := io.Copy(digest, io.LimitReader(f, 1<<20+1))
	if err != nil || n == 0 || n > 1<<20 || !strings.EqualFold(hex.EncodeToString(digest.Sum(nil)), cfg.SHA256) {
		f.Close()
		return nil, errModelScript
	}
	return f, nil
}

// Leave model ownership checks, GPU serialization, in-flight request
// protection and engine shutdown to the user's existing controller.
// Hold the controller's reentrant mutex over the last check and its action.
// Switch takes a destination, so it cannot check the expected source itself.
// Return only scalar service state, never logs, paths or request details.
const modelCommand = `
$ErrorActionPreference='Stop'
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
$path=$env:XINHU_MODEL_FILE
$action=$env:XINHU_MODEL_ACTION
$expected=$env:XINHU_MODEL_BACKEND
$target=$env:XINHU_MODEL_TARGET
if ($action -eq 'status') {
 $s=& $path -Action Status
} else {
 $gate=[Threading.Mutex]::new($false,'Local\Qwen4-Glimmer-Panel-GPU0')
 $owns=$false
 try {
   try { $owns=$gate.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owns=$true }
   if (!$owns) {exit 41}
   $s=& $path -Action Status
   if ($s.Conflict -or $s.Backend -ne $expected -or $s.State -ne $env:XINHU_MODEL_STATE) {exit 41}
   if ($action -eq 'start' -and $s.State -eq 'Stopped') {
     $result=& $path -Action Start -Backend $expected -SelectDsh:([bool]$s.SyncDsh) 6>$null
   } elseif ($action -eq 'stop' -and $s.State -eq 'Ready') {
     $null=& $path -Action Stop -Backend $expected 6>$null
   } elseif ($action -eq 'switch' -and $target -ne $expected -and $s.State -in 'Stopped','Ready') {
     $result=& $path -Action Switch -Backend $target -SelectDsh:([bool]$s.SyncDsh) 6>$null
   } else {exit 41}
   $s=& $path -Action Status
 } finally {
   if ($owns) { $gate.ReleaseMutex() }
   $gate.Dispose()
 }
}
[pscustomobject]@{
 Backend=$s.Backend; Port=$s.Port; State=$s.State; Conflict=$s.Conflict
 Loaded=$s.Loaded; InFlight=$s.Runtime.activity.in_flight; SyncWarning=[bool]$result.Warning
} | ConvertTo-Json -Compress
`

func decodeModelStatus(data []byte) (modelStatus, error) {
	var result struct {
		Backend, State   string
		Port             int
		Loaded, Conflict *bool
		InFlight         *int
		SyncWarning      bool
	}
	if json.Unmarshal(data, &result) != nil {
		return modelStatus{}, errModelStatus
	}
	backend, ok := modelBackends[result.Backend]
	if !ok || result.Port != backend.port || result.Loaded == nil || result.Conflict == nil {
		return modelStatus{}, errModelStatus
	}
	s := modelStatus{Backend: result.Backend, Name: backend.name, Port: result.Port, Conflict: *result.Conflict}
	switch {
	case s.Conflict:
		s.State = "多服务冲突"
	case result.State == "Stopped" && !*result.Loaded:
		s.State, s.Stopped = "已停止", true
	case result.State == "Loading":
		s.State = "加载中"
	case result.State != "Ready":
		return modelStatus{}, errModelStatus
	case result.Backend != "LlamaCpp" && (result.InFlight == nil || *result.InFlight < 0):
		s.State = "状态未知"
	case result.InFlight != nil && *result.InFlight > 0:
		s.State = "处理中"
	case !*result.Loaded:
		s.State, s.Ready = "待命", true
	default:
		s.State, s.Ready = "已就绪", true
	}
	if result.SyncWarning {
		return s, errors.New("模型已启动，DSH 同步失败")
	}
	return s, nil
}

type modelOperation struct {
	action, source, state, target string
}

func invokeModel(req modelOperation) (modelStatus, error) {
	script, err := verifiedModelFile(modelConfigPath())
	if err != nil {
		return modelStatus{}, err
	}
	defer script.Close()
	timeout := 18 * time.Second
	if req.action == "switch" {
		timeout = 22 * time.Minute // allow a failed load and restoration
	} else if req.action != "status" {
		timeout = 12 * time.Minute
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, systemPath("WindowsPowerShell\\v1.0\\powershell.exe"), "-NoLogo", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", modelCommand)
	cmd.Dir = filepath.Dir(script.Name())
	cmd.Env = append(os.Environ(), "XINHU_MODEL_FILE="+script.Name(), "XINHU_MODEL_ACTION="+req.action,
		"XINHU_MODEL_BACKEND="+req.source, "XINHU_MODEL_STATE="+req.state, "XINHU_MODEL_TARGET="+req.target)
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	cmd.WaitDelay = 3 * time.Second
	data, err := cmd.Output()
	if err != nil {
		if ctx.Err() != nil {
			return modelStatus{}, errors.New("模型操作超时，请刷新")
		}
		if cmd.ProcessState != nil && cmd.ProcessState.ExitCode() == 41 {
			return modelStatus{}, errModelChanged
		}
		switch req.action {
		case "start":
			return modelStatus{}, errors.New("启动失败，请查看模型面板")
		case "stop":
			return modelStatus{}, errors.New("未能停止，请检查请求状态")
		case "switch":
			return modelStatus{}, errors.New("切换失败，请查看模型面板")
		}
		return modelStatus{}, errModelStatus
	}
	return decodeModelStatus(data)
}

func modelConfigPath() string {
	return filepath.Join(companionLocal(), "XinhuClipboard", "model-service.json")
}

func readModelStatus() (modelStatus, error) {
	return invokeModel(modelOperation{action: "status"})
}

func runModelAction(action string, expected modelStatus, target string) (modelStatus, error) {
	return runModelCommand(action, expected, target, invokeModel)
}

func runModelCommand(action string, expected modelStatus, target string, call func(modelOperation) (modelStatus, error)) (modelStatus, error) {
	backend, ok := modelBackends[expected.Backend]
	if !ok || expected.Port != backend.port || expected.Conflict || expected.Stopped == expected.Ready {
		return modelStatus{}, errModelChanged
	}
	if action == "switch" {
		if _, ok := modelBackends[target]; !ok || target == expected.Backend {
			return modelStatus{}, errModelChanged
		}
	} else {
		if target != "" && target != expected.Backend || !(action == "start" && expected.Stopped || action == "stop" && expected.Ready) {
			return modelStatus{}, errModelChanged
		}
		target = expected.Backend
	}
	op := modelOperation{action: action, source: expected.Backend, state: "Ready", target: target}
	if expected.Stopped {
		op.state = "Stopped"
	}
	s, err := call(op)
	if err != nil {
		return s, err
	}
	if s.Backend != target || s.Conflict || s.Stopped != (action == "stop") {
		return s, errModelChanged
	}
	return s, nil
}
