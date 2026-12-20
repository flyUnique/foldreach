package main

import (
	"encoding/json"
	"errors"
	"math"
	"unicode/utf16"
	"unicode/utf8"
)

var denied = errors.New("operation unavailable")

type driver interface {
	active() bool
	key(binding, bool) error
	move(float64, float64) error
	button(right, down bool) error
	scroll(int) error
	text(string) error
	close()
}

type session struct {
	device  driver
	held    [128]bool
	buttons [2]bool
	stopped bool
}

func newSession(device driver) *session { return &session{device: device} }
func coordinate(unit float64, origin, extent int) int {
	return origin + int(math.Round(unit*float64(extent-1)))
}

type fields map[string]json.RawMessage

func (f fields) decode(name string, into any) bool {
	raw := f[name]
	return len(raw) > 0 && string(raw) != "null" && json.Unmarshal(raw, into) == nil
}

// Revalidate at the OS boundary. Only bounded, typed input commands fit this protocol.
func (s *session) apply(frame []byte) error {
	var command map[string]fields
	if s.stopped || len(frame) > 1024 || !utf8.Valid(frame) || json.Unmarshal(frame, &command) != nil || len(command) != 1 || !s.device.active() {
		return denied
	}
	for name, data := range command {
		switch name {
		case "key":
			var code, flags int
			var down bool
			if len(data) != 3 || !data.decode("_0", &code) || !data.decode("_1", &down) || !data.decode("_2", &flags) ||
				code < 0 || code >= 128 || flags&^0x1e0000 != 0 {
				return denied
			}
			if bindings[code].vk == 0 {
				return nil
			}
			return s.sendKey(code, down, flags)
		case "pointer":
			var action string
			var x, y float64
			if len(data) != 3 || !data.decode("_0", &action) || !data.decode("_1", &x) || !data.decode("_2", &y) ||
				x < 0 || y < 0 || x > 1 || y > 1 {
				return denied
			}
			switch action {
			case "move", "drag":
				return s.device.move(x, y)
			case "leftDown", "leftUp", "rightDown", "rightUp":
				index := 0
				if action == "rightDown" || action == "rightUp" {
					index = 1
				}
				down := action == "leftDown" || action == "rightDown"
				if err := s.device.move(x, y); err != nil {
					return err
				}
				if down == s.buttons[index] {
					return nil
				}
				if err := s.device.button(index == 1, down); err != nil {
					return err
				}
				s.buttons[index] = down
				return nil
			}
		case "text":
			var value string
			if len(data) != 1 || !data.decode("_0", &value) || value == "" || len(utf16.Encode([]rune(value))) > 64 {
				return denied
			}
			return s.device.text(value)
		case "scroll":
			var amount int
			if len(data) != 1 || !data.decode("_0", &amount) || amount < -1000 || amount > 1000 {
				return denied
			}
			if amount == 0 {
				return nil
			}
			return s.device.scroll(amount)
		}
	}
	return denied
}

func (s *session) sendKey(code int, down bool, flags int) error {
	if !down && !s.held[code] {
		return nil
	}
	// Apple may supply modifiers only on a key-down. Browser clients send explicit presses as well.
	var transient []int
	for _, m := range modifiers {
		if down && flags&m.mask != 0 && code != m.left && code != m.right && !s.held[m.left] && !s.held[m.right] {
			if err := s.device.key(bindings[m.left], true); err != nil {
				return err
			}
			s.held[m.left] = true
			transient = append(transient, m.left)
		}
	}
	if err := s.device.key(bindings[code], down); err != nil {
		return err
	}
	s.held[code] = down
	for i := len(transient) - 1; i >= 0; i-- {
		if err := s.device.key(bindings[transient[i]], false); err != nil {
			return err
		}
		s.held[transient[i]] = false
	}
	return nil
}
func (s *session) stop() {
	if s.stopped {
		return
	}
	s.stopped = true
	defer s.device.close()
	if !s.device.active() {
		return
	}
	for code, held := range s.held {
		if held {
			_ = s.device.key(bindings[code], false)
		}
	}
	for index, held := range s.buttons {
		if held {
			_ = s.device.button(index == 1, false)
		}
	}
}
