package relay

import (
	"context"
	"errors"
	"sync/atomic"
	"testing"
	"time"

	"xinhu/clipboard/link"
)

type fakeBoard struct {
	*Board
	seq           uint32
	reads, writes int
	sent          chan link.Command
}

func model(t *testing.T) *fakeBoard {
	t.Helper()
	f := &fakeBoard{seq: 10, sent: make(chan link.Command, 2)}
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	f.Board = &Board{
		ctx: ctx, cancel: cancel, session: "active", text: true, images: true,
		incoming: make(chan delivery, 1), commands: f.sent,
		sequence: func() uint32 { return f.seq }, busy: errors.New("busy"),
		read: func() (string, []byte, error) { f.reads++; return "text", []byte("示例"), nil },
		write: func(ctx context.Context, kind string, data []byte, n uint32) error {
			if f.seq != n || ctx.Err() != nil {
				t.Fatal("stale write")
			}
			f.seq++
			f.writes++
			return nil
		},
		seen: f.seq,
	}
	return f
}

func TestClipboardNotification(t *testing.T) {
	var seq atomic.Uint32
	seq.Store(11)
	out := make(chan link.Command, 2)
	b := Start("active", true, false, false, out, Clipboard{
		Notifications: true, Sequence: seq.Load,
		Read: func() (string, []byte, error) { return "text", []byte("change"), nil },
	})
	defer b.Stop()
	seq.Add(1)
	for range 32 {
		b.Notify()
	}
	select {
	case c := <-out:
		if c.Session != "active" || string(c.Data) != "change" {
			t.Fatal("invalid notification payload")
		}
	case <-time.After(500 * time.Millisecond):
		t.Fatal("missed event-driven copy")
	}
	select {
	case <-out:
		t.Fatal("duplicate notification")
	case <-time.After(15 * time.Millisecond):
	}
}

func TestNoHistoryOrEcho(t *testing.T) {
	f := model(t)
	f.poll()
	if f.reads != 0 {
		t.Fatal("read existing clipboard")
	}
	f.seq++
	f.poll()
	f.poll()
	select {
	case c := <-f.sent:
		if c.Session != "active" || c.Op != "send" || c.Kind != "text" || string(c.Data) != "示例" {
			t.Fatal("lost active session or payload")
		}
	default:
		t.Fatal("missing fresh copy")
	}
	f.Enqueue(link.Event{Session: "active", Kind: "png"})
	f.apply(<-f.incoming)
	f.poll()
	if f.writes != 1 || f.reads != 1 || len(f.sent) != 0 {
		t.Fatal("replayed a previous copy")
	}
}

func TestRejectStaleAndDisabled(t *testing.T) {
	f := model(t)
	f.images = false
	f.Enqueue(link.Event{Session: "previous", Kind: "text"})
	f.Enqueue(link.Event{Session: "active", Kind: "png"})
	if len(f.incoming) != 0 {
		t.Fatal("accepted stale session or disabled type")
	}
	f.Enqueue(link.Event{Session: "active", Kind: "text"})
	f.seq++
	f.apply(<-f.incoming)
	if f.writes != 0 {
		t.Fatal("overwrote intervening local copy")
	}
	f.read = func() (string, []byte, error) { return "png", []byte{1}, nil }
	f.poll()
	if len(f.sent) != 0 {
		t.Fatal("sent disabled image")
	}
}

func TestPausedDuringRead(t *testing.T) {
	f := model(t)
	f.read = func() (string, []byte, error) {
		f.cancel()
		return "text", []byte("unused"), nil
	}
	f.seq++
	f.poll()
	f.Enqueue(link.Event{Session: "active", Kind: "text"})
	if len(f.sent) != 0 || len(f.incoming) != 0 {
		t.Fatal("used clipboard while paused")
	}
}

func TestBusyAndSupersededCopies(t *testing.T) {
	f := model(t)
	f.seq++
	f.read = func() (string, []byte, error) {
		f.reads++
		if f.reads == 1 {
			return "", nil, f.busy
		}
		if f.reads == 2 {
			f.seq++
			return "text", []byte("old"), nil
		}
		return "text", []byte("new"), nil
	}
	for range 3 {
		f.poll()
	}
	if len(f.sent) != 1 || string((<-f.sent).Data) != "new" {
		t.Fatal("retry did not preserve newest copy")
	}
	f.Enqueue(link.Event{Session: "active", Kind: "text", Data: []byte("first")})
	f.Enqueue(link.Event{Session: "active", Kind: "text", Data: []byte("second")})
	if d := <-f.incoming; string(d.e.Data) != "second" {
		t.Fatal("retained obsolete incoming data")
	}
}

func TestImageArrivingDuringAnotherWriteWins(t *testing.T) {
	f := model(t)
	first := link.Event{Session: "active", Kind: "png", Data: []byte("first")}
	newest := link.Event{Session: "active", Kind: "png", Data: []byte("newest")}
	write := f.write
	var pasted string
	f.write = func(ctx context.Context, kind string, data []byte, seq uint32) error {
		if string(data) == "first" {
			// The window thread receives the next copy while the worker
			// is still converting the first image to a DIB.
			f.Enqueue(newest)
		}
		pasted = string(data)
		return write(ctx, kind, data, seq)
	}
	f.Enqueue(first)
	f.apply(<-f.incoming)
	f.apply(<-f.incoming)
	f.poll()
	if pasted != "newest" || len(f.sent) != 0 {
		t.Fatalf("pasted %q, echoed %d", pasted, len(f.sent))
	}
}

func TestImageRetriesArePerCopy(t *testing.T) {
	f := model(t)
	f.read = func() (string, []byte, error) {
		f.reads++
		if f.reads <= 9 {
			return "png", nil, f.busy
		}
		return "png", []byte("latest"), nil
	}
	f.seq++
	for range 3 {
		f.poll()
	}
	f.seq++
	for range 8 {
		f.poll()
	}
	if len(f.sent) != 1 || string((<-f.sent).Data) != "latest" {
		t.Fatalf("lost image after %d total read attempts", f.reads)
	}
}

func TestIncomingImageSurvivesShortClipboardLock(t *testing.T) {
	f := model(t)
	attempts := 0
	write := f.write
	f.write = func(ctx context.Context, kind string, data []byte, seq uint32) error {
		attempts++
		if attempts <= 4 {
			return f.busy
		}
		return write(ctx, kind, data, seq)
	}
	f.Enqueue(link.Event{Session: "active", Kind: "png", Data: []byte("image")})
	f.apply(<-f.incoming)
	f.poll()
	if f.writes != 1 || len(f.sent) != 0 {
		t.Fatalf("lost or echoed image after %d attempts", attempts)
	}
}

func expectImageResult(t *testing.T, f *fakeBoard, id uint64, ok bool) {
	t.Helper()
	select {
	case cmd := <-f.sent:
		if cmd.Op != "imageResult" || cmd.Session != "active" || cmd.ImageID != id || cmd.OK != ok || len(cmd.Data) != 0 {
			t.Fatalf("unexpected image result: %+v", cmd)
		}
	default:
		t.Fatalf("missing image result %d", id)
	}
}

func TestImageResultAfterWriteOnly(t *testing.T) {
	event := link.Event{Session: "active", Kind: "png", ImageID: 42}
	f := model(t)
	var notice string
	f.status = func(kind, msg string) { notice = msg }
	write := f.write
	f.write = func(ctx context.Context, kind string, data []byte, seq uint32) error {
		if len(f.sent) != 0 || notice != "" {
			t.Fatal("reported success before write")
		}
		return write(ctx, kind, data, seq)
	}
	f.Enqueue(event)
	f.apply(<-f.incoming)
	expectImageResult(t, f, 42, true)
	if notice == "" || f.writes != 1 {
		t.Fatal("missing local confirmation")
	}
	success := notice
	f.write = func(context.Context, string, []byte, uint32) error { return errors.New("invalid") }
	f.Enqueue(event)
	f.apply(<-f.incoming)
	expectImageResult(t, f, 42, false)
	if notice == "" || notice == success {
		t.Fatal("wrong failure status")
	}
	f.images = false
	f.Enqueue(event)
	expectImageResult(t, f, 42, false)
	f.Enqueue(link.Event{Session: "other", Kind: "png", ImageID: 43})
	f.Stop()
	f.Enqueue(event)
	if len(f.incoming) != 0 || len(f.sent) != 0 {
		t.Fatal("accepted or replied to stale event")
	}
}

func TestSupersededImageResults(t *testing.T) {
	f := model(t)
	image := func(id uint64) link.Event { return link.Event{Session: "active", Kind: "png", ImageID: id} }
	f.Enqueue(image(1))
	f.Enqueue(image(2))
	expectImageResult(t, f, 1, false)
	write := f.write
	f.write = func(ctx context.Context, kind string, data []byte, seq uint32) error {
		f.Enqueue(image(3))
		f.write = write
		return f.busy
	}
	f.apply(<-f.incoming)
	expectImageResult(t, f, 2, false)
	expectImageResult(t, f, 3, true)
	if f.writes != 1 {
		t.Fatal("unexpected writes")
	}
}

func TestLocalCopyAfterCloseIsNotSuppressed(t *testing.T) {
	f := model(t)
	f.owns = func() bool { return false }
	write := f.write
	f.write = func(ctx context.Context, kind string, data []byte, seq uint32) error {
		err := write(ctx, kind, data, seq)
		f.seq++ // Another app copied immediately after CloseClipboard.
		return err
	}
	f.Enqueue(link.Event{Session: "active", Kind: "png", ImageID: 44})
	f.apply(<-f.incoming)
	expectImageResult(t, f, 44, false)
	f.poll()
	if len(f.sent) != 1 || (<-f.sent).Op != "send" {
		t.Fatal("lost a fresh local copy")
	}
}

func TestLocalCopyBeatsImageQueuedDuringWrite(t *testing.T) {
	for _, pollFirst := range []bool{false, true} {
		f := model(t)
		write := f.write
		f.write = func(ctx context.Context, kind string, data []byte, seq uint32) error {
			f.Enqueue(link.Event{Session: "active", Kind: "png", ImageID: 45})
			return write(ctx, kind, data, seq)
		}
		f.Enqueue(link.Event{Session: "active", Kind: "png"})
		f.apply(<-f.incoming)
		f.seq++
		if pollFirst {
			f.poll()
			if len(f.sent) != 1 || (<-f.sent).Op != "send" {
				t.Fatal("lost local copy")
			}
		}
		f.apply(<-f.incoming)
		expectImageResult(t, f, 45, false)
		if f.writes != 1 {
			t.Fatal("overwrote newer local copy")
		}
	}
}

func TestImageQueuedBetweenWindowsFormatWrites(t *testing.T) {
	f := model(t)
	write := f.write
	f.write = func(ctx context.Context, kind string, data []byte, seq uint32) error {
		f.seq++ // EmptyClipboard
		f.Enqueue(link.Event{Session: "active", Kind: "png", ImageID: 46})
		f.seq++ // Final SetClipboardData
		f.write = write
		return nil
	}
	f.Enqueue(link.Event{Session: "active", Kind: "png"})
	f.apply(<-f.incoming)
	f.apply(<-f.incoming)
	expectImageResult(t, f, 46, true)
}

func TestImageStatusResetPrecedesSend(t *testing.T) {
	f := model(t)
	f.read = func() (string, []byte, error) { return "png", []byte("incoming"), nil }
	resets := 0
	f.status = func(kind, msg string) {
		if kind != "png" || msg != "" || len(f.sent) != 0 {
			t.Fatal("late reset can hide an immediate error from the link")
		}
		resets++
	}
	f.seq++
	f.poll()
	if resets != 1 || len(f.sent) != 1 {
		t.Fatal("missing status reset or send")
	}
}

func TestImageReadStatusAndFullQueue(t *testing.T) {
	f := model(t)
	var notice string
	f.status = func(kind, msg string) { notice = msg }
	f.read = func() (string, []byte, error) {
		f.reads++
		return "png", nil, f.busy
	}
	f.seq++
	for range maxReadRetries + 2 {
		f.poll()
	}
	if f.reads != maxReadRetries+1 || notice == "" {
		t.Fatal("busy clipboard was retried indefinitely or skipped silently")
	}
	busy := notice
	f.seq++
	f.read = func() (string, []byte, error) { return "png", nil, errors.New("unsupported") }
	f.poll()
	if notice == "" || notice == busy || len(f.sent) != 0 {
		t.Fatal("invalid image sent or skipped silently")
	}
	f.seq++
	f.read = func() (string, []byte, error) { return "png", []byte("new image"), nil }
	f.sent <- link.Command{}
	f.sent <- link.Command{}
	f.poll()
	<-f.sent
	<-f.sent
	f.poll()
	if len(f.sent) != 1 || string((<-f.sent).Data) != "new image" || notice != "" {
		t.Fatal("failed to resume after a full command queue")
	}
}

func TestFilesRespectLocalChangeAcrossTransfer(t *testing.T) {
	f := model(t)
	f.files = true
	e := link.Event{Event: "transfer", Session: "active", Kind: "receive", Status: "receiving"}
	files := link.Event{Event: "clip", Session: "active", Kind: "files", Data: []byte(`["C:\\cache\\a.txt"]`)}
	var notice string
	f.status = func(kind, msg string) { notice = msg }
	f.Transfer(e)
	f.seq++
	f.poll() // The poller has already seen this change when the batch finishes.
	f.Enqueue(files)
	f.apply(<-f.incoming)
	if f.writes != 0 || notice == "" {
		t.Fatal("stale file delivery")
	}
	skipped := notice
	f.Transfer(e)
	f.Enqueue(files)
	f.apply(<-f.incoming)
	f.poll()
	if f.writes != 1 || notice == "" || notice == skipped || len(f.sent) != 1 {
		t.Fatal("file did not reach clipboard or echoed")
	}
	f.Enqueue(files)
	f.apply(<-f.incoming)
	if f.writes != 1 {
		t.Fatal("reused transfer baseline")
	}
	f.Transfer(e)
	e.Status = "cancelled"
	f.Transfer(e)
	f.Enqueue(files)
	f.apply(<-f.incoming)
	if f.writes != 1 {
		t.Fatal("cancelled delivery")
	}
}

func TestFilesCanBeDisabledOrUsedAlone(t *testing.T) {
	f := model(t)
	e := link.Event{Event: "transfer", Session: "active", Kind: "receive", Status: "receiving"}
	f.Transfer(e)
	f.Enqueue(link.Event{Event: "clip", Session: "active", Kind: "files"})
	f.read = func() (string, []byte, error) { return "files", []byte("synthetic"), nil }
	f.seq++
	f.poll()
	if f.fileSequence != 0 || len(f.incoming) != 0 || len(f.sent) != 0 {
		t.Fatal("files forwarded with setting off")
	}
	f.files = true
	f.text, f.images = false, false
	f.seq++
	f.poll()
	if len(f.sent) != 1 {
		t.Fatal("files-only mode")
	}
	if cmd := <-f.sent; cmd.Op != "send" || cmd.Kind != "files" || cmd.Session != "active" || string(cmd.Data) != "synthetic" {
		t.Fatal("incorrect command")
	}
	f.Transfer(e)
	f.cancel()
	f.Enqueue(link.Event{Event: "clip", Session: "active", Kind: "files"})
	if len(f.incoming) != 0 {
		t.Fatal("paused worker accepted files")
	}
}

func TestCrossScreenPasteWaitsForMatchingImageResult(t *testing.T) {
	f := model(t)
	f.paste.set(f.seq, Ready)
	if f.Paste(f.seq) != Ready {
		t.Fatal("baseline blocked")
	}
	f.read = func() (string, []byte, error) { return "png", []byte("test image"), nil }
	f.seq++
	if f.Paste(f.seq) != Wait {
		t.Fatal("unread image pasted stale contents")
	}
	f.poll()
	first := <-f.sent
	if first.ImageID != uint64(f.seq) || f.Paste(f.seq) != Wait {
		t.Fatal("didn't wait for remote receipt")
	}
	f.seq++
	f.poll()
	second := <-f.sent
	f.ImageResult(first.ImageID, true)
	if f.Paste(f.seq) != Wait {
		t.Fatal("accepted obsolete receipt")
	}
	f.ImageResult(second.ImageID, false)
	f.ImageResult(second.ImageID, true)
	if f.Paste(f.seq) != Failed {
		t.Fatal("sent failed image")
	}
	f.seq++
	f.poll()
	f.ImageResult((<-f.sent).ImageID, true)
	if f.Paste(f.seq) != Ready {
		t.Fatal("didn't release confirmed paste")
	}
	f.Stop()
	if f.Paste(f.seq) != Failed {
		t.Fatal("released stale gesture")
	}
}

func TestLateImageStatusDoesNotReplaceNewCopyNotice(t *testing.T) {
	f := model(t)
	f.read = func() (string, []byte, error) { return "png", []byte("fixture"), nil }
	f.seq++
	f.poll()
	first := <-f.sent
	f.seq++ // Changed locally, but the worker hasn't polled yet.
	if f.ImageResult(first.ImageID, true) || f.ImageResult(0, true) || f.ImageResult(1<<32|first.ImageID, true) {
		t.Fatal("stale image notice was accepted")
	}
	f.poll()
	second := <-f.sent
	if !f.ImageResult(second.ImageID, true) || f.ImageResult(second.ImageID, false) || f.Paste(f.seq) != Ready {
		t.Fatal("missing or duplicate success")
	}
	f.Stop()
	if f.ImageResult(second.ImageID, true) {
		t.Fatal("receipt accepted after stop")
	}
}
