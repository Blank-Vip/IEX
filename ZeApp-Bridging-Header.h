//
//  ZeApp-Bridging-Header.h
//  ZeApp
//
//  Bridging header for importing C code into Swift
//

#ifndef ZeApp_Bridging_Header_h
#define ZeApp_Bridging_Header_h

// iSH umbrella header (includes all necessary headers)
#include "ish/ish.h"
// [T-ish-footprint-brake] ish_set_memory_status(): the host memory feed.
#include "ish/kernel/mm.h"
// [T-aojit-status] ish_aot_image_count()/path(): what is linked in.
#include "ish/asbestos/guest-arm64/aot.h"

// [T-aojit-runtime-switch] Declared here rather than by including jit.h: that
// header pulls in the whole translator (gen.h, fiber blocks), which Swift only
// needs to see as two functions.
#include <stdbool.h>
void ish_jit_set_enabled(bool on);
bool ish_jit_is_enabled(void);
#include <stddef.h>
size_t jit_describe(char *buf, size_t size);

// Embedded Tailscale tsnet c-archive. The archive is built by
// scripts/prepare-ze-native-deps.sh for the iOS 16 deployment target.
char *ZeTailscaleHandle(const char *request);
void ZeTailscaleFree(char *response);


// Additional headers not in umbrella
#include "fs/devices.h"

// ISH Kernel Wrapper
#import "ISHKernel.h"

// ISH Shell Executor (pipe-based process execution)
#import "ISHShellExecutor.h"

// Native Offloads (native offload handlers for iSH commands)
#import "FFmpegOffload.h"
#import "NativeOffloadUtils.h"
#import "CalendarOffload.h"
#import "LocationOffload.h"
#import "WeatherOffload.h"
#import "VisionOffload.h"
#import "OpenOffload.h"
#import "ClipboardOffload.h"
#import "AlarmOffload.h"

// Auto Touch (debug-only simulated touch/scroll/input)
#import "AutoTouch.h"

// Hang Detector (main-thread hang detector with stack capture).
// Available in both Debug and Release; runtime-gated by HangDetector +start.
#import "HangDetector.h"

// Signal/exception handler — captures crash stacks to disk for next-launch report.
#import "CrashSignalHandler.h"

// Safe KVC wrapper — @try/@catch for private WebKit preference keys.
#import "SafeKVCSetTrue.h"

// NSFileHandle write wrapper that catches NSException (avoids process abort
// when the reader thread hits a closed pipe / invalid fd / full disk).
#import "FileHandleSafeWrite.h"
#import "ObjCExceptionCatcher.h"

// Reentrancy guard for -[NSTextContainer setSize:] to prevent TextKit1
// fillLayoutHole storms (0x8BADF00D scene-update watchdog).
#import "NSTextContainerSetSizeGuard.h"

// CppJieba Chinese word segmentation (ObjC++ wrapper)
#import "JiebaWrapper.h"

// Recorder for -[NSConcreteMutableAttributedString attribute:atIndex:
// effectiveRange:] — captures the last 10 queries into a tiny ring so
// the HangDetector dump can show what the typesetter was asking about
// at stall time.
#import "AttributeQueryRecorder.h"

#endif /* ZeApp_Bridging_Header_h */
