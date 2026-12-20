package main

import (
	"os"
	"testing"
	"time"

	"github.com/godbus/dbus/v5"
)

// Export a synthetic session exclusively on an isolated test bus. No production binary links these methods.
type seatFixture struct{}

const seatPath dbus.ObjectPath = "/org/freedesktop/login1/session/qa"

func (seatFixture) GetSessionByPID(pid uint32) (dbus.ObjectPath, *dbus.Error) { return seatPath, nil }
func (seatFixture) GetAll(name string) (map[string]dbus.Variant, *dbus.Error) {
	_, err := os.Stat("/tmp/locked-" + os.Getenv("DISPLAY"))
	session := "x11"
	if wayland() {
		session = "wayland"
	}
	return map[string]dbus.Variant{
		"Display": dbus.MakeVariant(os.Getenv("DISPLAY")),
		"Type":    dbus.MakeVariant(session), "State": dbus.MakeVariant("active"),
		"Active": dbus.MakeVariant(true), "LockedHint": dbus.MakeVariant(err == nil), "Remote": dbus.MakeVariant(false),
		"User": dbus.MakeVariant(struct {
			UID  uint32
			Path dbus.ObjectPath
		}{uint32(os.Getuid()), "/org/freedesktop/login1/user/qa"}),
	}, nil
}
func TestSyntheticSeat(t *testing.T) {
	if os.Getenv("FOLDREACH_TEST_SEAT") != "1" {
		t.Skip("Xvfb fixture only")
	}
	if _, err := os.Stat("/.dockerenv"); err != nil {
		t.Skip("Docker only")
	}
	bus, err := dbus.SessionBus()
	if err != nil {
		t.Fatal(err)
	}
	if err = bus.Export(seatFixture{}, "/org/freedesktop/login1", login+".Manager"); err != nil {
		t.Fatal(err)
	}
	if err = bus.Export(seatFixture{}, seatPath, "org.freedesktop.DBus.Properties"); err != nil {
		t.Fatal(err)
	}
	reply, err := bus.RequestName(login, dbus.NameFlagDoNotQueue)
	if err != nil || reply != dbus.RequestNameReplyPrimaryOwner {
		t.Fatal("test bus unavailable")
	}
	if wayland() {
		if interactive() || !activeSeat(true) {
			t.Fatal("wayland active seat validation failed")
		}
		if _, err := openDriver(); err == nil {
			t.Fatal("X11 controls cannot run on Wayland")
		}
		t.Log("Synthetic Wayland seat ready")
		time.Sleep(3 * time.Minute)
		return
	}
	if !interactive() {
		t.Fatal("synthetic seat failed policy checks")
	}
	for i := 0; i < 6; i++ {
		dev, err := openDriver()
		if err != nil {
			t.Fatal("synthetic seat failed X11 control checks", i, err)
		}
		dev.close()
	}
	t.Log("Synthetic seat ready")
	if os.Getenv("FOLDREACH_SEAT_PROBE_ONLY") == "1" {
		return
	}
	if os.Getenv("FOLDREACH_SOAK_TEST") == "1" {
		time.Sleep(95 * time.Minute)
		return
	}
	time.Sleep(3 * time.Minute)
}
