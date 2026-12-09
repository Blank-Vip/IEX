//go:build cgo

package main

/*
#include <stdlib.h>
*/
import "C"

import "unsafe"

//export ZeTailscaleHandle
func ZeTailscaleHandle(raw *C.char) *C.char {
	return C.CString(handle(C.GoString(raw)))
}

//export ZeTailscaleFree
func ZeTailscaleFree(value *C.char) {
	C.free(unsafe.Pointer(value))
}
