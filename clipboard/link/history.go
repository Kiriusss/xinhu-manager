package link

import (
	"bytes"
	"encoding/json"
	"fmt"
	"strings"
	"time"
	"unicode"
)

// Optional local history, in memory only. Never send a history query,
// identifier, file name or label to the peer.
type historyItem struct {
	ID    uint64 `json:"id"`
	Label string `json:"label"`
	clip  Clip
}
type clipHistory struct {
	on     bool
	serial uint64
	items  []historyItem
	bytes  int
}

func (h *clipHistory) reset() { *h = clipHistory{serial: h.serial} }
func (h *clipHistory) publish(session string, emit func(Event)) {
	status := "off"
	if h.on {
		status = "on"
	}
	data := []byte("[]")
	if len(h.items) > 0 {
		data, _ = json.Marshal(h.items)
	}
	emit(Event{Event: "history", Status: status, Session: session, Data: data})
}
func (h *clipHistory) command(c Command, emit func(Event)) {
	switch c.Kind {
	case "on":
		h.on = true
	case "off":
		h.reset()
	case "clear":
		h.items = nil
		h.bytes = 0
	case "recall":
		if h.on {
			for _, i := range h.items {
				if c.HistoryID == i.ID {
					emit(Event{Event: "clip", Kind: i.clip.Kind, Data: i.clip.Data, Session: c.Session, HistoryID: i.ID})
					return
				}
			}
		}
		return
	default:
		return
	}
	h.publish(c.Session, emit)
}
func (h *clipHistory) save(session, kind string, data []byte, emit func(Event)) {
	if !h.on || (kind != "text" && kind != "png") || len(data) == 0 || len(data) > maxPNG {
		return
	}
	if len(h.items) > 0 && h.items[0].clip.Kind == kind && bytes.Equal(h.items[0].clip.Data, data) {
		return
	}
	label := time.Now().Format("15:04:05") + " · "
	if kind == "text" {
		r := []rune(strings.Map(func(c rune) rune {
			if unicode.IsControl(c) || unicode.Is(unicode.Cf, c) {
				return ' '
			}
			return c
		}, string(data[:min(len(data), 120)])))
		label += string(r[:min(len(r), 28)])
		if len(r) > 28 {
			label += "…"
		}
	} else {
		label += fmt.Sprintf("图片 · %.1f KiB", float64(len(data))/1024)
	}
	h.serial++
	h.bytes += len(data)
	for len(h.items) > 0 && (h.bytes > maxPNG || len(h.items) >= 10) {
		i := len(h.items) - 1
		h.bytes -= len(h.items[i].clip.Data)
		h.items[i] = historyItem{}
		h.items = h.items[:i]
	}
	h.items = append([]historyItem{{h.serial, label, Clip{kind, data}}}, h.items...)
	h.publish(session, emit)
}
