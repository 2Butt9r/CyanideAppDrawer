//
//  appdrawer.h
//  Cyanide
//
//  App Drawer: Android-style app drawer replacing pull-down Spotlight.
//  5 columns (matching the home screen), last-used order, pinned apps
//  fixed at the front (long-press to pin/unpin). Installs a JSContext
//  engine resident in SpringBoard (appdrawer.js, embedded in
//  appdrawer.m); Cyanide may close afterwards, respring restores
//  stock. See docs/PLAN.md.
//

#ifndef appdrawer_h
#define appdrawer_h

#import <stdbool.h>

// Install the drawer engine into the running SpringBoard session.
// Cyanide may close afterwards; the engine lives until respring.
bool appdrawer_apply_in_session(void);

// Tear the engine down inside the same SpringBoard session.
bool appdrawer_stop_in_session(void);

// SpringBoard restarted or session is gone: drop cached remote pointers.
void appdrawer_forget_remote_state(void);

#endif /* appdrawer_h */
