package main

import (
	"fmt"
	"io"
	"os"
	"time"

	"github.com/jezek/xgb"
	"github.com/jezek/xgb/damage"
	"github.com/jezek/xgb/randr"
	"github.com/jezek/xgb/xproto"
)

// The shell starts this read-only observer only for an active, single-monitor
// X11 capture. Never send pixels, window details or pointer positions to it.
func observeChanges() {
	if !interactive() {
		return
	}
	c, err := xgb.NewConn()
	if err != nil {
		return
	}
	defer c.Close()
	if damage.Init(c) != nil || randr.Init(c) != nil {
		return
	}
	root := xproto.Setup(c).DefaultScreen(c).Root
	monitors, err := randr.GetMonitors(c, root, true).Reply()
	if err != nil || len(monitors.Monitors) != 1 {
		return
	}
	if _, err = damage.QueryVersion(c, 1, 1).Reply(); err != nil {
		return
	}
	id, err := damage.NewDamageId(c)
	if err != nil || damage.CreateChecked(c, id, xproto.Drawable(root), damage.ReportLevelNonEmpty).Check() != nil {
		return
	}
	done := make(chan struct{})
	go func() {
		_, _ = io.Copy(io.Discard, os.Stdin)
		close(done)
	}()
	// Only one NonEmpty notification is outstanding until Subtract. Let
	// the first change wake a quiet track without polling X11 more often.
	changes := make(chan struct{}, 1)
	go func() {
		defer close(changes)
		for {
			event, failure := c.WaitForEvent()
			if failure != nil || event == nil {
				return
			}
			if _, ok := event.(damage.NotifyEvent); ok {
				select {
				case changes <- struct{}{}:
				default:
				}
			}
		}
	}()
	poll := time.NewTicker(60 * time.Millisecond)
	defer poll.Stop()
	sample := func(dirty bool) (int16, int16, bool) {
		if dirty {
			damage.Subtract(c, id, 0, 0)
		}
		// Hardware cursor movement doesn't always invalidate a screen region.
		pointer, err := xproto.QueryPointer(c, root).Reply()
		if err != nil || pointer == nil || !pointer.SameScreen {
			return 0, 0, false
		}
		return pointer.RootX, pointer.RootY, true
	}
	watchActivity(done, poll.C, changes, sample, func(quiet bool) bool {
		if !interactive() {
			return false
		}
		_, err := fmt.Fprintln(os.Stdout, quiet)
		return err == nil
	})
}
