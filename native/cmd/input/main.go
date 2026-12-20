// The helper has no listening socket, persistent settings or elevated privileges.
// Control requires an active control grant. The optional X11 activity observer
// has its own read-only path for an already active desktop.
package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"time"
)

type status struct {
	Unlocked   bool `json:"unlocked"`
	CanControl bool `json:"canControl"`
	Portal     bool `json:"portal,omitempty"`
}

func watch() {
	done := make(chan struct{})
	go func() { _, _ = io.Copy(io.Discard, os.Stdin); close(done) }()
	ticker := time.NewTicker(250 * time.Millisecond)
	defer ticker.Stop()
	var previous status
	out := json.NewEncoder(os.Stdout)
	for i := 0; ; i++ {
		now := probe()
		if now != previous || i%8 == 0 {
			if out.Encode(now) != nil {
				return
			}
			previous = now
		}
		select {
		case <-done:
			return
		case <-ticker.C:
		}
	}
}

func control() {
	dev, err := openDriver()
	if err != nil {
		return
	}
	s := newSession(dev)
	defer s.stop()
	if !dev.active() {
		return
	}
	frames := make(chan []byte)
	go func() {
		defer close(frames)
		scanner := bufio.NewScanner(os.Stdin)
		scanner.Buffer(make([]byte, 1026), 1026)
		for scanner.Scan() {
			frames <- append([]byte(nil), scanner.Bytes()...)
		}
	}()
	fmt.Println("ready")
	ticker := time.NewTicker(250 * time.Millisecond)
	defer ticker.Stop()
	last := time.Now()
	for {
		select {
		case data, ok := <-frames:
			if !ok {
				return
			}
			if string(data) == "ping" {
				last = time.Now()
				continue
			}
			if time.Since(last) > 4*time.Second || s.apply(data) != nil {
				return
			}
		case <-ticker.C:
			if time.Since(last) > 4*time.Second || !dev.active() {
				return
			}
		}
	}
}
func main() {
	if len(os.Args) == 3 && os.Args[1] == "control" {
		target, err := parseBounds(os.Args[2])
		if err != nil {
			return
		}
		selected = &target
	} else if len(os.Args) != 2 {
		return
	}
	switch os.Args[1] {
	case "watch":
		watch()
	case "control":
		control()
	case "activity":
		observeChanges()
	}
}
