package main

import (
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/godbus/dbus/v5"
	"github.com/jezek/xgb"
	"github.com/jezek/xgb/randr"
	"github.com/jezek/xgb/xproto"
	"github.com/jezek/xgb/xtest"
)

const login = "org.freedesktop.login1"

func init() { xgb.Logger.SetOutput(io.Discard) }

func wayland() bool {
	return os.Getenv("WAYLAND_DISPLAY") != "" || os.Getenv("XDG_SESSION_TYPE") == "wayland"
}

// XTest must never run in an XWayland fallback, even if DISPLAY is also present.
func interactive() bool { return !wayland() && activeSeat(false) }

func localCompositor() bool {
	dir, socket := os.Getenv("XDG_RUNTIME_DIR"), os.Getenv("WAYLAND_DISPLAY")
	if !filepath.IsAbs(dir) || socket == "" || filepath.Base(socket) != socket {
		return false
	}
	info, err := os.Lstat(filepath.Join(dir, socket))
	if err != nil || info.Mode()&os.ModeSocket == 0 {
		return false
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	return ok && stat.Uid == uint32(os.Getuid())
}

// The picker belongs to the local user. Require a portal that can offer a monitor.
func supportsScreenCast() bool {
	bus, err := dbus.SessionBus()
	if err != nil {
		return false
	}
	ctx, cancel := context.WithTimeout(context.Background(), 800*time.Millisecond)
	defer cancel()
	var flags dbus.Variant
	err = bus.Object("org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop").
		CallWithContext(ctx, "org.freedesktop.DBus.Properties.Get", 0,
			"org.freedesktop.portal.ScreenCast", "AvailableSourceTypes").Store(&flags)
	value, ok := flags.Value().(uint32)
	return err == nil && ok && value&1 == 1
}

// Require an unlocked local session belonging to the current user on either backend.
func activeSeat(portal bool) bool {
	display := strings.TrimSuffix(os.Getenv("DISPLAY"), ".0")
	if (portal && !localCompositor()) || (!portal && !strings.HasPrefix(display, ":")) {
		return false
	}
	bus, err := dbus.SystemBus()
	if err != nil {
		return false
	}
	ctx, cancel := context.WithTimeout(context.Background(), 350*time.Millisecond)
	defer cancel()
	manager := bus.Object(login, "/org/freedesktop/login1")
	var path dbus.ObjectPath
	if manager.CallWithContext(ctx, login+".Manager.GetSessionByPID", 0, uint32(os.Getpid())).Store(&path) != nil {
		id := os.Getenv("XDG_SESSION_ID")
		if id == "" {
			id = "auto"
		}
		if manager.CallWithContext(ctx, login+".Manager.GetSession", 0, id).Store(&path) != nil {
			return false
		}
	}
	if !path.IsValid() {
		return false
	}
	var properties map[string]dbus.Variant
	if bus.Object(login, path).CallWithContext(ctx, "org.freedesktop.DBus.Properties.GetAll", 0, login+".Session").Store(&properties) != nil {
		return false
	}
	var user struct {
		UID  uint32
		Path dbus.ObjectPath
	}
	if properties["User"].Store(&user) != nil || user.UID != uint32(os.Getuid()) {
		return false
	}
	if portal {
		if properties["Type"].Value() != "wayland" {
			return false
		}
	} else {
		name, ok := properties["Display"].Value().(string)
		if !ok || strings.TrimSuffix(name, ".0") != display || properties["Type"].Value() != "x11" {
			return false
		}
	}
	return properties["Active"].Value() == true && properties["LockedHint"].Value() == false &&
		properties["Remote"].Value() == false && properties["State"].Value() == "active"
}

type keyStroke struct {
	code  byte
	shift bool
}
type xDesktop struct {
	conn    *xgb.Conn
	root    xproto.Window
	monitor randr.MonitorInfo
	mapping map[uint32]keyStroke
}

var cached status
var lastCheck time.Time

func probe() status {
	if wayland() {
		if !activeSeat(true) {
			cached = status{Portal: true}
			lastCheck = time.Time{}
		} else if !cached.Portal || time.Since(lastCheck) > 3*time.Second {
			cached = status{Portal: true, Unlocked: supportsScreenCast()}
			lastCheck = time.Now()
		}
		return cached
	}
	if !interactive() {
		cached = status{}
		return cached
	}
	if !cached.Unlocked || time.Since(lastCheck) > 8*time.Second {
		cached = status{Unlocked: true}
		device, err := openDriver()
		if err == nil {
			device.close()
			cached.CanControl = true
		}
		lastCheck = time.Now()
	}
	return cached
}
func openDriver() (driver, error) {
	if !interactive() {
		return nil, denied
	}
	c, err := xgb.NewConn()
	if err != nil {
		return nil, errors.New("X11 connection unavailable")
	}
	if xtest.Init(c) != nil || randr.Init(c) != nil {
		c.Close()
		return nil, errors.New("XTest or RandR unavailable")
	}
	setup := xproto.Setup(c)
	root := setup.DefaultScreen(c).Root
	monitors, err := randr.GetMonitors(c, root, true).Reply()
	if err != nil || len(monitors.Monitors) == 0 {
		c.Close()
		return nil, errors.New("no active X11 monitors")
	}
	var monitor randr.MonitorInfo
	for _, m := range monitors.Monitors {
		if selected != nil {
			physical := bounds{int(m.X), int(m.Y), int(m.Width), int(m.Height)}
			if physical != *selected {
				continue
			}
			monitor = m
			break
		}
		if m.Primary || len(monitors.Monitors) == 1 {
			monitor = m
			break
		}
	}
	if monitor.Width == 0 || monitor.Height == 0 || int(monitor.X)+int(monitor.Width) > 32768 ||
		int(monitor.Y)+int(monitor.Height) > 32768 {
		c.Close()
		return nil, errors.New("no matching active X11 monitor")
	}
	keyboard, err := xproto.GetKeyboardMapping(c, setup.MinKeycode, byte(setup.MaxKeycode-setup.MinKeycode+1)).Reply()
	if err != nil || keyboard.KeysymsPerKeycode == 0 {
		c.Close()
		return nil, errors.New("no X11 keyboard map")
	}
	mapping := make(map[uint32]keyStroke)
	stride := int(keyboard.KeysymsPerKeycode)
	for level := 0; level < min(stride, 2); level++ {
		for i := level; i < len(keyboard.Keysyms); i += stride {
			symbol := uint32(keyboard.Keysyms[i])
			if _, exists := mapping[symbol]; !exists && symbol != 0 {
				mapping[symbol] = keyStroke{byte(int(setup.MinKeycode) + i/stride), level == 1}
			}
		}
	}
	return &xDesktop{c, root, monitor, mapping}, nil
}
func (d *xDesktop) active() bool { return interactive() }
func (d *xDesktop) close()       { d.conn.Close() }
func (d *xDesktop) send(kind, code byte) error {
	return xtest.FakeInputChecked(d.conn, kind, code, 0, 0, 0, 0, 0).Check()
}
func (d *xDesktop) move(x, y float64) error {
	m := d.monitor
	px := coordinate(x, int(m.X), int(m.Width))
	py := coordinate(y, int(m.Y), int(m.Height))
	return xtest.FakeInputChecked(d.conn, xproto.MotionNotify, 0, 0, d.root, int16(px), int16(py), 0).Check()
}
func (d *xDesktop) button(right, down bool) error {
	code := byte(1)
	if right {
		code = 3
	}
	if down {
		return d.send(xproto.ButtonPress, code)
	}
	return d.send(xproto.ButtonRelease, code)
}
func (d *xDesktop) key(k binding, down bool) error {
	code, ok := d.mapping[k.sym]
	if !ok {
		return nil
	}
	if down {
		return d.send(xproto.KeyPress, code.code)
	}
	return d.send(xproto.KeyRelease, code.code)
}
func (d *xDesktop) scroll(amount int) error {
	code := byte(4)
	if amount < 0 {
		code = 5
		amount = -amount
	}
	for i := 0; i < amount; i += 60 {
		if err := d.send(xproto.ButtonPress, code); err != nil {
			return err
		}
		if err := d.send(xproto.ButtonRelease, code); err != nil {
			return err
		}
	}
	return nil
}
func (d *xDesktop) text(value string) error {
	// Never replace the desktop clipboard or the system keyboard map.
	sequence := make([]keyStroke, 0, len(value))
	for _, r := range value {
		sym := uint32(r)
		switch r {
		case '\n', '\r':
			sym = 0xff0d
		case '\t':
			sym = 0xff09
		default:
			if sym > 255 {
				sym += 0x1000000
			}
		}
		stroke, ok := d.mapping[sym]
		if !ok {
			return nil
		}
		sequence = append(sequence, stroke)
	}
	for _, stroke := range sequence {
		if err := d.typeOne(stroke); err != nil {
			return err
		}
	}
	return nil
}
func (d *xDesktop) typeOne(stroke keyStroke) error {
	if stroke.shift {
		if err := d.key(bindings[56], true); err != nil {
			return err
		}
		defer d.key(bindings[56], false)
	}
	if err := d.send(xproto.KeyPress, stroke.code); err != nil {
		return err
	}
	return d.send(xproto.KeyRelease, stroke.code)
}
