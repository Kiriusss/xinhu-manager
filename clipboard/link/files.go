package link

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"encoding/binary"
	"fmt"
	"hash"
	"io"
	"time"

	"xinhu/clipboard/filebatch"
)

// File paths exist only in trusted, same-machine clipboard adapters. There
// is no network message that can ask the peer to open a path. Offers carry
// basenames and lengths. The sender waits for acceptance before streaming.
func (a *activation) fileMode() []byte {
	if a.disableFiles.Load() {
		return []byte{0}
	}
	return []byte{1}
}

func (a *activation) negotiateFiles(conn *tls.Conn) (bool, error) {
	if !a.server {
		if err := writeFrame(conn, modeFrame, a.fileMode()); err != nil {
			return false, err
		}
	}
	f, err := readFrame(conn, modeFrame)
	if err != nil || f.data[0] > 1 {
		return false, errFrame
	}
	if a.server {
		if err = writeFrame(conn, modeFrame, a.fileMode()); err != nil {
			return false, err
		}
	}
	return f.data[0] == 1, nil
}

type prepared struct {
	src *filebatch.Source
	err error
}
type transfers struct {
	ready                    <-chan prepared
	stopPacking              context.CancelFunc
	sentBytes, receivedBytes int64
	a                        *activation
	id                       string
	v2, peerFiles            bool
	pending                  []frame

	// Transfer IDs are directional, monotonic and scoped to this TLS session.
	serial, txID, rxID, lastOffer uint64
	tx                            *filebatch.Source
	rx                            *filebatch.Sink
	txHash, rxHash                hash.Hash
	streaming                     bool
	lastRead, lastWrite           time.Time
}

func (t *transfers) queue(kind byte, payload []byte) {
	t.pending = append(t.pending, frame{kind, payload})
}

func (t *transfers) ctrl(kind byte, id uint64, body []byte) {
	buf := make([]byte, 8+len(body))
	binary.BigEndian.PutUint64(buf, id)
	copy(buf[8:], body)
	t.queue(kind, buf)
}

func (t *transfers) status(direction, status, message string) {
	t.a.notify(Event{Event: "transfer", Session: t.id, Kind: direction, Status: status, Message: message})
}

func (t *transfers) clearSend() {
	if t.stopPacking != nil {
		t.stopPacking()
		t.stopPacking = nil
		t.ready = nil
	}
	if t.tx != nil {
		t.tx.Close()
	}
	t.tx, t.txHash, t.txID, t.streaming = nil, nil, 0, false
}
func (t *transfers) clearReceive() {
	if t.rx != nil {
		t.rx.Abort()
	}
	t.rx, t.rxHash, t.rxID = nil, nil, 0
}
func (t *transfers) close() { t.clearSend(); t.clearReceive() }

func (t *transfers) cancelSend(message string) {
	if t.stopPacking != nil {
		t.clearSend()
		t.status("send", "cancelled", message)
		return
	}
	if t.txID == 0 {
		return
	}
	t.ctrl(abortFrame, t.txID, nil)
	t.clearSend()
	t.status("send", "cancelled", message)
}
func (t *transfers) cancelReceive(message string) {
	if t.rxID == 0 {
		return
	}
	t.ctrl(rejectFrame, t.rxID, nil)
	t.clearReceive()
	t.status("receive", "cancelled", message)
}

func (t *transfers) expire(now time.Time) {
	// A peer may still be sending heartbeats while a transfer has stalled.
	if t.rxID != 0 && now.Sub(t.lastRead) > time.Minute {
		t.cancelReceive("文件接收超时")
	}
	if t.txID != 0 && now.Sub(t.lastWrite) > time.Minute {
		t.cancelSend("文件发送超时")
	}
}
func (t *transfers) options() {
	if t.a.disableFiles.Load() {
		t.cancelReceive("已关闭文件同步")
		t.cancelSend("已关闭文件同步")
	}
	t.queue(modeFrame, t.a.fileMode())
}
func (t *transfers) offer(paths []byte) {
	if t.a.disableFiles.Load() {
		return
	}
	if !t.v2 {
		t.status("send", "failed", "请先更新另一台电脑的剪贴板程序")
		return
	}
	if !t.peerFiles {
		t.status("send", "failed", "对方未开启文件同步")
		return
	}
	src, err := filebatch.Open(paths)
	t.begin(src, err)
}
func (t *transfers) prepare(ctx context.Context, paths []byte) {
	if t.a.disableFiles.Load() || !t.v2 || !t.peerFiles {
		t.status("send", "failed", "请检查两端的文件开关和版本。")
		return
	}
	ctx, cancel := context.WithCancel(ctx)
	result := make(chan prepared)
	t.stopPacking = cancel
	t.ready = result
	t.status("send", "packing", "正在准备文件，文件夹将打包为 ZIP…")
	go func() {
		src, err := filebatch.PrepareDrop(ctx, paths)
		select {
		case result <- prepared{src, err}:
		case <-ctx.Done():
			if src != nil {
				src.Close()
			}
		}
	}()
}
func (t *transfers) begin(src *filebatch.Source, err error) {
	t.sentBytes = 0
	if t.a.disableFiles.Load() || !t.peerFiles {
		if src != nil {
			src.Close()
		}
		return
	}
	if err != nil {
		t.status("send", "failed", err.Error())
		return
	}
	t.serial++
	t.txID, t.tx, t.txHash, t.lastWrite = t.serial, src, sha256.New(), time.Now()
	t.ctrl(offerFrame, t.txID, src.Manifest())
	t.status("send", "sending", "正在发送文件…")
}

// Read only when the previous block has been handed to the TLS writer.
func (t *transfers) next() {
	if t.a.disableFiles.Load() {
		t.cancelSend("已关闭文件同步")
		return
	}
	buf := make([]byte, 8+blockSize)
	binary.BigEndian.PutUint64(buf, t.txID)
	n, err := t.tx.Read(buf[8:])
	if err != nil && err != io.EOF || n == 0 && err == nil {
		t.cancelSend("源文件发生变化或无法读取")
		return
	}
	t.lastWrite = time.Now()
	if n > 0 {
		t.txHash.Write(buf[8 : 8+n])
		t.queue(chunkFrame, buf[:8+n])
		t.sentBytes += int64(n)
		if t.sentBytes%(16<<20) == 0 {
			t.status("send", "sending", fmt.Sprintf("已发送 %d MiB…", t.sentBytes>>20))
		}
	}
	if err == io.EOF {
		t.ctrl(endFrame, t.txID, t.txHash.Sum(nil))
		t.tx.Close()
		t.tx = nil
		t.streaming = false
	}
}

func (t *transfers) reject(id uint64, msg string) {
	t.ctrl(rejectFrame, id, nil)
	t.clearReceive()
	t.status("receive", "failed", msg)
}

// A rejection can cross data already in flight. Ignore the tail of the
// rejected batch, but never associate it with a later clipboard change.
func (t *transfers) handle(f frame) bool {
	if f.kind == modeFrame {
		if f.data[0] > 1 {
			return false
		}
		t.peerFiles = f.data[0] == 1
		if !t.peerFiles {
			t.cancelSend("对方已关闭文件同步")
			t.cancelReceive("对方已关闭文件同步")
		}
		return true
	}
	if len(f.data) < 8 {
		return false
	}
	id := binary.BigEndian.Uint64(f.data)
	payload := f.data[8:]
	if id == 0 {
		return false
	}
	switch f.kind {
	case offerFrame:
		if id <= t.lastOffer || t.rx != nil {
			return false
		}
		t.lastOffer = id
		if t.a.disableFiles.Load() || !t.peerFiles {
			t.ctrl(rejectFrame, id, nil)
			return true
		}
		t.receivedBytes = 0
		t.status("receive", "receiving", "正在接收文件…")
		dest, err := filebatch.Begin(payload)
		if err != nil {
			t.reject(id, err.Error())
			return true
		}
		t.rxID, t.rx, t.rxHash, t.lastRead = id, dest, sha256.New(), time.Now()
		t.ctrl(acceptFrame, id, nil)
	case abortFrame:
		if id == t.rxID {
			t.clearReceive()
			t.status("receive", "cancelled", "对方已取消文件传输")
		}
	case acceptFrame:
		if id != t.txID {
			return true
		}
		if t.tx == nil || t.streaming {
			return false
		}
		t.streaming = true
	case rejectFrame:
		if id == t.txID {
			t.clearSend()
			t.status("send", "failed", "对方未能接收文件，请检查文件开关和可用空间")
		}
	case savedFrame:
		if id != t.txID {
			return true
		}
		if t.tx != nil {
			return false
		}
		t.clearSend()
		t.status("send", "sent", "文件已传至对方设备")
	case chunkFrame, endFrame:
		if id != t.rxID {
			return id <= t.lastOffer
		}
		if t.a.disableFiles.Load() {
			t.cancelReceive("已关闭文件同步")
			return true
		}
		if f.kind == chunkFrame {
			if n, err := t.rx.Write(payload); err != nil || n != len(payload) {
				t.reject(id, "文件写入失败，请检查可用空间")
				return true
			}
			t.rxHash.Write(payload)
			t.receivedBytes += int64(len(payload))
			if t.receivedBytes%(16<<20) == 0 {
				t.status("receive", "progress", fmt.Sprintf("已接收 %d MiB…", t.receivedBytes>>20))
			}
			t.lastRead = time.Now()
			return true
		}
		if !bytes.Equal(t.rxHash.Sum(nil), payload) {
			t.reject(id, "文件完整性校验失败")
			return true
		}
		paths, err := t.rx.Finish()
		if err != nil {
			t.reject(id, err.Error())
			return true
		}
		t.clearReceive()
		t.ctrl(savedFrame, id, nil)
		if !t.a.disableFiles.Load() {
			t.a.notify(Event{Event: "clip", Kind: "files", Data: paths, Session: t.id})
			t.status("receive", "received", "文件已接收")
		}
	default:
		return false
	}
	return true
}
