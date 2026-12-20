package main

import (
	"testing"
	"time"
)

func TestWakeBeforeNextPointerPoll(t *testing.T) {
	ticks := make(chan time.Time)
	changes := make(chan struct{})
	writes := make(chan bool, 10)
	done := make(chan struct{})
	stopped := make(chan struct{})
	dirty := make(chan bool, 10)
	go func() {
		defer close(stopped)
		watchActivity(done, ticks, changes, func(yes bool) (int16, int16, bool) {
			dirty <- yes
			return 5, 0, true
		}, func(idle bool) bool { writes <- idle; return true })
	}()
	defer close(done)
	now := time.Now().Add(-1800 * time.Millisecond)
	read := func(q <-chan bool, want bool) {
		t.Helper()
		select {
		case got := <-q:
			if got != want {
				t.Fatalf("got %v, want %v", got, want)
			}
		case <-time.After(500 * time.Millisecond):
			t.Fatalf("observer did not report %v before next tick", want)
		}
	}
	ticks <- now
	read(writes, false)
	read(dirty, false)
	ticks <- now.Add(1800 * time.Millisecond)
	read(writes, true)
	read(dirty, false)
	changes <- struct{}{}
	read(writes, false)
	for i := 0; i < 3; i++ {
		changes <- struct{}{}
	}
	ticks <- now.Add(2 * time.Second)
	read(dirty, true)
	ticks <- now.Add(2400 * time.Millisecond)
	read(dirty, false)
	ticks <- now.Add(4 * time.Second)
	read(writes, true)
	ticks <- now.Add(6 * time.Second)
	read(writes, true)
	close(changes)
	select {
	case <-stopped:
	case <-time.After(time.Second):
		t.Fatal("observer did not stop")
	}
	if len(writes) != 0 {
		t.Fatal("extra writes")
	}
}

func TestNoActivityAfterStop(t *testing.T) {
	for _, cause := range []string{"seat", "write", "stop", "lost"} {
		t.Run(cause, func(t *testing.T) {
			ticks := make(chan time.Time, 2)
			ticks <- time.Now()
			ticks <- time.Now().Add(3 * time.Second)
			close(ticks)
			done := make(chan struct{})
			if cause == "stop" {
				close(done)
			}
			changes := make(chan struct{})
			calls := 0
			watchActivity(done, ticks, changes, func(bool) (int16, int16, bool) {
				if cause == "lost" {
					select {
					case <-done:
					default:
						close(done)
					}
				}
				return 1, 0, cause != "seat"
			}, func(bool) bool { calls++; return false })
			expected := 0
			if cause == "write" {
				expected = 1
			}
			if calls != expected {
				t.Fatalf("got %d reports, want %d", calls, expected)
			}
		})
	}
}
