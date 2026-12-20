package main

import (
	"strings"
	"testing"
)

type fake struct {
	notes   []string
	allowed bool
}

func (f *fake) active() bool { return f.allowed }
func (f *fake) key(k binding, down bool) error {
	action := "up"
	if down {
		action = "down"
	}
	f.notes = append(f.notes, action+":"+string(rune(k.sym)))
	return nil
}
func (f *fake) move(x, y float64) error { f.notes = append(f.notes, "move"); return nil }
func (f *fake) button(right, down bool) error {
	if down {
		f.notes = append(f.notes, "press")
	} else {
		f.notes = append(f.notes, "release")
	}
	return nil
}
func (f *fake) scroll(n int) error  { f.notes = append(f.notes, "scroll"); return nil }
func (f *fake) text(s string) error { f.notes = append(f.notes, "text"); return nil }
func (f *fake) close()              {}

func TestValidation(t *testing.T) {
	for _, value := range []string{
		`{"key":{"_0":0,"_1":true}}`, `{"key":{"_0":128,"_1":true,"_2":0}}`,
		`{"key":{"_0":0,"_1":true,"_2":1}}`, `{"pointer":{"_0":"move","_1":-0.01,"_2":1}}`,
		`{"pointer":{"_0":"move","_1":null,"_2":1}}`, `{"pointer":{"_0":"other","_1":0,"_2":1}}`,
		`{"text":{"_0":""}}`, `{"text":{"_0":"` + strings.Repeat("🙂", 33) + `"}}`, `{"scroll":{"_0":1001}}`,
		`{"text":{"_0":"hi"},"scroll":{"_0":1}}`, `{"key":null}`,
	} {
		f := &fake{allowed: true}
		if newSession(f).apply([]byte(value)) == nil || len(f.notes) > 0 {
			t.Fatal("invalid operation accepted")
		}
	}
}
func TestCleanupAndLock(t *testing.T) {
	f := &fake{allowed: true}
	s := newSession(f)
	for _, value := range []string{
		`{"pointer":{"_0":"leftDown","_1":0,"_2":1}}`,
		`{"key":{"_0":0,"_1":true,"_2":262144}}`,
	} {
		if s.apply([]byte(value)) != nil {
			t.Fatal("unexpected rejection")
		}
	}
	if len(f.notes) != 5 || f.notes[0] != "move" || f.notes[1] != "press" || f.notes[3] != "down:a" {
		t.Fatal("wrong key sequence")
	}
	s.stop()
	s.stop()
	if len(f.notes) != 7 || f.notes[5] != "up:a" || f.notes[6] != "release" {
		t.Fatal("held input not released exactly once")
	}
	if s.apply([]byte(`{"scroll":{"_0":1}}`)) == nil {
		t.Fatal("stale input accepted")
	}
	f.allowed = false
	if newSession(f).apply([]byte(`{"text":{"_0":"x"}}`)) == nil || len(f.notes) != 7 {
		t.Fatal("locked input accepted")
	}
}

func TestMappings(t *testing.T) {
	if bindings[36].vk != 13 || bindings[36].sym != 0xff0d || bindings[123].vk != 0x25 || bindings[123].sym != 0xff51 {
		t.Fatal("missing physical keys")
	}
	if coordinate(1, 100, 1280) != 1379 || coordinate(0, -200, 100) != -200 || coordinate(.5, 0, 1920) != 960 {
		t.Fatal("display edge off by one")
	}
}
