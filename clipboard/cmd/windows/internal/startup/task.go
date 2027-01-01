package startup

import (
	"bytes"
	"encoding/xml"
	"strings"
)

// TaskName includes the current user's SID because task names are machine-wide.
func TaskName(sid string) string { return "XinhuClipboard-Logon-" + sid }

// TaskEnabled accepts only our one-action, unelevated interactive logon task.
// schtasks /XML writes a UTF-16 declaration even on a redirected byte stream.
// Decode only the document body; don't rely on localized /FO LIST labels.
func TaskEnabled(data []byte, sid, account, exe string) (bool, error) {
	var t struct {
		XMLName   xml.Name                                       `xml:"Task"`
		Principal []struct{ UserId, LogonType, RunLevel string } `xml:"Principals>Principal"`
		Actions   struct {
			Entries []struct {
				XMLName                              xml.Name
				Command, Arguments, WorkingDirectory string
			} `xml:",any"`
		}
		Triggers struct {
			Entries []struct {
				XMLName       xml.Name
				UserId, Delay string
				Enabled       *bool
			} `xml:",any"`
		}
		Enabled *bool `xml:"Settings>Enabled"`
	}
	if i := bytes.Index(data, []byte("<Task")); i >= 0 {
		data = data[i:]
	}
	if err := xml.Unmarshal(data, &t); err != nil {
		return false, err
	}
	if len(t.Principal) != 1 || len(t.Actions.Entries) != 1 || len(t.Triggers.Entries) != 1 {
		return false, ErrOther
	}
	p, a, l := t.Principal[0], t.Actions.Entries[0], t.Triggers.Entries[0]
	last := strings.LastIndexByte(exe, '\\')
	if sid == "" || p.UserId != sid || p.LogonType != "InteractiveToken" ||
		(p.RunLevel != "" && p.RunLevel != "LeastPrivilege") ||
		l.XMLName.Local != "LogonTrigger" || (l.UserId != sid && (account == "" || !strings.EqualFold(l.UserId, account))) ||
		(l.Delay != "" && l.Delay != "PT0S") || (l.Enabled != nil && !*l.Enabled) ||
		a.XMLName.Local != "Exec" || !strings.EqualFold(a.Command, exe) || a.Arguments != background ||
		last < 1 || !strings.EqualFold(a.WorkingDirectory, exe[:last]) {
		return false, ErrOther
	}
	// The scheduler omits Settings/Enabled when it is at the default, true.
	return t.Enabled == nil || *t.Enabled, nil
}
