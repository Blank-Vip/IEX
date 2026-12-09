//go:build cgo && ios

package main

/* #include <stdint.h> */
import "C"

import (
	"net/netip"
	"unsafe"
)

// These calls only receive already-converted IPv4/IPv6 socket addresses;
// no node identity or proxy credentials are made available to the guest.
//
//export ZeTSGuestEnabled
func ZeTSGuestEnabled() C.int {
	node.Lock()
	enabled := node.server != nil
	node.Unlock()
	if enabled {
		return 1
	}
	return 0
}

//export ZeTSGuestRoute
func ZeTSGuestRoute(fd, udp C.int, addr *C.uchar, size, port, source C.int) C.int {
	if size != 4 && size != 16 || port < 1 || port > 65535 || source < 1 || source > 65535 {
		return -1
	}
	ip, ok := netip.AddrFromSlice(unsafe.Slice((*byte)(unsafe.Pointer(addr)), int(size)))
	if !ok {
		return -1
	}
	local, err := guestEndpoint(guestRouteKey{int(fd), udp != 0, netip.AddrPortFrom(ip, uint16(port))}, int(source))
	if err != nil {
		return -1
	}
	return C.int(local.Port())
}

//export ZeTSGuestReverse
func ZeTSGuestReverse(fd, udp, version, port C.int, addr *C.uchar) C.int {
	if port < 1 || port > 65535 {
		return 0
	}
	loop := netip.MustParseAddr("127.0.0.1")
	if version == 6 {
		loop = netip.IPv6Loopback()
	}
	dst, ok := guestOriginal(int(fd), udp != 0, netip.AddrPortFrom(loop, uint16(port)))
	if !ok {
		return 0
	}
	raw := dst.Addr().AsSlice()
	copy(unsafe.Slice((*byte)(unsafe.Pointer(addr)), len(raw)), raw)
	return C.int(dst.Port())
}

//export ZeTSGuestClose
func ZeTSGuestClose(fd C.int) { closeGuestRoutes(int(fd)) }
