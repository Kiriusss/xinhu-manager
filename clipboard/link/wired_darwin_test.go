package link

import (
	"maps"
	"testing"
)

func TestWiredFromMedia(t *testing.T) {
	const records = `en0: flags=8863
	status: active
	media: autoselect
	type: Wi-Fi
en2: flags=8863
	status: active
	type: IP over Thunderbolt
	media: autoselect <full-duplex>
en7: flags=8863
	status: active
	type: USB Ethernet
	media: autoselect
	supported media:
		media 2500Base-T mediaopt full-duplex
en12: flags=8863
	media: autoselect (10Gbase-SR <full-duplex,flow-control>)
	type: Ethernet
	status: active
en13: flags=8863
	status: active
	media: autoselect
		media 1000Base-CX-SGMII mediaopt full-duplex
	type: Ethernet
en14: flags=8863
	status: active
	media: autoselect (1000baseT <full-duplex>)
	type: Virtual Ethernet
en15: flags=8863
	status: active
	type: Ethernet
	media: autoselect
	description: 1000baseT
en16: flags=8863
	status: active
	media: 10BaseT/UTP
bridge0: flags=8863
	status: active
	type: Ethernet
	media: 1000baseT
utun1: flags=8051
	status: active
	type: Ethernet
	media: 1000baseT
vmenet0: flags=8863
	status: active
	type: Ethernet
	media: 1000baseT
`
	want := map[string]bool{"en7": true, "en12": true, "en13": true}
	if got := wiredFromMedia(records); !maps.Equal(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
}

func TestWiredInactiveShadow(t *testing.T) {
	const records = `en18: flags=8863
	inet 192.0.2.12 netmask 0xffffff00
	media: autoselect (1000baseT <full-duplex>)
	status: inactive
	type: Ethernet
en19: flags=8863
	inet 192.0.2.14 netmask 0xffffff00
	media: 1000baseT
	type: Ethernet
en20: flags=8863
	inet 192.0.2.16 netmask 0xffffff00
	media: 1000baseT
	status: active
	type: Ethernet
`
	if got := wiredFromMedia(records); !maps.Equal(got, map[string]bool{"en20": true}) {
		t.Fatalf("stale address or missing link status shadowed active port: %v", got)
	}
}

func TestWiredInterfacesLocal(t *testing.T) {
	if testing.Short() {
		t.Skip("skipping local read-only interface query")
	}
	ports := wiredInterfaces()
	if ports == nil {
		t.Skip("local interface query unavailable")
	}
	t.Logf("local Ethernet interfaces: %v", ports)
	for name := range ports {
		if !wiredBSDName.MatchString(name) {
			t.Errorf("unexpected interface %q", name)
		}
	}
}
