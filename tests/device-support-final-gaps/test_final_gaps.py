#!/usr/bin/env python3
"""Last discoverable offset profiles: iPad 9 early 24A + A12Z (29 pairs).

All offsets come from exact SHA-256-verified Apple kernelcaches (remote range
extraction of the IPSW kernelcache, rcfinder + XPF/lara allproc cross-check), or
are reused on a byte-identical kernelcache SHA. Their ANE carrier geometry is
rejected by target.m (subtype 3 redirect on iPad 9 24A, subtype 1 on A12Z), so
plan_supported must be False and neither Experimental mode nor the allowlist may
admit them. Their RemoteCall targets and offsets are still exact and present.
"""
import json
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
KRW = ROOT / "Cyanide/terminus/sources/krw"
PROFILES = ROOT / "tools/terminus/device_profiles"
sys.path.insert(0, str(ROOT / "tools/terminus"))
import gen_support_matrix as gsm  # noqa: E402

EXPECTED = (
    [(m, b, 3, "redirect") for b in ("24A435", "24A437") for m in ("iPad12,1", "iPad12,2")] +
    [("iPad12,2", "24A446", 3, "redirect")] +
    [(f"iPad8,{i}", b, 1, "redirect" if b.startswith("24A") else "legacy")
     for b in ("24A435", "24A437", "24A446", "24B115", "24B119", "24B156")
     for i in (9, 10, 11, 12)]
)

HARNESS = r"""
#include <stdio.h>
#include <string.h>
#include <sys/sysctl.h>

static const char *gM, *gB;
static int fake_sysctlbyname(const char *name, void *out, size_t *size, void *newp, size_t newlen) {
    (void)newp; (void)newlen;
    const char *s = !strcmp(name, "hw.machine") ? gM : (!strcmp(name, "kern.osversion") ? gB : NULL);
    if (!s || *size < strlen(s) + 1) return -1;
    *size = strlen(s) + 1; memcpy(out, s, *size); return 0;
}
#define sysctlbyname fake_sysctlbyname
uint64_t TerminusResolvedAllproc, TerminusResolvedPidHashDescriptor, TerminusResolvedPlatformTaskPolicy;
uint32_t TerminusResolvedProcTaskOffset, TerminusResolvedThreadTROOffset, TerminusResolvedThreadROTaskOffset, TerminusResolvedTaskSharedSlideOffset;
#include "offsets_24a94425.h"
#include "kernel_manifest.h"

static const char *TargetName(KRWDuoRemoteCallTarget t) {
    switch (t) {
__CASES__
        default: return "other";
    }
}

int main(int argc, char **argv) {
    if (argc != 3) return 2;
    gM = argv[1]; gB = argv[2];
    KRWDuoRemoteCallTarget t = KRWDuoRemoteCallCurrentTarget();
    const KRWKernelManifestEntry *e = KRWKernelManifestFind(gM, gB);
    if (!e) e = KRWKernelManifestFind(gM, KRWOffsetsBuild(gM, gB));
    bool experimental_plan = e && e->supported == 1 && e->plan == 1;
    printf("target=%s\nhas_offsets=%d\nexperimental_plan=%d\n", TargetName(t),
           KRWDuoRemoteCallOffsetsForCurrentTarget() != NULL, experimental_plan ? 1 : 0);
    const KRWDuoRemoteCallOffsets *o = KRWDuoRemoteCallOffsetsForCurrentTarget();
    if (o) {
        printf("allproc=0x%llx\nproc_pid=0x%x\nproc_name=0x%x\n",
               (unsigned long long)o->allproc, o->proc_pid, o->proc_name);
    }
    return 0;
}
"""


class FinalGapsCoverageTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        t = pathlib.Path(cls.tmp.name)
        hdr = (KRW / "offsets_24a94425.h").read_text()
        em = re.search(r"typedef enum \{(.*?)\} KRWDuoRemoteCallTarget;", hdr, re.S).group(1)
        em = re.sub(r"/\*.*?\*/", "", em, flags=re.S)
        names = sorted(set(re.findall(r"\b(KRWDuoRemoteCallTarget\w+)", em)))
        cases = "\n".join(f'        case {n}: return "{n}";' for n in names)
        src = t / "h.c"
        src.write_text(HARNESS.replace("__CASES__", cases))
        cls.exe = str(t / "h")
        subprocess.run([
            "clang", "-w", "-I", str(KRW),
            "-include", str(KRW / "build_alias.h"),
            str(src), "-o", cls.exe,
        ], check=True)
        cls.manifest = (KRW / "kernel_manifest.h").read_text()
        cls.identities = (KRW / "target_profile.m").read_text()
        cls.anchors = json.loads((PROFILES / "allproc-anchors.json").read_text())["anchors"]

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def run_pair(self, m, b):
        out = subprocess.run([self.exe, m, b], capture_output=True, text=True, check=True).stdout
        return dict(l.split("=", 1) for l in out.splitlines())

    def test_29_profiles_offsets_and_no_ane_plan_admission(self):
        seen_sha = {}
        for m, b, sub, geom in EXPECTED:
            with self.subTest(pair=f"{m}/{b}"):
                p = json.loads((PROFILES / f"{m.lower()}-{b.lower()}.json").read_text())
                self.assertEqual(p["machine"], m)
                self.assertEqual(p["build"], b)
                self.assertEqual(p["hwx_cpu_subtype"], sub)
                self.assertIs(p["terminus_plan"]["plan_supported"], False)
                self.assertEqual(p["terminus_plan"]["geometry_class"], geom)
                self.assertTrue(p["terminus_plan"]["unsupported_reasons"])
                self.assertFalse(p["runtime_validated"])
                self.assertNotIn("imported_from", p)
                sha = p["kernel_sha256"]
                self.assertRegex(sha, r"^[0-9a-f]{64}$")
                seen_sha.setdefault((m.split(",")[0] if m.startswith("iPad12") else "A12Z", b), set()).add(sha)

                ap = p["evidence"]["allproc"]
                self.assertTrue(p["remotecall"].startswith("KRWDuoRemoteCallTarget"))
                self.assertNotEqual(p["remotecall"], "KRWDuoRemoteCallTargetUnsupported")
                ident = f"{m.lower()}-{b}"
                self.assertEqual(self.anchors[ident]["allproc"].lower(), ap.lower())

                row = f'{{ "{ident}", "{m}", "{b}", "{sha}", {sub}, 0, 2, 1 }},'
                self.assertIn(row, self.manifest)
                self.assertIn(f'.identifier = "{ident}", .machine = "{m}", .build = "{b}"', self.identities)

                got = self.run_pair(m, b)
                self.assertEqual(got["target"], p["remotecall"])
                self.assertEqual(got["has_offsets"], "1")
                self.assertEqual(int(got["allproc"], 16), int(ap, 16))
                self.assertEqual(got["experimental_plan"], "0")
                self.assertGreater(int(got["proc_pid"], 16), 0)
                self.assertGreater(int(got["proc_name"], 16), 0)

        # Sibling models sharing an IPSW must share the exact kernel SHA.
        for (group, b), shas in seen_sha.items():
            self.assertEqual(len(shas), 1, (group, b, shas))

    def test_classified_blocked_by_no_ane_plan(self):
        rows = gsm.load()
        by_mb = {(r["machine"], r["build"]): r for r in rows}
        with tempfile.TemporaryDirectory() as tmp:
            exe = gsm.build_harness(tmp)
            for m, b, _, _ in EXPECTED:
                with self.subTest(pair=f"{m}/{b}"):
                    r = by_mb[(m, b)]
                    self.assertEqual(gsm.classify(exe, r), "Blocked: no ANE carrier plan")

    def test_undiscoverable_builds_stay_unwired(self):
        for m, b in [("iPad19,1", "24A7427"), ("iPad19,2", "24A7427"), ("iPhone19,4", "24B91016")]:
            with self.subTest(pair=f"{m}/{b}"):
                self.assertFalse((PROFILES / f"{m.lower()}-{b.lower()}.json").exists())
                self.assertEqual(self.run_pair(m, b)["target"], "KRWDuoRemoteCallTargetUnsupported")

    def test_generators_up_to_date(self):
        for script in ("gen_kernel_manifest.py", "gen_support_matrix.py"):
            subprocess.run([sys.executable, str(ROOT / "tools/terminus" / script), "--check"], check=True)


if __name__ == "__main__":
    unittest.main()
