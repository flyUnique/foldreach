package main

import (
	"os"
	"os/exec"
	"runtime"
	"testing"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

// Run the packaged binary as a Win32 child. This preserves full Windows exit codes
// and gives Chromium a regular Windows file handle for diagnostics under Wine.
func TestPackagedApplication(t *testing.T) {
	if _, err := os.Stat(`Z:\.dockerenv`); err != nil || os.Getenv("FOLDREACH_TEST_SURFACE") != "1" {
		t.Skip("Wine desktop fixture only")
	}
	args := []string{"--no-sandbox", "--disable-gpu", "--disable-dev-shm-usage",
		"--user-data-dir=C:/profiles/qa", "--remote-debugging-address=127.0.0.1",
		"--remote-debugging-port=9481", "--enable-logging=stderr"}
	log, err := os.OpenFile(`Z:\tmp\runtime.log`, os.O_CREATE|os.O_WRONLY|os.O_EXCL, 0600)
	if err != nil {
		t.Fatal("test log unavailable")
	}
	defer log.Close()
	app := exec.Command(`Z:\bundle\Foldreach.exe`, args...)
	app.Stdout, app.Stderr = log, log
	if err := app.Run(); err != nil {
		if app.ProcessState == nil {
			t.Fatal("could not launch packaged application")
		}
		t.Fatalf("Windows application returned %#x", uint32(app.ProcessState.ExitCode()))
	}
}

func TestWindowsInputRecords(t *testing.T) {
	var r inputRecord
	if unsafe.Sizeof(r) != 40 || unsafe.Offsetof(r.body) != 8 ||
		unsafe.Sizeof(mouseRecord{}) != 32 || unsafe.Sizeof(keyRecord{}) != 24 {
		t.Fatal("INPUT layout mismatch")
	}
	if sendInput.Find() != nil || openDesktop.Find() != nil || closeDesktop.Find() != nil || desktopName.Find() != nil {
		t.Fatal("Windows interactive APIs unavailable")
	}
	if state := probe(); state.CanControl && !state.Unlocked {
		t.Fatal("control offered when the interactive desktop is unavailable")
	}
}

// This window lives only in the test container's isolated Wine desktop. Count event types addressed
// to this window alone. Never inspect their character contents or listen for events on other windows.
func TestSyntheticWindow(t *testing.T) {
	if _, err := os.Stat(`Z:\.dockerenv`); err != nil || os.Getenv("FOLDREACH_TEST_SURFACE") != "1" {
		t.Skip("Wine desktop fixture only")
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	class, _ := windows.UTF16PtrFromString("EDIT")
	title, _ := windows.UTF16PtrFromString("Foldreach Synthetic Input")
	hwnd, _, _ := user32.NewProc("CreateWindowExW").Call(8, uintptr(unsafe.Pointer(class)),
		uintptr(unsafe.Pointer(title)), 0x10cf0004, 390, 270, 500, 360, 0, 0, 0, 0)
	if hwnd == 0 {
		t.Fatal("could not open synthetic window")
	}
	defer user32.NewProc("DestroyWindow").Call(hwnd)
	user32.NewProc("SetForegroundWindow").Call(hwnd)
	user32.NewProc("SetFocus").Call(hwnd)
	peek := user32.NewProc("PeekMessageW")
	dispatch := user32.NewProc("DispatchMessageW")
	var message struct {
		window               uintptr
		kind                 uint32
		wp, lp               uintptr
		time, x, y, reserved uint32
	}
	seen := map[uint32]bool{}
	t.Log("Synthetic window ready")
	for deadline := time.Now().Add(12 * time.Second); time.Now().Before(deadline); {
		ok, _, _ := peek.Call(uintptr(unsafe.Pointer(&message)), hwnd, 0, 0, 1)
		if ok == 0 {
			time.Sleep(10 * time.Millisecond)
			continue
		}
		if message.window == hwnd {
			seen[message.kind] = true
		}
		dispatch.Call(uintptr(unsafe.Pointer(&message)))
		if seen[0x201] && seen[0x202] && seen[0x100] && seen[0x101] {
			return
		}
	}
	t.Fatalf("missing test events, mouse complete=%v key complete=%v", seen[0x201] && seen[0x202], seen[0x100] && seen[0x101])
}
