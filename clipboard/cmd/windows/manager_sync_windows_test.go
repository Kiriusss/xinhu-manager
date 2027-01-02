package main

import (
	"os"
	"testing"
)

func TestSyncBridgeProtocol(t *testing.T) {
	for n, action := range []string{"status", "check", "pause", "resume"} {
		cmd, ok := syncRequest(action)
		if !ok || int(cmd) != n {
			t.Fatal("incorrect command", action, cmd)
		}
	}
	for _, action := range []string{"", "Check", "check ", "pause\nresume", "run", "status\x00"} {
		if _, err := syncCommand(action); err == nil {
			t.Fatal("unrecognized operation accepted")
		}
	}
	for n := 0; n < 256; n++ {
		st, err := syncReply(byte(n))
		if n >= 0x40 && n <= 0x43 {
			if err != nil || st.Enabled != (n&1 == 1) || st.Busy != (n&2 == 2) {
				t.Fatalf("invalid state: %x", n)
			}
		} else if err == nil {
			t.Fatalf("unknown reply accepted: %x", n)
		}
	}
	if id, err := syncIdentity(uint32(os.Getpid())); err != nil || id == "" {
		t.Fatal("local user identity")
	}
	if _, err := syncIdentity(0); err == nil {
		t.Fatal("invalid process")
	}
}
