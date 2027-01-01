package startup

import (
	"errors"
	"strings"
	"testing"
)

const exampleTask = `<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.3" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
<Principals><Principal id="Author"><UserId>S-1-5-21-1234</UserId><LogonType>InteractiveToken</LogonType></Principal></Principals>
<Settings><Enabled>false</Enabled></Settings>
<Triggers><LogonTrigger><UserId>PC\user</UserId></LogonTrigger></Triggers>
<Actions Context="Author"><Exec><Command>` + exe + `</Command><Arguments>--background</Arguments><WorkingDirectory>C:\Users\心 狐\AppData\Local\Programs\XinhuClipboard</WorkingDirectory></Exec></Actions>
</Task>`

func TestLoginTaskState(t *testing.T) {
	const sid = "S-1-5-21-1234"
	for _, v := range []string{"<Enabled>false</Enabled>", "<Enabled>true</Enabled>", ""} {
		doc := strings.Replace(exampleTask, "<Enabled>false</Enabled>", v, 1)
		on, err := TaskEnabled([]byte(doc), sid, `PC\user`, strings.ToLower(exe))
		if err != nil || on == strings.Contains(v, "false") {
			t.Fatalf("state %q: %v %v", v, on, err)
		}
	}
	for _, change := range [][2]string{
		{sid, "S-1-5-21-12345"}, {"InteractiveToken", "Password"},
		{"</Principal>", "<RunLevel>HighestAvailable</RunLevel></Principal>"},
		{"--background", "--open"}, {exe, exe + ".old"}, {"</Exec>", "</Exec><ComHandler/>"},
		{">PC\\user<", ">PC\\other<"}, {"</LogonTrigger>", "<Delay>PT2M</Delay></LogonTrigger>"},
		{"</Triggers>", "<BootTrigger/></Triggers>"}, {`PC\user`, ""},
		{"</LogonTrigger>", "<Enabled>false</Enabled></LogonTrigger>"},
		{"</WorkingDirectory>", `\other</WorkingDirectory>`},
	} {
		doc := strings.Replace(exampleTask, change[0], change[1], 1)
		if _, err := TaskEnabled([]byte(doc), sid, `PC\user`, exe); !errors.Is(err, ErrOther) {
			t.Errorf("accepted replacement %q: %v", change, err)
		}
	}
	if _, err := TaskEnabled([]byte("not a valid task"), sid, `PC\user`, exe); err == nil {
		t.Fatal("unreadable task accepted")
	}
}
