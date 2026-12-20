package main

import "time"

// watchActivity serializes X11 updates and coalesces active draws until the
// next pointer sample. A closed connection or rejected write ends observation.
func watchActivity(done <-chan struct{}, ticks <-chan time.Time, changes <-chan struct{},
	sample func(bool) (int16, int16, bool), send func(bool) bool) {
	lastChange := time.Now()
	var lastSent time.Time
	var idle, dirty bool
	var x, y int16
	for {
		select {
		case <-done:
			return
		case _, ok := <-changes:
			if !ok {
				return
			}
			dirty = true
			if !idle {
				continue
			}
			idle, lastSent = false, time.Now()
		case now, ok := <-ticks:
			if !ok {
				return
			}
			px, py, alive := sample(dirty)
			if !alive {
				return
			}
			if dirty || px != x || py != y {
				lastChange = now
				dirty = false
				x, y = px, py
			}
			quiet := now.Sub(lastChange) >= 1600*time.Millisecond
			if quiet == idle && now.Sub(lastSent) < 2*time.Second {
				continue
			}
			idle, lastSent = quiet, now
		}
		select {
		case <-done:
			return
		default:
		}
		if !send(idle) {
			return
		}
	}
}
