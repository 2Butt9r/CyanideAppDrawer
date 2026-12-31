#!/usr/bin/env python3
"""Phase 2: live-proven offsets for targets with no static offsets_24a94425.h row.

Compiles the real rc_layout.m into a test binary with a simulated kernel RAM
buffer, runs it on a fake unlisted machine/build (so KRWDuoRemoteCallCurrentTarget()
is Unsupported and KRWDuoRemoteCallOffsetsForCurrentTarget() is NULL), and checks
that KRWDuoRemoteCallOffsetsEffective() only returns a struct when every
supplemental structural proof is unique and exact.
"""
import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
KRW = ROOT / "Cyanide/terminus/sources/krw"
KEX = ROOT / "Cyanide/kexploit"

HARNESS = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <stdbool.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <dlfcn.h>
#include <sys/sysctl.h>
#include <unistd.h>

static const char *gMachine = "iPhone99,9", *gBuild = "24A5399z";
static int fake_sysctl(const char *name, void *out, size_t *size, void *n, size_t nl) {
    (void)n; (void)nl;
    const char *s = strcmp(name, "hw.machine") == 0 ? gMachine :
                    strcmp(name, "kern.osversion") == 0 ? gBuild :
                    strcmp(name, "kern.osproductversion") == 0 ? "27.0" : NULL;
    if (s) {
        size_t need = strlen(s) + 1;
        if (out) { if (*size < need) return -1; memcpy(out, s, need); }
        *size = need;
        return 0;
    }
    uint32_t v = 0x1b588bb3;
    if (out) memcpy(out, &v, 4);
    *size = 4;
    return 0;
}
#define sysctlbyname fake_sysctl
#define proc_listpids fake_proc_listpids
#define proc_name fake_proc_name
static int fake_proc_listpids(uint32_t a, uint32_t b, void *c, int d);
static int fake_proc_name(int pid, void *buf, uint32_t size);

#include "rc_layout.m"

static int fake_proc_listpids(uint32_t a, uint32_t b, void *c, int d) {
    (void)a; (void)b; (void)c; (void)d; return 0;
}
static int fake_proc_name(int pid, void *buf, uint32_t size) {
    (void)pid;
    const char *name = "DynTest";
    size_t n = strlen(name) + 1;
    if (size < n) return 0;
    memcpy(buf, name, n);
    return (int)n;
}

bool gKernelUsesMTE = false;
uint64_t TerminusResolvedAllproc, TerminusResolvedPidHashDescriptor, TerminusResolvedPlatformTaskPolicy;
uint32_t TerminusResolvedProcTaskOffset, TerminusResolvedThreadTROOffset,
         TerminusResolvedThreadROTaskOffset, TerminusResolvedTaskSharedSlideOffset;

#define RAM_SIZE (32u * 1024u * 1024u)
static uint8_t simRam[RAM_SIZE];      // static kernel image window
static uint8_t heapRam[RAM_SIZE];     // far-away zone heap (simBase + 1 GB)
static uint64_t simBase;
static uint64_t simHeapBase;
static uint64_t simSlide = 0x24000000ULL;
static uint32_t stackMutex, stackCtid, stackIPC, stackAST, stackGuard;

static uint8_t *simPtr(uint64_t addr) {
    if (addr >= simBase && addr - simBase < RAM_SIZE)
        return simRam + (addr - simBase);
    if (addr >= simHeapBase && addr - simHeapBase < RAM_SIZE)
        return heapRam + (addr - simHeapBase);
    return NULL;
}

static long gResolveReads = 0;
int krw_kreadbuf(uint64_t kaddr, void *output, size_t size) {
    ++gResolveReads;
    if (size == 0) return KRWStatusOK;
    uint8_t *p0 = simPtr(kaddr), *plast = simPtr(kaddr + size - 1);
    if (!p0 || !plast || plast < p0) return 1;
    memcpy(output, p0, size);
    return KRWStatusOK;
}
KRWInfo krw_info(void) {
    KRWInfo i = { .kernelSlide = simSlide, .kernelBase = simBase };
    return i;
}
BOOL krw_is_ready(void) { return YES; }
int krw_pid_hash_descriptor(uint64_t *address) {
    *address = simBase + 0x1801000ULL;
    return KRWStatusOK;
}
int krw_remotecall_stack_layout(KRWRemoteCallStackLayout *l) {
    memset(l, 0, sizeof(*l));
    l->lockReturn = simBase + 0x123456ULL;
    l->spillFromFP = -72;
    l->threadMutexOffset = stackMutex;
    l->threadCtidOffset = stackCtid;
    l->threadIPCActiveOffset = stackIPC;
    l->threadASTOffset = stackAST;
    l->taskExcGuardOffset = stackGuard;
    l->exceptionActionSize = 0x20;
    return KRWStatusOK;
}

static void w32(uint64_t addr, uint32_t v) { memcpy(simPtr(addr), &v, 4); }
static void w64(uint64_t addr, uint64_t v) { memcpy(simPtr(addr), &v, 8); }

static uint32_t hash_pid(uint32_t pid) {
    pid ^= pid >> 16; pid *= 0x7feb352dU;
    pid ^= pid >> 15; pid *= 0x846ca68bU;
    pid ^= pid >> 16;
    return pid;
}

static void build_kernel(int selfIndex, uint64_t t_tro, uint32_t userStateOff,
                         uint32_t ctrlPortOff, uint32_t ropOff,
                         int breakAllproc, int dupUserState) {
    memset(simRam, 0, sizeof(simRam));
    memset(heapRam, 0, sizeof(heapRam));
    simHeapBase = simBase + 0x40000000ULL;
    stackMutex = (uint32_t)(t_tro + 0x28);
    stackCtid = (uint32_t)(t_tro + 0xd8);
    stackIPC = 0x43b;
    stackAST = (uint32_t)(t_tro + 0x1c);
    stackGuard = 0x614;

    uint64_t heap = simHeapBase;
    uint64_t allprocVar = simBase + 0x1800000ULL;
    uint64_t procAddr[6];
    for (int i = 0; i < 6; ++i) {
        uint64_t p = heap + (uint64_t)i * 0x10000ULL;
        procAddr[i] = p;
        w64(p + 0x18, p + 0x2000ULL);
        w64(p + 0x2000ULL + 0x8, p + 0x900ULL);
        w32(p + 0x60, (uint32_t)(getpid() + i + 100));
    }
    for (int i = 0; i < 6; ++i) {
        uint64_t p = procAddr[i];
        w64(p + 0, (i < 5) ? procAddr[i + 1] : 0);
        w64(p + 0x8, (i == 0) ? allprocVar : procAddr[i - 1]);
    }
    w64(allprocVar, procAddr[0]);
    if (breakAllproc) {
        for (int i = 0; i < 6; ++i) w64(procAddr[i] + 0, 0x1234); // breaks *(prev)==cur backlink
    }

    uint64_t selfProc = procAddr[selfIndex];
    w32(selfProc + 0x60, (uint32_t)getpid());

    uint64_t tableVA = simBase + 0x1908000ULL;
    uint64_t desc = (tableVA & ((1ULL << 42) - 1)) | (61ULL << 48); // mask = 7
    w64(simBase + 0x1801000ULL, desc);
    uint32_t index = hash_pid((uint32_t)getpid()) & 7;
    w64(tableVA + index * 8, selfProc + 0xa0);
    w64(selfProc + 0xa0, 0);

    memcpy(simPtr(selfProc + 0x56d), "DynTest", 8);

    uint64_t selfTask = selfProc + 0x900ULL;
    uint64_t th = selfProc + 0x4000ULL;
    w64(selfTask + 0x50, th);
    w64(th + t_tro - 8, selfTask + 0x50);
    uint64_t troAddr = selfProc + 0x6000ULL;
    w64(th + t_tro, troAddr);
    w64(troAddr + 0x0, th);
    w64(troAddr + 0x28, selfTask);
    w64(troAddr + 0x18, selfProc); // troProc = 0x18 (0x20 left 0)

    w32(th + stackCtid, 4242);

    Dl_info dinfo; void *sym = dlsym(RTLD_DEFAULT, "getpid");
    uint32_t liveSlide = 0;
    if (sym && dladdr(sym, &dinfo)) {
        for (uint32_t i = 0; i < _dyld_image_count(); ++i) {
            if (_dyld_get_image_header(i) == dinfo.dli_fbase) {
                liveSlide = (uint32_t)_dyld_get_image_vmaddr_slide(i); break;
            }
        }
    }
    w32(selfTask + 0x640, liveSlide);

    uint64_t u1 = selfProc + 0x8000ULL;
    w64(th + userStateOff, u1);
    w32(u1 + 0, 0x15);
    w64(u1 + 0x100, 0x16f123450ULL);
    if (dupUserState) {
        uint32_t otherOff = userStateOff == 0x110 ? 0x108 : 0x110;
        if (dupUserState == 2) {
            // Real iOS 27 kernels expose the same saved state at both fields.
            w64(th + otherOff, u1);
        } else {
            // Two different valid-looking states must remain ambiguous.
            uint64_t u2 = selfProc + 0x8100ULL;
            w64(th + otherOff, u2);
            w32(u2 + 0, 0x15);
            w64(u2 + 0x100, 0x16f123450ULL);
        }
    }

    uint64_t portAddr = selfProc + 0x8200ULL;
    w64(th + ctrlPortOff, portAddr);
    w32(portAddr + 0, 0x80000d); // io_bits IKOT_THREAD_CONTROL = decimal 13
    w64(portAddr + 0x50, th);

    uint64_t keyA = 0x1122334455667788ULL, keyB = 0x99aabbccddeeff00ULL;
    // M1/24A446 has a nonzero word before the ROP/JOP pair. The proof must
    // identify the pair itself, as jinsb inj_discover does, not a 0-key-key
    // triple.
    w64(th + ropOff - 8, 0x0102030405060708ULL);
    w64(th + ropOff, keyA);
    w64(th + ropOff + 8, keyB);
    w64(selfTask + 0x400, keyA);
    w64(selfTask + 0x408, keyB);

    uint64_t space = selfProc + 0x9000ULL;
    uint64_t ipcTable = simBase + 0x1a08000ULL;
    uint64_t portSelf = selfProc + 0x9100ULL;
    w64(selfTask + 0x310, space);
    w64(space + 0x48, ipcTable);
    uint64_t entry = ipcTable + ((uint64_t)(uint32_t)mach_task_self() >> 8) * 0x18ULL;
    w64(entry + 0, portSelf);
    w64(portSelf + 0x50, selfTask);
}

static int check(int cond, const char *what) {
    if (!cond) { printf("FAIL: %s\n", what); return 1; }
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 2) return 2;
    const char *mode = argv[1];
    int failures = 0;

    int is39 = strcmp(mode, "variant") == 0 ||
               strcmp(mode, "mirror_userstate39") == 0;
    int isM1 = strcmp(mode, "m1") == 0;
    simBase = is39 ? 0xfffffff00700c000ULL : 0xfffffe000700c000ULL;
    int selfIndex = strcmp(mode, "firstnode") == 0 ? 0 : 2;
    uint64_t t_tro = is39 ? 0x410 : isM1 ? 0x408 : 0x420;
    uint32_t userStateOff = is39 ? 0x108 : 0x110;
    uint32_t ctrlPort = (t_tro == 0x408) ? 0x440 :
        (t_tro == 0x410 ? 0x448 : 0x458);
    uint32_t ropOff = (t_tro == 0x408) ? 0x1c0 :
        (t_tro == 0x410 ? 0x1c8 : 0x1d0);
    int dupU = strcmp(mode, "bad_userstate") == 0 ? 1 :
        (strstr(mode, "mirror_userstate") == mode ? 2 : 0);
    int badAP = strcmp(mode, "bad_allproc") == 0;
    if (dupU == 1 || badAP) {
        // Use default m5 fixture with the requested corruption.
        t_tro = 0x420; userStateOff = 0x110; ctrlPort = 0x458; ropOff = 0x1d0;
    }

    if (strcmp(mode, "listed") == 0 || strcmp(mode, "listed-force") == 0) {
        gMachine = "iPhone17,2";
        gBuild = "24B115";
    }

    build_kernel(selfIndex, t_tro, userStateOff, ctrlPort, ropOff, badAP, dupU);
    if (strcmp(mode, "slide_618") == 0 || strcmp(mode, "slide_6a0") == 0) {
        // Move the live slide outside the old 0x620..0x660 window.
        uint64_t st = simHeapBase + (uint64_t)selfIndex * 0x10000ULL + 0x900ULL;
        uint32_t v = 0; memcpy(&v, simPtr(st + 0x640), 4);
        w32(st + 0x640, 0);
        w32(st + (strcmp(mode, "slide_618") == 0 ? 0x618 : 0x6a0), v);
    }

    if (strcmp(mode, "listed") == 0 || strcmp(mode, "listed-force") == 0) {
        failures += check(KRWDuoRemoteCallOffsetsForCurrentTarget() != NULL, "expected static row for iPhone17,2/24B115");
        BOOL forceExpected = strcmp(mode, "listed-force") == 0;
        failures += check(KRWDuoRemoteCallForceLiveOffsetsEnabled() == forceExpected, "force-live flag state");
        NSString *err2 = nil;
        failures += check(RCDemoResolveTarget(&err2), "listed RCDemoResolveTarget succeeds");
        const KRWDuoRemoteCallOffsets *ef = KRWDuoRemoteCallOffsetsEffective();
        failures += check(ef != NULL, "listed Effective non-NULL");
        if (ef) {
            if (forceExpected) {
                failures += check(ef->thread_control_port == 0x458 && ef->thread_machine_user_state == 0x110,
                                  "force-live returns live-proven user_state/control_port");
                failures += check(ef->allproc == simBase + 0x1800000ULL - simSlide, "force-live unslid allproc");
            } else {
                failures += check(ef->allproc == KRWDuoRemoteCallOffsetsForCurrentTarget()->allproc,
                                  "normal listed Effective keeps static allproc base");
            }
        }
        NSString *rep = KRWDuoRemoteCallLiveOffsetReport();
        failures += check([rep containsString:@"SUMMARY:"] &&
                          [rep containsString:@"platform_task_policy (info):"], "report has summary and policy note");
        if (failures) { printf("%s: %d checks FAILED\n%s\n", mode, failures, rep.UTF8String); return 1; }
        printf("%s: listed live/force checks passed\n", mode);
        return failures ? 1 : 0;
    }

    failures += check(KRWDuoRemoteCallCurrentTarget() == KRWDuoRemoteCallTargetUnsupported, "expected Unsupported enum");
    failures += check(KRWDuoRemoteCallOffsetsForCurrentTarget() == NULL, "expected NULL static ForCurrentTarget");
    failures += check(KRWDuoRemoteCallOffsetsEffective() == NULL, "Effective before resolve must be NULL");

    NSString *err = nil;
    gResolveReads = 0;
    BOOL ok = RCDemoResolveTarget(&err);
    if (!ok) printf("resolve error: %s\n", err.UTF8String ?: "?");
    failures += check(ok, "RCDemoResolveTarget base layout should succeed");
    const KRWDuoRemoteCallOffsets *e = KRWDuoRemoteCallOffsetsEffective();
    if (dupU == 1 || badAP) {
        failures += check(e == NULL, "corrupt supplemental input must not yield Effective offsets");
        failures += check(KRWDuoRemoteCallOffsetsEffective() == NULL, "still NULL");
    } else {
        if (e == NULL) {
            printf("FAIL: Expected non-NULL dynamic Effective offsets\n");
            failures++;
        } else {
            uint64_t allprocExpected = simBase + 0x1800000ULL;
            failures += check(e->allproc == allprocExpected - simSlide, "allproc unslid mismatch");
            failures += check(e->pid_hash_descriptor == (simBase + 0x1801000ULL) - simSlide, "pid_hash unslid mismatch");
            failures += check(e->thread_t_tro == t_tro, "thread_t_tro mismatch");
            failures += check(e->thread_task_threads == t_tro - 0x10, "thread_task_threads mismatch");
            failures += check(e->thread_machine_user_state == userStateOff, "user_state mismatch");
            failures += check(e->thread_control_port == ctrlPort, "control_port mismatch");
            failures += check(e->thread_rop_pid == ropOff, "rop_pid mismatch");
            failures += check(e->thread_jop_pid == ropOff + 8, "jop_pid mismatch");
            failures += check(e->thread_mach_exc_os_reason == (t_tro - 0x60), "mach_exc os_reason mismatch");
            failures += check(e->thread_mach_exc_code == (t_tro - 0x58), "mach_exc code mismatch");
            failures += check(e->task_shared_region_slide != 0, "task_shared_region_slide nonzero");
            if (strcmp(mode, "slide_618") == 0)
                failures += check(e->task_shared_region_slide == 0x618, "slide offset 0x618 resolved live");
            if (strcmp(mode, "slide_6a0") == 0)
                failures += check(e->task_shared_region_slide == 0x6a0, "slide offset 0x6a0 resolved live");
            failures += check(e->proc_task == 0x900, "proc_task delta");
            failures += check(e->ipc_port_kobject == 0x50 && e->ipc_space_table == 0x48, "ipc constants");
            failures += check(KRWDuoRemoteCallOffsetsEffective() == e, "stable cached pointer");
            // Snapshot-batched resolve budget (baseline per-word loop was 66-70 calls).
            printf("%s: resolve kreadbuf calls = %ld\n", mode, gResolveReads);
            failures += check(gResolveReads <= 45, "resolve read budget (<= 45 kreadbuf calls)");
        }
    }

    if (failures) { printf("%s: %d checks FAILED\n", mode, failures); return 1; }
    printf("%s: all dynamic live-offset checks passed\n", mode);
    return 0;
}
'''


class DynamicTweaksTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        tmp = pathlib.Path(cls.tmp.name)
        m = tmp / "h.m"
        m.write_text(HARNESS)
        cls.exe = tmp / "h"
        subprocess.run([
            "clang", "-fobjc-arc", "-w",
            "-I", str(KRW), "-I", str(KEX),
            str(m), "-framework", "Foundation", "-o", str(cls.exe),
        ], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def run_scenario(self, name, extra_args=()):
        r = subprocess.run([str(self.exe), name, *extra_args], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, f"{name}: {r.stdout}\n{r.stderr}")

    def test_dynamic_live_offset_proofs(self):
        for name in ("m5", "m1", "variant", "firstnode", "bad_userstate",
                     "bad_allproc", "mirror_userstate", "mirror_userstate39",
                     "slide_618", "slide_6a0"):
            self.run_scenario(name)

    def test_listed_and_force_live_offsets_and_report(self):
        self.run_scenario("listed")
        # NSArgumentDomain argument: never touches on-disk preferences.
        self.run_scenario("listed-force", ["-CyanideTerminusForceDynamicOffsets", "YES"])

    def test_gates_and_wiring(self):
        backend = (KEX / "terminus_backend.m").read_text()
        duo = (KRW / "duo_milestone.m").read_text()
        self.assertIn("!TerminusDynamicTweaksPromotedFor(machine, build);", backend)
        self.assertIn("if (TerminusDynamicTweaksPromotedFor(machine, build))\n        return TerminusSupportSupported;", backend)
        self.assertIn("TerminusTryVerifyDynamicTweaksNow();", backend)
        self.assertNotIn("TerminusDynamicTweaksPromotedFor(m, TerminusSysctl(@\"kern.osversion\")) &&", backend)
        self.assertIn("terminus_backend_dynamic_tweaks_promoted();", duo)
        self.assertIn("dynamicStaticless && (!liveResolved || !KRWDuoRemoteCallOffsetsEffective())", duo)
        # Force-live UI, backend persistence, and A13 Legacy routing.
        si = (ROOT / "Cyanide/SystemInfoViewController.m").read_text()
        self.assertIn("terminus_backend_set_force_dynamic_offsets(true)", si)
        self.assertIn("terminus_backend_live_offset_report()", si)
        self.assertIn("void terminus_backend_set_force_dynamic_offsets(bool enabled)", backend)
        self.assertIn("RCDemoCurrentTarget() == RCDemoTargetLegacy", backend)
        self.assertIn("TerminusCaptureLiveOffsetReport();", backend)
        self.assertIn('@"CyanideTerminusForceDynamicOffsets"', backend)
        offsets = (KEX / "offsets.m").read_text()
        self.assertIn("(KRWDuoRemoteCallOffsetsEffective() ?", offsets)

    def test_beta_force_proof_runs_before_springboard_gate(self):
        settings = (ROOT / "Cyanide/SettingsViewController.m").read_text()
        helper_start = settings.index(
            "static BOOL settings_beta_live_proof_pending(void)")
        helper_end = settings.index("\n}\n", helper_start)
        helper = settings[helper_start:helper_end]
        self.assertIn("terminus_backend_force_dynamic_offsets()", helper)
        self.assertIn("terminus_backend_is_ios_beta_build()", helper)
        self.assertIn("terminus_backend_file_tools_only()", helper)

        run_start = settings.index(
            "static void settings_run_actions_internal(")
        early_gate = settings.index(
            "if (needsSpringBoard && settings_springboard_session_blocked() &&",
            run_start)
        kernel_stage = settings.index(
            "if (needsKernelPrimitiveStage)", run_start)
        deferred_gate = settings.index(
            "// If the forced proof did not unlock this build", run_start)
        self.assertIn("!betaLiveProofPending", settings[early_gate:early_gate + 180])
        self.assertLess(early_gate, kernel_stage)
        self.assertLess(kernel_stage, deferred_gate)
        self.assertIn(
            "settings_springboard_session_blocked())",
            settings[deferred_gate:deferred_gate + 700])

    def test_failed_live_proof_demotes_saved_promotion(self):
        backend = (KEX / "terminus_backend.m").read_text()
        self.assertIn(
            "removeObjectForKey:TerminusDynamicVerifiedKey(machine, build)]",
            backend)
        start = backend.index("static void TerminusTryVerifyDynamicTweaksNow")
        end = backend.index(
            "NSString *terminus_backend_live_offset_report", start)
        body = backend[start:end]
        # Force-dynamic, A13 Legacy, and 42-bit Duo failure paths must all
        # revoke an earlier success for the same machine/build.
        self.assertGreaterEqual(
            body.count("TerminusDemoteDynamicTweaks(dynMachine, dynBuild);"),
            3,
            "every live-proof failure path must demote the stored promotion")


if __name__ == "__main__":
    unittest.main()
