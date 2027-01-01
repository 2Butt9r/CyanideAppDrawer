//
//  appdrawer.m
//  Cyanide
//
//  App Drawer: Android-style app drawer replacing pull-down Spotlight.
//
//  Spec (Butter, 2026-12-31): 5 columns matching the home screen,
//  default sort by last-used time (most recent first), pinned apps
//  fixed at the front regardless of sort, long-press to pin/unpin.
//  Search (stage 5) and drag-reorder (stage 6) have JS interfaces
//  (adSetSearchQuery / adMovePinned) but no UI yet.
//
//  Architecture (FastLockX Lite pattern, experimental/fastlockx_lite.m):
//  Cyanide does not inject code into SpringBoard, so at Run time this
//  file, via RemoteCall:
//    1. enumerates installed apps (LSApplicationWorkspace, filtered the
//       stagestrip way) and the switcher recency order
//       (SBMainSwitcherControllerCoordinator.recentAppLayouts),
//    2. builds the drawer UI natively in SpringBoard (scroll view +
//       5-column tile grid; tap = invocation actions that record the
//       launch and openApplicationWithBundleID:, long-press = pin
//       command),
//    3. dlopens JavaScriptCore in SpringBoard, creates a JSContext,
//       exports the drawer objects via JSExport, evaluates
//       appdrawer.js (embedded below), and ticks it with an NSTimer
//       invocation. The context, timer and drawer view are kept alive
//       with associated objects on SBHomeScreenViewController, so
//       Cyanide may close afterwards; respring restores stock.
//
//  The resident script owns ordering/pin/last-used state. There is no
//  SBApplication lastLaunchDate-style API in upstream or the public
//  SpringBoard headers, so last-used = switcher-recency seed plus our
//  own foreground/launch record, persisted as JSON in SpringBoard's
//  NSUserDefaults (cyanideAppDrawerStateV1). See appdrawer.js.
//
//  NOT YET DEVICE-VERIFIED (stage 2-4 on-device checks still pending):
//  spotlight presented-state signal, JSExport CGRect/CGSize conversion
//  in this runtime-built protocol, drawer surviving Spotlight's own
//  layout, openApplicationWithBundleID: from an invocation action.
//

#import "appdrawer.h"
#import "remote_objc.h"
#import "../TaskRop/RemoteCall.h"
#import "../LogTextView.h"
#import <dlfcn.h>
#import <math.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

#define AD_MAX_APPS 320
#define AD_MAX_RECENTS 64
#define AD_COLS 5
#define AD_ICON_SIDE 48.0   // home-screen icon ~60pt at Butter's 80% scale
#define AD_TILE_H 88.0
#define AD_HEADER_H 56.0
#define AD_CMD_LAUNCH 1
#define AD_CMD_PIN 2
#define AD_CMD_CLOSE 3
#define AD_STATE_KEY "cyanideAppDrawerStateV1"
#define AD_DEBUG_KEY "cyanideAppDrawerDebugV1"

static const char *kADJSContextKey = "cyanideAppDrawerJSContext";
static const char *kADTickInvKey = "cyanideAppDrawerTickInv";
static const char *kADTimerKey = "cyanideAppDrawerTimer";
static const char *kADDrawerKey = "cyanideAppDrawerView";
static const char *kADTilesKey = "cyanideAppDrawerTiles";
static const char *kADMarkersKey = "cyanideAppDrawerMarkers";
static const char *kADActionTargetsKey = "cyanideAppDrawerActionTargets";
static const char *kADDimmingKey = "cyanideAppDrawerDimmingWindow";
static const char *kADWindowKey = "cyanideAppDrawerWindow";
static const char *kADSwitcherWinKey = "cyanideAppDrawerSwitcherWin";
static const char *kADHomeWinKey = "cyanideAppDrawerHomeWin";
static const char *kADCCWinKey = "cyanideAppDrawerCCWin";
static const char *kADCoverWinKey = "cyanideAppDrawerCoverWin";
static const char *kADSwitcherStateKey = "cyanideAppDrawerSwitcherState";
static const char *kADSpotViewKey = "cyanideAppDrawerSpotView";
static const char *kADSpotHostKey = "cyanideAppDrawerSpotHost";
// v6: drawer's own UIWindow level. 1900 is the axonlite standalone
// overlay level (taps verified there), below alert level (2000) and
// far above the dimming window (-1) / home window Spotlight covers.
#define AD_WINDOW_LEVEL 1900.0

static bool gADApplied = false;
static uint64_t gADHostObject = 0;

typedef struct {
    double x, y, width, height;
} ADRect;

typedef struct {
    char bid[160];
    char name[128];
    int recentRank;   // -1 = not in switcher recents
} ADApp;

// ---------------------------------------------------------------------------
// Small RemoteCall helpers (mirroring fastlockx_lite / stagestrip)
// ---------------------------------------------------------------------------

static uint64_t ad_assoc_object(uint64_t owner, const char *keyName)
{
    if (!r_is_objc_ptr(owner) || !keyName) return 0;
    uint64_t key = r_sel(keyName);
    if (!key) return 0;
    return r_dlsym_call(R_TIMEOUT, "objc_getAssociatedObject",
                        owner, key, 0, 0, 0, 0, 0, 0);
}

static bool ad_set_assoc_object(uint64_t owner, const char *keyName,
                                uint64_t object)
{
    if (!r_is_objc_ptr(owner) || !keyName) return false;
    uint64_t key = r_sel(keyName);
    if (!key) return false;
    r_dlsym_call(R_TIMEOUT, "objc_setAssociatedObject",
                 owner, key, object, 1 /* RETAIN_NONATOMIC */,
                 0, 0, 0, 0);
    return true;
}

// v3 install-cost cuts. The v2 device run (verbose log on) stretched
// install from 14.8 s to 150 s over ~105k remote calls and
// SpringBoard died before the tick timer was installed. v3 (verbose
// OFF, 12.3 s) died at the same stage, so verbose was an amplifier,
// not the root cause; the crash is in the v2/v3 init-tick detection
// path (see appdrawer.js v4 note). The install path should still make
// far fewer main-thread hops: every
// r_msg2_main is ~23 RemoteCall round trips. Classes/selectors/colors
// are cached, known selectors skip r_responds probes, and releases go
// direct (every object here responds to release).
static uint64_t ad_class_cached(const char *name)
{
    static struct { const char *name; uint64_t cls; } cache[24];
    static size_t count = 0;
    for (size_t i = 0; i < count; i++) {
        if (strcmp(cache[i].name, name) == 0) return cache[i].cls;
    }
    uint64_t cls = r_class(name);
    if (count < sizeof(cache) / sizeof(cache[0])) {
        cache[count].name = name;
        cache[count].cls = cls;
        count++;
    }
    return cls;
}

static void ad_release(uint64_t object)
{
    if (r_is_objc_ptr(object)) {
        r_msg2_main(object, "release", 0, 0, 0, 0);
    }
}

static bool ad_read_cstr(uint64_t addr, char *buf, size_t maxLen)
{
    if (!addr || !buf || maxLen == 0) return false;
    size_t i = 0;
    while (i + 8 <= maxLen) {
        uint64_t word = remote_read64(addr + i);
        memcpy(buf + i, &word, 8);
        for (size_t k = 0; k < 8; k++) {
            if (buf[i + k] == '\0') return true;
        }
        i += 8;
    }
    buf[maxLen - 1] = '\0';
    return true;
}

static bool ad_read_nsstring(uint64_t str, char *buf, size_t maxLen)
{
    if (!r_is_objc_ptr(str) || !buf || maxLen == 0) return false;
    buf[0] = '\0';
    // Fast path in remote_objc (1-2 round trips instead of a main hop
    // plus per-word remote reads).
    return r_read_nsstring(str, buf, maxLen);
}

static void ad_set_frame(uint64_t obj, ADRect rect)
{
    if (!r_is_objc_ptr(obj)) return;
    r_msg2_main_raw(obj, "setFrame:", &rect, sizeof(rect),
                    NULL, 0, NULL, 0, NULL, 0);
}

typedef struct {
    const void *data;
    size_t size;
} ADInvocationArg;
static uint64_t ad_invocation(uint64_t target, const char *selName,
                              const ADInvocationArg *args, size_t argCount);
static void ad_release(uint64_t object);

// v10: v9 device log showed drawer view frame=0,0 0x0 even though
// ad_build_ui set a full-screen frame through ad_set_frame, while
// the window (same call) read back 402x874 and its opaque black
// background became a black layer over apps. Re-send the frame
// through NSInvocation (struct argument copied by setArgument:)
// as a second, independent path for the few structural views.
static void ad_set_frame_strong(uint64_t obj, ADRect rect)
{
    ad_set_frame(obj, rect);
    if (!r_is_objc_ptr(obj)) return;
    ADInvocationArg arg = { &rect, sizeof(rect) };
    uint64_t inv = ad_invocation(obj, "setFrame:", &arg, 1);
    if (r_is_objc_ptr(inv)) {
        r_msg2_main(inv, "invoke", 0, 0, 0, 0);
        ad_release(inv);
    }
}

static void ad_send_double(uint64_t obj, const char *sel, double v)
{
    if (!r_is_objc_ptr(obj)) return;
    r_msg2_main_raw(obj, sel, &v, sizeof(v), NULL, 0, NULL, 0, NULL, 0);
}

static uint64_t ad_invocation(uint64_t target, const char *selName,
                              const ADInvocationArg *args, size_t argCount)
{
    if (!r_is_objc_ptr(target) || !selName) return 0;
    uint64_t sel = r_sel(selName);
    if (!sel) return 0;
    // Callers only pass selectors known to exist on their targets;
    // probing responds/numberOfArguments per tile cost ~2 main hops
    // x 5 invocations x ~148 tiles.
    uint64_t sig = r_msg2_main(target, "methodSignatureForSelector:",
                               sel, 0, 0, 0);
    if (!r_is_objc_ptr(sig)) return 0;
    uint64_t NSInvocation = ad_class_cached("NSInvocation");
    uint64_t inv = r_is_objc_ptr(NSInvocation)
        ? r_msg2_main(NSInvocation, "invocationWithMethodSignature:",
                      sig, 0, 0, 0)
        : 0;
    if (!r_is_objc_ptr(inv)) return 0;
    uint64_t retained = r_msg2_main(inv, "retain", 0, 0, 0, 0);
    if (r_is_objc_ptr(retained)) inv = retained;
    r_msg2_main(inv, "setTarget:", target, 0, 0, 0);
    r_msg2_main(inv, "setSelector:", sel, 0, 0, 0);
    // One leaked scratch buffer reused for every argument copy
    // (setArgument:atIndex: copies the bytes synchronously).
    static uint64_t scratch = 0;
    if (!scratch) {
        scratch = r_dlsym_call(R_TIMEOUT, "malloc", 64,
                               0, 0, 0, 0, 0, 0, 0);
    }
    if (!scratch) { ad_release(inv); return 0; }
    for (size_t i = 0; i < argCount; i++) {
        bool ok;
        if (args[i].size <= 8) {
            uint64_t value = 0;
            if (args[i].data && args[i].size) {
                memcpy(&value, args[i].data, args[i].size);
            }
            ok = remote_write64(scratch, value);
        } else {
            ok = args[i].data &&
                remote_write(scratch, args[i].data, args[i].size);
        }
        if (ok) {
            r_msg2_main(inv, "setArgument:atIndex:", scratch, i + 2, 0, 0);
        }
        if (!ok) { ad_release(inv); return 0; }
    }
    r_msg2_main(inv, "retainArguments", 0, 0, 0, 0);
    return inv;
}

static uint64_t ad_object_invocation(uint64_t target, const char *sel,
                                     uint64_t object)
{
    ADInvocationArg arg = { &object, sizeof(object) };
    return ad_invocation(target, sel, &arg, 1);
}

static uint64_t ad_int_invocation(uint64_t target, const char *sel,
                                  int64_t value)
{
    ADInvocationArg arg = { &value, sizeof(value) };
    return ad_invocation(target, sel, &arg, 1);
}

// Control/gesture targets are weak; keep invocations alive in a
// per-tile array the caller creates once and associates once (v2
// re-fetched/created it through associated objects on every add).
static uint64_t ad_invoke_sel(void)
{
    static uint64_t sel = 0;
    if (!sel) sel = r_sel("invoke");
    return sel;
}

static void ad_add_invocation_action(uint64_t control, uint64_t inv,
                                     uint64_t targets)
{
    if (!r_is_objc_ptr(control) || !r_is_objc_ptr(inv)) return;
    r_msg2_main(control, "addTarget:action:forControlEvents:",
                inv, ad_invoke_sel(),
                64 /* UIControlEventTouchUpInside */, 0);
    if (r_is_objc_ptr(targets)) {
        r_msg2_main(targets, "addObject:", inv, 0, 0, 0);
    }
    ad_release(inv);
}

static void ad_add_long_press_invocation(uint64_t view, uint64_t inv,
                                         uint64_t targets)
{
    if (!r_is_objc_ptr(view) || !r_is_objc_ptr(inv)) return;
    uint64_t cls = ad_class_cached("UILongPressGestureRecognizer");
    uint64_t alloc = r_is_objc_ptr(cls)
        ? r_msg2_main(cls, "alloc", 0, 0, 0, 0) : 0;
    uint64_t invokeSel = ad_invoke_sel();
    uint64_t gr = r_is_objc_ptr(alloc)
        ? r_msg2_main(alloc, "initWithTarget:action:", inv, invokeSel, 0, 0)
        : 0;
    if (!r_is_objc_ptr(gr)) { ad_release(inv); return; }
    ad_send_double(gr, "setMinimumPressDuration:", 0.45);
    r_msg2_main(gr, "setCancelsTouchesInView:", 0, 0, 0, 0);
    r_msg2_main(view, "addGestureRecognizer:", gr, 0, 0, 0);
    if (r_is_objc_ptr(targets)) {
        r_msg2_main(targets, "addObject:", inv, 0, 0, 0);
    }
    ad_release(inv);
    ad_release(gr);
}

// ---------------------------------------------------------------------------
// JSExport protocol construction (extended from fastlockx_lite: read/write
// properties and methods with arguments). JSExport converts BOOL, numbers,
// id, and the C structs CGPoint/CGSize/CGRect/NSRange.
// ---------------------------------------------------------------------------

typedef struct {
    const char *name;
    const char *typeEnc;
    const char *getterName;   // NULL = name
    const char *setterName;   // NULL = readonly
} ADJSPropSpec;

typedef struct {
    const char *selName;
    const char *typeEnc;      // full method type encoding
} ADJSMethodSpec;

static void ad_js_getter_sig(const char *typeEnc, char *buf, size_t len)
{
    snprintf(buf, len, "%s16@0:8", typeEnc);
}

static void ad_js_setter_sig(const char *typeEnc, char *buf, size_t len)
{
    // Argument offset 16; total size depends on the argument type.
    int total = 24;
    if (strstr(typeEnc, "CGRect")) total = 48;
    else if (strstr(typeEnc, "CGSize") || strstr(typeEnc, "CGPoint")) total = 40;
    snprintf(buf, len, "v%d@0:8%s16", total, typeEnc);
}

static bool ad_export_js_protocol(uint64_t jsExportProto,
                                  const char *protoName,
                                  uint64_t targetCls,
                                  const ADJSPropSpec *props, size_t propCount,
                                  const ADJSMethodSpec *methods,
                                  size_t methodCount)
{
    if (!jsExportProto || !protoName || !r_is_objc_ptr(targetCls)) return false;

    uint64_t namePtr = r_alloc_str(protoName);
    if (!namePtr) return false;
    uint64_t proto = r_dlsym_call(R_TIMEOUT, "objc_getProtocol",
                                  namePtr, 0, 0, 0, 0, 0, 0, 0);
    r_free(namePtr);
    if (proto) {
        r_dlsym_call(R_TIMEOUT, "class_addProtocol",
                     targetCls, proto, 0, 0, 0, 0, 0, 0);
        return true;
    }

    uint64_t nameAlloc = r_alloc_str(protoName);
    if (!nameAlloc) return false;
    proto = r_dlsym_call(R_TIMEOUT, "objc_allocateProtocol",
                         nameAlloc, 0, 0, 0, 0, 0, 0, 0);
    r_free(nameAlloc);
    if (!proto) return false;

    r_dlsym_call(R_TIMEOUT, "protocol_addProtocol",
                 proto, jsExportProto, 0, 0, 0, 0, 0, 0);
    uint64_t kT = r_alloc_str("T");
    uint64_t kN = r_alloc_str("N");
    uint64_t kR = r_alloc_str("R");
    uint64_t kG = r_alloc_str("G");
    uint64_t kS = r_alloc_str("S");
    uint64_t kEmpty = r_alloc_str("");
    uint64_t attrBuf = r_dlsym_call(R_TIMEOUT, "malloc", 5 * 16,
                                    0, 0, 0, 0, 0, 0, 0);

    // Type-encoding strings must outlive the protocol; leak them in
    // SpringBoard deliberately (fastlockx_lite does the same).
    uint64_t extPtrs[64];
    size_t extCount = 0;
    uint64_t firstSel = 0;

    if (kT && kN && kR && kG && kS && kEmpty && attrBuf && props) {
        for (size_t i = 0; i < propCount && extCount < 60; i++) {
            const char *gName = props[i].getterName ? props[i].getterName
                                                    : props[i].name;
            uint64_t gSel = r_sel(gName);
            if (!gSel) continue;
            uint64_t gMethod = r_dlsym_call(R_TIMEOUT, "class_getInstanceMethod",
                                            targetCls, gSel, 0, 0, 0, 0, 0, 0);
            if (!gMethod) continue;

            uint64_t pName = r_alloc_str(props[i].name);
            uint64_t tVal = r_alloc_str(props[i].typeEnc);
            uint64_t gVal = props[i].getterName
                ? r_alloc_str(props[i].getterName) : 0;
            uint64_t sVal = props[i].setterName
                ? r_alloc_str(props[i].setterName) : 0;
            if (pName && tVal) {
                uint64_t pairs[10];
                unsigned int ac = 0;
                pairs[ac * 2 + 0] = kT; pairs[ac * 2 + 1] = tVal; ac++;
                pairs[ac * 2 + 0] = kN; pairs[ac * 2 + 1] = kEmpty; ac++;
                if (!props[i].setterName) {
                    pairs[ac * 2 + 0] = kR; pairs[ac * 2 + 1] = kEmpty; ac++;
                }
                if (gVal) {
                    pairs[ac * 2 + 0] = kG; pairs[ac * 2 + 1] = gVal; ac++;
                }
                if (sVal) {
                    pairs[ac * 2 + 0] = kS; pairs[ac * 2 + 1] = sVal; ac++;
                }
                if (remote_write(attrBuf, pairs, (size_t)ac * 16)) {
                    r_dlsym_call(R_TIMEOUT, "protocol_addProperty",
                                 proto, pName, attrBuf, (uint64_t)ac, 1, 1,
                                 0, 0);
                }
            }
            if (sVal) r_free(sVal);
            if (gVal) r_free(gVal);
            if (tVal) r_free(tVal);
            if (pName) r_free(pName);

            char sigBuf[128];
            ad_js_getter_sig(props[i].typeEnc, sigBuf, sizeof(sigBuf));
            uint64_t gSig = r_alloc_str(sigBuf);
            if (gSig) {
                r_dlsym_call(R_TIMEOUT, "protocol_addMethodDescription",
                             proto, gSel, gSig, 1, 1, 0, 0, 0);
                extPtrs[extCount++] = gSig;
                if (!firstSel) firstSel = gSel;
            }
            if (props[i].setterName && extCount < 64) {
                uint64_t sSel = r_sel(props[i].setterName);
                ad_js_setter_sig(props[i].typeEnc, sigBuf, sizeof(sigBuf));
                uint64_t sSig = sSel ? r_alloc_str(sigBuf) : 0;
                if (sSel && sSig) {
                    r_dlsym_call(R_TIMEOUT, "protocol_addMethodDescription",
                                 proto, sSel, sSig, 1, 1, 0, 0, 0);
                    extPtrs[extCount++] = sSig;
                }
            }
        }
    }
    if (methods) {
        for (size_t i = 0; i < methodCount && extCount < 64; i++) {
            uint64_t mSel = r_sel(methods[i].selName);
            if (!mSel) continue;
            uint64_t mSig = r_alloc_str(methods[i].typeEnc);
            if (mSig) {
                r_dlsym_call(R_TIMEOUT, "protocol_addMethodDescription",
                             proto, mSel, mSig, 1, 1, 0, 0, 0);
                extPtrs[extCount++] = mSig;
                if (!firstSel) firstSel = mSel;
            }
        }
    }
    if (attrBuf) r_free(attrBuf);
    if (kEmpty) r_free(kEmpty);
    if (kS) r_free(kS);
    if (kG) r_free(kG);
    if (kR) r_free(kR);
    if (kN) r_free(kN);
    if (kT) r_free(kT);

    uint32_t protoSize = 0;
    if (extCount > 0 &&
        remote_read(proto + 0x40, &protoSize, sizeof(protoSize)) &&
        protoSize >= 0x50) {
        uint64_t extArr = r_dlsym_call(R_TIMEOUT, "calloc", extCount,
                                       sizeof(uint64_t), 0, 0, 0, 0, 0, 0);
        if (extArr && remote_write(extArr, extPtrs,
                                   extCount * sizeof(uint64_t))) {
            (void)remote_write(proto + 0x48, &extArr, sizeof(extArr));
        }
    }
    r_dlsym_call(R_TIMEOUT, "objc_registerProtocol",
                 proto, 0, 0, 0, 0, 0, 0, 0);
    if (firstSel) {
        uint64_t enc = r_dlsym_call(R_TIMEOUT,
                                    "_protocol_getMethodTypeEncoding",
                                    proto, firstSel, 1, 1, 0, 0, 0, 0);
        if (!enc) {
            printf("[AD] _protocol_getMethodTypeEncoding failed for %s\n",
                   protoName);
            return false;
        }
    }
    r_dlsym_call(R_TIMEOUT, "class_addProtocol",
                 targetCls, proto, 0, 0, 0, 0, 0, 0);
    return extCount > 0;
}

static void ad_js_set_global(uint64_t ctx, const char *key, uint64_t obj)
{
    if (!r_is_objc_ptr(ctx) || !key) return;
    uint64_t kStr = r_nsstr_retained(key);
    if (!r_is_objc_ptr(kStr)) return;
    r_msg2_main(ctx, "setObject:forKeyedSubscript:", obj, kStr, 0, 0);
    ad_release(kStr);
}

// ---------------------------------------------------------------------------
// App enumeration and recency (stagestrip recipes)
// ---------------------------------------------------------------------------

static bool ad_bid_is_user_app(const char *bid)
{
    if (!bid || !*bid) return false;
    // Cyanide itself stays in the drawer (unlike stagestrip, which must
    // not host its own scene).
    static const char *deny_exact[] = {
        "com.apple.springboard",
        "com.apple.PineBoard",
        "com.apple.InCallService",
        "com.apple.AccessibilityUIServer",
        "com.apple.CarPlayTemplateUIHost",
        "com.apple.CarPlayTemplateUIHost.legacy",
        "com.apple.siri.IntelligentLight",
        "com.apple.mobilesms.compose",
        "com.apple.Passcode",
        "com.apple.PineBoard.tvOSPushScreen",
        NULL,
    };
    for (int i = 0; deny_exact[i]; i++) {
        if (strcmp(bid, deny_exact[i]) == 0) return false;
    }
    static const char *deny_sub[] = {
        "WidgetRenderer", "PickerService", "ExtensionService",
        "ViewService", "UIService", "UIHost",
        ".XPCService", ".extension", ".Extension",
        NULL,
    };
    for (int i = 0; deny_sub[i]; i++) {
        if (strstr(bid, deny_sub[i])) return false;
    }
    return true;
}

static int ad_collect_recents(char out[][160], int maxOut)
{
    for (int i = 0; i < maxOut; i++) out[i][0] = '\0';
    uint64_t cls = r_class("SBMainSwitcherControllerCoordinator");
    uint64_t coord = r_is_objc_ptr(cls)
        ? r_msg2_main(cls, "sharedInstance", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(coord) || !r_responds(coord, "recentAppLayouts")) {
        return 0;
    }
    uint64_t layouts = r_msg2_main(coord, "recentAppLayouts", 0, 0, 0, 0);
    if (!r_is_objc_ptr(layouts)) return 0;
    uint64_t layoutCount = r_msg2_main(layouts, "count", 0, 0, 0, 0);
    if (layoutCount == 0 || layoutCount > 128) return 0;

    int written = 0;
    for (uint64_t i = 0; i < layoutCount && written < maxOut; i++) {
        uint64_t layout = r_msg2_main(layouts, "objectAtIndex:", i, 0, 0, 0);
        if (!r_is_objc_ptr(layout) || !r_responds(layout, "allItems")) {
            continue;
        }
        uint64_t items = r_msg2_main(layout, "allItems", 0, 0, 0, 0);
        if (!r_is_objc_ptr(items)) continue;
        uint64_t itemCount = r_msg2_main(items, "count", 0, 0, 0, 0);
        if (itemCount == 0 || itemCount > 32) continue;
        for (uint64_t j = 0; j < itemCount && written < maxOut; j++) {
            uint64_t item = r_msg2_main(items, "objectAtIndex:", j, 0, 0, 0);
            uint64_t bidObj = r_is_objc_ptr(item) &&
                r_responds(item, "bundleIdentifier")
                ? r_msg2_main(item, "bundleIdentifier", 0, 0, 0, 0) : 0;
            char bid[160] = {0};
            if (!ad_read_nsstring(bidObj, bid, sizeof(bid))) continue;
            if (!ad_bid_is_user_app(bid)) continue;
            bool dup = false;
            for (int k = 0; k < written; k++) {
                if (strcmp(out[k], bid) == 0) { dup = true; break; }
            }
            if (dup) continue;
            strncpy(out[written], bid, sizeof(out[written]) - 1);
            written++;
        }
    }
    return written;
}

static uint64_t ad_build_deny_app_tags(void)
{
    static const char *deny[] = {
        "hidden",
        "SBInternalAppTag",
        "system-app-with-no-launch-effect",
        "default-system-app-with-no-launch-effect",
        "no-home-screen",
        "no-home-screen-no-recents",
        NULL,
    };
    uint64_t NSMutableArray = r_class("NSMutableArray");
    if (!r_is_objc_ptr(NSMutableArray)) return 0;
    uint64_t arr = r_msg2_main(NSMutableArray, "array", 0, 0, 0, 0);
    if (!r_is_objc_ptr(arr)) return 0;
    r_msg2_main(arr, "retain", 0, 0, 0, 0);
    for (int i = 0; deny[i]; i++) {
        uint64_t s = r_nsstr_retained(deny[i]);
        if (!r_is_objc_ptr(s)) continue;
        r_msg2_main(arr, "addObject:", s, 0, 0, 0);
        ad_release(s);
    }
    return arr;
}

// Every home-screen-visible installed app via LSApplicationWorkspace.
// Deny appTags / launchProhibited / non-User-System types are dropped,
// which removes the system service angels from the 365-app raw list.
static int ad_collect_apps(ADApp *out, int maxOut)
{
    uint64_t LSCls = r_class("LSApplicationWorkspace");
    if (!r_is_objc_ptr(LSCls) || !r_responds(LSCls, "defaultWorkspace")) {
        printf("[AD] LSApplicationWorkspace unavailable\n");
        return 0;
    }
    uint64_t ws = r_msg2_main(LSCls, "defaultWorkspace", 0, 0, 0, 0);
    if (!r_is_objc_ptr(ws) || !r_responds(ws, "allApplications")) return 0;
    uint64_t apps = r_msg2_main(ws, "allApplications", 0, 0, 0, 0);
    if (!r_is_objc_ptr(apps)) return 0;
    uint64_t count = r_msg2_main(apps, "count", 0, 0, 0, 0);
    if (count == 0 || count > 2048) {
        printf("[AD] implausible installed-apps count=%llu\n", count);
        return 0;
    }

    uint64_t denyTags = ad_build_deny_app_tags();
    bool respType = false, respProhibited = false, respTags = false;
    bool respBid = false, respName = false, respShortName = false;
    uint64_t first = r_msg2_main(apps, "objectAtIndex:", 0, 0, 0, 0);
    if (r_is_objc_ptr(first)) {
        respType = r_responds(first, "applicationType");
        respProhibited = r_responds(first, "launchProhibited");
        respTags = r_responds(first, "appTags");
        respBid = r_responds(first, "bundleIdentifier");
        respName = r_responds(first, "localizedName");
        respShortName = r_responds(first, "localizedShortName");
    }

    // Snapshot the proxy pointers in 1-2 round trips instead of one
    // main-thread objectAtIndex: hop per proxy.
    static uint64_t proxies[2048];
    int proxyCount = r_array_items_of_class(apps, 0, proxies, 2048);
    int written = 0;
    for (int i = 0; i < proxyCount && written < maxOut; i++) {
        uint64_t proxy = proxies[i];
        if (!r_is_objc_ptr(proxy)) continue;
        if (respType) {
            char typeBuf[32] = {0};
            uint64_t typeObj = r_msg2_main(proxy, "applicationType",
                                           0, 0, 0, 0);
            ad_read_nsstring(typeObj, typeBuf, sizeof(typeBuf));
            if (typeBuf[0] && strcmp(typeBuf, "User") != 0 &&
                strcmp(typeBuf, "System") != 0) {
                continue;
            }
        }
        if (respProhibited &&
            r_msg2_main(proxy, "launchProhibited", 0, 0, 0, 0)) {
            continue;
        }
        if (r_is_objc_ptr(denyTags) && respTags) {
            uint64_t tags = r_msg2_main(proxy, "appTags", 0, 0, 0, 0);
            if (r_is_objc_ptr(tags)) {
                uint64_t hit = r_msg2_main(tags, "firstObjectCommonWithArray:",
                                           denyTags, 0, 0, 0);
                if (r_is_objc_ptr(hit)) continue;
            }
        }
        char bid[160] = {0};
        uint64_t bidObj = respBid
            ? r_msg2_main(proxy, "bundleIdentifier", 0, 0, 0, 0) : 0;
        if (!ad_read_nsstring(bidObj, bid, sizeof(bid))) continue;
        if (!ad_bid_is_user_app(bid)) continue;
        bool dup = false;
        for (int k = 0; k < written; k++) {
            if (strcmp(out[k].bid, bid) == 0) { dup = true; break; }
        }
        if (dup) continue;

        char name[128] = {0};
        uint64_t nameObj = respName
            ? r_msg2_main(proxy, "localizedName", 0, 0, 0, 0) : 0;
        if (!r_is_objc_ptr(nameObj) && respShortName) {
            nameObj = r_msg2_main(proxy, "localizedShortName", 0, 0, 0, 0);
        }
        ad_read_nsstring(nameObj, name, sizeof(name));
        if (!name[0]) {
            const char *dot = strrchr(bid, '.');
            strncpy(name, dot ? dot + 1 : bid, sizeof(name) - 1);
        }
        memset(&out[written], 0, sizeof(out[written]));
        strncpy(out[written].bid, bid, sizeof(out[written].bid) - 1);
        strncpy(out[written].name, name, sizeof(out[written].name) - 1);
        out[written].recentRank = -1;
        written++;
    }
    if (r_is_objc_ptr(denyTags)) ad_release(denyTags);
    printf("[AD] collected %d apps of %llu proxies\n", written, count);
    return written;
}

static uint64_t ad_fetch_icon_image(const char *bid, uint64_t uiImageCls,
                                    int *respPriv)
{
    if (!bid || !*bid || !r_is_objc_ptr(uiImageCls)) return 0;
    if (*respPriv < 0) {
        *respPriv = r_responds(
            uiImageCls,
            "_applicationIconImageForBundleIdentifier:format:scale:")
            ? 1 : 0;
    }
    if (*respPriv != 1) return 0;
    uint64_t bidStr = r_cfstr(bid);
    if (!bidStr) return 0;
    int64_t format = 2;   // SBIconImageFormatHomeScreen / 60pt
    double scale = 3.0;
    return r_msg2_main_raw(uiImageCls,
        "_applicationIconImageForBundleIdentifier:format:scale:",
        &bidStr, sizeof(bidStr),
        &format, sizeof(format),
        &scale, sizeof(scale),
        NULL, 0);
}

// ---------------------------------------------------------------------------
// View-controller discovery
// Probe results (2026-12-31, iPhone18,3 / iOS 27.0.1):
//   SBHomeScreenViewController > SBRootFolderController
//     > SBSpotlightPresentableViewController
//       > SBHomeScreenSpotlightViewController   (pull-down search)
//     > SBLibraryViewController                 (App Library)
// ---------------------------------------------------------------------------

static bool ad_class_name_is(uint64_t obj, const char *name)
{
    if (!r_is_objc_ptr(obj) || !name) return false;
    uint64_t cls = r_dlsym_call(R_TIMEOUT, "object_getClass",
                                obj, 0, 0, 0, 0, 0, 0, 0);
    if (!cls) return false;
    uint64_t namePtr = r_dlsym_call(R_TIMEOUT, "class_getName",
                                    cls, 0, 0, 0, 0, 0, 0, 0);
    if (!namePtr) return false;
    char buf[128] = {0};
    return ad_read_cstr(namePtr, buf, sizeof(buf)) &&
           strcmp(buf, name) == 0;
}

static bool ad_class_name(uint64_t obj, char *buf, size_t maxLen)
{
    if (!r_is_objc_ptr(obj) || !buf || maxLen == 0) return false;
    buf[0] = '\0';
    uint64_t cls = r_dlsym_call(R_TIMEOUT, "object_getClass",
                                obj, 0, 0, 0, 0, 0, 0, 0);
    if (!cls) return false;
    uint64_t namePtr = r_dlsym_call(R_TIMEOUT, "class_getName",
                                    cls, 0, 0, 0, 0, 0, 0, 0);
    if (!namePtr) return false;
    return ad_read_cstr(namePtr, buf, maxLen);
}

// v5 primary detection target: the HomeScreenDimming window
// (SBWindow, level -1). The QuickLoader probes (v0/v2/v4,
// 2026-12-31) watched its hidden flag flip with pull-down search,
// while the v4 resident heartbeat proved the spotlight content/host
// view alpha never moves on iOS 27 (tick=880, alpha stayed 0).
// Identify by description label first, then exact SBWindow class,
// then windowLevel == -1; log every window so a wrong pick is
// diagnosable from the next Run log. Returns 0 if not found; the
// script then falls back to the auxiliary signals.
static uint64_t ad_find_dimming_window(uint64_t uiApp)
{
    if (!r_is_objc_ptr(uiApp) || !r_responds(uiApp, "windows")) return 0;
    uint64_t windows = r_msg2_main(uiApp, "windows", 0, 0, 0, 0);
    if (!r_is_objc_ptr(windows)) return 0;
    uint64_t count = r_msg2_main(windows, "count", 0, 0, 0, 0);
    uint64_t best = 0;
    int bestScore = 0;
    for (uint64_t i = 0; i < count && i < 32; i++) {
        uint64_t win = r_msg2_main(windows, "objectAtIndex:", i, 0, 0, 0);
        if (!r_is_objc_ptr(win)) continue;
        char clsBuf[96] = {0};
        ad_class_name(win, clsBuf, sizeof(clsBuf));
        uint64_t hidden = r_responds(win, "isHidden")
            ? r_msg2_main(win, "isHidden", 0, 0, 0, 0) : 0;
        char descBuf[256] = {0};
        if (r_responds(win, "description")) {
            uint64_t desc = r_msg2_main(win, "description", 0, 0, 0, 0);
            ad_read_nsstring(desc, descBuf, sizeof(descBuf));
        }
        double level = 0;
        if (r_responds(win, "windowLevel")) {
            uint64_t bits = r_msg2_main(win, "windowLevel", 0, 0, 0, 0);
            memcpy(&level, &bits, sizeof(level));
        }
        double winAlpha = -1;
        if (r_responds(win, "alpha")) {
            uint64_t abits = r_msg2_main(win, "alpha", 0, 0, 0, 0);
            memcpy(&winAlpha, &abits, sizeof(winAlpha));
        }
        printf("[AD] window[%llu] class=%s hidden=%llu alpha=%.2f "
               "level=%.1f desc=%.120s\n",
               (unsigned long long)i, clsBuf[0] ? clsBuf : "?",
               (unsigned long long)(hidden & 1), winAlpha, level,
               descBuf);
        int score = 0;
        if (strstr(descBuf, "HomeScreenDimming")) score += 4;
        else if (strstr(descBuf, "Dimming")) score += 2;
        if (strcmp(clsBuf, "SBWindow") == 0) score += 2;
        if (level == -1.0) score += 1;
        if (score > bestScore) {
            bestScore = score;
            best = win;
        }
    }
    fflush(stdout);
    if (bestScore >= 2 && r_is_objc_ptr(best)) {
        printf("[AD] dimming window=%#llx score=%d\n",
               (unsigned long long)best, bestScore);
        log_user("[AD] App Drawer dimming-window signal found.\n");
        return best;
    }
    printf("[AD] dimming window not found (best score=%d); "
           "falling back to view signals\n", bestScore);
    log_user("[AD] App Drawer dimming window not found; "
             "using fallback detection.\n");
    return 0;
}

// v11 context windows: switcher / home / control center / cover
// sheet windows by exact class, for JS context gates. v10 drawer
// showed in the switcher and over apps because the frontmost
// gate never fired (front always "" in heartbeat).
static uint64_t ad_find_window_by_class(uint64_t uiApp,
                                        const char *className)
{
    if (!r_is_objc_ptr(uiApp) || !r_responds(uiApp, "windows")) return 0;
    uint64_t windows = r_msg2_main(uiApp, "windows", 0, 0, 0, 0);
    if (!r_is_objc_ptr(windows)) return 0;
    uint64_t count = r_msg2_main(windows, "count", 0, 0, 0, 0);
    for (uint64_t i = 0; i < count && i < 32; i++) {
        uint64_t win = r_msg2_main(windows, "objectAtIndex:", i, 0, 0, 0);
        if (r_is_objc_ptr(win) && ad_class_name_is(win, className)) {
            return win;
        }
    }
    return 0;
}

static void ad_window_baseline(uint64_t win, bool *hiddenOut,
                               double *alphaOut)
{
    *hiddenOut = true;
    *alphaOut = 0;
    if (!r_is_objc_ptr(win)) return;
    if (r_responds(win, "isHidden")) {
        *hiddenOut = (r_msg2_main(win, "isHidden", 0, 0, 0, 0) & 1) != 0;
    }
    if (r_responds(win, "alpha")) {
        uint64_t bits = r_msg2_main(win, "alpha", 0, 0, 0, 0);
        memcpy(alphaOut, &bits, sizeof(*alphaOut));
    }
}

// Switcher-state object: coordinator (sharedInstanceIfExists on
// iOS 27, per switcher_autoclose) or SBUIController. Candidate
// BOOL properties are probed in ad_install_exports; whichever
// exist are exported and logged.
static uint64_t ad_switcher_state_object(void)
{
    uint64_t cls = r_class("SBMainSwitcherControllerCoordinator");
    if (r_is_objc_ptr(cls)) {
        uint64_t inst = 0;
        if (r_responds(cls, "sharedInstanceIfExists")) {
            inst = r_msg2_main(cls, "sharedInstanceIfExists", 0, 0, 0, 0);
        }
        if (!r_is_objc_ptr(inst) && r_responds(cls, "sharedInstance")) {
            inst = r_msg2_main(cls, "sharedInstance", 0, 0, 0, 0);
        }
        if (r_is_objc_ptr(inst)) return inst;
    }
    cls = r_class("SBUIController");
    if (r_is_objc_ptr(cls) && r_responds(cls, "sharedInstance")) {
        uint64_t inst = r_msg2_main(cls, "sharedInstance", 0, 0, 0, 0);
        if (r_is_objc_ptr(inst)) return inst;
    }
    return 0;
}

// v6 display layer: the drawer's own UIWindow. v2-v5 hosted the
// drawer on the home screen view; v5 device evidence (2026-12-31
// 23:55) showed detection flipping (dimmingHidden:false,
// presented:true) while stock Spotlight still covered the screen --
// Spotlight presents in a different window above the home view.
// Creation follows nsbar/statbar: keyWindow's windowScene +
// initWithWindowScene:, then frame/level/hidden. v6 never made the
// window key and unhid only via JS property setters; on device
// (2027-01-01) it never presented. v7 adds a rootViewController,
// unhides via exported setHidden: methods, and makes the window
// key on the show transition; dismissing Spotlight (dimming signal
// flips back) hides the drawer again. Returns 0 on failure; caller
// falls back to home-view hosting.

static void ad_set_background_white_alpha(uint64_t view, double white,
                                          double alpha);

// v9 diagnostic: log a view's frame natively (struct return via
// RemoteCall, same path ad_screen_size uses for UIScreen bounds).
// JSExport struct returns stay banned (v4); this is native-only.
static void ad_log_frame(const char *label, uint64_t view)
{
    ADRect f = {0, 0, 0, 0};
    if (r_is_objc_ptr(view) &&
        r_msg2_main_struct_ret(view, "frame", &f, sizeof(f),
                               NULL, 0, NULL, 0, NULL, 0, NULL, 0)) {
        printf("[AD] %s frame=%.0f,%.0f %.0fx%.0f\n", label,
               f.x, f.y, f.width, f.height);
    } else {
        printf("[AD] %s frame unreadable\n", label);
    }
    fflush(stdout);
}

static uint64_t ad_make_drawer_window(uint64_t uiApp, uint64_t hostView,
                                      double screenW, double screenH)
{
    uint64_t scene = 0;
    uint64_t keyWin = (r_is_objc_ptr(uiApp) &&
                       r_responds(uiApp, "keyWindow"))
        ? r_msg2_main(uiApp, "keyWindow", 0, 0, 0, 0) : 0;
    if (r_is_objc_ptr(keyWin) && r_responds(keyWin, "windowScene")) {
        scene = r_msg2_main(keyWin, "windowScene", 0, 0, 0, 0);
    }
    if (!r_is_objc_ptr(scene) && r_is_objc_ptr(hostView) &&
        r_responds(hostView, "window")) {
        uint64_t hostWin = r_msg2_main(hostView, "window", 0, 0, 0, 0);
        if (r_is_objc_ptr(hostWin) && r_responds(hostWin, "windowScene")) {
            scene = r_msg2_main(hostWin, "windowScene", 0, 0, 0, 0);
        }
    }
    if (!r_is_objc_ptr(scene) && r_is_objc_ptr(uiApp) &&
        r_responds(uiApp, "windows")) {
        uint64_t windows = r_msg2_main(uiApp, "windows", 0, 0, 0, 0);
        uint64_t count = r_is_objc_ptr(windows)
            ? r_msg2_main(windows, "count", 0, 0, 0, 0) : 0;
        if (count > 0 && count < 64) {
            uint64_t first = r_msg2_main(windows, "objectAtIndex:",
                                         0, 0, 0, 0);
            if (r_is_objc_ptr(first) && r_responds(first, "windowScene")) {
                scene = r_msg2_main(first, "windowScene", 0, 0, 0, 0);
            }
        }
    }
    if (!r_is_objc_ptr(scene)) {
        printf("[AD] drawer window: no windowScene found\n");
        return 0;
    }
    uint64_t UIWindow = ad_class_cached("UIWindow");
    uint64_t alloc = r_is_objc_ptr(UIWindow)
        ? r_msg2_main(UIWindow, "alloc", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(alloc)) return 0;
    uint64_t win = r_msg2_main(alloc, "initWithWindowScene:",
                               scene, 0, 0, 0);
    if (!r_is_objc_ptr(win)) {
        printf("[AD] drawer window: initWithWindowScene failed\n");
        return 0;
    }
    ad_set_frame(win, (ADRect){0, 0, screenW, screenH});
    ad_send_double(win, "setWindowLevel:", AD_WINDOW_LEVEL);
    r_msg2_main(win, "setHidden:", 1, 0, 0, 0);
    // v9: NO rootViewController. v7/v8 hosted the drawer in a root
    // VC's view; on device the drawer rendered mostly offscreen
    // (Butter saw a sliver at the edge when rotating, 2027-01-01
    // 09:31) while its full-screen window blocked touches (control
    // center buttons dead). nsbar/statbar/nicebarlite add their
    // content directly to the window; do the same. Opaque dark
    // background + alpha 1 natively so a shown window is visible.
    // v10: transparent window. v9's opaque dark window became a
    // full-screen black layer when the drawer view was 0x0; the
    // drawer view itself carries the dark background now.
    ad_set_background_white_alpha(win, 0.0, 0.0);
    r_msg2_main(win, "setOpaque:", 0, 0, 0, 0);
    r_msg2_main(win, "setUserInteractionEnabled:", 0, 0, 0, 0);
    ad_send_double(win, "setAlpha:", 1.0);
    printf("[AD] drawer window=%#llx level=%.0f\n",
           (unsigned long long)win, AD_WINDOW_LEVEL);
    fflush(stdout);
    return win;
}

static uint64_t ad_home_screen_view_controller(void)
{
    uint64_t uiApp = r_msg2_main(r_class("UIApplication"),
                                 "sharedApplication", 0, 0, 0, 0);
    if (!r_is_objc_ptr(uiApp)) return 0;
    uint64_t windows = r_msg2_main(uiApp, "windows", 0, 0, 0, 0);
    if (!r_is_objc_ptr(windows)) return 0;
    uint64_t count = r_msg2_main(windows, "count", 0, 0, 0, 0);
    for (uint64_t i = 0; i < count && i < 32; i++) {
        uint64_t win = r_msg2_main(windows, "objectAtIndex:", i, 0, 0, 0);
        if (!r_is_objc_ptr(win)) continue;
        if (ad_class_name_is(win, "SBHomeScreenWindow")) {
            return r_msg2_main(win, "rootViewController", 0, 0, 0, 0);
        }
    }
    return 0;
}

static uint64_t ad_find_child_vc(uint64_t vc, const char *className, int depth)
{
    if (!r_is_objc_ptr(vc) || depth < 0) return 0;
    if (ad_class_name_is(vc, className)) return vc;
    if (!r_responds(vc, "childViewControllers")) return 0;
    uint64_t children = r_msg2_main(vc, "childViewControllers", 0, 0, 0, 0);
    if (!r_is_objc_ptr(children)) return 0;
    uint64_t count = r_msg2_main(children, "count", 0, 0, 0, 0);
    for (uint64_t i = 0; i < count && i < 32; i++) {
        uint64_t child = r_msg2_main(children, "objectAtIndex:", i, 0, 0, 0);
        uint64_t found = ad_find_child_vc(child, className, depth - 1);
        if (r_is_objc_ptr(found)) return found;
    }
    return 0;
}

static bool ad_screen_size(double *outW, double *outH)
{
    *outW = 393.0;
    *outH = 852.0;
    uint64_t cls = r_class("UIScreen");
    uint64_t screen = r_is_objc_ptr(cls)
        ? r_msg2_main(cls, "mainScreen", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(screen)) return false;
    ADRect bounds = {0, 0, 0, 0};
    if (!r_msg2_main_struct_ret(screen, "bounds", &bounds, sizeof(bounds),
                                NULL, 0, NULL, 0, NULL, 0, NULL, 0)) {
        return false;
    }
    if (bounds.width < 200.0 || bounds.height < 400.0) return false;
    *outW = bounds.width;
    *outH = bounds.height;
    return true;
}

// ---------------------------------------------------------------------------
// UI construction
// ---------------------------------------------------------------------------

static uint64_t ad_make_view(const char *className, ADRect frame)
{
    uint64_t cls = ad_class_cached(className);
    uint64_t alloc = r_is_objc_ptr(cls)
        ? r_msg2_main(cls, "alloc", 0, 0, 0, 0) : 0;
    uint64_t view = r_is_objc_ptr(alloc)
        ? r_msg2_main(alloc, "init", 0, 0, 0, 0) : 0;
    if (r_is_objc_ptr(view)) ad_set_frame(view, frame);
    return view;
}

static void ad_set_background_white_alpha(uint64_t view, double white,
                                          double alpha)
{
    uint64_t UIColor = ad_class_cached("UIColor");
    if (!r_is_objc_ptr(UIColor)) return;
    uint64_t color = r_msg2_main_raw(UIColor, "colorWithWhite:alpha:",
                                     &white, sizeof(white),
                                     &alpha, sizeof(alpha),
                                     NULL, 0, NULL, 0);
    if (r_is_objc_ptr(color)) {
        r_msg2_main(view, "setBackgroundColor:", color, 0, 0, 0);
    }
}

static uint64_t ad_white_color(void)
{
    static uint64_t white = 0;
    if (!white) {
        uint64_t UIColor = ad_class_cached("UIColor");
        white = r_is_objc_ptr(UIColor)
            ? r_msg2_main(UIColor, "whiteColor", 0, 0, 0, 0) : 0;
        if (r_is_objc_ptr(white)) {
            r_msg2_main(white, "retain", 0, 0, 0, 0);
        }
    }
    return white;
}

static uint64_t ad_font_cached(double size)
{
    static struct { double size; uint64_t font; } cache[4];
    static size_t count = 0;
    for (size_t i = 0; i < count; i++) {
        if (cache[i].size == size) return cache[i].font;
    }
    uint64_t UIFont = ad_class_cached("UIFont");
    uint64_t font = r_is_objc_ptr(UIFont)
        ? r_msg2_main_raw(UIFont, "systemFontOfSize:",
                          &size, sizeof(size), NULL, 0, NULL, 0, NULL, 0)
        : 0;
    if (r_is_objc_ptr(font)) r_msg2_main(font, "retain", 0, 0, 0, 0);
    if (count < sizeof(cache) / sizeof(cache[0])) {
        cache[count].size = size;
        cache[count].font = font;
        count++;
    }
    return font;
}

static void ad_configure_label(uint64_t label, const char *text,
                               double fontSize, bool centered)
{
    uint64_t str = r_nsstr_retained(text ? text : "");
    if (r_is_objc_ptr(str)) {
        r_msg2_main(label, "setText:", str, 0, 0, 0);
        ad_release(str);
    }
    uint64_t white = ad_white_color();
    if (r_is_objc_ptr(white)) {
        r_msg2_main(label, "setTextColor:", white, 0, 0, 0);
    }
    uint64_t font = ad_font_cached(fontSize);
    if (r_is_objc_ptr(font)) {
        r_msg2_main(label, "setFont:", font, 0, 0, 0);
    }
    r_msg2_main(label, "setTextAlignment:", centered ? 1 : 0, 0, 0, 0);
    // UILabel defaults: userInteractionEnabled NO, numberOfLines 1.
    r_msg2_main(label, "setAdjustsFontSizeToFitWidth:", 1, 0, 0, 0);
    ad_send_double(label, "setMinimumScaleFactor:", 0.6);
}

typedef struct {
    uint64_t drawer;
    uint64_t scroll;
    uint64_t tiles;     // NSMutableArray, index-aligned with apps
    uint64_t markers;   // NSMutableArray, index-aligned
    uint64_t cmdPanel;
    uint64_t pendingLabel;
} ADUI;

static bool ad_build_ui(const ADApp *apps, int appCount,
                        double screenW, double screenH,
                        uint64_t workspace, uint64_t drawerWindow,
                        uint64_t spotlightView,
                        uint64_t spotlightHostView, ADUI *out)
{
    memset(out, 0, sizeof(*out));
    double tileW = screenW / AD_COLS;

    uint64_t drawer = ad_make_view("UIView",
                                   (ADRect){0, 0, screenW, screenH});
    if (!r_is_objc_ptr(drawer)) return false;
    // v11: translucent frosted background like stock Spotlight
    // (Butter). Drawer itself clear; a UIVisualEffectView with
    // systemMaterialDark blur (style 22; dark=2 fallback) covers
    // the full frame as the first subview, so stock search
    // content underneath is frosted out, not readable through a
    // 94%-alpha tint (v10 screenshot showed Siri suggestions and
    // keyboard through it).
    ad_set_background_white_alpha(drawer, 0.0, 0.0);
    {
        uint64_t blurCls = ad_class_cached("UIBlurEffect");
        uint64_t effect = 0;
        if (r_is_objc_ptr(blurCls)) {
            effect = r_msg2_main(blurCls, "effectWithStyle:", 22, 0, 0, 0);
            if (!r_is_objc_ptr(effect)) {
                effect = r_msg2_main(blurCls, "effectWithStyle:", 2,
                                     0, 0, 0);
            }
        }
        uint64_t vevCls = ad_class_cached("UIVisualEffectView");
        uint64_t vevAlloc = r_is_objc_ptr(vevCls)
            ? r_msg2_main(vevCls, "alloc", 0, 0, 0, 0) : 0;
        uint64_t blurView = (r_is_objc_ptr(vevAlloc) &&
                             r_is_objc_ptr(effect))
            ? r_msg2_main(vevAlloc, "initWithEffect:", effect, 0, 0, 0)
            : 0;
        if (r_is_objc_ptr(blurView)) {
            ad_set_frame_strong(blurView,
                                (ADRect){0, 0, screenW, screenH});
            r_msg2_main(blurView, "setAutoresizingMask:", 0, 0, 0, 0);
            r_msg2_main(blurView, "setUserInteractionEnabled:", 0,
                        0, 0, 0);
            r_msg2_main(drawer, "addSubview:", blurView, 0, 0, 0);
            ad_release(blurView);
            printf("[AD] drawer blur background installed\n");
        } else {
            ad_set_background_white_alpha(drawer, 0.08, 0.97);
            printf("[AD] drawer blur unavailable; dark tint fallback\n");
        }
        fflush(stdout);
    }
    r_msg2_main(drawer, "setClipsToBounds:", 1, 0, 0, 0);
    // v9: fixed frame, no autoresizing -- flexible mask against a
    // resizing superview is what pushed the drawer offscreen in v8.
    r_msg2_main(drawer, "setAutoresizingMask:", 0, 0, 0, 0);
    ad_send_double(drawer, "setAlpha:", 1.0);
    r_msg2_main(drawer, "setHidden:", 1, 0, 0, 0);
    ad_set_frame_strong(drawer, (ADRect){0, 0, screenW, screenH});
    out->drawer = drawer;

    // Command channel for the resident script: pending bundle id in a
    // label's text, command code in a view's tag (stagestrip pattern).
    out->cmdPanel = ad_make_view("UIView", (ADRect){0, 0, 1, 1});
    out->pendingLabel = ad_make_view("UILabel", (ADRect){0, 0, 1, 1});
    if (r_is_objc_ptr(out->cmdPanel)) {
        r_msg2_main(out->cmdPanel, "setHidden:", 1, 0, 0, 0);
        r_msg2_main(drawer, "addSubview:", out->cmdPanel, 0, 0, 0);
    }
    if (r_is_objc_ptr(out->pendingLabel)) {
        r_msg2_main(out->pendingLabel, "setHidden:", 1, 0, 0, 0);
        r_msg2_main(drawer, "addSubview:", out->pendingLabel, 0, 0, 0);
    }

    // Header. Stage 5 replaces the hint with a search field.
    uint64_t title = ad_make_view("UILabel",
                                  (ADRect){16, 54, screenW - 96, 28});
    if (r_is_objc_ptr(title)) {
        ad_configure_label(title, "App \xE6\x8A\xBD\xE5\xB1\x9C", 20, false);
        r_msg2_main(drawer, "addSubview:", title, 0, 0, 0);
        ad_release(title);
    }
    uint64_t hint = ad_make_view("UILabel",
                                 (ADRect){16, 54 + 26, screenW - 96, 18});
    if (r_is_objc_ptr(hint)) {
        ad_configure_label(hint,
            "\xE9\x95\xB7\xE6\x8C\x89\xE9\x87\x98\xE9\x81\xB8 / "
            "\xE5\x8F\x96\xE6\xB6\x88\xE9\x87\x98\xE9\x81\xB8",
            12, false);
        r_msg2_main(drawer, "addSubview:", hint, 0, 0, 0);
        ad_release(hint);
    }
    uint64_t UIButton = ad_class_cached("UIButton");
    uint64_t closeBtn = r_is_objc_ptr(UIButton)
        ? r_msg2_main(UIButton, "buttonWithType:", 0, 0, 0, 0) : 0;
    if (r_is_objc_ptr(closeBtn)) {
        ad_set_frame(closeBtn, (ADRect){screenW - 56, 54, 44, 44});
        uint64_t xStr = r_nsstr_retained("\xE2\x9C\x95");
        if (r_is_objc_ptr(xStr)) {
            r_msg2_main(closeBtn, "setTitle:forState:", xStr, 0, 0, 0);
            ad_release(xStr);
        }
        uint64_t white = ad_white_color();
        if (r_is_objc_ptr(white)) {
            r_msg2_main(closeBtn, "setTitleColor:forState:", white, 0, 0, 0);
        }
        uint64_t closeTargets = r_msg2_main(
            ad_class_cached("NSMutableArray"), "array", 0, 0, 0, 0);
        ad_add_invocation_action(closeBtn,
            ad_int_invocation(out->cmdPanel, "setTag:", AD_CMD_CLOSE),
            closeTargets);
        ad_set_assoc_object(closeBtn, kADActionTargetsKey, closeTargets);
        r_msg2_main(drawer, "addSubview:", closeBtn, 0, 0, 0);
    }

    uint64_t scroll = ad_make_view("UIScrollView",
        (ADRect){0, 54 + AD_HEADER_H, screenW, screenH - 54 - AD_HEADER_H});
    if (!r_is_objc_ptr(scroll)) return false;
    r_msg2_main(scroll, "setShowsVerticalScrollIndicator:", 0, 0, 0, 0);
    r_msg2_main(scroll, "setAlwaysBounceVertical:", 1, 0, 0, 0);
    r_msg2_main(scroll, "setAutoresizingMask:", 0, 0, 0, 0);
    r_msg2_main(drawer, "addSubview:", scroll, 0, 0, 0);
    ad_set_frame_strong(scroll,
        (ADRect){0, 54 + AD_HEADER_H, screenW, screenH - 54 - AD_HEADER_H});
    out->scroll = scroll;

    uint64_t NSMutableArray = ad_class_cached("NSMutableArray");
    out->tiles = r_is_objc_ptr(NSMutableArray)
        ? r_msg2_main(NSMutableArray, "array", 0, 0, 0, 0) : 0;
    out->markers = r_is_objc_ptr(NSMutableArray)
        ? r_msg2_main(NSMutableArray, "array", 0, 0, 0, 0) : 0;
    if (r_is_objc_ptr(out->tiles)) {
        r_msg2_main(out->tiles, "retain", 0, 0, 0, 0);
    }
    if (r_is_objc_ptr(out->markers)) {
        r_msg2_main(out->markers, "retain", 0, 0, 0, 0);
    }

    uint64_t uiImageCls = ad_class_cached("UIImage");
    int respPriv = -1;
    for (int i = 0; i < appCount; i++) {
        // Initial frames are enumeration order; the resident script
        // re-layouts into pinned/last-used order at init and on show.
        double tx = (i % AD_COLS) * tileW;
        double ty = (i / AD_COLS) * AD_TILE_H;
        uint64_t tile = r_is_objc_ptr(UIButton)
            ? r_msg2_main(UIButton, "buttonWithType:", 0, 0, 0, 0) : 0;
        if (!r_is_objc_ptr(tile)) continue;
        ad_set_frame(tile, (ADRect){tx, ty, tileW, AD_TILE_H});

        uint64_t iconView = ad_make_view("UIImageView",
            (ADRect){(tileW - AD_ICON_SIDE) / 2.0, 8,
                     AD_ICON_SIDE, AD_ICON_SIDE});
        if (r_is_objc_ptr(iconView)) {
            uint64_t img = ad_fetch_icon_image(apps[i].bid, uiImageCls,
                                               &respPriv);
            if (r_is_objc_ptr(img)) {
                r_msg2_main(iconView, "setImage:", img, 0, 0, 0);
            } else {
                ad_set_background_white_alpha(iconView, 0.35, 1.0);
            }
            r_msg2_main(tile, "addSubview:", iconView, 0, 0, 0);
            ad_release(iconView);
        }

        uint64_t label = ad_make_view("UILabel",
            (ADRect){2, 8 + AD_ICON_SIDE + 2, tileW - 4, 16});
        if (r_is_objc_ptr(label)) {
            ad_configure_label(label, apps[i].name, 11, true);
            r_msg2_main(tile, "addSubview:", label, 0, 0, 0);
            ad_release(label);
        }

        uint64_t marker = ad_make_view("UILabel",
            (ADRect){tileW - 22, 2, 20, 16});
        if (r_is_objc_ptr(marker)) {
            ad_configure_label(marker, "\xF0\x9F\x93\x8C", 11, true);
            r_msg2_main(marker, "setHidden:", 1, 0, 0, 0);
            r_msg2_main(tile, "addSubview:", marker, 0, 0, 0);
        }

        uint64_t bidStr = r_nsstr_retained(apps[i].bid);
        if (r_is_objc_ptr(bidStr)) {
            uint64_t targets = r_is_objc_ptr(NSMutableArray)
                ? r_msg2_main(NSMutableArray, "array", 0, 0, 0, 0) : 0;
            // Tap (v11): record pending bid, post launch command,
            // then HIDE FIRST and launch delayed. v10 launched
            // synchronously while Spotlight was presented, the
            // drawer window was key and the keyboard was up;
            // Butter: tapping an app froze everything. Sequence:
            // hide drawer + window, interaction off, resign key,
            // end editing (drop keyboard), then
            // performSelector:openApplicationWithBundleID:
            // withObject:bid afterDelay:0.4 on the workspace.
            ad_add_invocation_action(tile,
                ad_object_invocation(out->pendingLabel, "setText:", bidStr),
                targets);
            ad_add_invocation_action(tile,
                ad_int_invocation(out->cmdPanel, "setTag:", AD_CMD_LAUNCH),
                targets);
            ad_add_invocation_action(tile,
                ad_int_invocation(drawer, "setHidden:", 1), targets);
            if (r_is_objc_ptr(drawerWindow)) {
                ad_add_invocation_action(tile,
                    ad_int_invocation(drawerWindow,
                                      "setUserInteractionEnabled:", 0),
                    targets);
                ad_add_invocation_action(tile,
                    ad_int_invocation(drawerWindow, "setHidden:", 1),
                    targets);
                ad_add_invocation_action(tile,
                    ad_invocation(drawerWindow, "resignKeyWindow",
                                  NULL, 0),
                    targets);
            }
            if (r_is_objc_ptr(spotlightHostView)) {
                ad_add_invocation_action(tile,
                    ad_int_invocation(spotlightHostView,
                                      "endEditing:", 1),
                    targets);
            }
            if (r_is_objc_ptr(spotlightView)) {
                ad_add_invocation_action(tile,
                    ad_int_invocation(spotlightView, "endEditing:", 1),
                    targets);
            }
            if (r_is_objc_ptr(workspace)) {
                uint64_t openSel = r_sel("openApplicationWithBundleID:");
                double delay = 0.4;
                ADInvocationArg launchArgs[3] = {
                    { &openSel, sizeof(openSel) },
                    { &bidStr, sizeof(bidStr) },
                    { &delay, sizeof(delay) },
                };
                ad_add_invocation_action(tile,
                    ad_invocation(workspace,
                        "performSelector:withObject:afterDelay:",
                        launchArgs, 3),
                    targets);
            }
            // Long-press: pin/unpin command (two recognizers, one per
            // invocation; the script debounces repeat firings).
            ad_add_long_press_invocation(tile,
                ad_object_invocation(out->pendingLabel, "setText:", bidStr),
                targets);
            ad_add_long_press_invocation(tile,
                ad_int_invocation(out->cmdPanel, "setTag:", AD_CMD_PIN),
                targets);
            ad_set_assoc_object(tile, kADActionTargetsKey, targets);
            ad_release(bidStr);
        }

        r_msg2_main(scroll, "addSubview:", tile, 0, 0, 0);
        if (r_is_objc_ptr(out->tiles)) {
            r_msg2_main(out->tiles, "addObject:", tile, 0, 0, 0);
        }
        if (r_is_objc_ptr(out->markers) && r_is_objc_ptr(marker)) {
            r_msg2_main(out->markers, "addObject:", marker, 0, 0, 0);
        }
        if (r_is_objc_ptr(marker)) ad_release(marker);
    }
    return true;
}

// ---------------------------------------------------------------------------
// JSON payloads for the resident script
// ---------------------------------------------------------------------------

static size_t ad_json_escape(const char *in, char *out, size_t outLen)
{
    size_t o = 0;
    for (size_t i = 0; in[i] && o + 7 < outLen; i++) {
        unsigned char c = (unsigned char)in[i];
        if (c == '"' || c == '\\') {
            out[o++] = '\\';
            out[o++] = (char)c;
        } else if (c < 0x20) {
            o += (size_t)snprintf(out + o, outLen - o, "\\u%04x", c);
        } else {
            out[o++] = (char)c;
        }
    }
    out[o] = '\0';
    return o;
}

static char *ad_build_data_json(const ADApp *apps, int appCount)
{
    size_t cap = (size_t)appCount * 512 + 64;
    char *buf = (char *)malloc(cap);
    if (!buf) return NULL;
    size_t o = 0;
    o += (size_t)snprintf(buf + o, cap - o, "{\"apps\":[");
    for (int i = 0; i < appCount; i++) {
        char bidEsc[512], nameEsc[512];
        ad_json_escape(apps[i].bid, bidEsc, sizeof(bidEsc));
        ad_json_escape(apps[i].name, nameEsc, sizeof(nameEsc));
        o += (size_t)snprintf(buf + o, cap - o,
            "%s{\"bid\":\"%s\",\"name\":\"%s\",\"recentRank\":%d}",
            i ? "," : "", bidEsc, nameEsc, apps[i].recentRank);
    }
    o += (size_t)snprintf(buf + o, cap - o, "]}");
    return buf;
}

// ---------------------------------------------------------------------------
// Resident script (embedded from appdrawer.js; regenerate with
// skeleton/embed_appdrawer_js.py — do not edit between the markers)
// ---------------------------------------------------------------------------

/*AD_JS_BEGIN*/
static const char *kAppDrawerJS =
    "// appdrawer.js — Cyanide App Drawer resident script.\n"
    "//\n"
    "// Runs inside SpringBoard in a JSContext installed by appdrawer.m at Run\n"
    "// time (FastLockX Lite pattern). Cyanide may close afterwards; this script\n"
    "// is ticked by an NSTimer invocation kept alive with associated objects\n"
    "// until respring. It is NOT a QuickLoader script: there is no r_class /\n"
    "// r_msg bridge here, only the objects appdrawer.m exports via JSExport:\n"
    "//\n"
    "//   adDrawer        UIView   drawer container (hidden toggled here)\n"
    "//   adDrawerWindow  UIWindow drawer's own window (level 1900); hidden\n"
    "//                            toggled with the drawer. May be undefined\n"
    "//                            if window creation failed at install, in\n"
    "//                            which case the drawer falls back to the\n"
    "//                            home view (v5 hosting, covered by\n"
    "//                            Spotlight -- see below).\n"
    "//   adScroll        UIScrollView\n"
    "//   adTiles         NSArray of tile UIControls, index-aligned with adData\n"
    "//   adMarkers       NSArray of pin-marker UIViews, index-aligned\n"
    "//   adSpotlightView UIView   SBHomeScreenSpotlightViewController's view\n"
    "//   adSpotlightHostView UIView SBSpotlightPresentableViewController's view\n"
    "//                            (may be undefined)\n"
    "//   adDimmingWindow UIWindow HomeScreenDimming window (level -1); its\n"
    "//                            hidden flag flips with pull-down search\n"
    "//                            (probe-verified 2026-12-31). May be\n"
    "//                            undefined if not found at install.\n"
    "// The drawer lives in its own UIWindow at level 1900 (v6 fix).\n"
    "// v2-v5 hosted it on SBHomeScreenViewController's view: v5 device\n"
    "// evidence (2026-12-31 23:55) showed detection finally flipping\n"
    "// (dimmingHidden:false, presented:true) while the screen still showed\n"
    "// stock Spotlight -- Spotlight presents in a different window above\n"
    "// the home view, so a shown drawer there stays covered. Level 1900\n"
    "// is the axonlite standalone-overlay level (taps verified there),\n"
    "// below alert level (2000). v6 toggled hidden via writable-property\n"
    "// setters only and never made the window key; on device\n"
    "// (2027-01-01 00:12) detection flipped and state claimed shown\n"
    "// while drawer/window stayed hidden and stock Spotlight showed.\n"
    "// v7 unhides via exported setHidden:/setAlpha: METHODS (the proven\n"
    "// JSExport path), makes the window key on the show transition, and\n"
    "// re-asserts the unhide every tick while presented. Dismissing\n"
    "// Spotlight (dimming signal flips back) hides us again.\n"
    "// v11 (Butter: replace the search UI itself, translucent frosted\n"
    "// background like stock): hosting inside the spotlight VC's view\n"
    "// was evaluated and rejected on device evidence -- v1 hosted\n"
    "// there and pull-down showed nothing; v4 heartbeat (tick=880)\n"
    "// proved content/host alpha stays 0 and out of window through\n"
    "// pull-down, i.e. the presented search UI does not live in that\n"
    "// view hierarchy on iOS 27. Closest equivalent: own window with\n"
    "// a UIVisualEffectView material-dark blur (native, appdrawer.m),\n"
    "// tick keeps the spotlight content/host views hidden while shown,\n"
    "// fade-in on show, and context gates (switcher / foreground app /\n"
    "// cover sheet / control center) hide the drawer. v10 front gate\n"
    "// never fired: heartbeat front was always \"\" because\n"
    "// bundleIdentifier was exported on SBApplication but JSExport\n"
    "// inheritance is not assumed and the frontmost object's concrete\n"
    "// class differs; v11 exports it on the concrete class too.\n"
    "//   adSpotlightVC   SBSpotlightPresentableViewController (candidate\n"
    "//                   presented-state properties, only existing ones exported)\n"
    "//   adHomeVC        SBHomeScreenViewController (presentedViewController)\n"
    "//   adDefaults      NSUserDefaults (SpringBoard's own domain)\n"
    "//   adApp           UIApplication (frontMostApp -> SBApplication)\n"
    "//   adCmd           UIView   command panel; .tag carries the command code\n"
    "//   adPending       UILabel  .text carries the pending bundle id\n"
    "//   adData          NSString JSON {apps:[{bid,name,recentRank}]}\n"
    "//   adLayout        NSString JSON {cols,tileW,tileH,headerH,width}\n"
    "//\n"
    "// Spec (Butter, 2026-12-31): 5 columns matching the home screen, default\n"
    "// sort by last-used time (most recent first), pinned apps fixed at the\n"
    "// front regardless of sort. Long-press a tile to pin/unpin.\n"
    "//\n"
    "// Last-used source: there is no SBApplication lastLaunchDate-style API in\n"
    "// the upstream code or public SpringBoard headers, so this combines\n"
    "//   1. a seed from SBMainSwitcherControllerCoordinator.recentAppLayouts\n"
    "//      (the app-switcher recency order, read natively at apply time and\n"
    "//      passed in as recentRank), and\n"
    "//   2. our own record: every foreground-app change observed by the tick\n"
    "//      (UIApplication._accessibilityFrontMostApplication) and every\n"
    "//      launch from the drawer stamps Date.now() for that bundle id.\n"
    "// State {pinned:[bid...], lastUsed:{bid:ms}} persists as a JSON string in\n"
    "// SpringBoard's NSUserDefaults under cyanideAppDrawerStateV1, so pins and\n"
    "// last-used times survive respring/reboot. Native apply reads the same\n"
    "// key to build the initial layout in the right order.\n"
    "//\n"
    "// Search (stage 5) and drag-reorder (stage 6) are not wired to UI yet;\n"
    "// adSetSearchQuery / adMovePinned below are the interfaces they will use.\n"
    "\n"
    "var AD_STATE_KEY = 'cyanideAppDrawerStateV1';\n"
    "var AD_DEBUG_KEY = 'cyanideAppDrawerDebugV1';\n"
    "var AD_CMD_NONE = 0;\n"
    "var AD_CMD_LAUNCH = 1;\n"
    "var AD_CMD_PIN = 2;\n"
    "var AD_CMD_CLOSE = 3;\n"
    "// Seed scores sit below any real timestamp so a recorded use always\n"
    "// outranks the switcher-recency seed.\n"
    "var AD_SEED_BASE = 1000000000000;\n"
    "\n"
    "var adApps = [];\n"
    "var adLayoutCfg = { cols: 5, tileW: 72, tileH: 88, headerH: 56, width: 360, height: 780 };\n"
    "var adState = { pinned: [], lastUsed: {} };\n"
    "var adQuery = '';\n"
    "var adWasPresented = false;\n"
    "// v10: only show after the presented signal has been seen OFF at\n"
    "// least once. v9 device evidence: dimming read presented:true at\n"
    "// install and in-app, so the drawer showed immediately and its\n"
    "// opaque window became a black layer over apps. A signal that\n"
    "// never flips off can no longer trap the user; pull-down must\n"
    "// produce a real off->on transition.\n"
    "var adSeenNotPresented = false;\n"
    "var adSuppressed = false;\n"
    "var adLastFrontBid = '';\n"
    "var adLastPinBid = '';\n"
    "var adLastPinMs = 0;\n"
    "var adDebugWritten = '';\n"
    "var adTickCount = 0;\n"
    "var adLastSignals = {};\n"
    "var adBaselineCfg = {};\n"
    "var adFadeAlpha = 1;\n"
    "\n"
    "function adParseJSON(text, fallback) {\n"
    "  try {\n"
    "    if (text === null || text === undefined) return fallback;\n"
    "    var s = String(text);\n"
    "    if (!s) return fallback;\n"
    "    return JSON.parse(s);\n"
    "  } catch (e) {\n"
    "    return fallback;\n"
    "  }\n"
    "}\n"
    "\n"
    "function adLoadState() {\n"
    "  var raw = null;\n"
    "  try { raw = adDefaults.objectForKey(AD_STATE_KEY); } catch (e) {}\n"
    "  var parsed = adParseJSON(raw, null);\n"
    "  if (parsed && typeof parsed === 'object') {\n"
    "    if (Array.isArray(parsed.pinned)) adState.pinned = parsed.pinned;\n"
    "    if (parsed.lastUsed && typeof parsed.lastUsed === 'object') {\n"
    "      adState.lastUsed = parsed.lastUsed;\n"
    "    }\n"
    "  }\n"
    "  // Drop pins for apps that no longer exist.\n"
    "  var known = {};\n"
    "  for (var i = 0; i < adApps.length; i++) known[adApps[i].bid] = true;\n"
    "  adState.pinned = adState.pinned.filter(function (bid) { return !!known[bid]; });\n"
    "}\n"
    "\n"
    "// synchronize is a cfprefsd round trip on SpringBoard's main thread;\n"
    "// only pin changes (rare, user-visible) pay for it. Last-used stamps\n"
    "// rely on NSUserDefaults' own periodic flush.\n"
    "function adSaveState(sync) {\n"
    "  try {\n"
    "    adDefaults.setObjectForKey(JSON.stringify(adState), AD_STATE_KEY);\n"
    "    if (sync) adDefaults.synchronize();\n"
    "  } catch (e) {}\n"
    "}\n"
    "\n"
    "function adEffectiveLastUsed(app) {\n"
    "  var recorded = adState.lastUsed[app.bid];\n"
    "  if (typeof recorded === 'number' && recorded > 0) return recorded;\n"
    "  if (typeof app.recentRank === 'number' && app.recentRank >= 0) {\n"
    "    return AD_SEED_BASE - app.recentRank * 1000;\n"
    "  }\n"
    "  return 0;\n"
    "}\n"
    "\n"
    "// Indices into adApps in display order: pinned first (in pin order),\n"
    "// then the rest by last-used descending, name as tie-break. A non-empty\n"
    "// search query filters by name/bundle id substring (stage 5 interface).\n"
    "function adDisplayOrder() {\n"
    "  var pinRank = {};\n"
    "  for (var p = 0; p < adState.pinned.length; p++) pinRank[adState.pinned[p]] = p;\n"
    "  var q = adQuery.toLowerCase();\n"
    "  var indices = [];\n"
    "  for (var i = 0; i < adApps.length; i++) {\n"
    "    if (q) {\n"
    "      var app = adApps[i];\n"
    "      if (app.name.toLowerCase().indexOf(q) < 0 &&\n"
    "          app.bid.toLowerCase().indexOf(q) < 0) continue;\n"
    "    }\n"
    "    indices.push(i);\n"
    "  }\n"
    "  indices.sort(function (a, b) {\n"
    "    var appA = adApps[a], appB = adApps[b];\n"
    "    var pinA = (appA.bid in pinRank) ? pinRank[appA.bid] : -1;\n"
    "    var pinB = (appB.bid in pinRank) ? pinRank[appB.bid] : -1;\n"
    "    if (pinA >= 0 || pinB >= 0) {\n"
    "      if (pinA < 0) return 1;\n"
    "      if (pinB < 0) return -1;\n"
    "      return pinA - pinB;\n"
    "    }\n"
    "    var usedA = adEffectiveLastUsed(appA);\n"
    "    var usedB = adEffectiveLastUsed(appB);\n"
    "    if (usedA !== usedB) return usedB - usedA;\n"
    "    return appA.name.localeCompare(appB.name);\n"
    "  });\n"
    "  return indices;\n"
    "}\n"
    "\n"
    "function adLayoutTiles() {\n"
    "  var order = adDisplayOrder();\n"
    "  var visible = {};\n"
    "  var cols = adLayoutCfg.cols;\n"
    "  for (var pos = 0; pos < order.length; pos++) {\n"
    "    var idx = order[pos];\n"
    "    visible[idx] = true;\n"
    "    var col = pos % cols;\n"
    "    var row = Math.floor(pos / cols);\n"
    "    try {\n"
    "      var tileFrame = {\n"
    "        x: col * adLayoutCfg.tileW,\n"
    "        y: row * adLayoutCfg.tileH,\n"
    "        width: adLayoutCfg.tileW,\n"
    "        height: adLayoutCfg.tileH\n"
    "      };\n"
    "      try { adTiles[idx].setFrame(tileFrame); }\n"
    "      catch (e) { adTiles[idx].frame = tileFrame; }\n"
    "      adSetHidden(adTiles[idx], false);\n"
    "      adSetHidden(adMarkers[idx],\n"
    "        adState.pinned.indexOf(adApps[idx].bid) < 0);\n"
    "    } catch (e) {}\n"
    "  }\n"
    "  for (var i = 0; i < adApps.length; i++) {\n"
    "    if (!visible[i]) {\n"
    "      adSetHidden(adTiles[i], true);\n"
    "    }\n"
    "  }\n"
    "  var rows = Math.ceil(order.length / cols);\n"
    "  try {\n"
    "    adScroll.contentSize = {\n"
    "      width: adLayoutCfg.width,\n"
    "      height: rows * adLayoutCfg.tileH + 24\n"
    "    };\n"
    "  } catch (e) {}\n"
    "}\n"
    "\n"
    "// Spotlight-presented detection (v2 hosting fix, v4 crash fix, v5\n"
    "// signal fix, v6 window fix): the drawer has its own window (v1 hosted it\n"
    "// inside the spotlight content view and pull-down showed nothing).\n"
    "// v4 device evidence (2026-12-31 23:12): tick alive (tick=880) but\n"
    "// content/host alpha stayed 0 and out of window through pull-down --\n"
    "// those views are simply the wrong detection target on iOS 27. The\n"
    "// primary signal is now the HomeScreenDimming window (level -1),\n"
    "// whose hidden flag the QuickLoader probes watched flip with\n"
    "// pull-down search (probe v0/v2/v4). Detection accepts any of:\n"
    "//   0. dimming window not hidden with alpha > 0.05 (primary),\n"
    "//   1. candidate presented-state properties on the presentable VC,\n"
    "//   2. homeVC.presentedViewController,\n"
    "//   3. effective visibility of the spotlight content/host view: walk\n"
    "//      the superview chain multiplying alpha; any hidden ancestor or\n"
    "//      no window means not visible.\n"
    "// v2/v3 also checked the view's bounds converted to window coordinates\n"
    "// (convertRectToView) and the app window count. On device (2026-12-31\n"
    "// 22:55, verbose log OFF) SpringBoard died during the init tick, after\n"
    "// evaluateScript succeeded and before the tick timer was installed;\n"
    "// the only new bridge surface exercised there was struct-returning\n"
    "// JSExport (bounds getter / convertRect:toView:), which v1 never used\n"
    "// (v1 only set struct properties). v4 removes every struct-returning\n"
    "// export and the windows signal, keeping only scalar/id properties of\n"
    "// the kinds v1 proved resident. Signals + a tick heartbeat are logged\n"
    "// to defaults (AD_DEBUG_KEY) so the next Cyanide Run can report\n"
    "// whether the tick is alive and which signal fired.\n"
    "function adEffectiveVisibility(view) {\n"
    "  var alpha = 1;\n"
    "  var node = view;\n"
    "  var depth = 0;\n"
    "  while (node && depth < 16) {\n"
    "    try {\n"
    "      if (node.hidden) return { visible: false, alpha: 0, inWindow: false };\n"
    "      var a = node.alpha;\n"
    "      if (typeof a === 'number') alpha *= a;\n"
    "    } catch (e) { break; }\n"
    "    var parent = null;\n"
    "    try { parent = node.superview; } catch (e) {}\n"
    "    if (!parent) break;\n"
    "    node = parent;\n"
    "    depth++;\n"
    "  }\n"
    "  var inWindow = false;\n"
    "  try { inWindow = !!view.window; } catch (e) {}\n"
    "  return { visible: inWindow && alpha > 0.05, alpha: alpha,\n"
    "           inWindow: inWindow };\n"
    "}\n"
    "\n"
    "function adSpotlightPresented() {\n"
    "  var signals = { tick: adTickCount };\n"
    "  var presented = false;\n"
    "  var candidates = ['isPresented', 'isSpotlightPresented',\n"
    "                    'spotlightPresented', 'isVisible'];\n"
    "  if (typeof adSpotlightVC !== 'undefined' && adSpotlightVC) {\n"
    "    for (var i = 0; i < candidates.length; i++) {\n"
    "      try {\n"
    "        var v = adSpotlightVC[candidates[i]];\n"
    "        if (typeof v !== 'undefined') {\n"
    "          signals[candidates[i]] = !!v;\n"
    "          if (v) presented = true;\n"
    "        }\n"
    "      } catch (e) {}\n"
    "    }\n"
    "  }\n"
    "  if (typeof adHomeVC !== 'undefined' && adHomeVC) {\n"
    "    try {\n"
    "      var pvc = adHomeVC.presentedViewController;\n"
    "      signals.presentedViewController = !!pvc;\n"
    "      if (pvc) presented = true;\n"
    "    } catch (e) {}\n"
    "  }\n"
    "  var views = [];\n"
    "  if (typeof adSpotlightView !== 'undefined' && adSpotlightView) {\n"
    "    views.push(['content', adSpotlightView]);\n"
    "  }\n"
    "  if (typeof adSpotlightHostView !== 'undefined' && adSpotlightHostView) {\n"
    "    views.push(['host', adSpotlightHostView]);\n"
    "  }\n"
    "  for (var j = 0; j < views.length; j++) {\n"
    "    var eff = adEffectiveVisibility(views[j][1]);\n"
    "    signals[views[j][0] + 'Alpha'] = Math.round(eff.alpha * 100) / 100;\n"
    "    signals[views[j][0] + 'InWindow'] = eff.inWindow;\n"
    "    if (eff.visible) presented = true;\n"
    "  }\n"
    "  if (typeof adDimmingWindow !== 'undefined' && adDimmingWindow) {\n"
    "    try {\n"
    "      var dimHidden = !!adDimmingWindow.hidden;\n"
    "      var dimAlpha = adDimmingWindow.alpha;\n"
    "      signals.dimmingHidden = dimHidden;\n"
    "      signals.dimmingAlpha = (typeof dimAlpha === 'number')\n"
    "        ? Math.round(dimAlpha * 100) / 100 : -1;\n"
    "      if (!dimHidden && typeof dimAlpha === 'number' &&\n"
    "          dimAlpha > 0.05) {\n"
    "        presented = true;\n"
    "      }\n"
    "    } catch (e) {\n"
    "      signals.dimmingError = true;\n"
    "    }\n"
    "  } else {\n"
    "    signals.dimmingHidden = null;\n"
    "  }\n"
    "  signals.front = adLastFrontBid;\n"
    "  signals.presented = presented;\n"
    "  // v6 display-layer diagnostics (scalar reads only): whether the\n"
    "  // drawer view and its window are actually unhidden. Read here, so\n"
    "  // they reflect the state left by the previous tick.\n"
    "  try { signals.drawerHidden = !!adDrawer.hidden; } catch (e) {\n"
    "    signals.drawerHidden = null;\n"
    "  }\n"
    "  if (typeof adDrawerWindow !== 'undefined' && adDrawerWindow) {\n"
    "    try { signals.windowHidden = !!adDrawerWindow.hidden; } catch (e) {\n"
    "      signals.windowHidden = null;\n"
    "    }\n"
    "  } else {\n"
    "    signals.windowHidden = null;\n"
    "  }\n"
    "  signals.drawerShown = signals.drawerHidden === false &&\n"
    "    signals.windowHidden === false;\n"
    "  // v9 diagnostics (scalar reads only, no frame/bounds struct):\n"
    "  // alpha of drawer/window and how many tiles are unhidden, so a\n"
    "  // shown-but-invisible drawer can be told apart from a frame\n"
    "  // problem (Butter saw only an edge sliver on rotate in v8).\n"
    "  try { signals.drawerAlpha = adDrawer.alpha; } catch (e) {\n"
    "    signals.drawerAlpha = null;\n"
    "  }\n"
    "  try {\n"
    "    signals.windowAlpha = (typeof adDrawerWindow !== 'undefined' &&\n"
    "      adDrawerWindow) ? adDrawerWindow.alpha : null;\n"
    "  } catch (e) { signals.windowAlpha = null; }\n"
    "  // v11 context signals (scalar reads only): windows whose state\n"
    "  // tells switcher / in-app / cover / control-center apart from\n"
    "  // home pull-down. Baselines captured natively at install (home\n"
    "  // screen, nothing presented) arrive as adBaseline JSON.\n"
    "  function winSig(name, obj) {\n"
    "    if (typeof obj === 'undefined' || !obj) {\n"
    "      signals[name + 'Hidden'] = null;\n"
    "      return;\n"
    "    }\n"
    "    try {\n"
    "      signals[name + 'Hidden'] = !!obj.hidden;\n"
    "      var wa = obj.alpha;\n"
    "      signals[name + 'Alpha'] = (typeof wa === 'number')\n"
    "        ? Math.round(wa * 100) / 100 : -1;\n"
    "    } catch (e) { signals[name + 'Hidden'] = null; }\n"
    "  }\n"
    "  winSig('switcherWin',\n"
    "    typeof adSwitcherWindow !== 'undefined' ? adSwitcherWindow : null);\n"
    "  winSig('homeWin',\n"
    "    typeof adHomeWindow !== 'undefined' ? adHomeWindow : null);\n"
    "  winSig('ccWin',\n"
    "    typeof adControlCenterWindow !== 'undefined'\n"
    "      ? adControlCenterWindow : null);\n"
    "  winSig('coverWin',\n"
    "    typeof adCoverSheetWindow !== 'undefined'\n"
    "      ? adCoverSheetWindow : null);\n"
    "  try {\n"
    "    signals.drawerKey = (typeof adDrawerWindow !== 'undefined' &&\n"
    "      adDrawerWindow) ? !!adDrawerWindow.isKeyWindow : null;\n"
    "  } catch (e) { signals.drawerKey = null; }\n"
    "  signals.switcherVisible = null;\n"
    "  if (typeof adSwitcherState !== 'undefined' && adSwitcherState) {\n"
    "    var swCands = ['isMainSwitcherVisible', 'mainSwitcherVisible',\n"
    "                   'isSwitcherVisible', 'isAppSwitcherShowing',\n"
    "                   'appSwitcherShowing', 'isVisible'];\n"
    "    for (var si = 0; si < swCands.length; si++) {\n"
    "      try {\n"
    "        var sv = adSwitcherState[swCands[si]];\n"
    "        if (typeof sv !== 'undefined') {\n"
    "          signals['switcher_' + swCands[si]] = !!sv;\n"
    "          if (sv) signals.switcherVisible = true;\n"
    "          else if (signals.switcherVisible === null) {\n"
    "            signals.switcherVisible = false;\n"
    "          }\n"
    "        }\n"
    "      } catch (e) {}\n"
    "    }\n"
    "  }\n"
    "  signals.tileCount = adApps.length;\n"
    "  var visTiles = 0;\n"
    "  for (var ti = 0; ti < adApps.length; ti++) {\n"
    "    try { if (!adTiles[ti].hidden) visTiles++; } catch (e) {}\n"
    "  }\n"
    "  signals.visibleTileCount = visTiles;\n"
    "  // v3 fix: v2 compared a JSON string that included the tick count,\n"
    "  // so it \"changed\" every tick and wrote + synchronize()d defaults\n"
    "  // 4x/second on SpringBoard's main thread. Compare without the tick,\n"
    "  // heartbeat every 40 ticks (~10 s), and never synchronize the debug\n"
    "  // key (the next Run reads it from the same process's defaults).\n"
    "  adLastSignals = signals;\n"
    "  var debugObj = {};\n"
    "  for (var dk in signals) {\n"
    "    if (dk !== 'tick') debugObj[dk] = signals[dk];\n"
    "  }\n"
    "  var debug = JSON.stringify(debugObj);\n"
    "  if (debug !== adDebugWritten || adTickCount % 40 === 0) {\n"
    "    adDebugWritten = debug;\n"
    "    try {\n"
    "      adDefaults.setObjectForKey(\n"
    "        JSON.stringify(signals), AD_DEBUG_KEY);\n"
    "    } catch (e) {}\n"
    "  }\n"
    "  return presented;\n"
    "}\n"
    "\n"
    "function adRecordUse(bid) {\n"
    "  if (!bid) return;\n"
    "  adState.lastUsed[bid] = Date.now();\n"
    "  adSaveState();\n"
    "}\n"
    "\n"
    "function adTogglePin(bid) {\n"
    "  var at = adState.pinned.indexOf(bid);\n"
    "  if (at >= 0) adState.pinned.splice(at, 1);\n"
    "  else adState.pinned.push(bid);\n"
    "  adSaveState(true);\n"
    "  adLayoutTiles();\n"
    "}\n"
    "\n"
    "// Stage 5 interface: search field will call this on every keystroke.\n"
    "function adSetSearchQuery(query) {\n"
    "  adQuery = query ? String(query) : '';\n"
    "  adLayoutTiles();\n"
    "}\n"
    "\n"
    "// Stage 6 interface: drag-reorder applies to the pinned section (the\n"
    "// unpinned section is always last-used order by spec).\n"
    "function adMovePinned(bid, toIndex) {\n"
    "  var from = adState.pinned.indexOf(bid);\n"
    "  if (from < 0) return;\n"
    "  adState.pinned.splice(from, 1);\n"
    "  if (toIndex < 0) toIndex = 0;\n"
    "  if (toIndex > adState.pinned.length) toIndex = adState.pinned.length;\n"
    "  adState.pinned.splice(toIndex, 0, bid);\n"
    "  adSaveState(true);\n"
    "  adLayoutTiles();\n"
    "}\n"
    "\n"
    "// v7: unhide via exported METHODS, not writable-property setters.\n"
    "// Device evidence (2027-01-01 00:12, v6): detection flipped\n"
    "// (dimmingHidden:false, presented:true, init tick state=shown) yet\n"
    "// the screen stayed stock Spotlight and heartbeat drawerHidden /\n"
    "// windowHidden stayed true. Readonly JSExport getters and\n"
    "// argument-taking JSExport methods are proven on device (heartbeat\n"
    "// signals round-trip through NSUserDefaults setObject:forKey:);\n"
    "// writable-property setters are our own extension over FastLockX\n"
    "// Lite (which exports only readonly properties + void methods) and\n"
    "// were never proven. nsbar/axonlite prove a standalone UIWindow\n"
    "// presents when setHidden: is sent natively, so send it as a method\n"
    "// call here too, with the property assignment as a fallback.\n"
    "function adSetHidden(obj, hidden) {\n"
    "  if (!obj) return;\n"
    "  try { obj.setHidden(hidden); } catch (e) {}\n"
    "  try { obj.hidden = hidden; } catch (e) {}\n"
    "}\n"
    "\n"
    "function adSetSpotlightContentHidden(hidden) {\n"
    "  // v11: while the drawer is shown, keep stock search content\n"
    "  // hidden so the two UIs never stack; restored when pull-down\n"
    "  // ends so stock search works again if the drawer is removed.\n"
    "  var views = [];\n"
    "  if (typeof adSpotlightView !== 'undefined' && adSpotlightView) {\n"
    "    views.push(adSpotlightView);\n"
    "  }\n"
    "  if (typeof adSpotlightHostView !== 'undefined' &&\n"
    "      adSpotlightHostView) {\n"
    "    views.push(adSpotlightHostView);\n"
    "  }\n"
    "  for (var i = 0; i < views.length; i++) {\n"
    "    adSetHidden(views[i], hidden);\n"
    "  }\n"
    "}\n"
    "\n"
    "function adHideDrawer() {\n"
    "  adSetHidden(adDrawer, true);\n"
    "  if (typeof adDrawerWindow !== 'undefined' && adDrawerWindow) {\n"
    "    // v9: a hidden-but-present level-1900 window must never eat\n"
    "    // touches (control center buttons were dead in v8).\n"
    "    try { adDrawerWindow.setUserInteractionEnabled(false); } catch (e) {}\n"
    "    adSetHidden(adDrawerWindow, true);\n"
    "  }\n"
    "}\n"
    "\n"
    "function adShowDrawer(makeKey) {\n"
    "  if (typeof adDrawerWindow !== 'undefined' && adDrawerWindow) {\n"
    "    adSetHidden(adDrawerWindow, false);\n"
    "    if (makeKey) {\n"
    "      // Belt and braces: a windowScene window that was created\n"
    "      // hidden may need to become key once to actually present.\n"
    "      // Only on the show transition / failed-unhide retry, never\n"
    "      // every tick, so we do not fight Spotlight's keyboard focus\n"
    "      // continuously. The drawer replaces Spotlight, so taking key\n"
    "      // (and dropping its keyboard) is the desired end state.\n"
    "      try { adDrawerWindow.makeKeyAndVisible(); } catch (e) {}\n"
    "      adSetHidden(adDrawerWindow, false);\n"
    "    }\n"
    "  }\n"
    "  adSetSpotlightContentHidden(true);\n"
    "  try { adDrawer.setAlpha(adFadeAlpha); } catch (e) {}\n"
    "  try { adDrawer.alpha = adFadeAlpha; } catch (e) {}\n"
    "  adSetHidden(adDrawer, false);\n"
    "  if (typeof adDrawerWindow !== 'undefined' && adDrawerWindow) {\n"
    "    try { adDrawerWindow.setAlpha(1); } catch (e) {}\n"
    "    try { adDrawerWindow.setUserInteractionEnabled(true); } catch (e) {}\n"
    "  }\n"
    "}\n"
    "\n"
    "function adDrawerIsHidden() {\n"
    "  try { if (adDrawer.hidden) return true; } catch (e) {}\n"
    "  if (typeof adDrawerWindow !== 'undefined' && adDrawerWindow) {\n"
    "    try { if (adDrawerWindow.hidden) return true; } catch (e) {}\n"
    "  }\n"
    "  return false;\n"
    "}\n"
    "\n"
    "function adHandleCommand() {\n"
    "  var cmd = AD_CMD_NONE;\n"
    "  try { cmd = adCmd.tag; } catch (e) {}\n"
    "  if (!cmd) return;\n"
    "  try { adCmd.tag = AD_CMD_NONE; } catch (e) {}\n"
    "  var bid = '';\n"
    "  try { bid = String(adPending.text || ''); } catch (e) {}\n"
    "  if (cmd === AD_CMD_LAUNCH) {\n"
    "    adRecordUse(bid);\n"
    "    // Stay hidden until Spotlight is dismissed and pulled down again;\n"
    "    // the app is coming to the foreground over us.\n"
    "    adSuppressed = true;\n"
    "    adHideDrawer();\n"
    "  } else if (cmd === AD_CMD_PIN) {\n"
    "    // Long-press recognizers fire repeatedly (began/changed/ended);\n"
    "    // debounce so one press toggles once.\n"
    "    var now = Date.now();\n"
    "    if (bid === adLastPinBid && now - adLastPinMs < 900) return;\n"
    "    adLastPinBid = bid;\n"
    "    adLastPinMs = now;\n"
    "    if (bid) adTogglePin(bid);\n"
    "  } else if (cmd === AD_CMD_CLOSE) {\n"
    "    adSuppressed = true;\n"
    "    adHideDrawer();\n"
    "  }\n"
    "}\n"
    "\n"
    "function adObserveFrontmost() {\n"
    "  var bid = '';\n"
    "  try {\n"
    "    var front = adApp.frontMostApp;\n"
    "    if (front) bid = String(front.bundleIdentifier || '');\n"
    "  } catch (e) {}\n"
    "  if (!bid || bid === adLastFrontBid) return;\n"
    "  adLastFrontBid = bid;\n"
    "  if (bid === 'com.apple.springboard') return;\n"
    "  for (var i = 0; i < adApps.length; i++) {\n"
    "    if (adApps[i].bid === bid) {\n"
    "      adRecordUse(bid);\n"
    "      return;\n"
    "    }\n"
    "  }\n"
    "}\n"
    "\n"
    "function adTick() {\n"
    "  adTickCount++;\n"
    "  adHandleCommand();\n"
    "  adObserveFrontmost();\n"
    "  var presented = adSpotlightPresented();\n"
    "  var sig = adLastSignals;\n"
    "  // v11 context gates: switcher / cover sheet / control center /\n"
    "  // home window gone (in-app) must never show the drawer, even\n"
    "  // though the dimming signal can stay presented:true there\n"
    "  // (v10: drawer showed in switcher and over apps).\n"
    "  var coverShown = sig.coverWinHidden === false &&\n"
    "    typeof sig.coverWinAlpha === 'number' && sig.coverWinAlpha > 0.05;\n"
    "  var ccShown = sig.ccWinHidden === false &&\n"
    "    typeof sig.ccWinAlpha === 'number' && sig.ccWinAlpha > 0.05;\n"
    "  var homeGone = sig.homeWinHidden === true;\n"
    "  var switcherShown = sig.switcherVisible === true;\n"
    "  if (!switcherShown && sig.switcherWinHidden !== null &&\n"
    "      typeof adBaselineCfg.switcherAlpha === 'number') {\n"
    "    if ((adBaselineCfg.switcherHidden &&\n"
    "         sig.switcherWinHidden === false) ||\n"
    "        (typeof sig.switcherWinAlpha === 'number' &&\n"
    "         sig.switcherWinAlpha > adBaselineCfg.switcherAlpha + 0.05)) {\n"
    "      switcherShown = true;\n"
    "    }\n"
    "  }\n"
    "  if (coverShown || ccShown || homeGone) {\n"
    "    adWasPresented = false;\n"
    "    adSuppressed = true;\n"
    "    adHideDrawer();\n"
    "    return coverShown ? 'hidden-cover'\n"
    "      : (ccShown ? 'hidden-cc' : 'hidden-home');\n"
    "  }\n"
    "  if (switcherShown) {\n"
    "    adWasPresented = false;\n"
    "    adHideDrawer();\n"
    "    return 'hidden-switcher';\n"
    "  }\n"
    "  // v9: never cover a foreground app or control center over one.\n"
    "  // The dimming signal reads presented:true even in-app (v8 edge\n"
    "  // sliver seen inside Muse, control center untappable), so gate\n"
    "  // on the frontmost app: only SpringBoard (home/pull-down) or\n"
    "  // unknown may show the drawer.\n"
    "  if (adLastFrontBid &&\n"
    "      adLastFrontBid !== 'com.apple.springboard') {\n"
    "    // v10: foreground app -> hide immediately, every tick, no\n"
    "    // waiting for a presented transition (v9 black layer).\n"
    "    adWasPresented = false;\n"
    "    adSuppressed = true;\n"
    "    adHideDrawer();\n"
    "    return 'hidden-front';\n"
    "  }\n"
    "  if (!presented) {\n"
    "    adSeenNotPresented = true;\n"
    "    adSuppressed = false;\n"
    "    if (adWasPresented) {\n"
    "      adWasPresented = false;\n"
    "      adHideDrawer();\n"
    "    }\n"
    "    adSetSpotlightContentHidden(false);\n"
    "    return 'hidden';\n"
    "  }\n"
    "  if (!adSeenNotPresented) {\n"
    "    adHideDrawer();\n"
    "    return 'waiting-signal';\n"
    "  }\n"
    "  if (adSuppressed) return 'suppressed';\n"
    "  if (!adWasPresented) {\n"
    "    adWasPresented = true;\n"
    "    adFadeAlpha = 0;\n"
    "    adLayoutTiles();\n"
    "    try { adScroll.contentOffset = { x: 0, y: 0 }; } catch (e) {}\n"
    "    adShowDrawer(true);\n"
    "    return 'shown';\n"
    "  }\n"
    "  // v7: re-assert the unhide every tick while presented. v6 only\n"
    "  // unhid once on the transition; if that single unhide did not\n"
    "  // take (see adSetHidden note), the drawer stayed hidden forever\n"
    "  // while state claimed shown. Checking the scalar hidden flags\n"
    "  // each tick is cheap and self-healing.\n"
    "  if (adDrawerIsHidden()) {\n"
    "    adShowDrawer(true);\n"
    "    return 'reshown';\n"
    "  }\n"
    "  // v11 fade-in + keep stock search content hidden (the system\n"
    "  // may unhide it while presented).\n"
    "  if (adFadeAlpha < 1) {\n"
    "    adFadeAlpha = Math.min(1, adFadeAlpha + 0.5);\n"
    "    try { adDrawer.setAlpha(adFadeAlpha); } catch (e) {}\n"
    "  }\n"
    "  adSetSpotlightContentHidden(true);\n"
    "  return 'visible';\n"
    "}\n"
    "\n"
    "(function adInit() {\n"
    "  var data = adParseJSON(typeof adData !== 'undefined' ? adData : null,\n"
    "                         { apps: [] });\n"
    "  adApps = Array.isArray(data.apps) ? data.apps : [];\n"
    "  var cfg = adParseJSON(typeof adLayout !== 'undefined' ? adLayout : null,\n"
    "                        null);\n"
    "  if (cfg && typeof cfg === 'object') {\n"
    "    for (var k in cfg) adLayoutCfg[k] = cfg[k];\n"
    "  }\n"
    "  var base = adParseJSON(\n"
    "    typeof adBaseline !== 'undefined' ? adBaseline : null, null);\n"
    "  if (base && typeof base === 'object') adBaselineCfg = base;\n"
    "  adLoadState();\n"
    "  adLayoutTiles();\n"
    "  adHideDrawer();\n"
    "})();\n";
/*AD_JS_END*/

// ---------------------------------------------------------------------------
// Engine install
// ---------------------------------------------------------------------------

static const ADJSPropSpec kADViewProps[] = {
    { "hidden", "B", "isHidden", "setHidden:" },
    { "alpha", "d", NULL, "setAlpha:" },
    { "frame", "{CGRect={CGPoint=dd}{CGSize=dd}}", NULL, "setFrame:" },
    { "window", "@", NULL, NULL },
    { "superview", "@", NULL, NULL },
    { "tag", "q", NULL, "setTag:" },
    { "userInteractionEnabled", "B", "isUserInteractionEnabled",
      "setUserInteractionEnabled:" },
};
#define AD_VIEW_PROP_COUNT (sizeof(kADViewProps) / sizeof(kADViewProps[0]))

static bool ad_install_exports(uint64_t jsExportProto,
                               uint64_t spotlightVC, uint64_t homeVC,
                               uint64_t uiApp, uint64_t dimmingWindow,
                               uint64_t drawerWindow,
                               uint64_t spotlightView,
                               uint64_t spotlightHostView,
                               uint64_t switcherWindow,
                               uint64_t homeWindow,
                               uint64_t ccWindow, uint64_t coverWindow,
                               uint64_t switcherState)
{
    bool ok = true;
    // Export view properties on each concrete class the script touches;
    // JSExport inheritance through the superclass chain is not assumed.
    struct { const char *cls; const char *proto; } viewClasses[] = {
        { "UIView", "CyanideADJSView6" },
        { "UIButton", "CyanideADJSButton6" },
        { "UIScrollView", "CyanideADJSScroll6" },
        { "UILabel", "CyanideADJSLabel6" },
    };
    // v4: no struct-returning methods. v2/v3 exported
    // convertRect:toView: (CGRect arg + return) and SpringBoard died
    // in the init tick that first called it; v1 only ever set struct
    // properties and stayed resident.
    // v7: setHidden:/setAlpha: as METHODS. Writable-property
    // setters are our extension over FastLockX Lite (readonly props
    // + void methods only) and v6 device evidence says the unhide
    // never took; argument-taking methods are proven (defaults
    // setObject:forKey: round-trips the heartbeat). Protocol names
    // bumped so a stale v6 protocol in the same SpringBoard session
    // cannot shadow the new method list.
    static const ADJSMethodSpec kViewMethods[] = {
        { "bringSubviewToFront:", "v24@0:8@16" },
        { "setHidden:", "v24@0:8B16" },
        { "setAlpha:", "v24@0:8d16" },
        { "setUserInteractionEnabled:", "v24@0:8B16" },
        { "setFrame:", "v48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16" },
    };
    for (size_t i = 0; i < sizeof(viewClasses) / sizeof(viewClasses[0]); i++) {
        uint64_t cls = r_class(viewClasses[i].cls);
        if (!r_is_objc_ptr(cls)) { ok = false; continue; }
        ADJSPropSpec props[AD_VIEW_PROP_COUNT + 3];
        size_t n = 0;
        for (size_t j = 0; j < AD_VIEW_PROP_COUNT; j++) props[n++] = kADViewProps[j];
        if (strcmp(viewClasses[i].cls, "UIScrollView") == 0) {
            props[n++] = (ADJSPropSpec){ "contentSize",
                "{CGSize=dd}", NULL, "setContentSize:" };
            props[n++] = (ADJSPropSpec){ "contentOffset",
                "{CGPoint=dd}", NULL, "setContentOffset:" };
        }
        if (strcmp(viewClasses[i].cls, "UILabel") == 0) {
            props[n++] = (ADJSPropSpec){ "text", "@", NULL, "setText:" };
        }
        ok &= ad_export_js_protocol(jsExportProto, viewClasses[i].proto,
                                    cls, props, n, kViewMethods, 5);
    }

    uint64_t defaultsCls = r_class("NSUserDefaults");
    if (r_is_objc_ptr(defaultsCls)) {
        static const ADJSMethodSpec kDefaultsMethods[] = {
            { "objectForKey:", "@24@0:8@16" },
            { "setObject:forKey:", "v32@0:8@16@24" },
            { "removeObjectForKey:", "v24@0:8@16" },
            { "synchronize", "B16@0:8" },
        };
        ok &= ad_export_js_protocol(jsExportProto, "CyanideADJSDefaults3",
                                    defaultsCls, NULL, 0,
                                    kDefaultsMethods, 4);
    } else {
        ok = false;
    }

    // Frontmost-app observation for last-used recording. Optional: if
    // the selector is gone, drawer launches still record use. (v4
    // dropped the v2 windows/keyWindow exports along with the
    // keyboard-window signal; see appdrawer.js v4 note.)
    if (r_is_objc_ptr(uiApp) &&
        r_responds(uiApp, "_accessibilityFrontMostApplication")) {
        uint64_t appCls = r_dlsym_call(R_TIMEOUT, "object_getClass",
                                       uiApp, 0, 0, 0, 0, 0, 0, 0);
        static const ADJSPropSpec kAppProps[] = {
            { "frontMostApp", "@", "_accessibilityFrontMostApplication",
              NULL },
        };
        if (r_is_objc_ptr(appCls)) {
            (void)ad_export_js_protocol(jsExportProto, "CyanideADJSApp3",
                                        appCls, kAppProps, 1, NULL, 0);
        }
        uint64_t sbAppCls = r_class("SBApplication");
        if (r_is_objc_ptr(sbAppCls)) {
            static const ADJSPropSpec kSBAppProps[] = {
                { "bundleIdentifier", "@", NULL, NULL },
            };
            (void)ad_export_js_protocol(jsExportProto, "CyanideADJSSBApp3",
                                        sbAppCls, kSBAppProps, 1, NULL, 0);
        }
        // v11: heartbeat front was always "" in v10 -- the
        // frontmost object's concrete class is not SBApplication
        // itself and JSExport inheritance is not assumed, so
        // bundleIdentifier read as undefined and the foreground
        // gate never fired. Export on the concrete class too,
        // and log what frontmost actually is at install.
        uint64_t frontObj = r_msg2_main(
            uiApp, "_accessibilityFrontMostApplication", 0, 0, 0, 0);
        char frontCls[96] = {0};
        char frontBid[160] = {0};
        if (r_is_objc_ptr(frontObj)) {
            ad_class_name(frontObj, frontCls, sizeof(frontCls));
            if (r_responds(frontObj, "bundleIdentifier")) {
                uint64_t fb = r_msg2_main(frontObj, "bundleIdentifier",
                                          0, 0, 0, 0);
                ad_read_nsstring(fb, frontBid, sizeof(frontBid));
            }
            uint64_t frontClsPtr = r_dlsym_call(
                R_TIMEOUT, "object_getClass", frontObj,
                0, 0, 0, 0, 0, 0, 0);
            static const ADJSPropSpec kFrontProps[] = {
                { "bundleIdentifier", "@", NULL, NULL },
            };
            if (r_is_objc_ptr(frontClsPtr)) {
                (void)ad_export_js_protocol(jsExportProto,
                                            "CyanideADJSFront3",
                                            frontClsPtr, kFrontProps,
                                            1, NULL, 0);
            }
        }
        printf("[AD] frontmost at install class=%s bid=%s\n",
               frontCls[0] ? frontCls : "(none)",
               frontBid[0] ? frontBid : "(empty)");
        fflush(stdout);
    }

    // Spotlight presented-state candidates: export only ones that exist
    // on this build; the script accepts any and logs which fired.
    if (r_is_objc_ptr(spotlightVC)) {
        static const char *candidates[] = {
            "isPresented", "isSpotlightPresented",
            "spotlightPresented", "isVisible",
        };
        ADJSPropSpec props[4];
        size_t n = 0;
        for (size_t i = 0; i < 4; i++) {
            if (r_responds(spotlightVC, candidates[i])) {
                props[n++] = (ADJSPropSpec){ candidates[i], "B",
                                             candidates[i], NULL };
            }
        }
        uint64_t cls = r_dlsym_call(R_TIMEOUT, "object_getClass",
                                    spotlightVC, 0, 0, 0, 0, 0, 0, 0);
        if (n > 0 && r_is_objc_ptr(cls)) {
            (void)ad_export_js_protocol(jsExportProto,
                                        "CyanideADJSSpotlight3",
                                        cls, props, n, NULL, 0);
        } else {
            printf("[AD] no spotlight presented-state candidate found; "
                   "falling back to view signals\n");
        }
    }
    // v5: dimming window hidden/alpha, scalar types only (BOOL /
    // double). No struct-returning export anywhere (v4 lesson).
    // Exported on the concrete SBWindow class; JSExport inheritance
    // through UIWindow/UIView is not assumed.
    if (r_is_objc_ptr(dimmingWindow)) {
        uint64_t cls = r_dlsym_call(R_TIMEOUT, "object_getClass",
                                    dimmingWindow,
                                    0, 0, 0, 0, 0, 0, 0);
        static const ADJSPropSpec kDimmingProps[] = {
            { "hidden", "B", "isHidden", NULL },
            { "alpha", "d", NULL, NULL },
        };
        if (r_is_objc_ptr(cls)) {
            (void)ad_export_js_protocol(jsExportProto,
                                        "CyanideADJSDimming4",
                                        cls, kDimmingProps, 2, NULL, 0);
        }
    }
    // v6: drawer window hidden/alpha, scalar types only, exported on
    // the concrete UIWindow class.
    // v7: plus setHidden:/setAlpha:/makeKeyAndVisible as methods --
    // the script unhides through the method path (see kViewMethods
    // note) and makes the window key on the show transition.
    if (r_is_objc_ptr(drawerWindow)) {
        uint64_t cls = r_dlsym_call(R_TIMEOUT, "object_getClass",
                                    drawerWindow,
                                    0, 0, 0, 0, 0, 0, 0);
        static const ADJSPropSpec kWindowProps[] = {
            { "hidden", "B", "isHidden", "setHidden:" },
            { "alpha", "d", NULL, "setAlpha:" },
            { "isKeyWindow", "B", NULL, NULL },
        };
        static const ADJSMethodSpec kWindowMethods[] = {
            { "setHidden:", "v24@0:8B16" },
            { "setAlpha:", "v24@0:8d16" },
            { "makeKeyAndVisible", "v16@0:8" },
            { "resignKeyWindow", "v16@0:8" },
            { "setUserInteractionEnabled:", "v24@0:8B16" },
        };
        if (r_is_objc_ptr(cls)) {
            (void)ad_export_js_protocol(jsExportProto,
                                        "CyanideADJSWindow7",
                                        cls, kWindowProps, 3,
                                        kWindowMethods, 5);
        }
    }
    // v11: spotlight content/host concrete classes, so the tick
    // can keep stock search content hidden while shown (methods,
    // not property setters). Scalar/id only.
    {
        struct { uint64_t obj; const char *proto; } spotViews[] = {
            { spotlightView, "CyanideADJSSpotContent6" },
            { spotlightHostView, "CyanideADJSSpotHost6" },
        };
        static const ADJSPropSpec kSpotProps[] = {
            { "hidden", "B", "isHidden", NULL },
            { "alpha", "d", NULL, NULL },
            { "window", "@", NULL, NULL },
            { "superview", "@", NULL, NULL },
        };
        static const ADJSMethodSpec kSpotMethods[] = {
            { "setHidden:", "v24@0:8B16" },
            { "setAlpha:", "v24@0:8d16" },
            { "endEditing:", "B24@0:8B16" },
        };
        for (size_t i = 0; i < 2; i++) {
            if (!r_is_objc_ptr(spotViews[i].obj)) continue;
            uint64_t cls = r_dlsym_call(R_TIMEOUT, "object_getClass",
                                        spotViews[i].obj,
                                        0, 0, 0, 0, 0, 0, 0);
            if (r_is_objc_ptr(cls)) {
                (void)ad_export_js_protocol(jsExportProto,
                                            spotViews[i].proto, cls,
                                            kSpotProps, 4,
                                            kSpotMethods, 3);
            }
        }
    }
    // v11: context windows (switcher/home/cc/cover) hidden/alpha.
    {
        struct { uint64_t obj; const char *proto; } ctxWins[] = {
            { switcherWindow, "CyanideADJSSwitcherWin6" },
            { homeWindow, "CyanideADJSHomeWin6" },
            { ccWindow, "CyanideADJSCCWin6" },
            { coverWindow, "CyanideADJSCoverWin6" },
        };
        static const ADJSPropSpec kCtxProps[] = {
            { "hidden", "B", "isHidden", NULL },
            { "alpha", "d", NULL, NULL },
            { "isKeyWindow", "B", NULL, NULL },
        };
        for (size_t i = 0; i < 4; i++) {
            if (!r_is_objc_ptr(ctxWins[i].obj)) continue;
            uint64_t cls = r_dlsym_call(R_TIMEOUT, "object_getClass",
                                        ctxWins[i].obj,
                                        0, 0, 0, 0, 0, 0, 0);
            if (r_is_objc_ptr(cls)) {
                (void)ad_export_js_protocol(jsExportProto,
                                            ctxWins[i].proto, cls,
                                            kCtxProps, 3, NULL, 0);
            }
        }
    }
    // v11: switcher-state candidates, only ones that exist.
    if (r_is_objc_ptr(switcherState)) {
        static const char *swCandidates[] = {
            "isMainSwitcherVisible", "mainSwitcherVisible",
            "isSwitcherVisible", "isAppSwitcherShowing",
            "appSwitcherShowing", "isVisible",
        };
        ADJSPropSpec props[6];
        size_t n = 0;
        for (size_t i = 0; i < 6; i++) {
            if (r_responds(switcherState, swCandidates[i])) {
                props[n++] = (ADJSPropSpec){ swCandidates[i], "B",
                                             swCandidates[i], NULL };
                printf("[AD] switcher-state candidate exists: %s\n",
                       swCandidates[i]);
            }
        }
        if (n == 0) {
            printf("[AD] no switcher-state candidate found; "
                   "window-alpha gate only\n");
        }
        fflush(stdout);
        uint64_t cls = r_dlsym_call(R_TIMEOUT, "object_getClass",
                                    switcherState,
                                    0, 0, 0, 0, 0, 0, 0);
        if (n > 0 && r_is_objc_ptr(cls)) {
            (void)ad_export_js_protocol(jsExportProto,
                                        "CyanideADJSSwitcherState6",
                                        cls, props, n, NULL, 0);
        }
    }
    if (r_is_objc_ptr(homeVC) && r_responds(homeVC, "presentedViewController")) {
        uint64_t cls = r_dlsym_call(R_TIMEOUT, "object_getClass",
                                    homeVC, 0, 0, 0, 0, 0, 0, 0);
        static const ADJSPropSpec kHomeProps[] = {
            { "presentedViewController", "@", NULL, NULL },
        };
        if (r_is_objc_ptr(cls)) {
            (void)ad_export_js_protocol(jsExportProto, "CyanideADJSHome3",
                                        cls, kHomeProps, 1, NULL, 0);
        }
    }
    return ok;
}

static bool ad_schedule_tick_timer(uint64_t owner, uint64_t tickInv)
{
    uint64_t NSTimer = r_class("NSTimer");
    if (!r_is_objc_ptr(NSTimer) ||
        !r_responds(NSTimer, "scheduledTimerWithTimeInterval:invocation:repeats:")) {
        return false;
    }
    double interval = 0.25;
    uint8_t repeats = 1;
    uint64_t timer = r_msg2_main_raw(NSTimer,
        "scheduledTimerWithTimeInterval:invocation:repeats:",
        &interval, sizeof(interval),
        &tickInv, sizeof(tickInv),
        &repeats, sizeof(repeats),
        NULL, 0);
    if (!r_is_objc_ptr(timer)) return false;
    if (r_responds(timer, "setTolerance:")) {
        ad_send_double(timer, "setTolerance:", 0.1);
    }
    uint64_t NSRunLoop = r_class("NSRunLoop");
    uint64_t loop = r_is_objc_ptr(NSRunLoop) &&
        r_responds(NSRunLoop, "mainRunLoop")
        ? r_msg2_main(NSRunLoop, "mainRunLoop", 0, 0, 0, 0) : 0;
    uint64_t commonMode = r_nsstr_retained("kCFRunLoopCommonModes");
    if (r_is_objc_ptr(loop) && r_is_objc_ptr(commonMode) &&
        r_responds(loop, "addTimer:forMode:")) {
        r_msg2_main(loop, "addTimer:forMode:", timer, commonMode, 0, 0);
    }
    ad_release(commonMode);
    return ad_set_assoc_object(owner, kADTimerKey, timer);
}

static void ad_log_debug_signals(const char *when)
{
    uint64_t defaultsCls = r_class("NSUserDefaults");
    uint64_t defaults = r_is_objc_ptr(defaultsCls)
        ? r_msg2_main(defaultsCls, "standardUserDefaults", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(defaults)) return;
    uint64_t debugKey = r_nsstr_retained(AD_DEBUG_KEY);
    uint64_t debugVal = r_is_objc_ptr(debugKey)
        ? r_msg2_main(defaults, "objectForKey:", debugKey, 0, 0, 0) : 0;
    char debugBuf[768] = {0};
    if (ad_read_nsstring(debugVal, debugBuf, sizeof(debugBuf)) &&
        debugBuf[0]) {
        printf("[AD] %s spotlight signals: %s\n", when, debugBuf);
        log_user("[AD] %s spotlight signals: %s\n", when, debugBuf);
    } else {
        printf("[AD] %s spotlight signals: none recorded\n", when);
    }
    ad_release(debugKey);
}

bool appdrawer_apply_in_session(void)
{
    uint64_t homeVC = ad_home_screen_view_controller();
    if (!r_is_objc_ptr(homeVC)) {
        printf("[AD] SBHomeScreenViewController not found\n");
        log_user("[AD] App Drawer is not available on this SpringBoard build.\n");
        return false;
    }
    if (gADApplied || r_is_objc_ptr(ad_assoc_object(homeVC, kADJSContextKey))) {
        gADApplied = true;
        gADHostObject = homeVC;
        // Surface the resident tick's last heartbeat/signals: this is
        // how a no-show report gets diagnosed without a debugger.
        ad_log_debug_signals("resident");
        log_user("[AD] App Drawer already installed. Respring restores stock.\n");
        return true;
    }
    ad_log_debug_signals("previous");

    uint64_t spotlightVC = ad_find_child_vc(
        homeVC, "SBSpotlightPresentableViewController", 4);
    uint64_t spotlightContentVC = ad_find_child_vc(
        homeVC, "SBHomeScreenSpotlightViewController", 4);
    uint64_t spotlightView = 0;
    if (r_is_objc_ptr(spotlightContentVC) &&
        r_responds(spotlightContentVC, "view")) {
        spotlightView = r_msg2_main(spotlightContentVC, "view", 0, 0, 0, 0);
    }
    uint64_t spotlightHostView = 0;
    if (r_is_objc_ptr(spotlightVC) && r_responds(spotlightVC, "view")) {
        spotlightHostView = r_msg2_main(spotlightVC, "view", 0, 0, 0, 0);
    }
    // v6: host the drawer in its own UIWindow (below, after UI build).
    // v1 hosted it inside the spotlight content view (inherited its
    // invisibility); v2-v5 hosted it on the home screen view, but
    // Spotlight presents in a window above that, so even a shown
    // drawer stayed covered (v5 device evidence). The spotlight
    // views are detection inputs only.
    uint64_t hostView = r_responds(homeVC, "view")
        ? r_msg2_main(homeVC, "view", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(hostView)) {
        log_user("[AD] App Drawer could not find the home screen view.\n");
        return false;
    }
    printf("[AD] spotlight content view=%#llx host view=%#llx\n",
           (unsigned long long)spotlightView,
           (unsigned long long)spotlightHostView);

    // Apps + recency seed.
    ADApp *apps = (ADApp *)calloc(AD_MAX_APPS, sizeof(ADApp));
    if (!apps) return false;
    int appCount = ad_collect_apps(apps, AD_MAX_APPS);
    if (appCount <= 0) {
        free(apps);
        log_user("[AD] App Drawer found no apps to show.\n");
        return false;
    }
    static char recents[AD_MAX_RECENTS][160];
    int recentCount = ad_collect_recents(recents, AD_MAX_RECENTS);
    for (int i = 0; i < appCount; i++) {
        for (int r = 0; r < recentCount; r++) {
            if (strcmp(apps[i].bid, recents[r]) == 0) {
                apps[i].recentRank = r;
                break;
            }
        }
    }
    printf("[AD] %d apps, %d recents\n", appCount, recentCount);
    printf("[AD] phase: collected\n");

    double screenW, screenH;
    ad_screen_size(&screenW, &screenH);

    uint64_t LSCls = r_class("LSApplicationWorkspace");
    uint64_t workspace = r_is_objc_ptr(LSCls)
        ? r_msg2_main(LSCls, "defaultWorkspace", 0, 0, 0, 0) : 0;

    // v11: drawer window created before UI build so tile tap
    // actions can hide it / resign key before launching.
    uint64_t uiAppEarly = r_msg2_main(r_class("UIApplication"),
                                      "sharedApplication", 0, 0, 0, 0);
    uint64_t drawerWindow = ad_make_drawer_window(uiAppEarly, hostView,
                                                  screenW, screenH);
    ADUI ui;
    if (!ad_build_ui(apps, appCount, screenW, screenH, workspace,
                     drawerWindow, spotlightView, spotlightHostView,
                     &ui)) {
        free(apps);
        log_user("[AD] App Drawer could not build its interface.\n");
        return false;
    }
    printf("[AD] phase: ui built\n");
    // v6: host the drawer in its own UIWindow above Spotlight.
    // v2-v5 hosted it on the home view (zPosition 10000 +
    // bringSubviewToFront); v5 detection flipped on device but
    // Spotlight's window still covered it. Fall back to the home
    // view only if window creation fails.
    if (r_is_objc_ptr(drawerWindow)) {
        // v9: drawer directly into the window (nsbar pattern), no
        // root VC view in between to offset/clip it.
        r_msg2_main(drawerWindow, "addSubview:", ui.drawer, 0, 0, 0);
        printf("[AD] phase: drawer window hosted\n");
        // v10: re-assert structural frames after hosting, then log
        // them all; v9 read drawer view 0x0 at exactly this point.
        ad_set_frame_strong(drawerWindow, (ADRect){0, 0, screenW, screenH});
        ad_set_frame_strong(ui.drawer, (ADRect){0, 0, screenW, screenH});
        ad_set_frame_strong(ui.scroll,
            (ADRect){0, 54 + AD_HEADER_H, screenW,
                     screenH - 54 - AD_HEADER_H});
        ad_log_frame("drawer window", drawerWindow);
        ad_log_frame("drawer view", ui.drawer);
        ad_log_frame("drawer scroll", ui.scroll);
        if (r_is_objc_ptr(ui.tiles) &&
            r_msg2_main(ui.tiles, "count", 0, 0, 0, 0) > 0) {
            ad_log_frame("drawer tile0",
                r_msg2_main(ui.tiles, "objectAtIndex:", 0, 0, 0, 0));
        }
    } else {
        printf("[AD] drawer window unavailable; "
               "falling back to home view hosting\n");
        r_msg2_main(hostView, "addSubview:", ui.drawer, 0, 0, 0);
        if (r_responds(hostView, "bringSubviewToFront:")) {
            r_msg2_main(hostView, "bringSubviewToFront:",
                        ui.drawer, 0, 0, 0);
        }
    }
    fflush(stdout);

    // JavaScriptCore may not be loaded into SpringBoard yet.
    uint64_t jscPath = r_alloc_str(
        "/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore");
    if (jscPath) {
        (void)r_dlsym_call(R_TIMEOUT, "dlopen", jscPath, RTLD_NOW,
                           0, 0, 0, 0, 0, 0);
        r_free(jscPath);
    }
    uint64_t jsContextCls = r_class("JSContext");
    uint64_t jsExportName = r_alloc_str("JSExport");
    uint64_t jsExportProto = jsExportName
        ? r_dlsym_call(R_TIMEOUT, "objc_getProtocol",
                       jsExportName, 0, 0, 0, 0, 0, 0, 0) : 0;
    if (jsExportName) r_free(jsExportName);
    if (!r_is_objc_ptr(jsContextCls) || !jsExportProto) {
        printf("[AD] JSContext/JSExport unavailable\n");
        r_msg2_main(ui.drawer, "removeFromSuperview", 0, 0, 0, 0);
        free(apps);
        log_user("[AD] Could not load JavaScriptCore in SpringBoard.\n");
        return false;
    }

    uint64_t uiApp = r_msg2_main(r_class("UIApplication"),
                                 "sharedApplication", 0, 0, 0, 0);
    uint64_t dimmingWindow = ad_find_dimming_window(uiApp);
    // v11 context windows + install-time baselines (home screen,
    // nothing presented) for the JS switcher/home gates.
    uint64_t switcherWindow = ad_find_window_by_class(
        uiApp, "SBMainSwitcherWindow");
    uint64_t homeWindow = ad_find_window_by_class(
        uiApp, "SBHomeScreenWindow");
    uint64_t ccWindow = ad_find_window_by_class(
        uiApp, "SBControlCenterWindow");
    uint64_t coverWindow = ad_find_window_by_class(
        uiApp, "SBCoverSheetWindow");
    uint64_t switcherState = ad_switcher_state_object();
    bool swHidden, homeHidden;
    double swAlpha, homeAlpha;
    ad_window_baseline(switcherWindow, &swHidden, &swAlpha);
    ad_window_baseline(homeWindow, &homeHidden, &homeAlpha);
    printf("[AD] context windows switcher=%#llx home=%#llx cc=%#llx "
           "cover=%#llx state=%#llx baseline switcher hidden=%d "
           "alpha=%.2f home hidden=%d alpha=%.2f\n",
           (unsigned long long)switcherWindow,
           (unsigned long long)homeWindow,
           (unsigned long long)ccWindow,
           (unsigned long long)coverWindow,
           (unsigned long long)switcherState,
           swHidden ? 1 : 0, swAlpha,
           homeHidden ? 1 : 0, homeAlpha);
    fflush(stdout);
    if (!ad_install_exports(jsExportProto, spotlightVC, homeVC, uiApp,
                            dimmingWindow, drawerWindow,
                            spotlightView, spotlightHostView,
                            switcherWindow, homeWindow, ccWindow,
                            coverWindow, switcherState)) {
        printf("[AD] JSExport installation incomplete\n");
    }

    uint64_t ctxAlloc = r_msg2_main(jsContextCls, "alloc", 0, 0, 0, 0);
    uint64_t ctx = r_is_objc_ptr(ctxAlloc)
        ? r_msg2_main(ctxAlloc, "init", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(ctx)) {
        r_msg2_main(ui.drawer, "removeFromSuperview", 0, 0, 0, 0);
        free(apps);
        log_user("[AD] Could not create the App Drawer engine.\n");
        return false;
    }

    uint64_t defaultsCls = r_class("NSUserDefaults");
    uint64_t defaults = r_is_objc_ptr(defaultsCls)
        ? r_msg2_main(defaultsCls, "standardUserDefaults", 0, 0, 0, 0) : 0;

    char *dataJSON = ad_build_data_json(apps, appCount);
    char layoutJSON[256];
    snprintf(layoutJSON, sizeof(layoutJSON),
             "{\"cols\":%d,\"tileW\":%.2f,\"tileH\":%.2f,"
             "\"headerH\":%.2f,\"width\":%.2f,\"height\":%.2f}",
             AD_COLS, screenW / AD_COLS, AD_TILE_H, AD_HEADER_H,
             screenW, screenH);
    uint64_t dataStr = dataJSON ? r_nsstr_retained(dataJSON) : 0;
    uint64_t layoutStr = r_nsstr_retained(layoutJSON);
    free(dataJSON);
    free(apps);

    ad_js_set_global(ctx, "adDrawer", ui.drawer);
    ad_js_set_global(ctx, "adDrawerWindow", drawerWindow);
    ad_js_set_global(ctx, "adScroll", ui.scroll);
    ad_js_set_global(ctx, "adTiles", ui.tiles);
    ad_js_set_global(ctx, "adMarkers", ui.markers);
    ad_js_set_global(ctx, "adSpotlightView", spotlightView);
    ad_js_set_global(ctx, "adSpotlightHostView", spotlightHostView);
    ad_js_set_global(ctx, "adSpotlightVC", spotlightVC);
    ad_js_set_global(ctx, "adHomeVC", homeVC);
    ad_js_set_global(ctx, "adDefaults", defaults);
    ad_js_set_global(ctx, "adApp", uiApp);
    ad_js_set_global(ctx, "adDimmingWindow", dimmingWindow);
    ad_js_set_global(ctx, "adSwitcherWindow", switcherWindow);
    ad_js_set_global(ctx, "adHomeWindow", homeWindow);
    ad_js_set_global(ctx, "adControlCenterWindow", ccWindow);
    ad_js_set_global(ctx, "adCoverSheetWindow", coverWindow);
    ad_js_set_global(ctx, "adSwitcherState", switcherState);
    {
        char baselineJSON[256];
        snprintf(baselineJSON, sizeof(baselineJSON),
                 "{\"switcherHidden\":%s,\"switcherAlpha\":%.3f,"
                 "\"homeHidden\":%s,\"homeAlpha\":%.3f}",
                 swHidden ? "true" : "false", swAlpha,
                 homeHidden ? "true" : "false", homeAlpha);
        uint64_t baselineStr = r_nsstr_retained(baselineJSON);
        ad_js_set_global(ctx, "adBaseline", baselineStr);
        ad_release(baselineStr);
    }
    ad_js_set_global(ctx, "adCmd", ui.cmdPanel);
    ad_js_set_global(ctx, "adPending", ui.pendingLabel);
    ad_js_set_global(ctx, "adData", dataStr);
    ad_js_set_global(ctx, "adLayout", layoutStr);
    ad_release(dataStr);
    ad_release(layoutStr);

    printf("[AD] phase: exports installed\n");
    fflush(stdout);
    uint64_t script = r_nsstr_retained(kAppDrawerJS);
    if (r_is_objc_ptr(script)) {
        (void)r_msg2_main(ctx, "evaluateScript:", script, 0, 0, 0);
        ad_release(script);
    }
    printf("[AD] phase: script evaluated\n");
    fflush(stdout);

    uint64_t fnKey = r_nsstr_retained("adTick");
    uint64_t jsFn = r_is_objc_ptr(fnKey)
        ? r_msg2_main(ctx, "objectForKeyedSubscript:", fnKey, 0, 0, 0) : 0;
    ad_release(fnKey);
    uint64_t NSArrayCls = r_class("NSArray");
    uint64_t emptyArr = r_is_objc_ptr(NSArrayCls)
        ? r_msg2_main(NSArrayCls, "array", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(jsFn) || !r_is_objc_ptr(emptyArr)) {
        printf("[AD] adTick not found after evaluateScript\n");
        r_msg2_main(ui.drawer, "removeFromSuperview", 0, 0, 0, 0);
        ad_release(ctx);
        log_user("[AD] App Drawer script failed to start.\n");
        return false;
    }
    uint64_t initRes = r_msg2_main(jsFn, "callWithArguments:",
                                   emptyArr, 0, 0, 0);
    uint64_t jsExc = r_msg2_main(ctx, "exception", 0, 0, 0, 0);
    if (r_is_objc_ptr(jsExc)) {
        uint64_t excStr = r_msg2_main(jsExc, "toString", 0, 0, 0, 0);
        char excBuf[256] = {0};
        ad_read_nsstring(excStr, excBuf, sizeof(excBuf));
        printf("[AD] JS exception: %s\n", excBuf[0] ? excBuf : "unknown");
        log_user("[AD] App Drawer script error: %s\n",
                 excBuf[0] ? excBuf : "unknown");
        r_msg2_main(ui.drawer, "removeFromSuperview", 0, 0, 0, 0);
        ad_release(ctx);
        return false;
    }
    char stateBuf[64] = {0};
    if (r_is_objc_ptr(initRes)) {
        uint64_t rs = r_msg2_main(initRes, "toString", 0, 0, 0, 0);
        ad_read_nsstring(rs, stateBuf, sizeof(stateBuf));
    }
    printf("[AD] phase: init tick state=%s\n",
           stateBuf[0] ? stateBuf : "?");
    fflush(stdout);

    ADInvocationArg tickArg = { &emptyArr, sizeof(emptyArr) };
    uint64_t tickInv = ad_invocation(jsFn, "callWithArguments:",
                                     &tickArg, 1);
    printf("[AD] phase: tick invocation %s\n",
           r_is_objc_ptr(tickInv) ? "created" : "failed");
    fflush(stdout);
    if (!r_is_objc_ptr(tickInv) ||
        !ad_schedule_tick_timer(homeVC, tickInv)) {
        printf("[AD] tick timer installation failed\n");
        ad_release(tickInv);
        r_msg2_main(ui.drawer, "removeFromSuperview", 0, 0, 0, 0);
        ad_release(ctx);
        log_user("[AD] App Drawer engine could not stay resident.\n");
        return false;
    }

    // Prove the resident tick fires on SpringBoard's main run loop
    // while we still have a session to report it (v1 gave no such
    // evidence; pull-down then did nothing and nobody could tell
    // whether the tick or the detection signal was at fault).
    printf("[AD] phase: timer scheduled\n");
    fflush(stdout);
    usleep(600000);
    ad_log_debug_signals("heartbeat");

    // Keep everything alive past Cyanide closing: associated objects on
    // the home screen view controller (RETAIN_NONATOMIC), mirroring
    // fastlockx_lite. Our alloc/init references are released after.
    ad_set_assoc_object(homeVC, kADJSContextKey, ctx);
    ad_set_assoc_object(homeVC, kADTickInvKey, tickInv);
    ad_set_assoc_object(homeVC, kADDrawerKey, ui.drawer);
    ad_set_assoc_object(homeVC, kADTilesKey, ui.tiles);
    ad_set_assoc_object(homeVC, kADMarkersKey, ui.markers);
    if (r_is_objc_ptr(dimmingWindow)) {
        ad_set_assoc_object(homeVC, kADDimmingKey, dimmingWindow);
    }
    if (r_is_objc_ptr(drawerWindow)) {
        ad_set_assoc_object(homeVC, kADWindowKey, drawerWindow);
    }
    if (r_is_objc_ptr(switcherWindow)) {
        ad_set_assoc_object(homeVC, kADSwitcherWinKey, switcherWindow);
    }
    if (r_is_objc_ptr(homeWindow)) {
        ad_set_assoc_object(homeVC, kADHomeWinKey, homeWindow);
    }
    if (r_is_objc_ptr(ccWindow)) {
        ad_set_assoc_object(homeVC, kADCCWinKey, ccWindow);
    }
    if (r_is_objc_ptr(coverWindow)) {
        ad_set_assoc_object(homeVC, kADCoverWinKey, coverWindow);
    }
    if (r_is_objc_ptr(switcherState)) {
        ad_set_assoc_object(homeVC, kADSwitcherStateKey, switcherState);
    }
    if (r_is_objc_ptr(spotlightView)) {
        ad_set_assoc_object(homeVC, kADSpotViewKey, spotlightView);
    }
    if (r_is_objc_ptr(spotlightHostView)) {
        ad_set_assoc_object(homeVC, kADSpotHostKey, spotlightHostView);
    }
    ad_release(tickInv);
    ad_release(ctx);
    ad_release(ui.drawer);
    ad_release(ui.scroll);
    ad_release(ui.tiles);
    ad_release(ui.markers);
    ad_release(ui.cmdPanel);
    ad_release(ui.pendingLabel);
    ad_release(drawerWindow);
    printf("[AD] phase: associated objects set\n");
    fflush(stdout);

    gADHostObject = homeVC;
    gADApplied = true;
    printf("[AD] engine installed state=%s apps=%d\n",
           stateBuf[0] ? stateBuf : "?", appCount);
    log_user("[AD] App Drawer installed (%d apps, 5 columns, "
             "last-used order, long-press to pin). "
             "Pull down on the home screen. Respring restores stock.\n",
             appCount);
    return true;
}

bool appdrawer_stop_in_session(void)
{
    uint64_t homeVC = r_is_objc_ptr(gADHostObject)
        ? gADHostObject : ad_home_screen_view_controller();
    if (!r_is_objc_ptr(homeVC)) {
        gADApplied = false;
        return false;
    }
    uint64_t timer = ad_assoc_object(homeVC, kADTimerKey);
    if (r_is_objc_ptr(timer) && r_responds(timer, "invalidate")) {
        r_msg2_main(timer, "invalidate", 0, 0, 0, 0);
    }
    uint64_t drawer = ad_assoc_object(homeVC, kADDrawerKey);
    if (r_is_objc_ptr(drawer)) {
        r_msg2_main(drawer, "setHidden:", 1, 0, 0, 0);
        r_msg2_main(drawer, "removeFromSuperview", 0, 0, 0, 0);
    }
    uint64_t drawerWindow = ad_assoc_object(homeVC, kADWindowKey);
    if (r_is_objc_ptr(drawerWindow)) {
        r_msg2_main(drawerWindow, "setHidden:", 1, 0, 0, 0);
    }
    ad_set_assoc_object(homeVC, kADTimerKey, 0);
    ad_set_assoc_object(homeVC, kADTickInvKey, 0);
    ad_set_assoc_object(homeVC, kADDrawerKey, 0);
    ad_set_assoc_object(homeVC, kADTilesKey, 0);
    ad_set_assoc_object(homeVC, kADMarkersKey, 0);
    // v11: give stock search its content back on removal.
    uint64_t spotView = ad_assoc_object(homeVC, kADSpotViewKey);
    if (r_is_objc_ptr(spotView)) {
        r_msg2_main(spotView, "setHidden:", 0, 0, 0, 0);
    }
    uint64_t spotHost = ad_assoc_object(homeVC, kADSpotHostKey);
    if (r_is_objc_ptr(spotHost)) {
        r_msg2_main(spotHost, "setHidden:", 0, 0, 0, 0);
    }
    ad_set_assoc_object(homeVC, kADDimmingKey, 0);
    ad_set_assoc_object(homeVC, kADWindowKey, 0);
    ad_set_assoc_object(homeVC, kADSwitcherWinKey, 0);
    ad_set_assoc_object(homeVC, kADHomeWinKey, 0);
    ad_set_assoc_object(homeVC, kADCCWinKey, 0);
    ad_set_assoc_object(homeVC, kADCoverWinKey, 0);
    ad_set_assoc_object(homeVC, kADSwitcherStateKey, 0);
    ad_set_assoc_object(homeVC, kADSpotViewKey, 0);
    ad_set_assoc_object(homeVC, kADSpotHostKey, 0);
    ad_set_assoc_object(homeVC, kADJSContextKey, 0);
    gADHostObject = 0;
    gADApplied = false;
    log_user("[AD] App Drawer removed for this SpringBoard session.\n");
    return true;
}

void appdrawer_forget_remote_state(void)
{
    gADHostObject = 0;
    gADApplied = false;
}
