package main

// Foldreach uses the same physical key codes as the Apple controller. Map to Win32 VKs and X11 keysyms.
type binding struct {
	vk       uint16
	sym      uint32
	extended bool
}

var bindings = func() [128]binding {
	var result [128]binding
	set := func(key int, vk uint16, sym uint32) { result[key] = binding{vk, sym, false} }
	for index, code := range []int{0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6} {
		set(code, uint16('A'+index), uint32('a'+index))
	}
	for index, code := range []int{29, 18, 19, 20, 21, 23, 22, 26, 28, 25} {
		set(code, uint16('0'+index), uint32('0'+index))
	}
	for index, code := range []int{122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111} {
		set(code, uint16(0x70+index), uint32(0xffbe+index))
	}
	for index, code := range []int{82, 83, 84, 85, 86, 87, 88, 89, 91, 92} {
		set(code, uint16(0x60+index), uint32(0xffb0+index))
	}
	set(24, 0xbb, '=')
	set(27, 0xbd, '-')
	set(30, 0xdd, ']')
	set(33, 0xdb, '[')
	set(36, 0x0d, 0xff0d)
	set(39, 0xde, '\'')
	set(41, 0xba, ';')
	set(42, 0xdc, '\\')
	set(43, 0xbc, ',')
	set(44, 0xbf, '/')
	set(47, 0xbe, '.')
	set(48, 0x09, 0xff09)
	set(49, 0x20, 0x20)
	set(50, 0xc0, 0x60)
	set(51, 0x08, 0xff08)
	set(53, 0x1b, 0xff1b)
	set(54, 0x5c, 0xffec)
	set(55, 0x5b, 0xffeb)
	set(56, 0xa0, 0xffe1)
	set(57, 0x14, 0xffe5)
	set(58, 0xa4, 0xffe9)
	set(59, 0xa2, 0xffe3)
	set(60, 0xa1, 0xffe2)
	set(61, 0xa5, 0xffea)
	set(62, 0xa3, 0xffe4)
	set(65, 0x6e, 0xffae)
	set(67, 0x6a, 0xffaa)
	set(69, 0x6b, 0xffab)
	set(71, 0x90, 0xff7f)
	set(75, 0x6f, 0xffaf)
	set(76, 0x0d, 0xff8d)
	set(78, 0x6d, 0xffad)
	set(114, 0x2d, 0xff63)
	set(115, 0x24, 0xff50)
	set(116, 0x21, 0xff55)
	set(117, 0x2e, 0xffff)
	set(119, 0x23, 0xff57)
	set(121, 0x22, 0xff56)
	set(123, 0x25, 0xff51)
	set(124, 0x27, 0xff53)
	set(125, 0x28, 0xff54)
	set(126, 0x26, 0xff52)
	for _, code := range []int{54, 55, 61, 62, 71, 75, 76, 114, 115, 116, 117, 119, 121, 123, 124, 125, 126} {
		result[code].extended = true
	}
	return result
}()

var modifiers = []struct{ mask, left, right int }{
	{0x20000, 56, 60}, {0x40000, 59, 62}, {0x80000, 58, 61}, {0x100000, 55, 54},
}
