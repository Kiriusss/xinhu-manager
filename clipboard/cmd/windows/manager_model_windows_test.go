package main

import (
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"
)

// Neither the actual controller nor a model process is ever run by these tests.
func TestModelStatus(t *testing.T) {
	for _, test := range []struct {
		state, active    string
		loaded, conflict bool
		label            string
		ready, stopped   bool
	}{
		{"Stopped", "null", false, false, "已停止", false, true},
		{"Ready", "0", true, false, "已就绪", true, false},
		{"Ready", "0", false, false, "待命", true, false},
		{"Ready", "1", true, false, "处理中", false, false},
		{"Ready", "null", true, false, "状态未知", false, false},
		{"Ready", "0", true, true, "多服务冲突", false, false},
		{"Loading", "0", false, false, "加载中", false, false},
	} {
		raw := fmt.Sprintf("{\"Backend\":\"Glimmer\",\"Port\":9934,\"State\":%q,\"Loaded\":%t,\"Conflict\":%t,\"InFlight\":%s}", test.state, test.loaded, test.conflict, test.active)
		s, err := decodeModelStatus([]byte(raw))
		if err != nil || s.State != test.label || s.Ready != test.ready || s.Stopped != test.stopped || s.Conflict != test.conflict {
			t.Fatalf("%s: %+v %v", raw, s, err)
		}
	}
	for _, bad := range []string{"{}", "broken", "{\"Backend\":\"Glimmer\",\"Port\":9935,\"State\":\"Ready\",\"Loaded\":true,\"Conflict\":false}", "{\"Backend\":\"Strata\",\"Port\":9932,\"State\":\"Ready\",\"Loaded\":true}"} {
		if _, err := decodeModelStatus([]byte(bad)); err == nil {
			t.Fatal("accepted incomplete or mismatched service")
		}
	}
}

func TestModelActions(t *testing.T) {
	stopped := modelStatus{Backend: "Strata", Port: 9932, Stopped: true}
	ready := modelStatus{Backend: "Strata", Port: 9932, Ready: true}
	active := modelStatus{Backend: "Strata", Port: 9932}
	conflict := modelStatus{Backend: "Strata", Port: 9932, Ready: true, Conflict: true}
	for _, test := range []struct {
		action   string
		expected modelStatus
		target   string
	}{
		{"start", ready, ""}, {"stop", stopped, ""}, {"stop", conflict, ""}, {"stop", active, ""},
		{"apply", ready, ""}, {"start", stopped, "Strata; exit"}, {"stop", ready, "LlamaCpp"},
		{"switch", stopped, ""}, {"switch", ready, "Strata"}, {"switch", conflict, "LlamaCpp"},
		{"switch", active, "Glimmer"}, {"switch", stopped, "LlamaCpp;exit"},
		{"start", modelStatus{Backend: "Other", Port: 9932, Stopped: true}, ""},
	} {
		_, err := runModelCommand(test.action, test.expected, test.target, func(modelOperation) (modelStatus, error) {
			t.Fatal("invalid operation reached controller")
			return modelStatus{}, nil
		})
		if err == nil {
			t.Fatal("invalid action", test)
		}
	}
	calls := 0
	mock := func(req modelOperation) (modelStatus, error) {
		calls++
		if req.target != "Strata" || req.source != "Strata" {
			t.Fatal("unexpected controller invocation")
		}
		switch req.action {
		case "start":
			return ready, nil
		case "stop":
			return stopped, nil
		default:
			t.Fatal("unknown operation")
			return modelStatus{}, nil
		}
	}
	if got, err := runModelCommand("start", stopped, "Strata", mock); err != nil || got != ready {
		t.Fatal("start", got, err)
	}
	if got, err := runModelCommand("stop", ready, "", mock); err != nil || got != stopped || calls != 2 {
		t.Fatal("stop", got, err)
	}
	if _, err := runModelCommand("stop", ready, "", func(modelOperation) (modelStatus, error) { return ready, nil }); err == nil {
		t.Fatal("reported success before shutdown")
	}
}

func TestModelSwitch(t *testing.T) {
	for _, target := range []string{"LlamaCpp", "Strata", "StrataAbliterated", "Glimmer", "GlimmerUncensored"} {
		for _, stopped := range []bool{false, true} {
			source, state := "Strata", "Ready"
			if source == target {
				source = "LlamaCpp"
			}
			if stopped {
				state = "Stopped"
			}
			before := modelStatus{Backend: source, Port: modelBackends[source].port, Stopped: stopped, Ready: !stopped}
			after := modelStatus{Backend: target, Port: modelBackends[target].port, Ready: true}
			got, err := runModelCommand("switch", before, target, func(req modelOperation) (modelStatus, error) {
				if req.action != "switch" || req.target != target || req.source != source || req.state != state {
					t.Fatal("wrong switch request", req)
				}
				return after, nil
			})
			if got != after || err != nil {
				t.Fatal("switch", got, err)
			}
			if _, err = runModelCommand("switch", before, target, func(modelOperation) (modelStatus, error) { return before, nil }); err == nil {
				t.Fatal("original service still present")
			}
		}
	}
}

func TestModelScriptPin(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "Model-Service.ps1")
	cfg := filepath.Join(dir, "model-service.json")
	data := []byte("# Test fixture, never executed")
	if _, err := verifiedModelFile(cfg); err == nil {
		t.Fatal("implicit opt-in")
	}
	write := func(name string, data []byte) {
		t.Helper()
		if err := os.WriteFile(name, data, 0600); err != nil {
			t.Fatal(err)
		}
	}
	write(path, data)
	raw, err := json.Marshal(modelConfig{Path: path, SHA256: fmt.Sprintf("%X", sha256.Sum256(data))})
	if err != nil {
		t.Fatal(err)
	}
	write(cfg, append([]byte{0xef, 0xbb, 0xbf}, raw...))
	f, err := verifiedModelFile(cfg)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte("changed"), 0600); err == nil {
		f.Close()
		t.Fatal("script writable during use")
	}
	f.Close()
	write(path, []byte("changed"))
	if f, err = verifiedModelFile(cfg); err == nil {
		f.Close()
		t.Fatal("modified script accepted")
	}
}
