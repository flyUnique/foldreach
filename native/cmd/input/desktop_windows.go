package main

import (
	"os"
	"strings"
	"unicode/utf16"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	user32       = windows.NewLazySystemDLL("user32.dll")
	openDesktop  = user32.NewProc("OpenInputDesktop")
	desktopName  = user32.NewProc("GetUserObjectInformationW")
	closeDesktop = user32.NewProc("CloseDesktop")
	sendInput    = user32.NewProc("SendInput")
)

// Query only the active interactive console. Never switch desktops or open a protected login session.
func interactive() bool {
	var sessionID uint32
	if windows.ProcessIdToSessionId(uint32(os.Getpid()), &sessionID) != nil ||
		sessionID == 0 || sessionID != windows.WTSGetActiveConsoleSessionId() {
		return false
	}
	handle, _, _ := openDesktop.Call(0, 0, 1) // DESKTOP_READOBJECTS
	if handle == 0 {
		return false
	}
	defer closeDesktop.Call(handle)
	var name [128]uint16
	var size uint32
	ok, _, _ := desktopName.Call(handle, 2, uintptr(unsafe.Pointer(&name[0])), unsafe.Sizeof(name), uintptr(unsafe.Pointer(&size)))
	return ok != 0 && strings.EqualFold(windows.UTF16ToString(name[:]), "Default")
}

type winDesktop struct{ monitor, virtual bounds }

var getMetrics = user32.NewProc("GetSystemMetrics")
var fromRect = user32.NewProc("MonitorFromRect")
var monitorInfo = user32.NewProc("GetMonitorInfoW")

func metric(which int) int {
	value, _, _ := getMetrics.Call(uintptr(which))
	return int(int32(value))
}
func virtualScreen() bounds { return bounds{metric(76), metric(77), metric(78), metric(79)} }
func (d winDesktop) matches() bool {
	type rect struct{ left, top, right, bottom int32 }
	type info struct {
		length        uint32
		monitor, work rect
		flags         uint32
	}
	m := d.monitor
	if !d.virtual.includes(m) || d.virtual != virtualScreen() {
		return false
	}
	area := rect{int32(m.x), int32(m.y), int32(m.x + m.w), int32(m.y + m.h)}
	h, _, _ := fromRect.Call(uintptr(unsafe.Pointer(&area)), 0)
	if h == 0 {
		return false
	}
	var value info
	value.length = uint32(unsafe.Sizeof(value))
	ok, _, _ := monitorInfo.Call(h, uintptr(unsafe.Pointer(&value)))
	return ok != 0 && value.monitor == area
}

func probe() status {
	unlocked := interactive()
	return status{Unlocked: unlocked, CanControl: unlocked && sendInput.Find() == nil}
}
func openDriver() (driver, error) {
	if !probe().CanControl || unsafe.Sizeof(inputRecord{}) != 40 {
		return nil, denied
	}
	dpi := user32.NewProc("SetProcessDpiAwarenessContext")
	if dpi.Find() == nil {
		dpi.Call(^uintptr(3))
	} // per-monitor v2
	monitor := bounds{0, 0, metric(0), metric(1)}
	if selected != nil {
		monitor = *selected
	}
	d := winDesktop{monitor, virtualScreen()}
	if !d.matches() {
		return nil, denied
	}
	return d, nil
}
func (d winDesktop) active() bool { return interactive() && d.matches() }
func (winDesktop) close()         {}

// Win64 INPUT contains an 8-byte-aligned union. Both supported Windows architectures use this layout.
type inputRecord struct {
	kind uint32
	body [4]uint64
}
type mouseRecord struct {
	x, y              int32
	data, flags, time uint32
	extra             uintptr
}
type keyRecord struct {
	vk, scan    uint16
	flags, time uint32
	extra       uintptr
}

func post(event *inputRecord) error {
	n, _, _ := sendInput.Call(1, uintptr(unsafe.Pointer(event)), unsafe.Sizeof(*event))
	if n != 1 {
		return denied
	}
	return nil
}
func mouse(x, y int32, data, flags uint32) error {
	var event inputRecord
	*(*mouseRecord)(unsafe.Pointer(&event.body)) = mouseRecord{x: x, y: y, data: data, flags: flags}
	return post(&event)
}
func keyboard(key, scan uint16, flags uint32) error {
	event := inputRecord{kind: 1}
	*(*keyRecord)(unsafe.Pointer(&event.body)) = keyRecord{vk: key, scan: scan, flags: flags}
	return post(&event)
}
func (d winDesktop) move(x, y float64) error {
	px, py := d.monitor.absolute(x, y, d.virtual)
	return mouse(px, py, 0, 0xC001) // absolute move across the virtual desktop
}
func (winDesktop) button(right, down bool) error {
	flags := uint32(2)
	if right {
		flags = 8
	}
	if !down {
		flags <<= 1
	}
	return mouse(0, 0, 0, flags)
}
func (winDesktop) scroll(amount int) error {
	delta := amount * 3
	if delta > 0 && delta < 120 {
		delta = 120
	}
	if delta < 0 && delta > -120 {
		delta = -120
	}
	return mouse(0, 0, uint32(int32(delta)), 0x800)
}
func (winDesktop) key(k binding, down bool) error {
	var flags uint32
	if k.extended {
		flags |= 1
	}
	if !down {
		flags |= 2
	}
	return keyboard(k.vk, 0, flags)
}
func (winDesktop) text(value string) error {
	for _, unit := range utf16.Encode([]rune(value)) {
		if err := keyboard(0, unit, 4); err != nil {
			return err
		}
		if err := keyboard(0, unit, 6); err != nil {
			return err
		}
	}
	return nil
}
