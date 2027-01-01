package winclip

import (
	"encoding/json"
	"strings"
	"unicode/utf16"
	"unicode/utf8"
)

// CF_HDROP is a 20-byte DROPFILES header and a double-NUL terminated
// list of absolute file names. This JSON list is local to the clipboard
// adapter and filebatch. It must never be sent to a peer as a wire frame.
const (
	dropHeader   = 20
	maxPaths     = 128
	maxPathBytes = 1 << 20
	maxPathUnits = 32767
)

// Explorer may also allow a link (COPY | LINK). Never forward a cut/move.
func copyEffect(b []byte) bool {
	if len(b) < 4 {
		return false
	}
	v := le.Uint32(b)
	return v == 1 || v == 5
}

func drivePath(path string) bool {
	if len(path) < 4 || !((path[0] >= 'A' && path[0] <= 'Z') || (path[0] >= 'a' && path[0] <= 'z')) ||
		path[1:3] != ":\\" || strings.ContainsAny(path[3:], "<>:\"/|?*") {
		return false
	}
	for _, part := range strings.Split(path[3:], "\\") {
		if part == "" || strings.HasSuffix(part, ".") || strings.HasSuffix(part, " ") {
			return false
		}
		for _, r := range part {
			if r < 32 {
				return false
			}
		}
	}
	return true
}

// Reject malformed paths and unpaired surrogates. Substituting a replacement
// character could silently select a different file on disk.
func dropPaths(b []byte, local func(string) bool) []byte {
	if len(b) < dropHeader+4 || len(b) > maxPathBytes || le.Uint32(b[16:]) == 0 {
		return nil
	}
	offset := le.Uint32(b)
	if offset < dropHeader || offset%2 != 0 || offset >= uint32(len(b)) {
		return nil
	}
	b = b[offset:]
	var paths []string
	var current strings.Builder
	units := 0
	for len(b) >= 2 {
		r := rune(le.Uint16(b))
		b = b[2:]
		if r == 0 {
			if units == 0 {
				if len(paths) == 0 {
					return nil
				}
				data, err := json.Marshal(paths)
				if err != nil || len(data) > maxPathBytes {
					return nil
				}
				return data
			}
			name := current.String()
			if len(paths) >= maxPaths || !drivePath(name) || !local(name) {
				return nil
			}
			paths = append(paths, name)
			current.Reset()
			units = 0
			continue
		}
		units++
		if utf16.IsSurrogate(r) {
			if len(b) < 2 {
				return nil
			}
			r = utf16.DecodeRune(r, rune(le.Uint16(b)))
			if r == utf8.RuneError {
				return nil
			}
			b = b[2:]
			units++
		}
		if units > maxPathUnits {
			return nil
		}
		current.WriteRune(r)
	}
	return nil
}

// Receive only local staging paths returned by filebatch after a complete
// transfer. Do not advertise remote paths as clipboard text.
func windowsDrop(data []byte, local func(string) bool) ([]byte, error) {
	var paths []string
	if len(data) > maxPathBytes || !utf8.Valid(data) || json.Unmarshal(data, &paths) != nil ||
		len(paths) == 0 || len(paths) > maxPaths {
		return nil, errInvalid
	}
	b := make([]byte, dropHeader)
	le.PutUint32(b, dropHeader)
	le.PutUint32(b[16:], 1) // fWide
	for _, path := range paths {
		if !drivePath(path) || !local(path) {
			return nil, errInvalid
		}
		units := utf16.Encode([]rune(path))
		if len(units) > maxPathUnits || len(b)+len(units)*2+4 > maxPathBytes {
			return nil, errInvalid
		}
		for _, u := range units {
			b = le.AppendUint16(b, u)
		}
		b = append(b, 0, 0)
	}
	return append(b, 0, 0), nil
}
