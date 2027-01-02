package relay

import (
	"context"
	"errors"
	"time"

	"xinhu/clipboard/link"
)

// A worker belongs to exactly one authenticated session and one set of
// preferences. No contents or in-flight conversions survive pause/reconnect.
type Board struct {
	paste               pasteGate
	ctx                 context.Context
	cancel              context.CancelFunc
	session             string
	text, images, files bool
	// Only the UI goroutine records/consumes this snapshot. The worker
	// compares the saved value with both its own baseline and the OS.
	fileSequence uint32
	incoming     chan delivery
	changed      chan struct{}
	commands     chan<- link.Command

	sequence func() uint32
	owns     func() bool
	read     func() (string, []byte, error)
	write    func(context.Context, string, []byte, uint32) error
	busy     error
	status   func(kind, message string)

	// Owned by the worker.
	seen         uint32
	replaced     uint32 // previous sequence replaced by our last successful write
	readSequence uint32
	readFailures int
}

// Clipboard adapters allow isolated tests without accessing a user's clipboard.
type Clipboard struct {
	Notifications bool
	Sequence      func() uint32
	Owns          func() bool
	Read          func() (string, []byte, error)
	Write         func(context.Context, string, []byte, uint32) error
	Busy          error
	Status        func(kind, message string)
}

func Start(session string, text, images, files bool, commands chan<- link.Command, adapter Clipboard) *Board {
	ctx, cancel := context.WithCancel(context.Background())
	b := &Board{ctx: ctx, cancel: cancel, session: session, text: text, images: images, files: files, status: adapter.Status, owns: adapter.Owns, commands: commands,
		incoming: make(chan delivery, 1), sequence: adapter.Sequence, read: adapter.Read, write: adapter.Write, busy: adapter.Busy, seen: adapter.Sequence()}
	b.paste.set(b.seen, Ready)
	if adapter.Notifications {
		b.changed = make(chan struct{}, 1)
	}
	go b.run()
	return b
}

func (b *Board) Stop() { b.cancel() }

// Win32 may send several notifications for a single copy. Only wake the
// session worker; never open or convert the clipboard on the input thread.
func (b *Board) Notify() {
	select {
	case b.changed <- struct{}{}:
	default:
	}
}

type delivery struct {
	e   link.Event
	seq uint32
}

func (b *Board) allows(kind string) bool {
	return kind == "text" && b.text || kind == "png" && b.images || kind == "files" && b.files
}

// Track the start, not the end, of a potentially long transfer. A poll
// may already have consumed the intervening change before the data arrives.
func (b *Board) Transfer(e link.Event) {
	if e.Session != b.session || !b.files || b.ctx.Err() != nil || e.Kind != "receive" {
		return
	}
	switch e.Status {
	case "receiving":
		b.fileSequence = b.sequence()
	case "failed", "cancelled":
		b.fileSequence = 0
	}
}

func (b *Board) report(kind, message string) {
	if b.status != nil && b.ctx.Err() == nil {
		b.status(kind, message)
	}
}

// Reply only to requests from the live session. Enqueue runs on the
// window thread, so a stalled peer must not hold up a lock or pause.
func (b *Board) imageResult(e link.Event, ok bool) {
	if e.Kind != "png" || e.ImageID == 0 || e.Session != b.session || b.ctx.Err() != nil {
		return
	}
	select {
	case b.commands <- link.Command{Op: "imageResult", Session: b.session, ImageID: e.ImageID, OK: ok}:
	default:
	}
}

// Only the latest pending remote copy matters. The UI is the sole sender.
func (b *Board) Enqueue(e link.Event) {
	if e.Session != b.session || b.ctx.Err() != nil {
		return
	}
	if !b.allows(e.Kind) {
		b.imageResult(e, false)
		return
	}
	select {
	case old := <-b.incoming:
		b.imageResult(old.e, false)
	default:
	}
	seq := b.sequence()
	if e.Kind == "files" {
		seq = b.fileSequence
		b.fileSequence = 0
	}
	b.incoming <- delivery{e, seq}
}

const (
	maxReadRetries  = 8 // up to two seconds at the regular 250 ms poll interval
	maxWriteRetries = 7
)

func (b *Board) poll() {
	seq := b.sequence()
	if seq == 0 || seq == b.seen || b.ctx.Err() != nil {
		return
	}
	kind, data, err := b.read()
	if b.ctx.Err() != nil || b.sequence() != seq {
		return
	}
	if b.readSequence != seq {
		b.readSequence, b.readFailures = seq, 0
	}
	sending := err == nil && b.allows(kind)
	state := Ready
	var message string
	switch {
	case err != nil && errors.Is(err, b.busy) && b.readFailures < maxReadRetries:
		b.readFailures++
		return
	case err != nil && errors.Is(err, b.busy):
		message = "本机剪贴板持续被占用，请稍后重新复制。"
	case err != nil && kind == "png" && b.images:
		message = "图片格式不支持或超过大小限制，请尝试复制原文件。"
	case sending:
		// Queue the reset before the link can report an immediate failure
		// (for example an old peer rejecting an image over 8 MiB).
		b.report(kind, "")
		cmd := link.Command{Op: "send", Session: b.session, Kind: kind, Data: data}
		if kind == "png" {
			state = Wait
			cmd.ImageID = uint64(seq)
			b.paste.set(seq, Wait)
		}
		select {
		case b.commands <- cmd:
		case <-b.ctx.Done():
			return
		default:
			// Retry only while the same local copy is current. The command
			// queue also carries pause and lock events; never block it.
			if b.readFailures < maxReadRetries {
				b.readFailures++
				return
			}
			message = "同步繁忙，请稍后重新复制。"
		}
	}
	if message != "" {
		state = Failed
	}
	if state != Wait {
		b.paste.set(seq, state)
	}
	b.seen, b.replaced, b.readFailures = seq, 0, 0
	if !sending || message != "" {
		b.report(kind, message)
	}
}

func (b *Board) apply(d delivery) {
	ok := false
	defer func() { b.imageResult(d.e, ok) }()
	for retries := 0; ; {
		// The UI may have enqueued a newer image during our last conversion.
		// EmptyClipboard and our format writes can advance the sequence
		// more than once under the same lock. Bridge only that interval
		// (using unsigned deltas for wraparound). Poll clears it on local
		// changes. File transfers always retain their start sequence.
		if d.e.Kind != "files" && b.replaced != 0 && d.seq != 0 && d.seq-b.replaced < b.seen-b.replaced {
			d.seq = b.seen
		}
		if b.ctx.Err() != nil || d.seq == 0 || d.seq != b.seen || b.sequence() != d.seq {
			if d.e.Kind == "files" || d.e.Kind == "png" {
				b.report(d.e.Kind, "本机剪贴板已更改，已保留本机新内容。")
			}
			return
		}
		err := b.write(b.ctx, d.e.Kind, d.e.Data, d.seq)
		if err == nil {
			// CloseClipboard releases the lock before write returns. Read
			// the sequence first, then check that we still own the contents.
			// Otherwise the poller must see the intervening local copy.
			seq := b.sequence()
			if b.owns != nil && !b.owns() {
				return
			}
			b.replaced, b.seen = d.seq, seq
			b.paste.set(seq, Ready)
			ok = true
			switch d.e.Kind {
			case "files":
				b.report("files", "文件已就绪，可在资源管理器中按 Ctrl+V 粘贴。")
			case "png":
				b.report("png", "图片已就绪，可在目标应用中按 Ctrl+V 粘贴。")
			default:
				b.report(d.e.Kind, "")
			}
			return
		}
		if retries == maxWriteRetries || !errors.Is(err, b.busy) {
			if d.e.Kind == "files" {
				b.report("files", "文件未能写入剪贴板，请在另一端重新复制。")
			} else if d.e.Kind == "png" {
				b.report("png", "图片未能写入剪贴板，请在另一端重新复制。")
			}
			return
		}
		select {
		case <-b.ctx.Done():
			return
		case <-time.After(time.Duration(retries+1) * 60 * time.Millisecond):
			retries++
		case newer := <-b.incoming:
			b.imageResult(d.e, false)
			d, retries = newer, 0
		}
	}
}

func (b *Board) run() {
	interval := 250 * time.Millisecond
	if b.changed != nil {
		interval = 2 * time.Second // fallback for missed or deferred messages
	}
	tick := time.NewTimer(interval)
	defer tick.Stop()
	for {
		select {
		case <-b.ctx.Done():
			return
		case <-b.changed:
			// The channel coalesces notifications while a conversion runs.
			b.poll()
		case <-tick.C:
			b.poll()
		case d := <-b.incoming:
			b.apply(d)
			continue
		}
		delay := interval
		if b.changed != nil && b.readFailures != 0 {
			delay = min(250*time.Millisecond, time.Duration(b.readFailures)*40*time.Millisecond)
		}
		tick.Reset(delay)
	}
}
