package link

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/tls"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"image/png"
	"io"
	"net"
	"slices"
	"strings"
	"time"
	"unicode/utf8"
)

const (
	approveFrame byte = iota + 1
	readyFrame
	addressFrame
	pingFrame
	textFrame
	pngFrame
	modeFrame
	offerFrame
	acceptFrame
	chunkFrame
	endFrame
	abortFrame
	rejectFrame
	savedFrame
	imageResultFrame
	screenshotFrame
	blockSize = 256 << 10
	maxText   = 1 << 20
	legacyPNG = 8 << 20
	maxPNG    = 48 << 20
)

type frame struct {
	kind byte
	data []byte
}

var errFrame = errors.New("invalid clipboard frame")

func validClip(kind string, data []byte) bool {
	if len(data) == 0 {
		return false
	}
	switch kind {
	case "text":
		return len(data) <= maxText && utf8.Valid(data) && bytes.IndexByte(data, 0) < 0
	case "png":
		if len(data) > maxPNG {
			return false
		}
		cfg, err := png.DecodeConfig(bytes.NewReader(data))
		return err == nil && cfg.Width > 0 && cfg.Height > 0 && cfg.Width <= 16384 && cfg.Height <= 16384 && cfg.Width*cfg.Height <= 16777216
	}
	return false
}

// Header: 1 byte type, 4 bytes unsigned big-endian size. Reject wrong
// phases and sizes before allocating payload memory.
func readFrame(r io.Reader, expected byte) (frame, error) {
	return readSessionFrame(r, expected, false)
}

func readSessionFrame(r io.Reader, expected byte, v3 bool) (frame, error) {
	return readBulkFrame(r, expected, v3, false)
}
func readBulkFrame(r io.Reader, expected byte, v3, shots bool) (frame, error) {
	var head [5]byte
	if _, err := io.ReadFull(r, head[:]); err != nil {
		return frame{}, err
	}
	kind, n := head[0], binary.BigEndian.Uint32(head[1:])
	if expected != 0 && kind != expected {
		return frame{}, errFrame
	}
	switch kind {
	case approveFrame, readyFrame:
		if expected == 0 || n != 0 {
			return frame{}, errFrame
		}
	case pingFrame:
		if n != 0 {
			return frame{}, errFrame
		}
	case modeFrame:
		if n != 1 {
			return frame{}, errFrame
		}
	case offerFrame:
		if n <= 8 || n > 8+(64<<10) {
			return frame{}, errFrame
		}
	case chunkFrame:
		if n <= 8 || n > 8+blockSize {
			return frame{}, errFrame
		}
	case endFrame:
		if n != 8+32 {
			return frame{}, errFrame
		}
	case acceptFrame, abortFrame, rejectFrame, savedFrame:
		if n != 8 {
			return frame{}, errFrame
		}
	case addressFrame:
		if n == 0 || n > maxAddresses*16 {
			return frame{}, errFrame
		}
	case textFrame:
		if n == 0 || n > maxText {
			return frame{}, errFrame
		}
	case imageResultFrame:
		if !v3 || n != 9 {
			return frame{}, errFrame
		}
	case screenshotFrame:
		if !shots || n == 0 || n > maxPNG {
			return frame{}, errFrame
		}
	case pngFrame:
		if n == 0 || n > maxPNG || (!v3 && n > legacyPNG) {
			return frame{}, errFrame
		}
	default:
		return frame{}, errFrame
	}
	f := frame{kind: kind, data: make([]byte, n)}
	if _, err := io.ReadFull(r, f.data); err != nil {
		return frame{}, err
	}
	return f, nil
}

func writeFrame(w io.Writer, kind byte, data []byte) error {
	var head [5]byte
	head[0] = kind
	binary.BigEndian.PutUint32(head[1:], uint32(len(data)))
	if _, err := w.Write(head[:]); err != nil {
		return err
	}
	if len(data) > 0 {
		if _, err := w.Write(data); err != nil {
			return err
		}
	}
	return nil
}

// One reader and one writer keep both directions flowing when two large
// copies cross. The session loop owns all file handles. At most one block
// is prefetched, and backpressure never requires buffering a whole file.
func (a *activation) sync(conn *tls.Conn, v2, v3, peerFiles bool) error {
	var nonce [16]byte
	rand.Read(nonce[:])
	id := hex.EncodeToString(nonce[:])
	var side *tls.Conn
	var lane *motionLane
	if strings.HasSuffix(conn.ConnectionState().NegotiatedProtocol, "/4") {
		var err error
		side, err = a.openBridge(conn)
		if err != nil {
			return err
		}
		if side != nil {
			defer side.NetConn().Close()
			if side.ConnectionState().NegotiatedProtocol == motionProtocol {
				side.SetDeadline(time.Now().Add(2400 * time.Millisecond))
				lane, err = openDatagram(side, a.server)
				side.SetDeadline(time.Time{})
				if err != nil {
					return err
				}
				defer lane.close()
			}
		}
	}
	a.notify(Event{Event: "state", Status: "connected", Address: peer(conn), Message: "已连接", Session: id, PairID: a.pairID(), ImageReceipts: v3, Bridge: side != nil, FastMotion: side != nil && side.ConnectionState().NegotiatedProtocol == motionProtocol})
	ctx, cancel := context.WithCancel(a.ctx)
	defer cancel()
	if side != nil {
		go a.runBridge(ctx, cancel, side, lane, id)
	}
	incoming, writes := make(chan frame), make(chan frame)
	var routes <-chan routeSample
	var move migration
	var advertised chan string
	var localIP string
	if a.server && a.watch != nil && a.localBridge(conn) {
		localIP = conn.LocalAddr().(*net.TCPAddr).IP.String()
		routes = a.watch(ctx, localIP, peer(conn))
		advertised = make(chan string, 1)
	}
	go func() {
		defer cancel()
		for {
			conn.SetReadDeadline(time.Now().Add(4 * a.ping))
			f, err := readBulkFrame(conn, 0, v3, a.server && side != nil)
			if err != nil {
				return
			}
			select {
			case incoming <- f:
			case <-ctx.Done():
				return
			}
		}
	}()
	go func() {
		defer cancel()
		for {
			select {
			case <-ctx.Done():
				return
			case f := <-writes:
				conn.SetWriteDeadline(time.Now().Add(3 * a.ping))
				if writeFrame(conn, f.kind, f.data) != nil {
					return
				}
				if advertised != nil && f.kind == addressFrame {
					first, _, _ := strings.Cut(string(f.data), ",")
					select {
					case advertised <- first:
					case <-ctx.Done():
						return
					}
				}
			}
		}
	}()
	tick := time.NewTicker(a.ping)
	defer tick.Stop()
	files := transfers{a: a, id: id, v2: v2, peerFiles: peerFiles}
	defer files.close()
	// PNG frames are ordered by TLS. Count only PNGs actually placed on this
	// stream, separately in each direction, starting over after a reconnect.
	// Never use clipboard content or a content hash as an identifier.
	var sent, received, awaiting, localImageID, pendingWrite uint64
	for ctx.Err() == nil {
		if len(files.pending) == 0 && files.streaming {
			files.next()
		}
		// Only one clipboard change can be waiting behind the current write.
		// Control frames are small; reject a peer flooding unsolicited offers.
		if len(files.pending) > 12 {
			return errFrame
		}
		var out chan<- frame
		var next frame
		var local, screenshots <-chan Command
		if len(files.pending) > 0 {
			out, next = writes, files.pending[0]
		}
		if len(files.pending) == 0 || (len(files.pending) == 1 && next.kind == chunkFrame) {
			local, screenshots = a.outgoing, a.screenshots
		}
		select {
		case <-ctx.Done():
			return errConnect
		case ip := <-advertised:
			move.announce(ip, time.Now())
		case s := <-routes:
			now := time.Now()
			if s.device != "" && (s.device != move.last.device || s.wired != move.last.wired) {
				kind := "lan"
				if s.wired {
					kind = "wired"
				}
				a.notify(Event{Event: "route", Kind: kind, Address: localIP, Session: id})
			}
			move.last = s
			busy := a.activity.busy(now) || files.migratingBusy() || len(a.outgoing) > 0 || len(a.interactive) > 0 || awaiting != 0 || pendingWrite != 0
			send, switchNow := move.consider(now, s, &a.preference, peer(conn), busy)
			if send && len(files.pending) == 0 {
				live := a.local()
				if !slices.Contains(live, s.candidate) {
					continue
				}
				ips := ordered(append([]string{s.candidate}, live...))
				if a.validAddresses(ips) {
					files.queue(addressFrame, []byte(strings.Join(ips, ",")))
				}
			}
			if switchNow {
				a.notify(Event{Event: "route", Kind: "switch", Session: id})
				return errConnect
			}
		case out <- next:
			files.pending[0] = frame{}
			files.pending = files.pending[1:]
		case <-a.fileModeChanged:
			if v2 {
				files.options()
			}
		case result := <-files.ready:
			files.stopPacking()
			files.stopPacking = nil
			files.ready = nil
			files.begin(result.src, result.err)
		case s := <-a.overload:
			if s == id {
				return errConnect
			}
		case s := <-a.cancelFiles:
			if s == id {
				files.cancelSend("已取消发送")
				files.cancelReceive("已取消接收")
			}
		case result := <-a.imageResults:
			if !v3 || result.Session != id || result.ImageID == 0 || result.ImageID != pendingWrite {
				continue
			}
			pendingWrite = 0
			flag := byte(0)
			if result.OK {
				flag = 1
			}
			files.ctrl(imageResultFrame, result.ImageID, []byte{flag})
		case f := <-incoming:
			if routes != nil && f.kind != pingFrame {
				move.busyUntil = time.Now().Add(2 * time.Second)
			}
			switch f.kind {
			case pingFrame:
			case addressFrame:
				if a.server {
					return errFrame
				}
				changed, err := a.updateAddresses(f.data, peer(conn))
				if err != nil {
					return err
				}
				if changed {
					if err := a.persist(); err != nil {
						return err
					}
				}
			case screenshotFrame:
				if !validClip("png", f.data) {
					return errFrame
				}
				a.notify(Event{Event: "bridge", Session: id, Kind: "screenshot", Data: f.data})
			case imageResultFrame:
				seq := binary.BigEndian.Uint64(f.data)
				if seq == 0 || seq > sent || f.data[8] > 1 {
					return errFrame
				}
				if seq != awaiting {
					continue // stale or duplicate result
				}
				awaiting = 0
				ev := Event{Event: "image", Session: id, ImageID: localImageID, Status: "failed", Message: "对方未写入图片，请检查图片开关或重新复制。"}
				if f.data[8] == 1 {
					ev.Status, ev.Message = "ready", "图片已写入对方剪贴板。"
				}
				a.notify(ev)
			case textFrame, pngFrame:
				kind := "text"
				if f.kind == pngFrame {
					kind = "png"
				}
				if !validClip(kind, f.data) {
					return errFrame
				}
				files.cancelReceive("对方复制了新内容")
				pendingWrite = 0
				if v3 && kind == "png" {
					received++
					pendingWrite = received
				}
				a.notify(Event{Event: "clip", Kind: kind, Data: f.data, Session: id, ImageID: pendingWrite})
			default:
				if !v2 || !files.handle(f) {
					return errFrame
				}
			}
		case c := <-screenshots:
			if c.Session == id && c.Kind == "screenshot" && !a.server && side != nil {
				files.queue(screenshotFrame, c.Data)
			}
		case c := <-local:
			if routes != nil {
				move.busyUntil = time.Now().Add(2 * time.Second)
			}
			if c.Session != id {
				continue
			}
			files.cancelSend("已切换到新复制的内容")
			if c.Kind != "drop" {
				awaiting = 0
			}
			switch c.Kind {
			case "drop":
				files.prepare(ctx, c.Data)
			case "files":
				files.offer(c.Data)
			case "text":
				files.queue(textFrame, c.Data)
			case "png":
				if !v3 && len(c.Data) > legacyPNG {
					a.notify(Event{Event: "image", Session: id, ImageID: c.ImageID, Status: "failed", Message: "对方版本仅支持 8 MiB 图片，请升级两端或复制原文件。"})
					continue
				}
				if v3 {
					sent++
					awaiting, localImageID = sent, c.ImageID
				}
				files.queue(pngFrame, c.Data)
			}
		case now := <-tick.C:
			files.expire(now)
			if a.server {
				ips := a.local()
				if !a.validAddresses(ips) {
					return errConnect
				}
				files.queue(addressFrame, []byte(strings.Join(ips, ",")))
			} else {
				files.queue(pingFrame, nil)
			}
		}
	}
	return errConnect
}
