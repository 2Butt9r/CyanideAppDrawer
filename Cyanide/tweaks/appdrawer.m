//
//  appdrawer.m
//  Cyanide
//
//  App Drawer: Android-style app drawer opened by swiping up from
//  the Dock (v12; pull-down Spotlight triggering abandoned after
//  v11 device evidence -- stock search showed first and the drawer
//  popped up over switcher/apps).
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
static const char *kADPanKey = "cyanideAppDrawerPans";
static const char *kADDimKey = "cyanideAppDrawerDim";
static const char *kADAnimTimerKey = "cyanideAppDrawerAnimTimer";
static const char *kADAnimInvKey = "cyanideAppDrawerAnimInv";
// v12: drawer window level 4 -- above home (-2) and dimming (-1),
// below the switcher window (5), cover sheet (1050) and control
// center (1080), so the system naturally covers the drawer in
// switcher/CC/cover instead of the drawer (level 1900 in v6-v11)
// popping up over them. Only ever shown from the Dock pan on the
// home screen; tick gates hide it if context leaves home.
#define AD_WINDOW_LEVEL 4.0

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

// v21: find the Dock view inside the home window so the home pan
// attaches ONLY there. On the whole window (v12-v20) the pan
// recognized every home swipe and stole page/switcher gestures
// (v20 device: pages and switcher cards stuck half-way), even
// with cancels/delays off -- a competing recognizer still makes
// the system pan fail. Recursive subview walk, depth/count
// capped; exact SBDockView wins, any *DockView* is fallback.
static uint64_t ad_find_dock_view(uint64_t view, int depth, int *budget)
{
    if (!r_is_objc_ptr(view) || depth > 8 || *budget <= 0) return 0;
    (*budget)--;
    if (ad_class_name_is(view, "SBDockView")) return view;
    uint64_t fallback = 0;
    char clsBuf[96] = {0};
    if (depth > 0 && ad_class_name(view, clsBuf, sizeof(clsBuf)) &&
        strstr(clsBuf, "DockView")) {
        fallback = view;
    }
    if (!r_responds(view, "subviews")) return fallback;
    uint64_t subs = r_msg2_main(view, "subviews", 0, 0, 0, 0);
    if (!r_is_objc_ptr(subs)) return fallback;
    uint64_t count = r_msg2_main(subs, "count", 0, 0, 0, 0);
    for (uint64_t i = 0; i < count && i < 64; i++) {
        uint64_t sub = r_msg2_main(subs, "objectAtIndex:", i, 0, 0, 0);
        uint64_t hit = ad_find_dock_view(sub, depth + 1, budget);
        if (r_is_objc_ptr(hit) && ad_class_name_is(hit, "SBDockView")) {
            return hit;
        }
        if (r_is_objc_ptr(hit) && !fallback) fallback = hit;
    }
    return fallback;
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

// v16: read back alpha/opaque so the frost stack is verifiable
// from the install log (v15 blur frame was right yet opaque).
static void ad_log_alpha_opaque(const char *label, uint64_t view)
{
    double alpha = -1;
    long opaque = -1;
    if (r_is_objc_ptr(view) && r_responds(view, "alpha")) {
        uint64_t bits = r_msg2_main(view, "alpha", 0, 0, 0, 0);
        memcpy(&alpha, &bits, sizeof(alpha));
    }
    if (r_is_objc_ptr(view) && r_responds(view, "isOpaque")) {
        opaque = (long)(r_msg2_main(view, "isOpaque", 0, 0, 0, 0) & 1);
    }
    printf("[AD] %s alpha=%.2f opaque=%ld\n", label, alpha, opaque);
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
    // v15: UIScreen bounds follow the current interface
    // orientation and came back landscape (874x402) on device
    // at Run time, making the sheet 874 wide, tiles 175 wide
    // (2 visible columns) and the grabber off-screen. The
    // drawer is portrait-only: normalize width=min, height=max.
    double rawW = bounds.width, rawH = bounds.height;
    *outW = rawW < rawH ? rawW : rawH;
    *outH = rawW < rawH ? rawH : rawW;
    printf("[AD] screen bounds raw=%.0fx%.0f portrait=%.0fx%.0f\n",
           rawW, rawH, *outW, *outH);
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

// v13: sheet rounded top corners / grabber pill via CALayer.
static void ad_set_layer_corner(uint64_t view, double radius,
                                uint64_t maskedCorners)
{
    if (!r_is_objc_ptr(view) || !r_responds(view, "layer")) return;
    uint64_t layer = r_msg2_main(view, "layer", 0, 0, 0, 0);
    if (!r_is_objc_ptr(layer)) return;
    if (r_responds(layer, "setCornerRadius:")) {
        ad_send_double(layer, "setCornerRadius:", radius);
    }
    if (maskedCorners && r_responds(layer, "setMaskedCorners:")) {
        r_msg2_main(layer, "setMaskedCorners:", maskedCorners, 0, 0, 0);
    }
    if (r_responds(layer, "setMasksToBounds:")) {
        r_msg2_main(layer, "setMasksToBounds:", 1, 0, 0, 0);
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
    uint64_t dim;       // full-screen dim button behind the sheet
    uint64_t blur;      // UIVisualEffectView frost (v14 re-framed)
    uint64_t tint;
    uint64_t scroll;
    uint64_t sheetScroll;  // v27 outer paging scroll carrying sheet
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
    // v13 sheet: stops short of the top (~10% of screen height),
    // rounded top corners, grabber bar (Butter). Sheet height is
    // screenH - topInset; JS opens it at y=topInset.
    double topInset = screenH * 0.10;
    double sheetH = screenH - topInset;

    uint64_t drawer = ad_make_view("UIView",
                                   (ADRect){0, screenH, screenW, sheetH});
    if (!r_is_objc_ptr(drawer)) return false;
    // v11: translucent frosted background like stock Spotlight.
    // v13 blur root cause: v11/v12 used UIBlurEffectStyle 22,
    // which is not systemMaterialDark (that is 18; 22 is past the
    // documented range and produced a clear effect on device --
    // Butter: no frost, no dimming, despite the installed log),
    // and the v12 black tint was framed only through ad_make_view's
    // raw-struct ad_set_frame, the same path that left the v9
    // drawer at 0x0. Now: style 18 (dark=2 fallback), strong
    // frames for blur AND tint, frame readbacks logged, and a
    // translucent dark drawer background underneath so the sheet
    // is dimmed even if the effect view fails.
    // v16: drawer bg fully clear + opaque off. v15 stacked bg
    // 0.55 under the blur, tint 0.35 over it, dim 0.45 behind
    // and systemMaterialDark -- visually opaque, no frost.
    ad_set_background_white_alpha(drawer, 0.0, 0.0);
    r_msg2_main(drawer, "setOpaque:", 0, 0, 0, 0);
    {
        uint64_t blurCls = ad_class_cached("UIBlurEffect");
        uint64_t effect = 0;
        if (r_is_objc_ptr(blurCls)) {
            effect = r_msg2_main(blurCls, "effectWithStyle:", 2, 0, 0, 0); // v18: UIBlurEffectStyleDark truly (v17 passed 16 ultra-thin material = grey)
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
            // v14 blur frame root cause: v13 set the frame BEFORE
            // addSubview into a drawer whose own frame was not yet
            // final, and the effect view read back 0x0 on device.
            // Add first, flexible autoresizing so it follows the
            // sheet bounds, then strong-frame and read back.
            r_msg2_main(blurView, "setHidden:", 0, 0, 0, 0);
            ad_send_double(blurView, "setAlpha:", 1.0);
            r_msg2_main(blurView, "setOpaque:", 0, 0, 0, 0);
            r_msg2_main(blurView, "setAutoresizingMask:", 18, 0, 0, 0);
            r_msg2_main(blurView, "setUserInteractionEnabled:", 0,
                        0, 0, 0);
            r_msg2_main(drawer, "addSubview:", blurView, 0, 0, 0);
            ad_set_frame_strong(blurView,
                                (ADRect){0, 0, screenW, sheetH});
            ad_log_frame("drawer blur after-add", blurView);
            out->blur = blurView;
            // v12: deepen the frost -- v11 blur let underlying
            // content read through. Black tint over the blur,
            // under the tiles.
            uint64_t tint = ad_make_view("UIView",
                                         (ADRect){0, 0, screenW, sheetH});
            if (r_is_objc_ptr(tint)) {
                ad_set_background_white_alpha(tint, 0.0, 0.0); // v17: no tint, pure blur
                r_msg2_main(tint, "setOpaque:", 0, 0, 0, 0);
                r_msg2_main(tint, "setAutoresizingMask:", 18, 0, 0, 0);
                r_msg2_main(tint, "setUserInteractionEnabled:", 0,
                            0, 0, 0);
                r_msg2_main(drawer, "addSubview:", tint, 0, 0, 0);
                ad_set_frame_strong(tint,
                                    (ADRect){0, 0, screenW, sheetH});
                ad_log_frame("drawer tint", tint);
                out->tint = tint;
            }
            ad_log_frame("drawer blur", blurView);
            printf("[AD] drawer blur background installed style=2 tint=0 dim=0.05 drawerbg=clear\n");
        } else {
            ad_set_background_white_alpha(drawer, 0.08, 0.97);
            printf("[AD] drawer blur unavailable; dark tint fallback\n");
        }
        fflush(stdout);
    }
    r_msg2_main(drawer, "setClipsToBounds:", 1, 0, 0, 0);
    // Rounded top corners only (CACornerMask minXMinY|maxXMinY).
    ad_set_layer_corner(drawer, 26.0, 1 | 2);
    // v9: fixed frame, no autoresizing -- flexible mask against a
    // resizing superview is what pushed the drawer offscreen in v8.
    r_msg2_main(drawer, "setAutoresizingMask:", 0, 0, 0, 0);
    ad_send_double(drawer, "setAlpha:", 1.0);
    r_msg2_main(drawer, "setHidden:", 1, 0, 0, 0);
    ad_set_frame_strong(drawer, (ADRect){0, screenH, screenW, sheetH});
    out->drawer = drawer;

    // Grabber bar: 36x5 pill, centered, near the sheet top.
    uint64_t grabber = ad_make_view("UIView",
        (ADRect){(screenW - 36) / 2.0, 9, 36, 5});
    if (r_is_objc_ptr(grabber)) {
        ad_set_frame_strong(grabber,
            (ADRect){(screenW - 36) / 2.0, 9, 36, 5});
        ad_set_background_white_alpha(grabber, 1.0, 0.35);
        ad_set_layer_corner(grabber, 2.5, 0);
        r_msg2_main(grabber, "setUserInteractionEnabled:", 0, 0, 0, 0);
        r_msg2_main(drawer, "addSubview:", grabber, 0, 0, 0);
        ad_log_frame("drawer grabber", grabber);
        ad_release(grabber);
    }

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

    // v13 dim: full-screen button behind the sheet. JS drives its
    // alpha from gesture progress; tapping the dimmed area above
    // the sheet posts the close command. Hosted in the window
    // before the drawer (see apply), alpha 0 + hidden when closed.
    {
        uint64_t UIButtonCls = ad_class_cached("UIButton");
        uint64_t dim = r_is_objc_ptr(UIButtonCls)
            ? r_msg2_main(UIButtonCls, "buttonWithType:", 0, 0, 0, 0) : 0;
        if (r_is_objc_ptr(dim)) {
            ad_set_frame_strong(dim, (ADRect){0, 0, screenW, screenH});
            ad_set_background_white_alpha(dim, 0.0, 1.0);
            ad_send_double(dim, "setAlpha:", 0.0);
            r_msg2_main(dim, "setHidden:", 1, 0, 0, 0);
            r_msg2_main(dim, "setAutoresizingMask:", 0, 0, 0, 0);
            uint64_t dimTargets = r_msg2_main(
                ad_class_cached("NSMutableArray"), "array", 0, 0, 0, 0);
            ad_add_invocation_action(dim,
                ad_int_invocation(out->cmdPanel, "setTag:",
                                  AD_CMD_CLOSE),
                dimTargets);
            ad_set_assoc_object(dim, kADActionTargetsKey, dimTargets);
            out->dim = dim;
        }
    }

    // Header. Stage 5 replaces the hint with a search field.
    uint64_t title = ad_make_view("UILabel",
                                  (ADRect){16, 24, screenW - 96, 28});
    if (r_is_objc_ptr(title)) {
        ad_configure_label(title, "App \xE6\x8A\xBD\xE5\xB1\x9C", 20, false);
        r_msg2_main(drawer, "addSubview:", title, 0, 0, 0);
        ad_release(title);
    }
    uint64_t hint = ad_make_view("UILabel",
                                 (ADRect){16, 24 + 26, screenW - 96, 18});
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
        ad_set_frame(closeBtn, (ADRect){screenW - 56, 24, 44, 44});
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
        (ADRect){0, 24 + AD_HEADER_H, screenW, sheetH - 24 - AD_HEADER_H});
    if (!r_is_objc_ptr(scroll)) return false;
    ad_set_background_white_alpha(scroll, 0.0, 0.0);
    r_msg2_main(scroll, "setOpaque:", 0, 0, 0, 0);
    r_msg2_main(scroll, "setShowsVerticalScrollIndicator:", 0, 0, 0, 0);
    r_msg2_main(scroll, "setAlwaysBounceVertical:", 1, 0, 0, 0);
    r_msg2_main(scroll, "setAutoresizingMask:", 0, 0, 0, 0);
    r_msg2_main(drawer, "addSubview:", scroll, 0, 0, 0);
    ad_set_frame_strong(scroll,
        (ADRect){0, 24 + AD_HEADER_H, screenW, sheetH - 24 - AD_HEADER_H});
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
            // v19: launch on a detached background thread.
            // workspace openApplicationWithBundleID: waits
            // ~11s synchronously (v16/v18 home freeze); on a
            // background thread that wait is harmless and the
            // activation XPC still lands on SpringBoard's main
            // run loop. Added last so hide actions run first.
            if (r_is_objc_ptr(workspace)) {
                uint64_t threadCls = ad_class_cached("NSThread");
                uint64_t launchSel = r_sel("openApplicationWithBundleID:");
                if (r_is_objc_ptr(threadCls) && launchSel) {
                    ADInvocationArg detachArgs[3] = {
                        { &launchSel, sizeof(launchSel) },
                        { &workspace, sizeof(workspace) },
                        { &bidStr, sizeof(bidStr) },
                    };
                    ad_add_invocation_action(tile,
                        ad_invocation(threadCls,
                            "detachNewThreadSelector:toTarget:withObject:",
                            detachArgs, 3),
                        targets);
                }
            }
            // v16: NO native launch here. v1-v15 scheduled
            // performSelector:openApplicationWithBundleID:
            // afterDelay:0.4 from the tap and the screen froze
            // (Butter, since v1) with no breadcrumb to pinpoint
            // it. The JS tick now opens after tap-pre/tap-hidden
            // crumbs + full hide + 2-tick wait (see appdrawer.js).
            (void)workspace;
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
    "// is ticked by NSTimer invocations kept alive with associated objects\n"
    "// until respring. It is NOT a QuickLoader script: there is no r_class /\n"
    "// r_msg bridge here, only the objects appdrawer.m exports via JSExport:\n"
    "//\n"
    "//   adDrawer        UIView   sheet container (frame y = slide offset;\n"
    "//                            open at topInset, closed at height)\n"
    "//   adDim           UIButton full-screen dim behind the sheet; alpha\n"
    "//                            follows gesture progress, tap closes\n"
    "//   adDrawerWindow  UIWindow drawer's own window (level 4, below the\n"
    "//                            switcher window at 5 so the system covers\n"
    "//                            it naturally); may be undefined on failure\n"
    "//   adScroll        UIScrollView\n"
    "//   adTiles         NSArray of tile UIControls, index-aligned with adData\n"
    "//   adMarkers       NSArray of pin-marker UIViews, index-aligned\n"
    "//   adHomePan       UIPanGestureRecognizer on the Dock view (v21)\n"
    "//   adDrawerPan     UIPanGestureRecognizer on the drawer view\n"
    "//   adHomeWindow    SBHomeScreenWindow (pan translation reference)\n"
    "//   adSwitcherWindow / adControlCenterWindow / adCoverSheetWindow\n"
    "//                   context windows for hide gates (scalar hidden/alpha)\n"
    "//   adDefaults      NSUserDefaults (SpringBoard's own domain)\n"
    "//   adApp           UIApplication (frontMostApp -> SBApplication)\n"
    "//   adCmd           UIView   command panel; .tag carries the command code\n"
    "//   adPending       UILabel  .text carries the pending bundle id\n"
    "//   adWorkspace     LSApplicationWorkspace (launch, v16)\n"
    "//   adData          NSString JSON {apps:[{bid,name,recentRank}]}\n"
    "//   adLayout        NSString JSON {cols,tileW,tileH,headerH,width,height}\n"
    "//\n"
    "// v16 (Butter, 2027-01-01): sheet/5-col/grabber finally right,\n"
    "// two old faults remain: (1) tapping an app froze the screen\n"
    "// (since v1; native tap hid the sheet then performSelector\n"
    "// openApplicationWithBundleID: afterDelay:0.4, no breadcrumbs, so\n"
    "// the freeze step was never pinpointed), (2) sheet fully opaque,\n"
    "// no frost despite blur hosted 402x787 style 18 (drawer bg 0.55\n"
    "// under blur + black tint 0.35 over it + dim 0.45 behind +\n"
    "// systemMaterialDark stacked to opaque). v16: launch moves to\n"
    "// the JS tick -- tap-pre crumb (sync), finishClosed, tap-hidden\n"
    "// crumb (sync), wait 2 ticks, open-pre crumb (sync),\n"
    "// adWorkspace.openApplicationWithBundleID, open-done crumb\n"
    "// (sync); repeat taps ignored while launching/cooling down.\n"
    "// Frost: native clears drawer bg, ultra-thin dark material,\n"
    "// tint 0.18; dim max 0.28 here.\n"
    "// v17: Butter: frost too grey -- want pure blur like the stock\n"
    "// app-switcher background, wallpaper colour showing through\n"
    "// blurred. Native now classic UIBlurEffectStyleDark (2), no\n"
    "// tint layer, dim max 0.10 here. Launch: v16 opened but froze\n"
    "// home ~11s -- LSApplicationWorkspace openApplicationWithBundleID\n"
    "// is synchronous on SpringBoard's main thread. v17 opens via\n"
    "// FBSSystemService openApplication:options:withResult: (async,\n"
    "// result block nil), workspace only as fallback; crumbs carry\n"
    "// dt ms from tap-pre so the next log times each step.\n"
    "// v27: Butter: v26 functional, still 60 Hz (log panFps=60,\n"
    "// animFps=62, animator idle) -- finger events cap scrub.\n"
    "// Sheet now lives in an outer paging UIScrollView content\n"
    "// (adSheetScroll, native): closed offset 0, open offset =\n"
    "// screen height, sheet content y = height+topInset. Release\n"
    "// converts the exact finger position to a scroll offset with\n"
    "// no jump, then setContentOffset:animated: runs the snap in\n"
    "// UIKit's native scroll animation (panel rate, no JS frames).\n"
    "// Outer scroll is scrollEnabled=NO (programmatic only) so the\n"
    "// inner app list and Dock/home touches are never stolen; when\n"
    "// open its frame shrinks to the sheet so dim tap still works.\n"
    "// v26: Butter: v25 slid half-way and stuck, home swipe stuck;\n"
    "// log panFps=58 (touch events themselves ~60), state closed.\n"
    "// Research: UIViewPropertyAnimator scrubbing is Apple's\n"
    "// interactive-sheet pattern (began: build+pause animator,\n"
    "// changed: fractionComplete, ended: continue spring), but its\n"
    "// animations BLOCK cannot be built from resident JS -- JSC\n"
    "// does not convert JS functions to ObjC blocks (JSExport docs:\n"
    "// only ObjC-origin blocks round-trip). Equivalent scrub here:\n"
    "// CASpringAnimation + dim CABasicAnimation paused via layer\n"
    "// speed=0, finger sets layer timeOffset = fraction*duration\n"
    "// (transform+dim scrubbed by render server), release restores\n"
    "// layer timing and continues with the native spring snap;\n"
    "// housekeeping tick also finishes a native snap past endMs so\n"
    "// it can never stick mid-way if the display link pauses.\n"
    "// v25: Butter: v24 functional but still no 120 Hz. Drawer runs\n"
    "// in SpringBoard, so Cyanide's Info.plist ProMotion key cannot\n"
    "// help, and every display-link frame crossed the JS bridge\n"
    "// (NSInvocation -> JSValue -> JSExport struct calls). Snap now\n"
    "// runs as a native CASpringAnimation on the drawer layer\n"
    "// (render-server interpolation, no per-frame JS); JS only sets\n"
    "// from/to/initialVelocity once and finishes state on settle.\n"
    "// Finger-following applies transform directly in the pan event\n"
    "// (no display-link coalescing cap), dim alpha throttled.\n"
    "// v24: Butter chose finger-following again; research (Apple\n"
    "// ProMotion doc): CADisplayLink preferredFrameRateRange\n"
    "// 80-120 preferred 120, add to .common, and Info.plist\n"
    "// CADisableMinimumFrameDurationOnPhone=true or >60 hints are\n"
    "// ignored on iPhone. Per-frame only transform/opacity\n"
    "// (compositor); frame/bounds triggers layout and drops frames.\n"
    "// Pan events only store pending offset; display link applies.\n"
    "// v23: Butter: v22 nothing happened again + home swipe stuck\n"
    "// returned. Log: switcherKey=true resident too (basis\n"
    "// key-window), orientation=null. Switcher auto-hide gate REMOVED\n"
    "// entirely (level-4 window is covered by system; bottom swipe\n"
    "// closes). Orientation from home window frame w/h. Home trigger\n"
    "// is now a UISwipeGestureRecognizer (up only) on the Dock view:\n"
    "// a pan recognizer there still recognized horizontal page\n"
    "// swipes starting on the Dock and made the system pan fail.\n"
    "// v22: Butter: v21 home/switcher normal again but nothing\n"
    "// happened on Dock swipe; landscape game bottom swipe crashed.\n"
    "// Log: dockFound=1, lastGesture home-trigger-open, state closed,\n"
    "// switcherWinHidden false alpha 1 at install baseline too --\n"
    "// SBMainSwitcherWindow is resident visible, so hidden/alpha can\n"
    "// never prove presentation on this build. Switcher gate now\n"
    "// only trusts isKeyWindow / a state candidate / a baseline that\n"
    "// started hidden-or-transparent and became visible; a resident\n"
    "// visible baseline is ignored (rather not hide than mis-hide\n"
    "// the opening animation). Signals record switcherShown +\n"
    "// switcherBasis + key windows + orientation. Pans refuse to\n"
    "// engage in landscape, off-home, CC/cover/switcher-up, or with\n"
    "// a front app. Transform now via setTransform: method (writable\n"
    "// property setters are unproven, v6 lesson).\n"
    "// v21: Butter: home page swipes and switcher cards stuck\n"
    "// half-way. Home pan was on the whole home window, so it\n"
    "// recognized every swipe and competed with system pans; also\n"
    "// breadcrumb synchronize() ran on every pan began/ended.\n"
    "// Native now attaches home pan to the Dock view only; JS\n"
    "// disables home pan while open/switcher-up, drawer pan only\n"
    "// while open, no sync crumbs on began/ended, horizontal abort\n"
    "// at 12pt. Trigger slide/bottom-close/launch untouched.\n"
    "// v20: Butter: tap launch instant, background OK, but slide\n"
    "// still 60 Hz. Finger-following setFrame every pan/display-link\n"
    "// frame forces layout of the sheet (blur + 149 tiles) on the main\n"
    "// thread. v20: trigger-style -- Dock swipe past a threshold starts\n"
    "// a spring that only moves the sheet's transform (compositor\n"
    "// translation, frame fixed at the open position, no per-frame\n"
    "// layout). Close animates the same way. Bottom-edge swipe up\n"
    "// while open (drawer or home pan, incl. system-gesture cancel)\n"
    "// shrinks it closed. Switcher gate added: tick now reads the\n"
    "// switcher window vs its install baseline and hides the drawer,\n"
    "// so it cannot linger under the switcher / on return home.\n"
    "// v19: background OK (Butter). Tap still froze home ~11s and\n"
    "// slide still felt 60 Hz. 11s matches v16 exactly, so the v18\n"
    "// launchApplicationWithIdentifier:suspended: either returned\n"
    "// false or blocks the same way, and the workspace sync fallback\n"
    "// then froze the main thread. v19: native tile action detaches\n"
    "// a background thread running workspace\n"
    "// openApplicationWithBundleID: (the sync wait happens off the\n"
    "// main thread; activation XPC still lands on SpringBoard's main\n"
    "// run loop), JS no longer opens synchronously at all, crumbs\n"
    "// record the path. Anim: CADisplayLink 80-120 Hz (paused when\n"
    "// idle) replaces the 1/120 NSTimer -- timer + JSValue call every\n"
    "// 8.3ms forever likely coalesced/saturated; display link is\n"
    "// vsync-driven and only runs during snap. FPS counters in\n"
    "// signals. Tile layout only when order dirty (149 setFrame on\n"
    "// every engage was start-of-slide jank).\n"
    "// v18: v17 still grey (native passed style 16, not 2) and tap\n"
    "// respringed via FBS. Native now truly UIBlurEffectStyleDark\n"
    "// (2), dim max 0.05 here; launch via SpringBoard's own\n"
    "// launchApplicationWithIdentifier:suspended:, workspace sync\n"
    "// only as last fallback. Anim timer 120 Hz (Butter: slide felt\n"
    "// 60 Hz on the 120 Hz panel).\n"
    "//\n"
    "// v15 (Butter, 2027-01-01): v14 opened/scrolled/closed without\n"
    "// respring, but UIScreen bounds came back landscape (874x402) at\n"
    "// Run time, so the sheet was 874 wide / 362 tall, tiles 175 wide\n"
    "// (2 visible columns), grabber off-screen at x=419. Native now\n"
    "// normalizes to portrait (width=min, height=max) in\n"
    "// ad_screen_size; JS repeats the guard on the layout JSON.\n"
    "//\n"
    "// v14 (Butter, 2027-01-01): v13 Dock swipe-up respringed instantly\n"
    "// and the breadcrumb never recorded it. Suspects vs v12, in order:\n"
    "// breadcrumb called adScrollOffsetY() (KVC valueForKeyPath on\n"
    "// contentOffset.y) even on the home pan; dim hidden toggled on\n"
    "// every pan event; breadcrumb written only after the first struct\n"
    "// location call and never synchronize()d. v14: breadcrumb first\n"
    "// (before any struct call) with synchronize on began/ended/first\n"
    "// engage, no KVC scroll read anywhere, dim alpha only per event\n"
    "// (hidden toggles on transitions), version marker in signals.\n"
    "//\n"
    "// v13 (Butter, 2027-01-01): iOS sheet style -- the drawer stops\n"
    "// short of the top (topInset ~10% of screen height), rounded top\n"
    "// corners, grabber bar; drag the grabber/header down to close, tap\n"
    "// the dimmed area above the sheet to close. Dim alpha follows\n"
    "// gesture progress. Gesture breadcrumbs (phase/offset) are written\n"
    "// to the debug defaults key on began/ended and throttled during\n"
    "// changed, so if SpringBoard resprings mid-gesture (once in v12\n"
    "// testing, while swiping down to close) the next Run's resident\n"
    "// report shows the last step reached.\n"
    "//\n"
    "// v12 direction change (Butter, 2027-01-01): pull-down Spotlight\n"
    "// triggering is abandoned -- v11 showed stock search first and the\n"
    "// drawer popping up over switcher/apps. The drawer now opens with a\n"
    "// swipe up starting on the Dock, following the finger 1:1 with iOS\n"
    "// rubber-band damping past the ends, snapping open/closed on release\n"
    "// by distance + velocity (damped-spring animation). Swipe down on\n"
    "// the open drawer (list at top) follows the finger back down.\n"
    "// Gesture recognizers target NSInvocations that call adHomePanEvent /\n"
    "// adDrawerPanEvent here on every movement event, so tracking is\n"
    "// event-driven, not tick-polled. Pan translation/velocity/location\n"
    "// are CGPoint struct returns via JSExport (officially supported\n"
    "// conversion; v2/v3's crash suspect was convertRect:toView: with a\n"
    "// CGRect arg+return, never a plain CGPoint return).\n"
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
    "var adLayoutCfg = { cols: 5, tileW: 72, tileH: 88, headerH: 56, width: 360, height: 780, topInset: 78 };\n"
    "var adState = { pinned: [], lastUsed: {} };\n"
    "var adQuery = '';\n"
    "var adOpen = false;\n"
    "var adOffset = -1;          // sheet frame y; topInset open, height closed\n"
    "var adDragging = null;      // 'open' | 'close' | null\n"
    "var adDragStartMs = 0;\n"
    "var adDragStartOffset = 0;\n"
    "var adDragEngaged = false;\n"
    "var adAnim = null;          // {x, v, target, lastMs}\n"
    "var adLastGesture = '';\n"
    "var adLastFrontBid = '';\n"
    "var adLastPinBid = '';\n"
    "var adLastPinMs = 0;\n"
    "var adDebugWritten = '';\n"
    "var adTickCount = 0;\n"
    "var adDragFromHeader = false;\n"
    "var adLastCrumbMs = 0;\n"
    "var adDimShown = false;\n"
    "var adLastDimAlpha = 0;\n"
    "var adPendingLaunch = null; // {bid, wait} ticks until open (v16)\n"
    "var adTapStartMs = 0; // v17 launch timing crumbs\n"
    "var adLaunchCooldownUntil = 0;\n"
    "var adLastSignals = {};\n"
    "var adLayoutDirty = true;\n"
    "var adAnimFps = 0;\n"
    "var adAnimFrames = 0;\n"
    "var adAnimFpsStartMs = 0;\n"
    "var adPanFps = 0;\n"
    "var adPanFrames = 0;\n"
    "var adPanFpsStartMs = 0;\n"
    "var adPendingOffset = null;\n"
    "var adBaselineCfg = null;\n"
    "var adDragFromBottom = false;\n"
    "var adScrub = null;         // {fraction, dur} CA scrub state (v26)\n"
    "var adSheetScrollOffset = 0; // outer scroll offset (v27)\n"
    "var adSheetFrameY = 0;       // outer scroll frame y (v27)\n"
    "function adHasSheetScroll() {\n"
    "  return typeof adSheetScroll !== 'undefined' && !!adSheetScroll;\n"
    "}\n"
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
    "  adLayoutDirty = false;\n"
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
    "// Heartbeat signals (scalar reads only): drawer state for the next\n"
    "// Run's resident report. Written on change or every 40 ticks; never\n"
    "// synchronize()d (v3 lesson: defaults write+sync 4x/s on the main\n"
    "// thread dragged SpringBoard down).\n"
    "function adWinHidden(obj) {\n"
    "  if (typeof obj === 'undefined' || !obj) return null;\n"
    "  try { return !!obj.hidden; } catch (e) { return null; }\n"
    "}\n"
    "\n"
    "function adWinAlpha(obj) {\n"
    "  if (typeof obj === 'undefined' || !obj) return null;\n"
    "  try {\n"
    "    var a = obj.alpha;\n"
    "    return (typeof a === 'number') ? Math.round(a * 100) / 100 : null;\n"
    "  } catch (e) { return null; }\n"
    "}\n"
    "\n"
    "// v22 switcher decision. Device log (v21): SBMainSwitcherWindow\n"
    "// baseline hidden=false alpha=1 while sitting on the home\n"
    "// screen -- the window is resident visible, so hidden/alpha\n"
    "// alone can NEVER prove the switcher is presented here, and a\n"
    "// gate trusting them mis-hides the drawer the moment it opens.\n"
    "// Trust, in order: switcher window is key, a switcher-state\n"
    "// candidate BOOL, or a baseline that started hidden/transparent\n"
    "// and became visible. Resident-visible baseline = ignored.\n"
    "function adWinKey(obj) {\n"
    "  if (typeof obj === 'undefined' || !obj) return null;\n"
    "  try { return !!obj.isKeyWindow; } catch (e) { return null; }\n"
    "}\n"
    "function adOrientation() {\n"
    "  // v23: statusBarOrientation read null on device (v22 log).\n"
    "  // Home window frame follows interface orientation: w>h is\n"
    "  // landscape. Struct frame read only on gesture/tick signals.\n"
    "  try {\n"
    "    if (typeof adHomeWindow !== 'undefined' && adHomeWindow) {\n"
    "      var f = adHomeWindow.frame;\n"
    "      if (f && f.size && typeof f.size.width === 'number' &&\n"
    "          typeof f.size.height === 'number' &&\n"
    "          f.size.width > 0 && f.size.height > 0) {\n"
    "        return f.size.width > f.size.height ? 3 : 1;\n"
    "      }\n"
    "    }\n"
    "  } catch (e) {}\n"
    "  try {\n"
    "    if (typeof adApp !== 'undefined' && adApp &&\n"
    "        typeof adApp.statusBarOrientation === 'number') {\n"
    "      return adApp.statusBarOrientation;\n"
    "    }\n"
    "  } catch (e) {}\n"
    "  return null;\n"
    "}\n"
    "function adSwitcherStateShown() {\n"
    "  if (typeof adSwitcherState === 'undefined' || !adSwitcherState) {\n"
    "    return null;\n"
    "  }\n"
    "  var names = ['isMainSwitcherVisible', 'mainSwitcherVisible',\n"
    "    'isSwitcherVisible', 'isAppSwitcherShowing',\n"
    "    'appSwitcherShowing', 'isVisible'];\n"
    "  var saw = false;\n"
    "  for (var i = 0; i < names.length; i++) {\n"
    "    try {\n"
    "      var v = adSwitcherState[names[i]];\n"
    "      if (typeof v === 'boolean') {\n"
    "        saw = true;\n"
    "        if (v) return true;\n"
    "      }\n"
    "    } catch (e) {}\n"
    "  }\n"
    "  return saw ? false : null;\n"
    "}\n"
    "function adSwitcherDecision(sig) {\n"
    "  // v23: gate removed. SBMainSwitcherWindow is resident\n"
    "  // visible AND resident key on this build (v21/v22 logs), so\n"
    "  // no window signal can prove presentation; trusting any of\n"
    "  // them mis-hides the drawer. Level 4 sits below switcher(5)/\n"
    "  // cover/CC, system covers it; bottom swipe closes manually.\n"
    "  return { shown: false, basis: 'gate-removed' };\n"
    "}\n"
    "function adSwitcherShown(sig) {\n"
    "  return adSwitcherDecision(sig).shown;\n"
    "}\n"
    "// v22 gesture context guard: pans engage only portrait, on the\n"
    "// home screen, nothing else presented, no front app. Landscape\n"
    "// game bottom swipes must never reach the drawer (v21 crash).\n"
    "function adGestureContextOK() {\n"
    "  var ori = adOrientation();\n"
    "  if (ori === 3 || ori === 4) return false;\n"
    "  if (adLastFrontBid &&\n"
    "      adLastFrontBid !== 'com.apple.springboard') return false;\n"
    "  if ((typeof adHomeWindow !== 'undefined') &&\n"
    "      adWinHidden(adHomeWindow) === true) return false;\n"
    "  if ((typeof adControlCenterWindow !== 'undefined') &&\n"
    "      adWinHidden(adControlCenterWindow) === false) return false;\n"
    "  if ((typeof adCoverSheetWindow !== 'undefined') &&\n"
    "      adWinHidden(adCoverSheetWindow) === false) return false;\n"
    "  return true;\n"
    "}\n"
    "\n"
    "function adWriteSignals() {\n"
    "  var signals = {\n"
    "    v: 29,\n"
    "    tick: adTickCount,\n"
    "    state: adDragging ? 'drag-' + adDragging\n"
    "      : (adAnim ? 'anim' : (adOpen ? 'open' : 'closed')),\n"
    "    offset: Math.round(adOffset),\n"
    "    front: adLastFrontBid,\n"
    "    lastGesture: adLastGesture,\n"
    "    drawerHidden: adWinHidden(adDrawer),\n"
    "    windowHidden: (typeof adDrawerWindow !== 'undefined')\n"
    "      ? adWinHidden(adDrawerWindow) : null,\n"
    "    homeWinHidden: (typeof adHomeWindow !== 'undefined')\n"
    "      ? adWinHidden(adHomeWindow) : null,\n"
    "    ccWinHidden: (typeof adControlCenterWindow !== 'undefined')\n"
    "      ? adWinHidden(adControlCenterWindow) : null,\n"
    "    coverWinHidden: (typeof adCoverSheetWindow !== 'undefined')\n"
    "      ? adWinHidden(adCoverSheetWindow) : null,\n"
    "    switcherWinHidden: (typeof adSwitcherWindow !== 'undefined')\n"
    "      ? adWinHidden(adSwitcherWindow) : null,\n"
    "    switcherWinAlpha: adWinAlpha(\n"
    "      (typeof adSwitcherWindow !== 'undefined')\n"
    "        ? adSwitcherWindow : null),\n"
    "    switcherKey: (typeof adSwitcherWindow !== 'undefined')\n"
    "      ? adWinKey(adSwitcherWindow) : null,\n"
    "    homeKey: (typeof adHomeWindow !== 'undefined')\n"
    "      ? adWinKey(adHomeWindow) : null,\n"
    "    ccKey: (typeof adControlCenterWindow !== 'undefined')\n"
    "      ? adWinKey(adControlCenterWindow) : null,\n"
    "    coverKey: (typeof adCoverSheetWindow !== 'undefined')\n"
    "      ? adWinKey(adCoverSheetWindow) : null,\n"
    "    orientation: adOrientation(),\n"
    "    baseSwitcherHidden: (adBaselineCfg &&\n"
    "      typeof adBaselineCfg.switcherHidden === 'boolean')\n"
    "      ? adBaselineCfg.switcherHidden : null,\n"
    "    baseSwitcherAlpha: (adBaselineCfg &&\n"
    "      typeof adBaselineCfg.switcherAlpha === 'number')\n"
    "      ? adBaselineCfg.switcherAlpha : null,\n"
    "    tileCount: adApps.length,\n"
    "    animFps: adAnimFps,\n"
    "    panFps: adPanFps,\n"
    "    nativeAnim: (typeof adSpringAnim !== 'undefined' && !!adSpringAnim),\n"
    "    animatorState: adScrub ? 'scrubbing'\n"
    "      : (adAnim ? (adAnim.scroll ? 'scroll' : 'animating') : 'idle'),\n"
    "    animatorFraction: adScrub\n"
    "      ? Math.round(adScrub.fraction * 1000) / 1000 : null,\n"
    "    sheetScroll: adHasSheetScroll(),\n"
    "    sheetScrollOffset: Math.round(adSheetScrollOffset),\n"
    "    stockLibrary: (typeof adLibraryVC !== 'undefined' && !!adLibraryVC),\n"
    "    stockStep: adStockStep,\n"
    "    presentingSearch: adStockPresentingSearch(),\n"
    "    searchState: adStockSearchState()\n"
    "  };\n"
    "  var swDecision = adSwitcherDecision(signals);\n"
    "  signals.switcherShown = swDecision.shown;\n"
    "  signals.switcherBasis = swDecision.basis;\n"
    "  adLastSignals = signals;\n"
    "  var debugObj = {};\n"
    "  for (var dk in signals) {\n"
    "    if (dk !== 'tick') debugObj[dk] = signals[dk];\n"
    "  }\n"
    "  var debug = JSON.stringify(debugObj);\n"
    "  if (debug !== adDebugWritten || adTickCount % 40 === 0) {\n"
    "    adDebugWritten = debug;\n"
    "    try {\n"
    "      adDefaults.setObjectForKey(JSON.stringify(signals), AD_DEBUG_KEY);\n"
    "    } catch (e) {}\n"
    "  }\n"
    "  return signals;\n"
    "}\n"
    "\n"
    "// v14: gesture breadcrumb into the same debug key. Written BEFORE\n"
    "// any struct pan call on began, and synchronize()d on began/ended/\n"
    "// first-engage so a mid-gesture respring leaves the last step in\n"
    "// defaults for the next Run's resident report. No scroll KVC read\n"
    "// (v13 suspect). Changed crumbs stay throttled + unsynchronized.\n"
    "function adBreadcrumb(phase, sync, bid) {\n"
    "  var now = Date.now();\n"
    "  if (phase === 'changed' && now - adLastCrumbMs < 250) return;\n"
    "  adLastCrumbMs = now;\n"
    "  try {\n"
    "    adDefaults.setObjectForKey(JSON.stringify({\n"
    "      v: 26,\n"
    "      crumb: phase,\n"
    "      state: adDragging ? 'drag-' + adDragging\n"
    "        : (adAnim ? 'anim' : (adOpen ? 'open' : 'closed')),\n"
    "      offset: Math.round(adOffset),\n"
    "      fromHeader: adDragFromHeader,\n"
    "      bid: bid || '',\n"
    "      dt: adTapStartMs ? now - adTapStartMs : 0,\n"
    "      ms: now\n"
    "    }), AD_DEBUG_KEY);\n"
    "    if (sync) adDefaults.synchronize();\n"
    "  } catch (e) {}\n"
    "}\n"
    "\n"
    "function adRecordUse(bid) {\n"
    "  if (!bid) return;\n"
    "  adLayoutDirty = true;\n"
    "  adState.lastUsed[bid] = Date.now();\n"
    "  adSaveState();\n"
    "}\n"
    "\n"
    "function adTogglePin(bid) {\n"
    "  adLayoutDirty = true;\n"
    "  var at = adState.pinned.indexOf(bid);\n"
    "  if (at >= 0) adState.pinned.splice(at, 1);\n"
    "  else adState.pinned.push(bid);\n"
    "  adSaveState(true);\n"
    "  adLayoutTiles();\n"
    "}\n"
    "\n"
    "// Stage 5 interface: search field will call this on every keystroke.\n"
    "function adSetSearchQuery(query) {\n"
    "  adLayoutDirty = true;\n"
    "  adQuery = query ? String(query) : '';\n"
    "  adLayoutTiles();\n"
    "}\n"
    "\n"
    "// Stage 6 interface: drag-reorder applies to the pinned section (the\n"
    "// unpinned section is always last-used order by spec).\n"
    "function adMovePinned(bid, toIndex) {\n"
    "  adLayoutDirty = true;\n"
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
    "// --- Drawer presentation: offset-driven, finger-following --------\n"
    "// adOffset is the sheet frame's y: topInset fully open (sheet\n"
    "// stops short of the top, iOS sheet style), height fully closed\n"
    "// (below the screen). Dragging sets it 1:1 from the pan\n"
    "// translation; past either end iOS rubber-band damping applies\n"
    "// (the scroll-view overscroll curve, c = 0.55):\n"
    "//   damped(x) = sign(x) * (|x| * d * c) / (d + c * |x|)\n"
    "// Release snaps with a damped spring (stiffness 180, damping ratio\n"
    "// 0.86) seeded with the gesture velocity, integrated in adAnimTick\n"
    "// at 60 Hz; the housekeeping tick stays at 4 Hz.\n"
    "\n"
    "function adHeight() { return adLayoutCfg.height || 780; }\n"
    "function adOpenOffset() {\n"
    "  var t = adLayoutCfg.topInset;\n"
    "  return (typeof t === 'number' && t > 0) ? t : Math.round(adHeight() * 0.10);\n"
    "}\n"
    "// 0 closed .. 1 fully open, for the dim alpha.\n"
    "function adProgress(offset) {\n"
    "  var span = adHeight() - adOpenOffset();\n"
    "  if (span <= 0) return 0;\n"
    "  var p = (adHeight() - offset) / span;\n"
    "  if (p < 0) p = 0;\n"
    "  if (p > 1) p = 1;\n"
    "  return p;\n"
    "}\n"
    "\n"
    "function adRubberBand(x, dimension) {\n"
    "  var c = 0.55;\n"
    "  var ax = Math.abs(x);\n"
    "  var damped = (ax * dimension * c) / (dimension + c * ax);\n"
    "  return x < 0 ? -damped : damped;\n"
    "}\n"
    "\n"
    "// Raw (undamped) offset -> displayed offset with damping past ends.\n"
    "function adDampedOffset(raw) {\n"
    "  var h = adHeight();\n"
    "  var open = adOpenOffset();\n"
    "  if (raw < open) {\n"
    "    // Cap over-pull so the grabber never leaves the screen.\n"
    "    var over = adRubberBand(raw - open, h);\n"
    "    return open + (over < -44 ? -44 : over);\n"
    "  }\n"
    "  if (raw > h) return h + adRubberBand(raw - h, h);\n"
    "  return raw;\n"
    "}\n"
    "\n"
    "function adApplyOffset(displayOffset) {\n"
    "  adOffset = displayOffset;\n"
    "  // v20: frame stays at the open position; only the transform\n"
    "  // translates. setFrame per frame relaid out blur+tiles and\n"
    "  // capped the slide at 60 Hz; transform is compositor-only.\n"
    "  // v27: sheet is outer-scroll content at y=height+topInset;\n"
    "  // screen y = frameY + contentY + ty - scrollOffset.\n"
    "  var ty = adHasSheetScroll()\n"
    "    ? displayOffset - (adHeight() + adOpenOffset())\n"
    "        + adSheetScrollOffset - adSheetFrameY\n"
    "    : displayOffset - adOpenOffset();\n"
    "  try {\n"
    "    // v22: method, not writable-property setter (unproven, v6).\n"
    "    adDrawer.setTransform({ a: 1, b: 0, c: 0, d: 1, tx: 0, ty: ty });\n"
    "  } catch (e) {\n"
    "    var frame = { x: 0, y: adHasSheetScroll()\n"
    "                    ? adHeight() + adOpenOffset() : displayOffset,\n"
    "                  width: adLayoutCfg.width,\n"
    "                  height: adHeight() - adOpenOffset() };\n"
    "    try { adDrawer.setFrame(frame); }\n"
    "    catch (e2) { try { adDrawer.frame = frame; } catch (e3) {} }\n"
    "  }\n"
    "  // Dim follows the gesture: open amount = darkness.\n"
    "  if (typeof adDim !== 'undefined' && adDim) {\n"
    "    var p = adProgress(displayOffset);\n"
    "    var dimA = p * 0.05;\n"
    "    if (Math.abs(dimA - (adLastDimAlpha || 0)) > 0.002 ||\n"
    "        dimA === 0 || dimA >= 0.05) {\n"
    "      adLastDimAlpha = dimA;\n"
    "      try { adDim.setAlpha(dimA); } catch (e) {}\n"
    "    }\n"
    "    var showDim = p > 0.001;\n"
    "    if (showDim !== adDimShown) {\n"
    "      adDimShown = showDim;\n"
    "      adSetHidden(adDim, !showDim);\n"
    "    }\n"
    "  }\n"
    "}\n"
    "\n"
    "function adSetWindowVisible(visible, interactive) {\n"
    "  if (typeof adDrawerWindow === 'undefined' || !adDrawerWindow) return;\n"
    "  if (visible) {\n"
    "    adSetHidden(adDrawerWindow, false);\n"
    "    try { adDrawerWindow.setAlpha(1); } catch (e) {}\n"
    "  }\n"
    "  try {\n"
    "    adDrawerWindow.setUserInteractionEnabled(!!interactive);\n"
    "  } catch (e) {}\n"
    "  if (!visible) adSetHidden(adDrawerWindow, true);\n"
    "}\n"
    "\n"
    "function adBeginPresenting(resetScroll) {\n"
    "  if (adLayoutDirty) adLayoutTiles();\n"
    "  if (adHasSheetScroll()) {\n"
    "    // Full-screen frame during drag/transition; shrinks to the\n"
    "    // sheet in adFinishOpen so the dim above stays tappable.\n"
    "    adSheetFrameY = 0;\n"
    "    try {\n"
    "      adSheetScroll.setFrame({ x: 0, y: 0,\n"
    "                               width: adLayoutCfg.width,\n"
    "                               height: adHeight() });\n"
    "    } catch (e) {}\n"
    "    if (resetScroll) {\n"
    "      adSheetScrollOffset = 0;\n"
    "      try { adSheetScroll.contentOffset = { x: 0, y: 0 }; }\n"
    "      catch (e) {}\n"
    "    }\n"
    "  }\n"
    "  try {\n"
    "    adDrawer.setFrame({ x: 0, y: adHasSheetScroll()\n"
    "                          ? adHeight() + adOpenOffset()\n"
    "                          : adOpenOffset(),\n"
    "                        width: adLayoutCfg.width,\n"
    "                        height: adHeight() - adOpenOffset() });\n"
    "  } catch (e) {}\n"
    "  try { adScroll.contentOffset = { x: 0, y: 0 }; } catch (e) {}\n"
    "  adSetHidden(adDrawer, false);\n"
    "  try { adDrawer.setAlpha(1); } catch (e) {}\n"
    "  adSetWindowVisible(true, false);\n"
    "}\n"
    "\n"
    "// v21: pans must never compete with system gestures. Home pan\n"
    "// lives on the Dock view (native side) and is disabled while the\n"
    "// drawer is open or the switcher is up; drawer pan is enabled\n"
    "// only while open. A recognizer on the whole home window stole\n"
    "// page/switcher swipes in v20 (stuck half-way).\n"
    "function adSetPanEnabled(pan, on) {\n"
    "  try { if (pan) pan.setEnabled(!!on); } catch (e) {}\n"
    "}\n"
    "function adRestorePans() {\n"
    "  adSetPanEnabled(typeof adHomePan !== 'undefined' ? adHomePan : null, !adOpen);\n"
    "  adSetPanEnabled(typeof adDrawerPan !== 'undefined' ? adDrawerPan : null, adOpen);\n"
    "}\n"
    "\n"
    "function adRestoreLayerTiming() {\n"
    "  try { adDrawer.layer.setSpeed(1); } catch (e) {}\n"
    "  try { adDrawer.layer.setTimeOffset(0); } catch (e) {}\n"
    "  try { adDrawer.layer.setBeginTime(0); } catch (e) {}\n"
    "  try { adDim.layer.setSpeed(1); } catch (e) {}\n"
    "  try { adDim.layer.setTimeOffset(0); } catch (e) {}\n"
    "  try { adDim.layer.setBeginTime(0); } catch (e) {}\n"
    "}\n"
    "function adRemoveNativeAnim() {\n"
    "  adScrub = null;\n"
    "  try { adDrawer.layer.removeAnimationForKey('adSlide'); } catch (e) {}\n"
    "  try { adDim.layer.removeAnimationForKey('adDimFade'); } catch (e) {}\n"
    "  adRestoreLayerTiming();\n"
    "}\n"
    "// v26 scrub: paused CA animations, finger drives fraction via\n"
    "// layer timeOffset (PropertyAnimator fractionComplete pattern,\n"
    "// block-free). Animation always runs closed->open; fraction is\n"
    "// open progress, so close drags scrub it backwards.\n"
    "function adBeginScrub() {\n"
    "  if (adScrub) return true;\n"
    "  if (typeof adSpringAnim === 'undefined' || !adSpringAnim) return false;\n"
    "  try {\n"
    "    var span = adHeight() - adOpenOffset();\n"
    "    if (adHasSheetScroll() && adSheetFrameY === 0) {\n"
    "      // Dragging from closed: ty runs -topInset .. -height.\n"
    "      adSpringAnim.setFromValue(-adOpenOffset());\n"
    "      adSpringAnim.setToValue(-adHeight());\n"
    "    } else {\n"
    "      adSpringAnim.setFromValue(span);\n"
    "      adSpringAnim.setToValue(0);\n"
    "    }\n"
    "    adSpringAnim.setInitialVelocity(0);\n"
    "    var dur = adSpringAnim.settlingDuration;\n"
    "    if (!(dur > 0.05 && dur < 3)) dur = 0.6;\n"
    "    adSpringAnim.setDuration(dur);\n"
    "    adSpringAnim.setFillMode('both');\n"
    "    adSpringAnim.setRemovedOnCompletion(false);\n"
    "    adDrawer.layer.setSpeed(0);\n"
    "    adDrawer.layer.setBeginTime(0);\n"
    "    adDrawer.layer.addAnimationForKey(adSpringAnim, 'adSlide');\n"
    "    if (typeof adDimAnim !== 'undefined' && adDimAnim &&\n"
    "        typeof adDim !== 'undefined' && adDim) {\n"
    "      adDimAnim.setFromValue(0);\n"
    "      adDimAnim.setToValue(0.05);\n"
    "      adDimAnim.setDuration(dur);\n"
    "      adDimAnim.setFillMode('both');\n"
    "      adDimAnim.setRemovedOnCompletion(false);\n"
    "      adDim.layer.setSpeed(0);\n"
    "      adDim.layer.setBeginTime(0);\n"
    "      adDim.layer.addAnimationForKey(adDimAnim, 'adDimFade');\n"
    "      adSetHidden(adDim, false);\n"
    "      adDimShown = true;\n"
    "    }\n"
    "    adScrub = { fraction: adProgress(adOffset), dur: dur };\n"
    "    adScrubApply(adOffset);\n"
    "    return true;\n"
    "  } catch (e) { adScrub = null; adRestoreLayerTiming(); return false; }\n"
    "}\n"
    "function adScrubApply(displayOffset) {\n"
    "  adOffset = displayOffset;\n"
    "  if (!adScrub) { adApplyOffset(displayOffset); return; }\n"
    "  var f = adProgress(displayOffset);\n"
    "  adScrub.fraction = f;\n"
    "  try { adDrawer.layer.setTimeOffset(f * adScrub.dur); } catch (e) {}\n"
    "  try { adDim.layer.setTimeOffset(f * adScrub.dur); } catch (e) {}\n"
    "  adLastDimAlpha = f * 0.05;\n"
    "}\n"
    "function adEndScrub() {\n"
    "  if (!adScrub) return;\n"
    "  var off = adOffset;\n"
    "  adRemoveNativeAnim();\n"
    "  adApplyOffset(off);\n"
    "}\n"
    "function adFinishClosed() {\n"
    "  adRemoveNativeAnim();\n"
    "  if (adHasSheetScroll()) {\n"
    "    adSheetFrameY = 0;\n"
    "    adSheetScrollOffset = 0;\n"
    "    try {\n"
    "      adSheetScroll.setFrame({ x: 0, y: 0,\n"
    "                               width: adLayoutCfg.width,\n"
    "                               height: adHeight() });\n"
    "      adSheetScroll.contentOffset = { x: 0, y: 0 };\n"
    "    } catch (e) {}\n"
    "  }\n"
    "  adOpen = false;\n"
    "  adAnim = null;\n"
    "  adDragging = null;\n"
    "  adApplyOffset(adHeight());\n"
    "  adSetHidden(adDrawer, true);\n"
    "  adSetWindowVisible(false, false);\n"
    "  try { adScroll.setScrollEnabled(true); } catch (e) {}\n"
    "  adRestorePans();\n"
    "}\n"
    "\n"
    "function adFinishOpen() {\n"
    "  adRemoveNativeAnim();\n"
    "  adOpen = true;\n"
    "  if (adHasSheetScroll()) {\n"
    "    // Shrink outer frame to the sheet: dim area above remains\n"
    "    // tappable, inner list scroll untouched (outer disabled).\n"
    "    adSheetFrameY = adOpenOffset();\n"
    "    adSheetScrollOffset = adHeight() + adOpenOffset();\n"
    "    try {\n"
    "      adSheetScroll.setFrame({ x: 0, y: adOpenOffset(),\n"
    "                               width: adLayoutCfg.width,\n"
    "                               height: adHeight() - adOpenOffset() });\n"
    "      adSheetScroll.contentOffset =\n"
    "        { x: 0, y: adHeight() + adOpenOffset() };\n"
    "    } catch (e) {}\n"
    "  }\n"
    "  try {\n"
    "    adDrawer.setFrame({ x: 0, y: adHasSheetScroll()\n"
    "                          ? adHeight() + adOpenOffset()\n"
    "                          : adOpenOffset(),\n"
    "                        width: adLayoutCfg.width,\n"
    "                        height: adHeight() - adOpenOffset() });\n"
    "  } catch (e) {}\n"
    "  adAnim = null;\n"
    "  adDragging = null;\n"
    "  adApplyOffset(adOpenOffset());\n"
    "  adSetHidden(adDrawer, false);\n"
    "  adSetWindowVisible(true, true);\n"
    "  try { adScroll.setScrollEnabled(true); } catch (e) {}\n"
    "  adRestorePans();\n"
    "}\n"
    "\n"
    "// Snap decision on release: distance past 140pt or a fling faster\n"
    "// than 450pt/s in the opening/closing direction wins; otherwise\n"
    "// settle back to whichever end is nearer.\n"
    "function adSnapTarget(dragKind, translationY, velocityY, rawOffset) {\n"
    "  var open = adOpenOffset();\n"
    "  if (dragKind === 'open') {\n"
    "    if (translationY < -140 || velocityY < -450) return open;\n"
    "    if (translationY > -40 && velocityY > -120) return adHeight();\n"
    "  } else {\n"
    "    if (translationY > 140 || velocityY > 450) return adHeight();\n"
    "    if (translationY < 40 && velocityY < 120) return open;\n"
    "  }\n"
    "  return rawOffset < (open + adHeight()) / 2 ? open : adHeight();\n"
    "}\n"
    "\n"
    "function adSetDisplayLinkPaused(paused) {\n"
    "  try {\n"
    "    if (typeof adDisplayLink !== 'undefined' && adDisplayLink) {\n"
    "      adDisplayLink.setPaused(!!paused);\n"
    "    }\n"
    "  } catch (e) {}\n"
    "}\n"
    "\n"
    "function adStartSnap(target, velocityY) {\n"
    "  adEndScrub();\n"
    "  adDragging = null;\n"
    "  adAnimFrames = 0;\n"
    "  adAnimFpsStartMs = Date.now();\n"
    "  if (target === adOpenOffset()) adBeginPresenting();\n"
    "  // v27 scroll snap: exact finger position -> scroll offset\n"
    "  // (no jump), then UIKit animates the rest natively.\n"
    "  if (adHasSheetScroll()) {\n"
    "    try {\n"
    "      var curDisplay = adOffset;\n"
    "      adBeginPresenting(false);\n"
    "      var exact = adHeight() + adOpenOffset() - curDisplay;\n"
    "      if (exact < 0) exact = 0;\n"
    "      if (exact > adHeight()) exact = adHeight();\n"
    "      adSheetScroll.contentOffset = { x: 0, y: exact };\n"
    "      adSheetScrollOffset = exact;\n"
    "      adSheetFrameY = 0;\n"
    "      adApplyOffset(curDisplay);  // ty back to 0 at exact offset\n"
    "      adSetHidden(adDrawer, false);\n"
    "      adSetWindowVisible(true, false);\n"
    "      if (typeof adDimAnim !== 'undefined' && adDimAnim &&\n"
    "          typeof adDim !== 'undefined' && adDim) {\n"
    "        adDimAnim.setFromValue(adProgress(curDisplay) * 0.05);\n"
    "        adDimAnim.setToValue(adProgress(target) * 0.05);\n"
    "        adDimAnim.setDuration(0.35);\n"
    "        adDimAnim.setFillMode('both');\n"
    "        adDimAnim.setRemovedOnCompletion(false);\n"
    "        adSetHidden(adDim, false);\n"
    "        adDimShown = true;\n"
    "        adDim.layer.addAnimationForKey(adDimAnim, 'adDimFade');\n"
    "      }\n"
    "      var targetOffset = target === adOpenOffset() ? adHeight() : 0;\n"
    "      adSheetScroll.setContentOffsetAnimated(\n"
    "        { x: 0, y: targetOffset }, true);\n"
    "      adSheetScrollOffset = targetOffset;\n"
    "      adOffset = target;\n"
    "      adAnim = { x: target, v: 0, target: target, native: true,\n"
    "                 scroll: true, endMs: Date.now() + 550,\n"
    "                 lastMs: Date.now() };\n"
    "      adSetDisplayLinkPaused(false);\n"
    "      return;\n"
    "    } catch (e) {}\n"
    "  }\n"
    "  // v25 native snap: CASpringAnimation interpolates\n"
    "  // transform.translation.y in the render server at panel\n"
    "  // rate; no JS per frame. Model values jump to target now,\n"
    "  // presentation follows the spring. JS finishes state when\n"
    "  // settlingDuration elapses (display link only checks time).\n"
    "  if (typeof adSpringAnim !== 'undefined' && adSpringAnim) {\n"
    "    try {\n"
    "      var fromTy = adOffset - adOpenOffset();\n"
    "      var toTy = target - adOpenOffset();\n"
    "      var dist = toTy - fromTy;\n"
    "      adSpringAnim.setFromValue(fromTy);\n"
    "      adSpringAnim.setToValue(toTy);\n"
    "      adSpringAnim.setInitialVelocity(\n"
    "        dist !== 0 ? (velocityY || 0) / dist : 0);\n"
    "      var dur = adSpringAnim.settlingDuration;\n"
    "      if (!(dur > 0.05 && dur < 3)) dur = 0.6;\n"
    "      adSpringAnim.setDuration(dur);\n"
    "      adSpringAnim.setFillMode('both');\n"
    "      adSpringAnim.setRemovedOnCompletion(false);\n"
    "      if (typeof adDimAnim !== 'undefined' && adDimAnim &&\n"
    "          typeof adDim !== 'undefined' && adDim) {\n"
    "        adDimAnim.setFromValue(adProgress(adOffset) * 0.05);\n"
    "        adDimAnim.setToValue(adProgress(target) * 0.05);\n"
    "        adDimAnim.setDuration(dur);\n"
    "        adDimAnim.setFillMode('both');\n"
    "        adDimAnim.setRemovedOnCompletion(false);\n"
    "        adDim.layer.addAnimationForKey(adDimAnim, 'adDimFade');\n"
    "      }\n"
    "      adDrawer.layer.addAnimationForKey(adSpringAnim, 'adSlide');\n"
    "      adApplyOffset(target);\n"
    "      adAnim = { x: target, v: 0, target: target, native: true,\n"
    "                 endMs: Date.now() + dur * 1000,\n"
    "                 lastMs: Date.now() };\n"
    "      adSetDisplayLinkPaused(false);\n"
    "      return;\n"
    "    } catch (e) {}\n"
    "  }\n"
    "  adSetDisplayLinkPaused(false);\n"
    "  adAnim = { x: adOffset, v: velocityY || 0, target: target,\n"
    "             lastMs: Date.now() };\n"
    "}\n"
    "\n"
    "function adAnimTick() {\n"
    "  if (adDragging) {\n"
    "    // v25: pan events apply transform directly; display link\n"
    "    // stays paused during drag so it cannot cap the rate.\n"
    "    adSetDisplayLinkPaused(true);\n"
    "    return 'dragging';\n"
    "  }\n"
    "  if (adAnim && adAnim.native) {\n"
    "    adAnimFrames++;\n"
    "    var nNow = Date.now();\n"
    "    if (adAnimFpsStartMs && nNow - adAnimFpsStartMs >= 500) {\n"
    "      adAnimFps = Math.round(adAnimFrames * 1000 /\n"
    "                             (nNow - adAnimFpsStartMs));\n"
    "      adAnimFrames = 0;\n"
    "      adAnimFpsStartMs = nNow;\n"
    "    }\n"
    "    if (nNow >= adAnim.endMs) {\n"
    "      var nTarget = adAnim.target;\n"
    "      if (nTarget === adOpenOffset()) adFinishOpen();\n"
    "      else adFinishClosed();\n"
    "      adSetDisplayLinkPaused(true);\n"
    "      return 'settled-native';\n"
    "    }\n"
    "    return 'animating-native';\n"
    "  }\n"
    "  if (!adAnim) {\n"
    "    adSetDisplayLinkPaused(true);\n"
    "    return 'idle';\n"
    "  }\n"
    "  adAnimFrames++;\n"
    "  var fpsNow = Date.now();\n"
    "  if (adAnimFpsStartMs && fpsNow - adAnimFpsStartMs >= 500) {\n"
    "    adAnimFps = Math.round(adAnimFrames * 1000 /\n"
    "                           (fpsNow - adAnimFpsStartMs));\n"
    "    adAnimFrames = 0;\n"
    "    adAnimFpsStartMs = fpsNow;\n"
    "  }\n"
    "  var now = Date.now();\n"
    "  var dt = (now - adAnim.lastMs) / 1000;\n"
    "  adAnim.lastMs = now;\n"
    "  if (dt <= 0) dt = 1 / 60;\n"
    "  if (dt > 0.05) dt = 0.05;\n"
    "  // Damped spring: x'' = -k (x - target) - c x'\n"
    "  var k = 180;\n"
    "  var c = 2 * Math.sqrt(k) * 0.86;\n"
    "  var steps = 4;\n"
    "  var h = dt / steps;\n"
    "  for (var i = 0; i < steps; i++) {\n"
    "    var accel = -k * (adAnim.x - adAnim.target) - c * adAnim.v;\n"
    "    adAnim.v += accel * h;\n"
    "    adAnim.x += adAnim.v * h;\n"
    "  }\n"
    "  if (Math.abs(adAnim.x - adAnim.target) < 0.5 &&\n"
    "      Math.abs(adAnim.v) < 12) {\n"
    "    if (adAnim.target === adOpenOffset()) adFinishOpen();\n"
    "    else adFinishClosed();\n"
    "    adSetDisplayLinkPaused(true);\n"
    "    return 'settled';\n"
    "  }\n"
    "  adApplyOffset(adDampedOffset(adAnim.x));\n"
    "  return 'animating';\n"
    "}\n"
    "\n"
    "function adCountPanFrame() {\n"
    "  adPanFrames++;\n"
    "  var now = Date.now();\n"
    "  if (adPanFpsStartMs && now - adPanFpsStartMs >= 500) {\n"
    "    adPanFps = Math.round(adPanFrames * 1000 /\n"
    "                          (now - adPanFpsStartMs));\n"
    "    adPanFrames = 0;\n"
    "    adPanFpsStartMs = now;\n"
    "  }\n"
    "}\n"
    "function adPanPoint(pan, selector, view) {\n"
    "  try {\n"
    "    var p = pan[selector](view);\n"
    "    if (p && typeof p.y === 'number') {\n"
    "      return { x: (typeof p.x === 'number') ? p.x : 0, y: p.y };\n"
    "    }\n"
    "  } catch (e) {}\n"
    "  return null;\n"
    "}\n"
    "\n"
    "\n"
    "// v28: stock App Library instead of a custom drawer window.\n"
    "// Evidence: v27 stuck mid-way; v26 functional at 60 Hz; Apple\n"
    "// docs say UIKit delivers touches ~60 Hz (coalesced), so any\n"
    "// JS-driven slide caps there. Stock library page + its search\n"
    "// (alphabetic list) animate in the system at panel rate.\n"
    "// Dock swipe-up now asks the icon manager to present the\n"
    "// overscroll library, then begins search editing so the\n"
    "// alphabetic list shows. Custom sheet stays hidden.\n"
    "var adStockStep = 'idle';\n"
    "var adStockSearchWait = -1;\n"
    "function adStockPresentingSearch() {\n"
    "  try {\n"
    "    if (typeof adLibraryVC !== 'undefined' && adLibraryVC)\n"
    "      return !!adLibraryVC.isPresentingSearch;\n"
    "  } catch (e) {}\n"
    "  return null;\n"
    "}\n"
    "function adStockSearchState() {\n"
    "  try {\n"
    "    if (typeof adLibraryVC !== 'undefined' && adLibraryVC) {\n"
    "      var c = adLibraryVC.containerViewController;\n"
    "      if (c) return c.searchState;\n"
    "    }\n"
    "  } catch (e) {}\n"
    "  return null;\n"
    "}\n"
    "function adOpenStockLibrary() {\n"
    "  adStockStep = 'start';\n"
    "  adBreadcrumb('stock-open-pre', true);\n"
    "  var mgr = (typeof adIconManager !== 'undefined') ? adIconManager : null;\n"
    "  var lib = (typeof adLibraryVC !== 'undefined') ? adLibraryVC : null;\n"
    "  // v29: evidence (iOS 17 SBIconController.h) -- stock present\n"
    "  // path is presentLibraryForIconManager:windowScene:animated:\n"
    "  // on SBIconController, scene from mainDisplayWindowScene.\n"
    "  // v28 overscroll: canPresent=0, nothing happened. No block.\n"
    "  try {\n"
    "    var ctrl = (typeof adIconController !== 'undefined')\n"
    "      ? adIconController : null;\n"
    "    var scene = ctrl ? ctrl.mainDisplayWindowScene : null;\n"
    "    if (ctrl && mgr && scene &&\n"
    "        ctrl.presentLibraryForIconManagerWindowSceneAnimated) {\n"
    "      ctrl.presentLibraryForIconManagerWindowSceneAnimated(\n"
    "        mgr, scene, true);\n"
    "      adStockStep = 'present-library';\n"
    "    }\n"
    "  } catch (e) { adStockStep = 'present-library-failed'; }\n"
    "  try {\n"
    "    if (adStockStep !== 'present-library' && mgr && mgr.setCanPresentOverscrollLibraryForPageTransition) {\n"
    "      mgr.setCanPresentOverscrollLibraryForPageTransition(true);\n"
    "      adStockStep = 'can-present';\n"
    "    }\n"
    "  } catch (e) { adStockStep = 'can-present-failed'; }\n"
    "  try {\n"
    "    if (adStockStep !== 'present-library' && mgr && mgr.setMainDisplayLibraryViewVisibleLibraryViewTransitioning) {\n"
    "      mgr.setMainDisplayLibraryViewVisibleLibraryViewTransitioning(true, false);\n"
    "      adStockStep = 'visible';\n"
    "    }\n"
    "  } catch (e) { adStockStep = 'visible-failed'; }\n"
    "  try {\n"
    "    if (adStockStep !== 'present-library' && mgr && mgr._updateOverscrollModalLibraryForScrollToPresented) {\n"
    "      mgr._updateOverscrollModalLibraryForScrollToPresented(true);\n"
    "      adStockStep = 'overscroll-presented';\n"
    "    }\n"
    "  } catch (e) { adStockStep = 'overscroll-failed'; }\n"
    "  // Alphabetic list = library search presented. Wait a few\n"
    "  // housekeeping ticks for the page transition, then begin\n"
    "  // editing (stock behaviour: tap search / swipe down).\n"
    "  adStockSearchWait = 3;\n"
    "  adLastGesture = 'stock-library-open';\n"
    "  adBreadcrumb('stock-open-' + adStockStep, true);\n"
    "  return adStockStep;\n"
    "}\n"
    "function adStockTick() {\n"
    "  if (adStockSearchWait < 0) return;\n"
    "  if (adStockSearchWait > 0) { adStockSearchWait--; return; }\n"
    "  adStockSearchWait = -1;\n"
    "  try {\n"
    "    var lib = (typeof adLibraryVC !== 'undefined') ? adLibraryVC : null;\n"
    "    if (!lib) { adStockStep = 'no-library-vc'; return; }\n"
    "    var c = lib.containerViewController;\n"
    "    if (c && c.beginEditingForSearchField) {\n"
    "      c.beginEditingForSearchField();\n"
    "      adStockStep = 'search-editing';\n"
    "    } else if (c && c._performPresentation) {\n"
    "      c._performPresentation(true);\n"
    "      adStockStep = 'search-presented';\n"
    "    } else {\n"
    "      adStockStep = 'no-search-container';\n"
    "    }\n"
    "  } catch (e) { adStockStep = 'search-failed'; }\n"
    "  adBreadcrumb('stock-' + adStockStep, true);\n"
    "}\n"
    "\n"
    "function adHomePanEvent() {\n"
    "  if (typeof adHomePan === 'undefined' || !adHomePan) return 'no-pan';\n"
    "  var state = 0;\n"
    "  try { state = adHomePan.state; } catch (e) {}\n"
    "  var view = (typeof adHomeWindow !== 'undefined' && adHomeWindow)\n"
    "    ? adHomeWindow : adDrawer;\n"
    "  if (state === 1) {  // began: finger-following drag\n"
    "    adBreadcrumb('home-began-pre', false);\n"
    "    if (adPendingLaunch) return 'ignored-launching';\n"
    "    if (adDragging) return 'ignored-dragging';\n"
    "    if (adLastFrontBid &&\n"
    "        adLastFrontBid !== 'com.apple.springboard') {\n"
    "      return 'ignored-front';\n"
    "    }\n"
    "    if (!adGestureContextOK()) {\n"
    "      adLastGesture = 'home-ignored-context';\n"
    "      return 'ignored-context';\n"
    "    }\n"
    "    var loc = adPanPoint(adHomePan, 'locationInView', view);\n"
    "    // Dock/bottom zone: bottom 150pt only.\n"
    "    if (loc && loc.y < adHeight() - 150) return 'ignored-zone';\n"
    "    // v20: already open -> bottom swipe up closes (switcher\n"
    "    // gesture path); closed -> swipe up triggers open animation.\n"
    "    adDragging = adOpen ? 'close-home' : 'open';\n"
    "    adDragStartMs = Date.now();\n"
    "    adDragEngaged = false;\n"
    "    adDragStartOffset = adOpen ? adOpenOffset() : adHeight();\n"
    "    adAnim = null;\n"
    "    adPendingOffset = null;\n"
    "    adPanFrames = 0;\n"
    "    adPanFpsStartMs = Date.now();\n"
    "    if (!adOpen && !(typeof adLibraryVC !== 'undefined' && adLibraryVC)) { adBeginPresenting(true); adApplyOffset(adHeight()); }\n"
    "    adRemoveNativeAnim();\n"
    "    adLastGesture = 'home-began';\n"
    "    adBreadcrumb('home-began', false);\n"
    "    return 'began';\n"
    "  }\n"
    "  if (adDragging !== 'open' && adDragging !== 'close-home') {\n"
    "    return 'ignored';\n"
    "  }\n"
    "  var tr = adPanPoint(adHomePan, 'translationInView', view);\n"
    "  if (!tr) return 'no-translation';\n"
    "  if (state === 2) {  // changed: follow finger 1:1 (transform)\n"
    "    if (Math.abs(tr.x) > Math.abs(tr.y) * 1.2 && Math.abs(tr.x) > 12) {\n"
    "      adDragging = null;\n"
    "      adPendingOffset = null;\n"
    "      adEndScrub();\n"
    "      adSetDisplayLinkPaused(true);\n"
    "      if (!adOpen) adFinishClosed();\n"
    "      adLastGesture = 'home-horizontal-abort';\n"
    "      return 'aborted-horizontal';\n"
    "    }\n"
    "    adPendingOffset = adDragStartOffset + tr.y;\n"
    "    adCountPanFrame();\n"
    "    if (typeof adLibraryVC !== 'undefined' && adLibraryVC)\n"
    "      return 'stock-tracking';\n"
    "    if (!adScrub) adBeginScrub();\n"
    "    if (adScrub) adScrubApply(adDampedOffset(adPendingOffset));\n"
    "    else adApplyOffset(adDampedOffset(adPendingOffset));\n"
    "    return 'following';\n"
    "  }\n"
    "  if (state === 3 || state === 4 || state === 5) {\n"
    "    adBreadcrumb('home-ended', false);\n"
    "    var wasClose = adDragging === 'close-home';\n"
    "    var kind2 = adDragging;\n"
    "    adDragging = null;\n"
    "    adPendingOffset = null;\n"
    "    if (wasClose && adOpen && (state === 4 || state === 5)) {\n"
    "      adLastGesture = 'home-cancel-close';\n"
    "      adStartSnap(adHeight(), -900);\n"
    "      return 'cancel-close';\n"
    "    }\n"
    "    var vel1 = adPanPoint(adHomePan, 'velocityInView', view);\n"
    "    var vy1 = vel1 ? vel1.y : 0;\n"
    "    if (typeof adLibraryVC !== 'undefined' && adLibraryVC) {\n"
    "      adFinishClosed();\n"
    "      if (tr.y < -36 || vy1 < -450) return adOpenStockLibrary();\n"
    "      adLastGesture = 'stock-swipe-too-small';\n"
    "      return adLastGesture;\n"
    "    }\n"
    "    var raw1 = adDragStartOffset + tr.y;\n"
    "    adApplyOffset(adDampedOffset(raw1));\n"
    "    var target1 = adSnapTarget(kind2 === 'open' ? 'open' : 'close',\n"
    "                               tr.y, vy1, raw1);\n"
    "    adLastGesture = target1 === adOpenOffset()\n"
    "      ? 'home-follow-open' : 'home-follow-close';\n"
    "    adBreadcrumb(adLastGesture, true);\n"
    "    adStartSnap(target1, vy1);\n"
    "    return adLastGesture;\n"
    "  }\n"
    "  return 'state-' + state;\n"
    "}\n"
    "\n"
    "function adScrollOffsetY() {\n"
    "  // v14: struct property only; the v13 KVC valueForKeyPath read is\n"
    "  // a respring suspect and is gone.\n"
    "  try {\n"
    "    var o = adScroll.contentOffset;\n"
    "    if (o && typeof o.y === 'number') return o.y;\n"
    "  } catch (e) {}\n"
    "  return 0;\n"
    "}\n"
    "\n"
    "function adDrawerPanEvent() {\n"
    "  if (typeof adDrawerPan === 'undefined' || !adDrawerPan) return 'no-pan';\n"
    "  var state = 0;\n"
    "  try { state = adDrawerPan.state; } catch (e) {}\n"
    "  if (state === 1) {  // began\n"
    "    adBreadcrumb('drawer-began-pre', false);\n"
    "    if (!adOpen || adDragging) return 'ignored';\n"
    "    if (!adGestureContextOK()) {\n"
    "      adLastGesture = 'drawer-ignored-context';\n"
    "      return 'ignored-context';\n"
    "    }\n"
    "    adDragging = 'close';\n"
    "    adDragStartMs = Date.now();\n"
    "    adDragEngaged = false;\n"
    "    adDragStartOffset = adOpenOffset();\n"
    "    adAnim = null;\n"
    "    var loc = adPanPoint(adDrawerPan, 'locationInView', adDrawer);\n"
    "    adDragFromHeader = !!(loc && loc.y < 110);\n"
    "    // Bottom strip of the sheet: swipe up here closes (the\n"
    "    // switcher/home gesture zone), Butter v20.\n"
    "    var sheetH = adHeight() - adOpenOffset();\n"
    "    adDragFromBottom = !!(loc && loc.y > sheetH - 70);\n"
    "    adPendingOffset = null;\n"
    "    adPanFrames = 0;\n"
    "    adPanFpsStartMs = Date.now();\n"
    "    adRemoveNativeAnim();\n"
    "    adLastGesture = 'drawer-began';\n"
    "    adBreadcrumb('drawer-began', false);\n"
    "    return 'began';\n"
    "  }\n"
    "  if (adDragging !== 'close') return 'ignored';\n"
    "  var tr = adPanPoint(adDrawerPan, 'translationInView', adDrawer);\n"
    "  if (!tr) return 'no-translation';\n"
    "  if (state === 2) {  // changed: threshold trigger, no finger-follow\n"
    "    if (Math.abs(tr.x) > Math.abs(tr.y) * 1.2 && Math.abs(tr.x) > 12 &&\n"
    "        !adDragFromBottom) {\n"
    "      adDragging = null;\n"
    "      adDragFromHeader = false;\n"
    "      adEndScrub();\n"
    "      adLastGesture = 'drawer-horizontal-abort';\n"
    "      return 'aborted-horizontal';\n"
    "    }\n"
    "    var vel0 = adPanPoint(adDrawerPan, 'velocityInView', adDrawer);\n"
    "    var vy0 = vel0 ? vel0.y : 0;\n"
    "    // Bottom-edge swipe up -> shrink closed.\n"
    "    if (adDragFromBottom && (tr.y < -36 || vy0 < -650)) {\n"
    "      adDragging = null;\n"
    "      adDragFromBottom = false;\n"
    "      adBreadcrumb('drawer-bottom-close', true);\n"
    "      adLastGesture = 'drawer-bottom-close';\n"
    "      adStartSnap(adHeight(), Math.max(vy0, -1400));\n"
    "      return 'bottom-close';\n"
    "    }\n"
    "    // Header grab, or list-at-top pull down: follow finger.\n"
    "    var canClose = adDragFromHeader || adScrollOffsetY() <= 1;\n"
    "    if (canClose && tr.y > 0) {\n"
    "      try { adScroll.setScrollEnabled(false); } catch (e) {}\n"
    "      adPendingOffset = adDragStartOffset + tr.y;\n"
    "      adCountPanFrame();\n"
    "      if (!adScrub) adBeginScrub();\n"
    "      if (adScrub) adScrubApply(adDampedOffset(adPendingOffset));\n"
    "      else adApplyOffset(adDampedOffset(adPendingOffset));\n"
    "      return 'following';\n"
    "    }\n"
    "    return canClose ? 'waiting' : 'scrolling';\n"
    "  }\n"
    "  if (state === 3 || state === 4 || state === 5) {\n"
    "    adBreadcrumb('drawer-ended', false);\n"
    "    var wasBottom = adDragFromBottom;\n"
    "    var followed = adPendingOffset !== null || adOffset > adOpenOffset() + 1;\n"
    "    adDragging = null;\n"
    "    adPendingOffset = null;\n"
    "    adDragFromHeader = false;\n"
    "    adDragFromBottom = false;\n"
    "    try { adScroll.setScrollEnabled(true); } catch (e) {}\n"
    "    // System gesture took over from the bottom strip (switcher):\n"
    "    // close so nothing lingers underneath.\n"
    "    if (wasBottom && adOpen && (state === 4 || state === 5)) {\n"
    "      adLastGesture = 'drawer-cancel-close';\n"
    "      adStartSnap(adHeight(), -900);\n"
    "      return 'cancel-close';\n"
    "    }\n"
    "    if (followed && adOpen) {\n"
    "      var vel2 = adPanPoint(adDrawerPan, 'velocityInView', adDrawer);\n"
    "      var vy2 = vel2 ? vel2.y : 0;\n"
    "      var raw2 = adDragStartOffset + tr.y;\n"
    "      adApplyOffset(adDampedOffset(raw2));\n"
    "      var target2 = adSnapTarget('close', tr.y, vy2, raw2);\n"
    "      adLastGesture = target2 === adOpenOffset()\n"
    "        ? 'drawer-follow-open' : 'drawer-follow-close';\n"
    "      adBreadcrumb(adLastGesture, true);\n"
    "      adStartSnap(target2, vy2);\n"
    "      return adLastGesture;\n"
    "    }\n"
    "    adSetDisplayLinkPaused(true);\n"
    "    return 'scroll-through';\n"
    "  }\n"
    "  return 'state-' + state;\n"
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
    "    // v16 safe launch: crumb first (sync), fully close/hide,\n"
    "    // crumb again, then open from a later tick -- never in the\n"
    "    // tap's own call stack, never twice.\n"
    "    if (!bid || adPendingLaunch ||\n"
    "        Date.now() < adLaunchCooldownUntil) return;\n"
    "    adTapStartMs = Date.now();\n"
    "    adBreadcrumb('tap-pre', true, bid);\n"
    "    adRecordUse(bid);\n"
    "    adFinishClosed();\n"
    "    adBreadcrumb('tap-hidden', true, bid);\n"
    "    adPendingLaunch = { bid: bid, wait: 2 };\n"
    "  } else if (cmd === AD_CMD_PIN) {\n"
    "    // Long-press recognizers fire repeatedly (began/changed/ended);\n"
    "    // debounce so one press toggles once.\n"
    "    var now = Date.now();\n"
    "    if (bid === adLastPinBid && now - adLastPinMs < 900) return;\n"
    "    adLastPinBid = bid;\n"
    "    adLastPinMs = now;\n"
    "    if (bid) adTogglePin(bid);\n"
    "  } else if (cmd === AD_CMD_CLOSE) {\n"
    "    adStartSnap(adHeight(), 0);\n"
    "  }\n"
    "}\n"
    "\n"
    "function adProcessPendingLaunch() {\n"
    "  if (!adPendingLaunch) return;\n"
    "  if (adPendingLaunch.wait > 0) { adPendingLaunch.wait--; return; }\n"
    "  var bid = adPendingLaunch.bid;\n"
    "  adPendingLaunch = null;\n"
    "  adLaunchCooldownUntil = Date.now() + 1500;\n"
    "  adBreadcrumb('open-pre', true, bid);\n"
    "  // v19: native tile action already detached a background\n"
    "  // thread running workspace openApplicationWithBundleID: --\n"
    "  // the ~11s sync wait is off the main thread now. JS must NOT\n"
    "  // open again (double launch) and must never fall back to the\n"
    "  // synchronous workspace call that froze home in v16/v18.\n"
    "  if (typeof adNativeLaunch !== 'undefined' && adNativeLaunch) {\n"
    "    adBreadcrumb('open-done-bg', true, bid);\n"
    "    return;\n"
    "  }\n"
    "  var ok = false;\n"
    "  try {\n"
    "    if (typeof adApp !== 'undefined' && adApp &&\n"
    "        adApp.launchApplicationWithIdentifierSuspended) {\n"
    "      ok = !!adApp.launchApplicationWithIdentifierSuspended(bid, false);\n"
    "    }\n"
    "  } catch (e) {}\n"
    "  adBreadcrumb(ok ? 'open-done' : 'open-failed', true, bid);\n"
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
    "// Housekeeping tick (4 Hz): commands, last-used observation, and\n"
    "// context gates. The drawer only ever opens from the Dock pan on\n"
    "// the home screen; if context leaves home while open (app, cover\n"
    "// sheet, control center), hide immediately. Switcher/CC/cover\n"
    "// windows are above the drawer's level 4 anyway, so the system\n"
    "// covers it even if a gate misses.\n"
    "function adTick() {\n"
    "  adTickCount++;\n"
    "  // v26: never stick mid-way -- housekeeping finishes a native\n"
    "  // snap past its end even if the display link is paused.\n"
    "  if (adAnim && adAnim.native && Date.now() >= adAnim.endMs) {\n"
    "    var tickTarget = adAnim.target;\n"
    "    if (tickTarget === adOpenOffset()) adFinishOpen();\n"
    "    else adFinishClosed();\n"
    "    adSetDisplayLinkPaused(true);\n"
    "  }\n"
    "  // v29 watchdog: UIKit does NOT call action for .failed\n"
    "  // (Apple gesture state machine), so a drag whose recognizer\n"
    "  // reset would stick mid-way (Butter v28 home swipe stuck).\n"
    "  if (adDragging && Date.now() - adDragStartMs > 600) {\n"
    "    var panState = -1;\n"
    "    try {\n"
    "      var panObj = (adDragging === 'close') ? adDrawerPan : adHomePan;\n"
    "      if (panObj) panState = panObj.state;\n"
    "    } catch (e) {}\n"
    "    if (panState !== 1 && panState !== 2) {\n"
    "      adBreadcrumb('watchdog-settle-' + adDragging, true);\n"
    "      adDragging = null;\n"
    "      adPendingOffset = null;\n"
    "      adDragFromHeader = false;\n"
    "      adDragFromBottom = false;\n"
    "      adEndScrub();\n"
    "      if (adOpen) adFinishOpen(); else adFinishClosed();\n"
    "      adSetDisplayLinkPaused(true);\n"
    "      adLastGesture = 'watchdog-settle';\n"
    "    }\n"
    "  }\n"
    "  adHandleCommand();\n"
    "  adStockTick();\n"
    "  adProcessPendingLaunch();\n"
    "  adObserveFrontmost();\n"
    "  var sig = adWriteSignals();\n"
    "  if (!adOpen && !adDragging && !adAnim) return 'closed';\n"
    "  var coverShown = sig.coverWinHidden === false;\n"
    "  var ccShown = sig.ccWinHidden === false;\n"
    "  var homeGone = sig.homeWinHidden === true;\n"
    "  var frontApp = adLastFrontBid &&\n"
    "    adLastFrontBid !== 'com.apple.springboard';\n"
    "  if (coverShown || ccShown || homeGone || frontApp) {\n"
    "    adFinishClosed();\n"
    "    return coverShown ? 'hidden-cover'\n"
    "      : (ccShown ? 'hidden-cc'\n"
    "        : (homeGone ? 'hidden-home' : 'hidden-front'));\n"
    "  }\n"
    "  return adOpen ? 'open' : 'moving';\n"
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
    "  // v15 portrait guard: bounds may arrive landscape; the drawer\n"
    "  // is portrait-only, so width=min / height=max and derived\n"
    "  // tileW/topInset are recomputed from the normalized size.\n"
    "  if (adLayoutCfg.width > adLayoutCfg.height) {\n"
    "    var swap = adLayoutCfg.width;\n"
    "    adLayoutCfg.width = adLayoutCfg.height;\n"
    "    adLayoutCfg.height = swap;\n"
    "  }\n"
    "  adLayoutCfg.tileW = adLayoutCfg.width / adLayoutCfg.cols;\n"
    "  adLayoutCfg.topInset = adLayoutCfg.height * 0.10;\n"
    "  adBaselineCfg = adParseJSON(\n"
    "    (typeof adBaseline !== 'undefined') ? adBaseline : null, null);\n"
    "  adLoadState();\n"
    "  adLayoutTiles();\n"
    "  adFinishClosed();\n"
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
    // v20: transform translation for trigger-style slide
    // (compositor-only; per-frame setFrame capped at 60 Hz).
    { "transform", "{CGAffineTransform=dddddd}", NULL, "setTransform:" },
    // v25: layer for native CASpringAnimation snap.
    { "layer", "@", NULL, NULL },
};
#define AD_VIEW_PROP_COUNT (sizeof(kADViewProps) / sizeof(kADViewProps[0]))

// v12: pan recognizer targeting an NSInvocation that calls a JS
// function (same invocation-as-target pattern as tile actions and
// long-press pin). cancelsTouchesInView/delays off so Dock icon
// taps and page swipes keep working; the script decides by start
// location and direction whether to engage.
static uint64_t ad_make_pan_recognizer(uint64_t inv, bool swipeUp)
{
    // v23: home trigger is UISwipeGestureRecognizer direction
    // up (4): discrete, vertical only -- horizontal page swipes
    // starting on the Dock never recognize it, so system pans
    // cannot fail/stick (v20/v22). Drawer keeps the pan.
    uint64_t cls = ad_class_cached(swipeUp
        ? "UISwipeGestureRecognizer" : "UIPanGestureRecognizer");
    uint64_t alloc = r_is_objc_ptr(cls)
        ? r_msg2_main(cls, "alloc", 0, 0, 0, 0) : 0;
    uint64_t gr = r_is_objc_ptr(alloc)
        ? r_msg2_main(alloc, "initWithTarget:action:",
                      inv, ad_invoke_sel(), 0, 0)
        : 0;
    if (!r_is_objc_ptr(gr)) return 0;
    r_msg2_main(gr, "setCancelsTouchesInView:", 0, 0, 0, 0);
    r_msg2_main(gr, "setDelaysTouchesBegan:", 0, 0, 0, 0);
    r_msg2_main(gr, "setDelaysTouchesEnded:", 0, 0, 0, 0);
    if (swipeUp) {
        r_msg2_main(gr, "setDirection:", 4, 0, 0, 0);
        r_msg2_main(gr, "setNumberOfTouchesRequired:", 1, 0, 0, 0);
    } else {
        r_msg2_main(gr, "setMaximumNumberOfTouches:", 1, 0, 0, 0);
        r_msg2_main(gr, "setMinimumNumberOfTouches:", 1, 0, 0, 0);
    }
    return gr;
}

static bool ad_install_exports(uint64_t jsExportProto,
                               uint64_t spotlightVC, uint64_t homeVC,
                               uint64_t uiApp, uint64_t dimmingWindow,
                               uint64_t drawerWindow,
                               uint64_t spotlightView,
                               uint64_t spotlightHostView,
                               uint64_t switcherWindow,
                               uint64_t homeWindow,
                               uint64_t ccWindow, uint64_t coverWindow,
                               uint64_t switcherState, uint64_t workspace,
                               uint64_t libraryVC, uint64_t iconManager,
                               uint64_t iconController)
{
    bool ok = true;
    // Export view properties on each concrete class the script touches;
    // JSExport inheritance through the superclass chain is not assumed.
    struct { const char *cls; const char *proto; } viewClasses[] = {
        { "UIView", "CyanideADJSView29" },
        { "UIButton", "CyanideADJSButton29" },
        { "UIScrollView", "CyanideADJSScroll29" },
        { "UILabel", "CyanideADJSLabel29" },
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
        // v22: transform via method, not writable-property
        // setter (unproven path, v6 lesson).
        { "setTransform:", "v64@0:8{CGAffineTransform=dddddd}16" },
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
        if (strcmp(viewClasses[i].cls, "UIScrollView") == 0) {
            static const ADJSMethodSpec kScrollMethods[] = {
                { "bringSubviewToFront:", "v24@0:8@16" },
                { "setHidden:", "v24@0:8B16" },
                { "setAlpha:", "v24@0:8d16" },
                { "setUserInteractionEnabled:", "v24@0:8B16" },
                { "setFrame:", "v48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16" },
                { "setTransform:", "v64@0:8{CGAffineTransform=dddddd}16" },
                { "setScrollEnabled:", "v24@0:8B16" },
                { "valueForKeyPath:", "@24@0:8@16" },
                // v27: native scroll snap (UIKit animates at
                // panel rate; JS sets it once, no per-frame JS).
                { "setContentOffset:animated:",
                  "v40@0:8{CGPoint=dd}16B32" },
                { "setPagingEnabled:", "v24@0:8B16" },
                { "setBounces:", "v24@0:8B16" },
                { "setDecelerationRate:", "v24@0:8d16" },
            };
            ok &= ad_export_js_protocol(jsExportProto, viewClasses[i].proto,
                                        cls, props, n, kScrollMethods, 12);
        } else {
            ok &= ad_export_js_protocol(jsExportProto, viewClasses[i].proto,
                                        cls, props, n, kViewMethods, 6);
        }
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
            // v22: landscape guard for pan engagement.
            { "statusBarOrientation", "q", NULL, NULL },
        };
        if (r_is_objc_ptr(appCls)) {
            // v18: SpringBoard's own launch selector; FBS path
            // respringed on device in v17, workspace sync froze
            // ~11s in v16. id + BOOL args only.
            static const ADJSMethodSpec kAppMethods[] = {
                { "launchApplicationWithIdentifier:suspended:",
                  "B28@0:8@16B24" },
            };
            (void)ad_export_js_protocol(jsExportProto, "CyanideADJSApp29",
                                        appCls, kAppProps, 2,
                                        kAppMethods, 1);
            printf("[AD] launch export responds=%d\n",
                   r_responds(uiApp,
                       "launchApplicationWithIdentifier:suspended:")
                       ? 1 : 0);
            fflush(stdout);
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
                                        "CyanideADJSWindow29",
                                        cls, kWindowProps, 3,
                                        kWindowMethods, 5);
        }
    }
    // v11: spotlight content/host concrete classes, so the tick
    // can keep stock search content hidden while shown (methods,
    // not property setters). Scalar/id only.
    {
        struct { uint64_t obj; const char *proto; } spotViews[] = {
            { spotlightView, "CyanideADJSSpotContent7" },
            { spotlightHostView, "CyanideADJSSpotHost7" },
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
            { switcherWindow, "CyanideADJSSwitcherWin29" },
            { homeWindow, "CyanideADJSHomeWin29" },
            { ccWindow, "CyanideADJSCCWin29" },
            { coverWindow, "CyanideADJSCoverWin29" },
        };
        static const ADJSPropSpec kCtxProps[] = {
            { "hidden", "B", "isHidden", NULL },
            { "alpha", "d", NULL, NULL },
            { "isKeyWindow", "B", NULL, NULL },
            // v23: orientation from frame w/h (statusBarOrientation
            // read null on device in v22).
            { "frame", "{CGRect={CGPoint=dd}{CGSize=dd}}", NULL, NULL },
        };
        for (size_t i = 0; i < 4; i++) {
            if (!r_is_objc_ptr(ctxWins[i].obj)) continue;
            uint64_t cls = r_dlsym_call(R_TIMEOUT, "object_getClass",
                                        ctxWins[i].obj,
                                        0, 0, 0, 0, 0, 0, 0);
            if (r_is_objc_ptr(cls)) {
                (void)ad_export_js_protocol(jsExportProto,
                                            ctxWins[i].proto, cls,
                                            kCtxProps, 4, NULL, 0);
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
                                        "CyanideADJSSwitcherState7",
                                        cls, props, n, NULL, 0);
        }
    }
    // v12: pan recognizers. state is scalar; translation/velocity/
    // location are CGPoint struct returns (JSExport's officially
    // supported conversion). v2/v3's crash suspect was
    // convertRect:toView: (CGRect arg + return) in the init tick;
    // a plain CGPoint return with one id argument is the narrowest
    // struct surface that makes finger-following possible, and it
    // is only exercised during a user gesture.
    {
        uint64_t panCls = r_class("UIPanGestureRecognizer");
        static const ADJSPropSpec kPanProps[] = {
            { "state", "q", NULL, NULL },
        };
        static const ADJSMethodSpec kPanMethods[] = {
            { "translationInView:", "{CGPoint=dd}24@0:8@16" },
            { "velocityInView:", "{CGPoint=dd}24@0:8@16" },
            { "locationInView:", "{CGPoint=dd}24@0:8@16" },
            // v21: JS disables pans outside their context so they
            // never compete with page/switcher system gestures.
            { "setEnabled:", "v24@0:8B16" },
        };
        if (r_is_objc_ptr(panCls)) {
            ok &= ad_export_js_protocol(jsExportProto, "CyanideADJSPan29",
                                        panCls, kPanProps, 1,
                                        kPanMethods, 4);
        } else {
            ok = false;
        }
    }
    // v23: swipe recognizer export (subclass of pan class;
    // JSExport inheritance not assumed).
    {
        uint64_t swipeCls = r_class("UISwipeGestureRecognizer");
        static const ADJSPropSpec kSwipeProps[] = {
            { "state", "q", NULL, NULL },
        };
        static const ADJSMethodSpec kSwipeMethods[] = {
            { "locationInView:", "{CGPoint=dd}24@0:8@16" },
            { "setEnabled:", "v24@0:8B16" },
        };
        if (r_is_objc_ptr(swipeCls)) {
            ok &= ad_export_js_protocol(jsExportProto,
                                        "CyanideADJSSwipe29",
                                        swipeCls, kSwipeProps, 1,
                                        kSwipeMethods, 2);
        }
    }
    // v19: CADisplayLink setPaused: for 120 Hz snap animation.
    {
        uint64_t dlCls = r_class("CADisplayLink");
        if (r_is_objc_ptr(dlCls)) {
            static const ADJSMethodSpec kDisplayLinkMethods[] = {
                { "setPaused:", "v24@0:8B16" },
            };
            (void)ad_export_js_protocol(jsExportProto,
                                        "CyanideADJSDisplayLink29",
                                        dlCls, NULL, 0,
                                        kDisplayLinkMethods, 1);
        }
    }
    // v25: native snap animation. CASpringAnimation on the
    // drawer layer interpolates in the render server at panel
    // rate; JS sets from/to/initialVelocity once (JS numbers
    // convert to NSNumber for id arguments), no per-frame JS.
    {
        uint64_t layerCls = r_class("CALayer");
        if (r_is_objc_ptr(layerCls)) {
            // v26: layer timing for CA scrub (speed/timeOffset/
            // beginTime) -- PropertyAnimator fractionComplete
            // equivalent without an animations block, which
            // resident JS cannot build (JSC does not convert JS
            // functions to ObjC blocks).
            static const ADJSPropSpec kLayerProps[] = {
                { "speed", "f", NULL, "setSpeed:" },
                { "timeOffset", "d", NULL, "setTimeOffset:" },
                { "beginTime", "d", NULL, "setBeginTime:" },
            };
            static const ADJSMethodSpec kLayerMethods[] = {
                { "addAnimation:forKey:", "v32@0:8@16@24" },
                { "removeAnimationForKey:", "v24@0:8@16" },
                { "setSpeed:", "v24@0:8f16" },
                { "setTimeOffset:", "v24@0:8d16" },
                { "setBeginTime:", "v24@0:8d16" },
            };
            (void)ad_export_js_protocol(jsExportProto,
                                        "CyanideADJSLayer29",
                                        layerCls, kLayerProps, 3,
                                        kLayerMethods, 5);
        }
        static const ADJSPropSpec kAnimProps[] = {
            { "fromValue", "@", NULL, "setFromValue:" },
            { "toValue", "@", NULL, "setToValue:" },
            { "duration", "d", NULL, "setDuration:" },
            { "fillMode", "@", NULL, "setFillMode:" },
            { "removedOnCompletion", "B", NULL,
              "setRemovedOnCompletion:" },
        };
        static const ADJSMethodSpec kAnimMethods[] = {
            { "setFromValue:", "v24@0:8@16" },
            { "setToValue:", "v24@0:8@16" },
            { "setDuration:", "v24@0:8d16" },
            { "setFillMode:", "v24@0:8@16" },
            { "setRemovedOnCompletion:", "v24@0:8B16" },
        };
        uint64_t basicCls = r_class("CABasicAnimation");
        if (r_is_objc_ptr(basicCls)) {
            (void)ad_export_js_protocol(jsExportProto,
                                        "CyanideADJSBasicAnim29",
                                        basicCls, kAnimProps, 5,
                                        kAnimMethods, 5);
        }
        uint64_t springCls = r_class("CASpringAnimation");
        if (r_is_objc_ptr(springCls)) {
            static const ADJSPropSpec kSpringProps[] = {
                { "fromValue", "@", NULL, "setFromValue:" },
                { "toValue", "@", NULL, "setToValue:" },
                { "duration", "d", NULL, "setDuration:" },
                { "fillMode", "@", NULL, "setFillMode:" },
                { "removedOnCompletion", "B", NULL,
                  "setRemovedOnCompletion:" },
                { "initialVelocity", "d", NULL,
                  "setInitialVelocity:" },
                { "settlingDuration", "d", NULL, NULL },
            };
            static const ADJSMethodSpec kSpringMethods[] = {
                { "setFromValue:", "v24@0:8@16" },
                { "setToValue:", "v24@0:8@16" },
                { "setDuration:", "v24@0:8d16" },
                { "setFillMode:", "v24@0:8@16" },
                { "setRemovedOnCompletion:", "v24@0:8B16" },
                { "setInitialVelocity:", "v24@0:8d16" },
            };
            (void)ad_export_js_protocol(jsExportProto,
                                        "CyanideADJSSpringAnim29",
                                        springCls, kSpringProps, 7,
                                        kSpringMethods, 6);
        }
    }
    // v16: launch from the JS tick (breadcrumbs around it).
    if (r_is_objc_ptr(workspace)) {
        uint64_t cls = r_dlsym_call(R_TIMEOUT, "object_getClass",
                                    workspace, 0, 0, 0, 0, 0, 0, 0);
        static const ADJSMethodSpec kWorkspaceMethods[] = {
            { "openApplicationWithBundleID:", "B24@0:8@16" },
        };
        if (r_is_objc_ptr(cls)) {
            ok &= ad_export_js_protocol(jsExportProto,
                                        "CyanideADJSWorkspace29", cls,
                                        NULL, 0, kWorkspaceMethods, 1);
        }
        printf("[AD] workspace export responds=%d\n",
               r_responds(workspace, "openApplicationWithBundleID:") ? 1 : 0);
        fflush(stdout);
    }
    // v18: FBS export removed (respringed on tap in v17).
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

    // v28: stock App Library objects. Scalar/id only.
    // SBHLibraryViewController (iOS 17 headers): containerView-
    // Controller (SBHLibrarySearchController), isPresentingSearch,
    // dismissSearch. Search container: beginEditingForSearchField
    // presents the alphabetic list, searchState scalar.
    // SBHIconManager: canPresentOverscrollLibraryForPageTransition
    // + setMainDisplayLibraryViewVisible:libraryViewTransitioning:
    // + _updateOverscrollModalLibraryForScrollToPresented:
    // (selectors proven in springboard_tweaks disable path).
    if (r_is_objc_ptr(libraryVC)) {
        uint64_t cls = r_dlsym_call(R_TIMEOUT, "object_getClass",
                                    libraryVC, 0, 0, 0, 0, 0, 0, 0);
        static const ADJSPropSpec kLibProps[] = {
            { "containerViewController", "@", NULL, NULL },
            { "iconTableViewController", "@", NULL, NULL },
            { "isPresentingSearch", "B", NULL, NULL },
            { "view", "@", NULL, NULL },
        };
        static const ADJSMethodSpec kLibMethods[] = {
            { "dismissSearch", "v16@0:8" },
        };
        if (r_is_objc_ptr(cls)) {
            (void)ad_export_js_protocol(jsExportProto,
                                        "CyanideADJSLibrary29", cls,
                                        kLibProps, 4, kLibMethods, 1);
        }
        uint64_t container = r_responds(libraryVC, "containerViewController")
            ? r_msg2_main(libraryVC, "containerViewController", 0,0,0,0) : 0;
        if (r_is_objc_ptr(container)) {
            uint64_t ccls = r_dlsym_call(R_TIMEOUT, "object_getClass",
                                         container, 0,0,0,0,0,0,0);
            static const ADJSPropSpec kSearchProps[] = {
                { "searchState", "q", NULL, NULL },
                { "active", "B", "isActive", "setActive:" },
                { "searchBar", "@", NULL, NULL },
            };
            static const ADJSMethodSpec kSearchMethods[] = {
                { "beginEditingForSearchField", "v16@0:8" },
                { "endEditingForSearchField", "v16@0:8" },
                { "setActive:", "v24@0:8B16" },
                { "_performPresentation:", "v24@0:8B16" },
            };
            if (r_is_objc_ptr(ccls)) {
                (void)ad_export_js_protocol(jsExportProto,
                                            "CyanideADJSLibSearch29", ccls,
                                            kSearchProps, 3,
                                            kSearchMethods, 4);
            }
            char cname[96] = {0};
            ad_class_name(container, cname, sizeof(cname));
            printf("[AD] library search container class=%s "
                   "beginEditing=%d searchState=%d\n", cname,
                   r_responds(container, "beginEditingForSearchField") ? 1 : 0,
                   r_responds(container, "searchState") ? 1 : 0);
        } else {
            printf("[AD] library search container unavailable\n");
        }
        fflush(stdout);
    }
    if (r_is_objc_ptr(iconManager)) {
        uint64_t cls = r_dlsym_call(R_TIMEOUT, "object_getClass",
                                    iconManager, 0, 0, 0, 0, 0, 0, 0);
        static const ADJSPropSpec kMgrProps[] = {
            { "canPresentOverscrollLibraryForPageTransition", "B",
              NULL, "setCanPresentOverscrollLibraryForPageTransition:" },
            { "overlayLibraryViewController", "@", NULL, NULL },
        };
        static const ADJSMethodSpec kMgrMethods[] = {
            { "setCanPresentOverscrollLibraryForPageTransition:",
              "v24@0:8B16" },
            { "setMainDisplayLibraryViewVisible:libraryViewTransitioning:",
              "v28@0:8B16B24" },
            { "_updateOverscrollModalLibraryForScrollToPresented:",
              "v24@0:8B16" },
        };
        if (r_is_objc_ptr(cls)) {
            (void)ad_export_js_protocol(jsExportProto,
                                        "CyanideADJSIconMgr29", cls,
                                        kMgrProps, 2, kMgrMethods, 3);
        }
    }
    // v29: SBIconController present path (iOS 17 header).
    if (r_is_objc_ptr(iconController)) {
        uint64_t cls = r_dlsym_call(R_TIMEOUT, "object_getClass",
                                    iconController, 0, 0, 0, 0, 0, 0, 0);
        static const ADJSPropSpec kCtrlProps[] = {
            { "mainDisplayWindowScene", "@", NULL, NULL },
            { "overlayLibraryViewController", "@", NULL, NULL },
            { "isMainDisplayLibraryViewVisible", "B", NULL, NULL },
        };
        static const ADJSMethodSpec kCtrlMethods[] = {
            { "presentLibraryForIconManager:windowScene:animated:",
              "v36@0:8@16@24B32" },
            { "dismissLibraryForIconManager:windowScene:animated:",
              "v36@0:8@16@24B32" },
        };
        if (r_is_objc_ptr(cls)) {
            (void)ad_export_js_protocol(jsExportProto,
                                        "CyanideADJSIconCtrl29", cls,
                                        kCtrlProps, 3, kCtrlMethods, 2);
        }
        printf("[AD] icon controller present=%d scene=%d\n",
               r_responds(iconController,
                   "presentLibraryForIconManager:windowScene:animated:")
                   ? 1 : 0,
               r_responds(iconController, "mainDisplayWindowScene")
                   ? 1 : 0);
        fflush(stdout);
    }
    return ok;
}

static bool ad_schedule_tick_timer(uint64_t owner, uint64_t tickInv,
                                   double interval, const char *assocKey)
{
    uint64_t NSTimer = r_class("NSTimer");
    if (!r_is_objc_ptr(NSTimer) ||
        !r_responds(NSTimer, "scheduledTimerWithTimeInterval:invocation:repeats:")) {
        return false;
    }
    uint8_t repeats = 1;
    uint64_t timer = r_msg2_main_raw(NSTimer,
        "scheduledTimerWithTimeInterval:invocation:repeats:",
        &interval, sizeof(interval),
        &tickInv, sizeof(tickInv),
        &repeats, sizeof(repeats),
        NULL, 0);
    if (!r_is_objc_ptr(timer)) return false;
    if (r_responds(timer, "setTolerance:")) {
        ad_send_double(timer, "setTolerance:",
                       interval < 0.05 ? 0.0 : 0.1);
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
    return ad_set_assoc_object(owner, assocKey, timer);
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
        if (r_is_objc_ptr(ui.dim)) {
            r_msg2_main(drawerWindow, "addSubview:", ui.dim, 0, 0, 0);
        }
        // v27: outer paging UIScrollView carries the sheet.
        // Evidence: v26 log panFps=60/animFps=62 -- finger
        // events cap every JS-driven slide at 60. UIKit scroll
        // animation (setContentOffset:animated:) interpolates
        // natively at panel rate. Closed offset 0, open offset
        // screenH, sheet content y = screenH+topInset.
        // scrollEnabled=NO: programmatic only, never steals
        // Dock/home/inner-list touches.
        {
            double topInset = screenH * 0.10;
            uint64_t sheetScroll = ad_make_view("UIScrollView",
                (ADRect){0, 0, screenW, screenH});
            if (r_is_objc_ptr(sheetScroll)) {
                ad_set_background_white_alpha(sheetScroll, 0.0, 0.0);
                r_msg2_main(sheetScroll, "setOpaque:", 0, 0, 0, 0);
                r_msg2_main(sheetScroll, "setPagingEnabled:", 1, 0, 0, 0);
                r_msg2_main(sheetScroll, "setBounces:", 0, 0, 0, 0);
                r_msg2_main(sheetScroll, "setScrollEnabled:", 0, 0, 0, 0);
                r_msg2_main(sheetScroll,
                            "setShowsVerticalScrollIndicator:",
                            0, 0, 0, 0);
                r_msg2_main(sheetScroll,
                            "setShowsHorizontalScrollIndicator:",
                            0, 0, 0, 0);
                r_msg2_main(sheetScroll, "setClipsToBounds:", 0, 0, 0, 0);
                ad_send_double(sheetScroll, "setDecelerationRate:",
                               0.998);  // UIScrollViewDecelerationRateFast
                struct { double w, h; } contentSize =
                    { screenW, screenH * 2.0 + topInset };
                r_msg2_main_raw(sheetScroll, "setContentSize:",
                                &contentSize, sizeof(contentSize),
                                NULL, 0, NULL, 0, NULL, 0);
                r_msg2_main(drawerWindow, "addSubview:", sheetScroll,
                            0, 0, 0);
                ad_set_frame_strong(sheetScroll,
                    (ADRect){0, 0, screenW, screenH});
                r_msg2_main(sheetScroll, "addSubview:", ui.drawer,
                            0, 0, 0);
                ui.sheetScroll = sheetScroll;
                printf("[AD] sheet scroll hosted paging=1 "
                       "contentH=%.0f\n", screenH * 2.0 + topInset);
            } else {
                r_msg2_main(drawerWindow, "addSubview:", ui.drawer,
                            0, 0, 0);
                printf("[AD] sheet scroll unavailable; "
                       "drawer hosted directly\n");
            }
        }
        printf("[AD] phase: drawer window hosted\n");
        // v10: re-assert structural frames after hosting, then log
        // them all; v9 read drawer view 0x0 at exactly this point.
        ad_set_frame_strong(drawerWindow, (ADRect){0, 0, screenW, screenH});
        ad_set_frame_strong(ui.drawer,
            (ADRect){0, r_is_objc_ptr(ui.sheetScroll)
                        ? screenH + screenH * 0.10 : screenH,
                     screenW, screenH - screenH * 0.10});
        ad_set_frame_strong(ui.scroll,
            (ADRect){0, 24 + AD_HEADER_H, screenW,
                     screenH - screenH * 0.10 - 24 - AD_HEADER_H});
        // v14: re-frame frost/tint/dim after hosting (v13 blur
        // read back 0x0) and log every structural frame.
        if (r_is_objc_ptr(ui.blur)) {
            ad_set_frame_strong(ui.blur,
                (ADRect){0, 0, screenW, screenH - screenH * 0.10});
        }
        if (r_is_objc_ptr(ui.tint)) {
            ad_set_frame_strong(ui.tint,
                (ADRect){0, 0, screenW, screenH - screenH * 0.10});
        }
        if (r_is_objc_ptr(ui.dim)) {
            ad_set_frame_strong(ui.dim, (ADRect){0, 0, screenW, screenH});
        }
        ad_log_frame("drawer window", drawerWindow);
        ad_log_frame("drawer view", ui.drawer);
        ad_log_frame("drawer blur hosted", ui.blur);
        ad_log_alpha_opaque("drawer window", drawerWindow);
        ad_log_alpha_opaque("drawer view", ui.drawer);
        ad_log_alpha_opaque("drawer blur", ui.blur);
        ad_log_alpha_opaque("drawer tint", ui.tint);
        ad_log_alpha_opaque("drawer scroll", ui.scroll);
        ad_log_frame("drawer tint hosted", ui.tint);
        ad_log_frame("drawer dim", ui.dim);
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

    // v28: stock App Library objects (probe + log evidence).
    uint64_t libraryVC = ad_find_child_vc(
        homeVC, "SBHLibraryViewController", 5);
    if (!r_is_objc_ptr(libraryVC)) {
        libraryVC = ad_find_child_vc(homeVC, "SBLibraryViewController", 5);
    }
    uint64_t iconCtrlCls = r_class("SBIconController");
    uint64_t iconController = r_is_objc_ptr(iconCtrlCls) &&
        r_responds(iconCtrlCls, "sharedInstance")
        ? r_msg2_main(iconCtrlCls, "sharedInstance", 0, 0, 0, 0) : 0;
    uint64_t iconManager = r_is_objc_ptr(iconController) &&
        r_responds(iconController, "iconManager")
        ? r_msg2_main(iconController, "iconManager", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(libraryVC) && r_is_objc_ptr(iconManager) &&
        r_responds(iconManager, "overlayLibraryViewController")) {
        libraryVC = r_msg2_main(iconManager,
                                "overlayLibraryViewController", 0,0,0,0);
    }
    {
        char libCls[96] = {0}, mgrCls[96] = {0};
        if (r_is_objc_ptr(libraryVC)) ad_class_name(libraryVC, libCls, sizeof(libCls));
        if (r_is_objc_ptr(iconManager)) ad_class_name(iconManager, mgrCls, sizeof(mgrCls));
        printf("[AD] stock library vc=%#llx class=%s iconManager=%#llx "
               "class=%s supported=%d allowed=%d canPresent=%d "
               "setVisible=%d overscroll=%d container=%d\n",
               (unsigned long long)libraryVC, libCls[0] ? libCls : "(none)",
               (unsigned long long)iconManager, mgrCls[0] ? mgrCls : "(none)",
               (r_is_objc_ptr(iconController) && r_responds(iconController, "isAppLibrarySupported"))
                   ? (int)r_msg2_main(iconController, "isAppLibrarySupported", 0,0,0,0) : -1,
               (r_is_objc_ptr(iconController) && r_responds(iconController, "isAppLibraryAllowed"))
                   ? (int)r_msg2_main(iconController, "isAppLibraryAllowed", 0,0,0,0) : -1,
               (r_is_objc_ptr(iconManager) && r_responds(iconManager, "canPresentOverscrollLibraryForPageTransition"))
                   ? (int)r_msg2_main(iconManager, "canPresentOverscrollLibraryForPageTransition", 0,0,0,0) : -1,
               (r_is_objc_ptr(iconManager) && r_responds(iconManager, "setMainDisplayLibraryViewVisible:libraryViewTransitioning:")) ? 1 : 0,
               (r_is_objc_ptr(iconManager) && r_responds(iconManager, "_updateOverscrollModalLibraryForScrollToPresented:")) ? 1 : 0,
               (r_is_objc_ptr(libraryVC) && r_responds(libraryVC, "containerViewController")) ? 1 : 0);
        fflush(stdout);
    }
    if (!ad_install_exports(jsExportProto, spotlightVC, homeVC, uiApp,
                            dimmingWindow, drawerWindow,
                            spotlightView, spotlightHostView,
                            switcherWindow, homeWindow, ccWindow,
                            coverWindow, switcherState, workspace, libraryVC, iconManager,
                            iconController)) {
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
    char layoutJSON[320];
    snprintf(layoutJSON, sizeof(layoutJSON),
             "{\"cols\":%d,\"tileW\":%.2f,\"tileH\":%.2f,"
             "\"headerH\":%.2f,\"width\":%.2f,\"height\":%.2f,"
             "\"topInset\":%.2f}",
             AD_COLS, screenW / AD_COLS, AD_TILE_H, AD_HEADER_H,
             screenW, screenH, screenH * 0.10);
    uint64_t dataStr = dataJSON ? r_nsstr_retained(dataJSON) : 0;
    uint64_t layoutStr = r_nsstr_retained(layoutJSON);
    free(dataJSON);
    free(apps);

    ad_js_set_global(ctx, "adDrawer", ui.drawer);
    ad_js_set_global(ctx, "adDim", ui.dim);
    ad_js_set_global(ctx, "adDrawerWindow", drawerWindow);
    ad_js_set_global(ctx, "adScroll", ui.scroll);
    ad_js_set_global(ctx, "adSheetScroll", ui.sheetScroll);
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
    ad_js_set_global(ctx, "adWorkspace", workspace);
    ad_js_set_global(ctx, "adLibraryVC", libraryVC);
    ad_js_set_global(ctx, "adIconManager", iconManager);
    ad_js_set_global(ctx, "adIconController", iconController);
    // v19: tells JS the native background-thread launch is
    // armed, so it must not open synchronously itself.
    if (r_is_objc_ptr(workspace)) {
        uint64_t numCls = ad_class_cached("NSNumber");
        uint64_t yesNum = r_is_objc_ptr(numCls)
            ? r_msg2_main(numCls, "numberWithBool:", 1, 0, 0, 0) : 0;
        if (r_is_objc_ptr(yesNum)) {
            ad_js_set_global(ctx, "adNativeLaunch", yesNum);
        }
        printf("[AD] native background launch armed\n");
        fflush(stdout);
    }
    // v25/v26: pre-created native animations (snap + scrub) (JS configures and
    // adds them to layers at snap time). Spring matches the
    // old JS spring: stiffness 180, damping ratio 0.86
    // (damping = 2*sqrt(180)*0.86 ~= 23.07), mass 1.
    {
        uint64_t springCls = ad_class_cached("CASpringAnimation");
        uint64_t keyPath = r_nsstr_retained("transform.translation.y");
        uint64_t springAnim = (r_is_objc_ptr(springCls) &&
                               r_is_objc_ptr(keyPath))
            ? r_msg2_main(springCls, "animationWithKeyPath:",
                          keyPath, 0, 0, 0) : 0;
        ad_release(keyPath);
        if (r_is_objc_ptr(springAnim)) {
            r_msg2_main(springAnim, "retain", 0, 0, 0, 0);
            ad_send_double(springAnim, "setMass:", 1.0);
            ad_send_double(springAnim, "setStiffness:", 180.0);
            ad_send_double(springAnim, "setDamping:", 23.07);
            ad_js_set_global(ctx, "adSpringAnim", springAnim);
            ad_set_assoc_object(homeVC, "cyanideAppDrawerSpringAnim",
                                springAnim);
            ad_release(springAnim);
        }
        uint64_t basicCls = ad_class_cached("CABasicAnimation");
        uint64_t opKey = r_nsstr_retained("opacity");
        uint64_t dimAnim = (r_is_objc_ptr(basicCls) &&
                            r_is_objc_ptr(opKey))
            ? r_msg2_main(basicCls, "animationWithKeyPath:",
                          opKey, 0, 0, 0) : 0;
        ad_release(opKey);
        if (r_is_objc_ptr(dimAnim)) {
            r_msg2_main(dimAnim, "retain", 0, 0, 0, 0);
            ad_js_set_global(ctx, "adDimAnim", dimAnim);
            ad_set_assoc_object(homeVC, "cyanideAppDrawerDimAnim",
                                dimAnim);
            ad_release(dimAnim);
        }
        printf("[AD] native spring anim spring=%d dim=%d\n",
               r_is_objc_ptr(springAnim) ? 1 : 0,
               r_is_objc_ptr(dimAnim) ? 1 : 0);
        fflush(stdout);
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

    // v12: Dock pan (home window) + drawer pan, event-driven into
    // JS. Recognizers/invocations retained in an array associated
    // with homeVC; removed again in stop.
    uint64_t panTargets = r_msg2_main(
        ad_class_cached("NSMutableArray"), "array", 0, 0, 0, 0);
    int dockBudget = 512;
    uint64_t dockView = ad_find_dock_view(homeWindow, 0, &dockBudget);
    uint64_t homePanHost = r_is_objc_ptr(dockView) ? dockView : homeWindow;
    {
        char hostCls[96] = {0};
        ad_class_name(homePanHost, hostCls, sizeof(hostCls));
        printf("[AD] home pan host=%#llx class=%s dockFound=%d\n",
               (unsigned long long)homePanHost,
               hostCls[0] ? hostCls : "?",
               r_is_objc_ptr(dockView) ? 1 : 0);
        fflush(stdout);
    }
    struct { const char *fn; const char *global; uint64_t host; }
        panSpecs[2] = {
            { "adHomePanEvent", "adHomePan", homePanHost },
            { "adDrawerPanEvent", "adDrawerPan", ui.drawer },
        };
    for (int pi = 0; pi < 2; pi++) {
        uint64_t fnKey2 = r_nsstr_retained(panSpecs[pi].fn);
        uint64_t panFn = r_is_objc_ptr(fnKey2)
            ? r_msg2_main(ctx, "objectForKeyedSubscript:", fnKey2,
                          0, 0, 0) : 0;
        ad_release(fnKey2);
        if (!r_is_objc_ptr(panFn) || !r_is_objc_ptr(panSpecs[pi].host)) {
            printf("[AD] pan %s unavailable (fn=%#llx host=%#llx)\n",
                   panSpecs[pi].fn, (unsigned long long)panFn,
                   (unsigned long long)panSpecs[pi].host);
            continue;
        }
        ADInvocationArg panArg = { &emptyArr, sizeof(emptyArr) };
        uint64_t panInv = ad_invocation(panFn, "callWithArguments:",
                                        &panArg, 1);
        uint64_t pan = r_is_objc_ptr(panInv)
            ? ad_make_pan_recognizer(panInv, false) : 0;
        if (!r_is_objc_ptr(pan)) {
            printf("[AD] pan %s creation failed\n", panSpecs[pi].fn);
            ad_release(panInv);
            continue;
        }
        ad_js_set_global(ctx, panSpecs[pi].global, pan);
        // v21: drawer pan only while open (JS re-enables on
        // finishOpen); a live pan on the hidden drawer view must
        // not see touches meant for home/switcher.
        if (pi == 1) r_msg2_main(pan, "setEnabled:", 0, 0, 0, 0);
        r_msg2_main(panSpecs[pi].host, "addGestureRecognizer:",
                    pan, 0, 0, 0);
        if (r_is_objc_ptr(panTargets)) {
            r_msg2_main(panTargets, "addObject:", pan, 0, 0, 0);
            r_msg2_main(panTargets, "addObject:", panInv, 0, 0, 0);
            r_msg2_main(panTargets, "addObject:", panSpecs[pi].host,
                        0, 0, 0);
        }
        printf("[AD] pan installed %s host=%#llx\n", panSpecs[pi].fn,
               (unsigned long long)panSpecs[pi].host);
        ad_release(panInv);
        ad_release(pan);
    }
    fflush(stdout);

    ADInvocationArg tickArg = { &emptyArr, sizeof(emptyArr) };
    uint64_t tickInv = ad_invocation(jsFn, "callWithArguments:",
                                     &tickArg, 1);
    printf("[AD] phase: tick invocation %s\n",
           r_is_objc_ptr(tickInv) ? "created" : "failed");
    fflush(stdout);
    if (!r_is_objc_ptr(tickInv) ||
        !ad_schedule_tick_timer(homeVC, tickInv, 0.25, kADTimerKey)) {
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
    // v19: CADisplayLink 80-120 Hz for snap spring. v18's
    // 1/120 NSTimer still felt 60 Hz (timer coalescing + a
    // JSValue call every 8.3ms forever). Display link is
    // vsync-driven, preferredFrameRateRange 80/120/120, and
    // paused while idle (JS unpauses on snap start).
    uint64_t animKey = r_nsstr_retained("adAnimTick");
    uint64_t animFn = r_is_objc_ptr(animKey)
        ? r_msg2_main(ctx, "objectForKeyedSubscript:", animKey, 0, 0, 0)
        : 0;
    ad_release(animKey);
    uint64_t animInv = 0;
    if (r_is_objc_ptr(animFn)) {
        ADInvocationArg animArg = { &emptyArr, sizeof(emptyArr) };
        animInv = ad_invocation(animFn, "callWithArguments:",
                                &animArg, 1);
        uint64_t dlCls = ad_class_cached("CADisplayLink");
        uint64_t displayLink = (r_is_objc_ptr(animInv) &&
                                r_is_objc_ptr(dlCls))
            ? r_msg2_main(dlCls, "displayLinkWithTarget:selector:",
                          animInv, ad_invoke_sel(), 0, 0) : 0;
        if (r_is_objc_ptr(displayLink)) {
            // CAFrameRateRange {float min, max, preferred}
            float range[3] = { 80.0f, 120.0f, 120.0f };
            ADInvocationArg rangeArg = { range, sizeof(range) };
            uint64_t rangeInv = ad_invocation(displayLink,
                "setPreferredFrameRateRange:", &rangeArg, 1);
            if (r_is_objc_ptr(rangeInv)) {
                r_msg2_main(rangeInv, "invoke", 0, 0, 0, 0);
                ad_release(rangeInv);
            }
            r_msg2_main(displayLink, "setPaused:", 1, 0, 0, 0);
            uint64_t NSRunLoop = ad_class_cached("NSRunLoop");
            uint64_t loop = r_is_objc_ptr(NSRunLoop)
                ? r_msg2_main(NSRunLoop, "mainRunLoop", 0, 0, 0, 0) : 0;
            uint64_t commonMode = r_nsstr_retained("kCFRunLoopCommonModes");
            if (r_is_objc_ptr(loop) && r_is_objc_ptr(commonMode)) {
                r_msg2_main(displayLink, "addToRunLoop:forMode:",
                            loop, commonMode, 0, 0);
            }
            ad_release(commonMode);
            ad_js_set_global(ctx, "adDisplayLink", displayLink);
            ad_set_assoc_object(homeVC, kADAnimTimerKey, displayLink);
            printf("[AD] phase: display link installed (v26 CA scrub fraction, native snap)\n");
        } else {
            printf("[AD] display link installation failed\n");
        }
        fflush(stdout);
    }
    usleep(600000);
    ad_log_debug_signals("heartbeat");

    // Keep everything alive past Cyanide closing: associated objects on
    // the home screen view controller (RETAIN_NONATOMIC), mirroring
    // fastlockx_lite. Our alloc/init references are released after.
    ad_set_assoc_object(homeVC, kADJSContextKey, ctx);
    ad_set_assoc_object(homeVC, kADTickInvKey, tickInv);
    if (r_is_objc_ptr(panTargets)) {
        ad_set_assoc_object(homeVC, kADPanKey, panTargets);
    }
    if (r_is_objc_ptr(animInv)) {
        ad_set_assoc_object(homeVC, kADAnimInvKey, animInv);
        ad_release(animInv);
    }
    ad_set_assoc_object(homeVC, kADDrawerKey, ui.drawer);
    if (r_is_objc_ptr(ui.sheetScroll)) {
        ad_set_assoc_object(homeVC, "cyanideAppDrawerSheetScroll",
                            ui.sheetScroll);
    }
    ad_set_assoc_object(homeVC, kADDimKey, ui.dim);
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
    ad_release(ui.sheetScroll);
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
             "Swipe up from the Dock. Respring restores stock.\n",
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
    uint64_t animTimer = ad_assoc_object(homeVC, kADAnimTimerKey);
    if (r_is_objc_ptr(animTimer) &&
        r_responds(animTimer, "invalidate")) {
        r_msg2_main(animTimer, "invalidate", 0, 0, 0, 0);
    }
    // v12: remove pan recognizers (targets array holds
    // pan, invocation, host triples).
    uint64_t panTargets = ad_assoc_object(homeVC, kADPanKey);
    if (r_is_objc_ptr(panTargets)) {
        uint64_t panCount = r_msg2_main(panTargets, "count", 0, 0, 0, 0);
        for (uint64_t pi = 0; pi + 2 < panCount; pi += 3) {
            uint64_t pan = r_msg2_main(panTargets, "objectAtIndex:",
                                       pi, 0, 0, 0);
            uint64_t host = r_msg2_main(panTargets, "objectAtIndex:",
                                        pi + 2, 0, 0, 0);
            if (r_is_objc_ptr(host) && r_is_objc_ptr(pan)) {
                r_msg2_main(host, "removeGestureRecognizer:",
                            pan, 0, 0, 0);
            }
        }
    }
    uint64_t drawer = ad_assoc_object(homeVC, kADDrawerKey);
    if (r_is_objc_ptr(drawer)) {
        r_msg2_main(drawer, "setHidden:", 1, 0, 0, 0);
        r_msg2_main(drawer, "removeFromSuperview", 0, 0, 0, 0);
    }
    uint64_t dimView = ad_assoc_object(homeVC, kADDimKey);
    if (r_is_objc_ptr(dimView)) {
        r_msg2_main(dimView, "setHidden:", 1, 0, 0, 0);
        r_msg2_main(dimView, "removeFromSuperview", 0, 0, 0, 0);
    }
    uint64_t drawerWindow = ad_assoc_object(homeVC, kADWindowKey);
    if (r_is_objc_ptr(drawerWindow)) {
        r_msg2_main(drawerWindow, "setHidden:", 1, 0, 0, 0);
    }
    ad_set_assoc_object(homeVC, kADTimerKey, 0);
    ad_set_assoc_object(homeVC, kADAnimTimerKey, 0);
    ad_set_assoc_object(homeVC, kADAnimInvKey, 0);
    ad_set_assoc_object(homeVC, kADPanKey, 0);
    ad_set_assoc_object(homeVC, kADTickInvKey, 0);
    ad_set_assoc_object(homeVC, kADDrawerKey, 0);
    ad_set_assoc_object(homeVC, kADDimKey, 0);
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
