package main

import (
	"os"
	"path/filepath"
	"syscall"
	"unsafe"
)

func alert(s string) {
	t, _ := syscall.UTF16PtrFromString(s)
	c, _ := syscall.UTF16PtrFromString("SideGlass")
	syscall.NewLazyDLL("user32.dll").NewProc("MessageBoxW").Call(0, uintptr(unsafe.Pointer(t)), uintptr(unsafe.Pointer(c)), 0x40)
}

func browser() string {
	for _, rel := range []string{`Microsoft\Edge\Application\msedge.exe`, `Google\Chrome\Application\chrome.exe`} {
		for _, env := range []string{"ProgramFiles(x86)", "ProgramFiles", "LocalAppData"} {
			if d := os.Getenv(env); d != "" {
				f := filepath.Join(d, rel)
				if _, err := os.Stat(f); err == nil {
					return f
				}
			}
		}
	}
	return ""
}

// keepOnTop stops other windows from popping up over SideGlass while it is locked.
func keepOnTop(on bool) {
	user := syscall.NewLazyDLL("user32.dll")
	title, _ := syscall.UTF16PtrFromString("SideGlass")
	window, _, _ := user.NewProc("FindWindowW").Call(0, uintptr(unsafe.Pointer(title)))
	if window == 0 {
		return
	}
	place := ^uintptr(0) // -1: always on top
	if !on {
		place = ^uintptr(1) // -2: back to normal
	}
	const keepSize, keepPosition, noFocus = 0x1, 0x2, 0x10
	user.NewProc("SetWindowPos").Call(window, place, 0, 0, 0, 0, keepSize|keepPosition|noFocus)
}

// steadyWiFi asks Windows to treat the Wi-Fi as streaming video: no background searches for other
// networks, which would freeze the picture for a moment. It returns a function that undoes this.
// Windows also undoes it by itself when the program ends. Failing is harmless.
func steadyWiFi() func() {
	nothing := func() {}
	api := syscall.NewLazyDLL("wlanapi.dll")
	open, list, set := api.NewProc("WlanOpenHandle"), api.NewProc("WlanEnumInterfaces"), api.NewProc("WlanSetInterface")
	free, shut := api.NewProc("WlanFreeMemory"), api.NewProc("WlanCloseHandle")
	for _, p := range []*syscall.LazyProc{open, list, set, free, shut} {
		if p.Find() != nil {
			return nothing
		}
	}
	var version uint32
	var handle syscall.Handle
	if r, _, _ := open.Call(2, 0, uintptr(unsafe.Pointer(&version)), uintptr(unsafe.Pointer(&handle))); r != 0 {
		return nothing
	}
	type wifi struct {
		id    [16]byte
		name  [256]uint16
		state uint32
	}
	var found *struct {
		count, index uint32
		items        [64]wifi
	}
	if r, _, _ := list.Call(uintptr(handle), 0, uintptr(unsafe.Pointer(&found))); r == 0 && found != nil {
		for i := 0; i < int(min(found.count, 64)); i++ {
			id := found.items[i].id
			off, on := int32(0), int32(1)
			const backgroundScan, mediaStreaming = 2, 3
			set.Call(uintptr(handle), uintptr(unsafe.Pointer(&id)), backgroundScan, 4, uintptr(unsafe.Pointer(&off)), 0)
			set.Call(uintptr(handle), uintptr(unsafe.Pointer(&id)), mediaStreaming, 4, uintptr(unsafe.Pointer(&on)), 0)
		}
		free.Call(uintptr(unsafe.Pointer(found)))
	}
	return func() { shut.Call(uintptr(handle), 0) }
}
