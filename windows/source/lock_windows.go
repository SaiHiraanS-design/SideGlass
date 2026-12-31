package main

// Finding, hiding and locking the SideGlass window.

import (
	"runtime"
	"sync"
	"syscall"
	"unsafe"
)

var (
	user32       = syscall.NewLazyDLL("user32.dll")
	kernel32     = syscall.NewLazyDLL("kernel32.dll")
	setWindowPos = user32.NewProc("SetWindowPos")
	foreground   = user32.NewProc("GetForegroundWindow")
	threadOf     = user32.NewProc("GetWindowThreadProcessId")
)

func screens() int {
	const count = 80 // SM_CMONITORS
	n, _, _ := user32.NewProc("GetSystemMetrics").Call(count)
	return int(n)
}

func ownerOf(window uintptr) int {
	var pid uint32
	threadOf.Call(window, uintptr(unsafe.Pointer(&pid)))
	return int(pid)
}

var search struct {
	sync.Mutex
	pid   int
	found uintptr
}

var checkWindow = syscall.NewCallback(func(window, _ uintptr) uintptr {
	if ownerOf(window) != search.pid {
		return 1
	}
	if shown, _, _ := user32.NewProc("IsWindowVisible").Call(window); shown == 0 {
		return 1
	}
	var text [64]uint16
	user32.NewProc("GetWindowTextW").Call(window, uintptr(unsafe.Pointer(&text)), uintptr(len(text)))
	if s := syscall.UTF16ToString(text[:]); len(s) < 9 || s[:9] != "SideGlass" {
		return 1
	}
	search.found = window
	return 0
})

func windowOf(pid int) uintptr {
	search.Lock()
	defer search.Unlock()
	search.pid, search.found = pid, 0
	user32.NewProc("EnumWindows").Call(checkWindow, 0)
	return search.found
}

// hideWindow minimizes the window while the Mac shows this laptop's screen, and brings it back after.
func hideWindow(pid int, hide bool) {
	window := windowOf(pid)
	if window == 0 {
		return
	}
	const minimize, restore = 6, 9
	how := uintptr(restore)
	if hide {
		how = minimize
	}
	user32.NewProc("ShowWindow").Call(window, how)
	if !hide {
		bringBack(window)
	}
}

// bringBack gives a window the keyboard. Windows only allows that to a program that shares input
// with the window in front, so join it for a moment.
func bringBack(window uintptr) {
	front, _, _ := foreground.Call()
	attach := user32.NewProc("AttachThreadInput")
	me, _, _ := kernel32.NewProc("GetCurrentThreadId").Call()
	other, _, _ := threadOf.Call(front, 0)
	joined := uintptr(0)
	if front != 0 && other != me {
		joined, _, _ = attach.Call(me, other, 1)
	}
	user32.NewProc("BringWindowToTop").Call(window)
	user32.NewProc("SetForegroundWindow").Call(window)
	if joined != 0 {
		attach.Call(me, other, 0)
	}
}

// ---- the lock ----

type keyPress struct {
	key, scan, flags, time uint32
	extra                  uintptr
}

// blockSwitching is asked about each key press, but only while locked. It drops the shortcuts that
// leave a full-screen window and passes everything else on. Nothing is stored.
var blockSwitching = syscall.NewCallback(func(code, message, data uintptr) uintptr {
	if int32(code) == 0 {
		k := *(**keyPress)(unsafe.Pointer(&data))
		const altHeld = 0x20
		const tab, escape, space, leftWin, rightWin, f4, control = 0x09, 0x1B, 0x20, 0x5B, 0x5C, 0x73, 0x11
		drop := k.key == leftWin || k.key == rightWin
		if k.flags&altHeld != 0 {
			drop = drop || k.key == tab || k.key == escape || k.key == space || k.key == f4
		}
		if k.key == escape {
			state, _, _ := user32.NewProc("GetAsyncKeyState").Call(control)
			drop = drop || state&0x8000 != 0
		}
		if drop {
			return 1
		}
	}
	r, _, _ := user32.NewProc("CallNextHookEx").Call(0, code, message, data)
	return r
})

var lock struct {
	sync.Mutex
	on     bool
	thread uint32
}

func lockWindow(pid int, on bool) {
	lock.Lock()
	defer lock.Unlock()
	if on == lock.on {
		return
	}
	if !on {
		lock.on = false
		const quit = 0x12
		user32.NewProc("PostThreadMessageW").Call(uintptr(lock.thread), quit, 0, 0)
		return
	}
	window := windowOf(pid)
	if window == 0 {
		return
	}
	ready := make(chan uint32)
	go guard(window, pid, ready)
	lock.thread = <-ready
	lock.on = true
}

// guard holds the lock on one Windows thread until it is told to quit.
func guard(window uintptr, pid int, ready chan<- uint32) {
	runtime.LockOSThread() // the thread ends with this function
	const keepSize, keepPosition, noFocus = 0x1, 0x2, 0x10
	onTop, normal := ^uintptr(0), ^uintptr(1)

	// Asking for messages once creates this thread's queue, so "quit" can't get lost.
	var m struct {
		window         uintptr
		message        uint32
		_              uint32
		wParam, lParam uintptr
		time           uint32
		x, y           int32
		_              uint32
	}
	user32.NewProc("PeekMessageW").Call(uintptr(unsafe.Pointer(&m)), 0, 0, 0, 0)
	me, _, _ := kernel32.NewProc("GetCurrentThreadId").Call()

	setWindowPos.Call(window, onTop, 0, 0, 0, 0, keepSize|keepPosition|noFocus)
	module, _, _ := kernel32.NewProc("GetModuleHandleW").Call(0)
	const lowLevelKeyboard = 13
	hook, _, _ := user32.NewProc("SetWindowsHookExW").Call(lowLevelKeyboard, blockSwitching, module, 0)
	timer, _, _ := user32.NewProc("SetTimer").Call(0, 0, 100, 0)
	ready <- uint32(me)

	for {
		r, _, _ := user32.NewProc("GetMessageW").Call(uintptr(unsafe.Pointer(&m)), 0, 0, 0)
		if int32(r) <= 0 {
			break
		}
		const tick = 0x113
		if m.message != tick {
			continue
		}
		if there, _, _ := user32.NewProc("IsWindow").Call(window); there == 0 {
			break
		}
		// Touchpad swipes don't go through the keyboard, so also check who is in front.
		if front, _, _ := foreground.Call(); front != 0 && ownerOf(front) != pid {
			bringBack(window)
		}
	}
	user32.NewProc("KillTimer").Call(0, timer)
	if hook != 0 {
		user32.NewProc("UnhookWindowsHookEx").Call(hook)
	}
	setWindowPos.Call(window, normal, 0, 0, 0, 0, keepSize|keepPosition|noFocus)
}
