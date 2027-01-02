package main

import (
	"context"

	"xinhu/clipboard/cmd/windows/internal/relay"
	"xinhu/clipboard/link"
	"xinhu/clipboard/winclip"
)

func (a *app) stopBoard() {
	if a.board != nil {
		user.NewProc("RemoveClipboardFormatListener").Call(a.hwnd)
		a.board.Stop()
		a.board = nil
	}
}

func (a *app) startBoard() {
	if a.suspended || a.locked || a.forgetting || a.prefs.Paused || a.state.Status != "connected" || a.state.Session == "" || a.board != nil {
		return
	}
	hwnd, prefs, session := a.hwnd, a.prefs, a.state.Session
	listening, _, _ := user.NewProc("AddClipboardFormatListener").Call(hwnd)
	a.board = relay.Start(session, prefs.Text, prefs.Images, prefs.Files, a.commands, relay.Clipboard{
		Notifications: listening != 0,
		Sequence:      winclip.Sequence, Busy: winclip.ErrBusy,
		Owns: func() bool { return winclip.Owns(hwnd) },
		Read: func() (string, []byte, error) { return winclip.ReadEnabled(prefs.Text, prefs.Images, prefs.Files) },
		Status: func(kind, msg string) {
			select {
			case a.events <- link.Event{Event: "boardStatus", Session: session, Kind: kind, Message: msg}:
				post.Call(hwnd, wmLink, 0, 0)
			default:
			}
		},
		Write: func(ctx context.Context, k string, d []byte, n uint32) error {
			return winclip.WriteIfActive(ctx, hwnd, k, d, n)
		},
	})
}
