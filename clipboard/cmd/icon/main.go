// Command icon creates Go-linkable Windows resources from the same transparent
// fox used in the macOS panel. Run go run ./cmd/icon from clipboard/.
package main

import (
	"bytes"
	"debug/pe"
	"encoding/binary"
	"flag"
	"image"
	"image/color"
	"image/png"
	"os"
)

const manifest = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
 <assemblyIdentity version="5.2.10.0" processorArchitecture="*" name="Xinhu.Clipboard" type="win32"/>
 <description>心狐互联</description>
 <trustInfo xmlns="urn:schemas-microsoft-com:asm.v3"><security><requestedPrivileges>
   <requestedExecutionLevel level="asInvoker" uiAccess="false"/>
 </requestedPrivileges></security></trustInfo>
 <dependency><dependentAssembly><assemblyIdentity type="win32" name="Microsoft.Windows.Common-Controls" version="6.0.0.0" processorArchitecture="*" publicKeyToken="6595b64144ccf1df" language="*"/></dependentAssembly></dependency>
 <application xmlns="urn:schemas-microsoft-com:asm.v3"><windowsSettings>
   <dpiAware xmlns="http://schemas.microsoft.com/SMI/2005/WindowsSettings">true</dpiAware>
 </windowsSettings></application>
</assembly>`

func must(err error) {
	if err != nil {
		panic(err)
	}
}

// Average premultiplied pixels to preserve the logo's transparent edges.
func thumbnail(src image.Image, size int) []byte {
	dst := image.NewRGBA(image.Rect(0, 0, size, size))
	dx, dy := src.Bounds().Dx(), src.Bounds().Dy()
	for y := range size {
		for x := range size {
			var r, g, b, a, n uint64
			for j := y * dy / size; j < (y+1)*dy/size; j++ {
				for i := x * dx / size; i < (x+1)*dx/size; i++ {
					rr, gg, bb, aa := src.At(i, j).RGBA()
					r += uint64(rr)
					g += uint64(gg)
					b += uint64(bb)
					a += uint64(aa)
					n += 257
				}
			}
			dst.SetRGBA(x, y, color.RGBA{R: uint8(r / n), G: uint8(g / n), B: uint8(b / n), A: uint8(a / n)})
		}
	}
	var buf bytes.Buffer
	must(png.Encode(&buf, dst))
	return buf.Bytes()
}

type group struct {
	id     uint32
	values [][]byte
}

func resources(src image.Image) []group {
	sizes := []int{16, 20, 24, 32, 40, 48, 64, 128, 256}
	var index bytes.Buffer
	must(binary.Write(&index, binary.LittleEndian, []uint16{0, 1, uint16(len(sizes))}))
	icons := group{id: 3} // RT_ICON
	for i, n := range sizes {
		data := thumbnail(src, n)
		icons.values = append(icons.values, data)
		index.Write([]byte{byte(n), byte(n), 0, 0, 1, 0, 32, 0})
		must(binary.Write(&index, binary.LittleEndian, uint32(len(data))))
		must(binary.Write(&index, binary.LittleEndian, uint16(i+1)))
	}
	// RT_GROUP_ICON and RT_MANIFEST both use resource ID 1.
	return []group{icons, {14, [][]byte{index.Bytes()}}, {24, [][]byte{[]byte(manifest)}}}
}

func section(groups []group) ([]byte, []uint32) {
	var b []byte
	var addrs []uint32
	alloc := func(n int) uint32 {
		start := uint32(len(b))
		b = append(b, make([]byte, (n+3)&^3)...)
		return start
	}
	set := func(pos, value uint32) { binary.LittleEndian.PutUint32(b[pos:], value) }
	dir := func(n int) uint32 {
		p := alloc(16 + n*8)
		binary.LittleEndian.PutUint16(b[p+14:], uint16(n))
		return p
	}
	const subdir = 0x80000000
	root := dir(len(groups))
	for i, g := range groups {
		t := root + 16 + uint32(i*8)
		names := dir(len(g.values))
		set(t, g.id)
		set(t+4, subdir|names)
		for j, payload := range g.values {
			name := names + 16 + uint32(j*8)
			lang := dir(1)
			set(name, uint32(j+1))
			set(name+4, subdir|lang)
			entry := alloc(16)
			set(lang+20, entry) // LANG_NEUTRAL
			start := alloc(len(payload))
			copy(b[start:], payload)
			set(entry, start)
			set(entry+4, uint32(len(payload)))
			addrs = append(addrs, entry)
		}
	}
	return b, addrs
}

// COFF relocations convert the IMAGE_RESOURCE_DATA_ENTRY offsets to RVAs.
// This avoids a dependency on windres, llvm-rc or a Windows SDK.
func object(machine, reloc uint16, data []byte, entries []uint32) []byte {
	var out bytes.Buffer
	put := func(value any) { must(binary.Write(&out, binary.LittleEndian, value)) }
	header := pe.SectionHeader32{PointerToRawData: 60, SizeOfRawData: uint32(len(data)), NumberOfRelocations: uint16(len(entries)), Characteristics: pe.IMAGE_SCN_CNT_INITIALIZED_DATA | pe.IMAGE_SCN_MEM_READ}
	header.PointerToRelocations = header.PointerToRawData + header.SizeOfRawData
	copy(header.Name[:], ".rsrc")
	put(pe.FileHeader{Machine: machine, NumberOfSections: 1, PointerToSymbolTable: header.PointerToRelocations + 10*uint32(len(entries)), NumberOfSymbols: 1})
	put(header)
	out.Write(data)
	for _, addr := range entries {
		put(pe.Reloc{VirtualAddress: addr, Type: reloc})
	}
	put(pe.COFFSymbol{Name: header.Name, SectionNumber: 1, StorageClass: 3})
	put(uint32(4)) // empty string table
	return out.Bytes()
}

// The MSI shortcut and Windows Settings use an ICO (the EXE uses PE resources).
func writeICO(path string, images [][]byte) {
	var out bytes.Buffer
	put := func(v any) { must(binary.Write(&out, binary.LittleEndian, v)) }
	put([]uint16{0, 1, uint16(len(images))})
	offset := uint32(6 + 16*len(images))
	for _, data := range images {
		size := byte(binary.BigEndian.Uint32(data[16:20])) // 0 encodes 256
		out.Write([]byte{size, size, 0, 0, 1, 0, 32, 0})
		put(uint32(len(data)))
		put(offset)
		offset += uint32(len(data))
	}
	for _, data := range images {
		out.Write(data)
	}
	must(os.WriteFile(path, out.Bytes(), 0644))
}

func main() {
	ico := flag.String("ico", "", "write the Windows Installer icon only")
	flag.Parse()
	f, err := os.Open("../XinhuManager.png")
	must(err)
	defer f.Close()
	src, err := png.Decode(f)
	must(err)
	groups := resources(src)
	if *ico != "" {
		writeICO(*ico, groups[0].values)
		return
	}
	data, entries := section(groups)
	must(os.WriteFile("cmd/windows/rsrc_windows_amd64.syso", object(pe.IMAGE_FILE_MACHINE_AMD64, 3, data, entries), 0644))
	must(os.WriteFile("cmd/windows/rsrc_windows_arm64.syso", object(pe.IMAGE_FILE_MACHINE_ARM64, 2, data, entries), 0644))
}
