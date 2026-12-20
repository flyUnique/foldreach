package main

import "testing"

func TestBindOnlyExactActiveMonitor(t *testing.T) {
	for _, raw := range []string{"1,0", "0,0,1280,0", "-70000,42,20,20", "1,1,65537,2", "0,0,800,600,1", "a,1,2,3"} {
		if _, e := parseBounds(raw); e == nil {
			t.Fatal("accepted invalid monitor")
		}
	}
	m, e := parseBounds("-1920,-180,1920,1080")
	if e != nil || m != (bounds{-1920, -180, 1920, 1080}) {
		t.Fatal("monitor geometry lost")
	}
	virtual := bounds{-1920, -180, 4480, 1620}
	if !virtual.includes(m) || m.includes(virtual) || virtual.includes(bounds{-1921, 0, 50, 50}) {
		t.Fatal("incorrect containment")
	}
	x, y := m.absolute(0, 0, virtual)
	if x != 0 || y != 0 {
		t.Fatal("wrong virtual origin")
	}
	x, y = m.absolute(1, 1, virtual)
	if x < 28060 || x > 28090 || y < 43655 || y > 43700 {
		t.Fatal("wrong virtual end")
	}
	x, y = virtual.absolute(1, 1, virtual)
	if x != 65535 || y != 65535 {
		t.Fatal("wrong virtual edge")
	}
}
