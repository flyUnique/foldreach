package main

import (
	"bufio"
	"fmt"
	"os"
	"testing"
	"time"

	"github.com/jezek/xgb"
	x "github.com/jezek/xgb/xproto"
)

// Draw a synthetic table on a dedicated Xvfb display. The generator is a sibling
// of the app, so its CPU time is excluded from both desktop process trees.
func TestSyntheticScene(t *testing.T) {
	if os.Getenv("FOLDREACH_RESOURCE_TEST") != "1" || os.Getenv("DISPLAY") != ":94" || os.Geteuid() == 0 {
		t.Skip("requires the desktop resource fixture")
	}
	if _, err := os.Stat("/.dockerenv"); err != nil {
		t.Fatal("expected isolated container")
	}
	check := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	c, err := xgb.NewConn()
	check(err)
	defer c.Close()
	screen := x.Setup(c).DefaultScreen(c)
	w, h := screen.WidthInPixels, screen.HeightInPixels
	if w != 2560 || h != 1440 {
		t.Fatal("unexpected test display")
	}
	win, err := x.NewWindowId(c)
	check(err)
	check(x.CreateWindowChecked(c, screen.RootDepth, win, screen.Root, 0, 0, w, h, 0, x.WindowClassInputOutput, screen.RootVisual, x.CwOverrideRedirect, []uint32{1}).Check())
	buf, err := x.NewPixmapId(c)
	check(err)
	check(x.CreatePixmapChecked(c, screen.RootDepth, buf, x.Drawable(win), w, h*2).Check())
	gc, err := x.NewGcontextId(c)
	check(err)
	check(x.CreateGCChecked(c, gc, x.Drawable(buf), x.GcForeground|x.GcBackground|x.GcGraphicsExposures, []uint32{0x182337, 0xf8fafb, 0}).Check())
	color := func(rgb uint32) { x.ChangeGC(c, gc, x.GcForeground, []uint32{rgb}) }
	rect := func(left, top int, width, height uint16, rgb uint32) {
		color(rgb)
		x.PolyFillRectangle(c, x.Drawable(buf), gc, []x.Rectangle{{X: int16(left), Y: int16(top), Width: width, Height: height}})
	}
	rect(0, 0, w, h*2, 0xf8fafb)
	palette := []uint32{0x2b8193, 0x316dad, 0xb48539, 0x607391}
	for y := 0; y < int(h)*2; y += 30 {
		rect(0, y, w, 1, 0xd0d6df)
		for j := 0; j < int(w)/270; j++ {
			px := 14 + j*270
			rect(px, y+10, 9, 9, palette[(y/30+3*j+7)%4])
			text := fmt.Sprintf("Test record %06d   %d.%02d", y*11+j*37, (y*17+j*97)%310, (y+j*73)%100)
			color(0x182337)
			x.ImageText8(c, byte(len(text)), x.Drawable(buf), gc, int16(px+20), int16(y+19), text)
		}
	}
	commands := make(chan string)
	go func() {
		defer close(commands)
		input := bufio.NewScanner(os.Stdin)
		for input.Scan() {
			commands <- input.Text()
		}
	}()
	timer := time.NewTicker(time.Second / 30)
	defer timer.Stop()
	check(x.MapWindowChecked(c, win).Check())
	var top, speed int16
	var mode string
	var frame int
	var page, marked x.Pixmap
	benchmark := os.Getenv("FOLDREACH_VIDEO_TEST") != ""
	layoutCount := 8
	if os.Getenv("FOLDREACH_REPEAT_PAGES") == "1" {
		layoutCount = 24
	}
	draw := func() {
		x.CopyArea(c, x.Drawable(buf), x.Drawable(win), gc, 0, top, 0, 0, w, h)
	}
	// Alternate two very different layouts, independent of the scrolling table's wraparound.
	// The moving bar keeps the active desktop out of the idle capture path between changes.
	if benchmark {
		marked, err = x.NewPixmapId(c)
		check(err)
		check(x.CreatePixmapChecked(c, screen.RootDepth, marked, x.Drawable(win), w, h).Check())
		page, err = x.NewPixmapId(c)
		check(err)
		check(x.CreatePixmapChecked(c, screen.RootDepth, page, x.Drawable(win), w, h).Check())
		block := func(left, top int, width, height uint16, rgb uint32) {
			color(rgb)
			x.PolyFillRectangle(c, x.Drawable(page), gc, []x.Rectangle{{X: int16(left), Y: int16(top), Width: width, Height: height}})
		}
		block(0, 0, w, h, 0x14233c)
		block(0, 0, 340, h, 0x0b1929)
		for row := 0; row < 16; row++ {
			block(48, 80+row*74, uint16(136+row%5*20), 14, 0xa9c1d3)
		}
		for i := 0; i < 6; i++ {
			left, top := 408+i%3*716, 60+i/3*650
			block(left, top, 656, 600, 0xe9eff4)
			for j := 0; j < 30; j++ {
				size := 60 + (j*53+i*89)%428
				block(left+24+j*20, top+554-size, 14, uint16(size), palette[i%len(palette)])
			}
		}
	}
	compose := func(n int) {
		base := buf
		if n%2 == 1 {
			base = page
		}
		x.CopyArea(c, x.Drawable(base), x.Drawable(marked), gc, 0, 0, 0, 0, w, h)
		code := (n & 15) | ((^n & 15) << 4)
		for bit := 0; bit < 8; bit++ {
			color(uint32((code>>bit)&1) * 0xffffff)
			x.PolyFillRectangle(c, x.Drawable(marked), gc, []x.Rectangle{{X: int16(bit * 40), Width: 40, Height: 40}})
		}
	}
	clickPages := os.Getenv("FOLDREACH_FROM_CLICK") == "1"
	idlePage := 0
	draw()
	c.Sync()
	fmt.Println("ready")
	for {
		select {
		case action, ok := <-commands:
			if !ok {
				return
			}
			if benchmark && mode == "still" && ((clickPages && action == "await-click") || (!clickPages && action == "advance")) {
				if clickPages {
					// Subscribe only on this private synthetic window, never the root.
					check(x.ChangeWindowAttributesChecked(c, win, x.CwEventMask, []uint32{x.EventMaskButtonPress}).Check())
					fmt.Println("armed")
					end := time.Now().Add(4 * time.Second)
					for {
						event, failure := c.PollForEvent()
						if failure != nil || time.Now().After(end) {
							t.Fatal("missing synthetic window event")
						}
						if press, ok := event.(x.ButtonPressEvent); ok && press.Event == win {
							break
						}
						time.Sleep(time.Millisecond)
					}
					check(x.ChangeWindowAttributesChecked(c, win, x.CwEventMask, []uint32{0}).Check())
				}
				// A single copy changes both the full layout and its marker.
				idlePage++
				compose(idlePage)
				start := time.Now().UnixMilli()
				x.CopyArea(c, x.Drawable(marked), x.Drawable(win), gc, 0, 0, 0, 0, w, h)
				c.Sync()
				fmt.Println("layout", start)
				continue
			}
			if benchmark {
				top, frame = 0, 0
				draw()
			}
			mode = action
			switch action {
			case "still":
				speed = 0
			case "scroll":
				speed = 4
			case "fast":
				speed = 24
			case "cursor", "pages":
				if !benchmark {
					t.Fatal("benchmark only")
				}
				speed = 0
			default:
				t.Fatal("unknown scene")
			}
			fmt.Println(action)
		case <-timer.C:
			frame++
			if mode == "pages" {
				if frame == 1 || frame%60 == 0 {
					// Compose the page and its 4-bit ID plus complement off-screen,
					// then publish both in one copy. Only this test draws the tag.
					compose(frame / 60)
				}
				// Only report measured changes, leaving a two-second tail.
				start := time.Now().UnixMilli()
				x.CopyArea(c, x.Drawable(marked), x.Drawable(win), gc, 0, 0, 0, 0, w, h)
				if frame%60 == 0 && frame <= 60*layoutCount {
					fmt.Println("layout", start)
				}
				color(0xf28e35)
				x.PolyFillRectangle(c, x.Drawable(win), gc, []x.Rectangle{{X: int16(frame * 22 % int(w-160)), Y: int16(h - 30), Width: 160, Height: 20}})
			} else if mode == "cursor" {
				position := (frame * 12) % int(w-80)
				x.CopyArea(c, x.Drawable(buf), x.Drawable(win), gc, 0, 197, 0, 197, w, 40)
				color(0x136add)
				x.PolyFillRectangle(c, x.Drawable(win), gc, []x.Rectangle{{X: int16(position), Y: 205, Width: 22, Height: 22}})
			} else if speed > 0 {
				top = (top + speed) % int16(h)
				draw()
			}
		}
	}
}
