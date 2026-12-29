#!/usr/bin/env python3
"""iPad Dock on iOS 27: the window scene and the Dock controller both come from
new places, and an iPad (which has this Dock already) is left alone."""
from pathlib import Path
T = Path(__file__).resolve().parents[2] / "Cyanide/tweaks"
R, F = (T / "remote_objc.m").read_text(), (T / "floatingdock.m").read_text()
def body(src, head):
    i = src.index(head); return src[i:src.index("\n}\n", i)]
scene = body(R, "uint64_t r_main_window_scene(void)\n{")
assert scene.index('"mainWindowScene"') < scene.index('"embeddedDisplayWindowScene"')
users = [p.name for p in T.glob("*.m") if '"mainWindowScene"' in p.read_text()]
assert users == ["remote_objc.m"], users   # everyone else goes through the helper
make = body(F, "static uint64_t floatingdock_create_controller(")
old, init, conf = (make.index(s) for s in ('"createFloatingDockControllerForWindowScene:"',
    'r_msg2_main(controller, "initWithWindowScene:homeScreenContextProvider:applicationController:"',
    'r_msg2_main(homeScreenController, "_configureFloatingDockController:forWindowScene:"'))
assert old < init < conf
# SpringBoard aborts on a nil Home Screen provider.
assert make.index("if (!r_is_objc_ptr(homeScreenController)) return 0;") < init
apply = body(F, "bool floatingdock_apply_in_session(void)\n{")
assert apply.index("UIUserInterfaceIdiomPad") < apply.index("floatingdock_patch_gate(")
print("ipad dock ok")
