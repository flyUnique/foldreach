package main

import (
	"math"
	"strconv"
	"strings"
)

// The shell can select a whole existing physical monitor. It cannot extend the desktop.
type bounds struct{ x, y, w, h int }

var selected *bounds

func parseBounds(raw string) (bounds, error) {
	parts := strings.Split(raw, ",")
	if len(parts) != 4 {
		return bounds{}, denied
	}
	var values [4]int
	for i, field := range parts {
		n, err := strconv.Atoi(field)
		if err != nil || strconv.Itoa(n) != field || n < -65535 || n > 65535 || (i > 1 && (n < 1 || n > 32768)) {
			return bounds{}, denied
		}
		values[i] = n
	}
	return bounds{values[0], values[1], values[2], values[3]}, nil
}
func (d bounds) includes(m bounds) bool {
	return m.w > 0 && m.h > 0 && m.x >= d.x && m.y >= d.y && m.x+m.w <= d.x+d.w && m.y+m.h <= d.y+d.h
}
func (d bounds) absolute(x, y float64, virtual bounds) (int32, int32) {
	axis := func(value, origin, extent int) int32 {
		return int32(math.Round(float64(value-origin) * 65535 / float64(max(1, extent-1))))
	}
	return axis(coordinate(x, d.x, d.w), virtual.x, virtual.w), axis(coordinate(y, d.y, d.h), virtual.y, virtual.h)
}
