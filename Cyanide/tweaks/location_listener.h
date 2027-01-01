//
//  location_listener.h
//  Cyanide
//
//  Lets SpringBoard switch Location Services when the Control Center button asks
//  for it, without Cyanide. Set up once; SpringBoard sleeps until it is asked.
//

#ifndef location_listener_h
#define location_listener_h

#include <stdbool.h>

// What the button posts (CyanideControls/LocationServicesControl.swift has the same
// names). While SpringBoard listens, the first one's state is LOCATION_LISTENER_READY;
// notifyd drops it with SpringBoard.
#define LOCATION_LISTENER_ON  "com.zeroxjf.ios-cyanide1.location.on"
#define LOCATION_LISTENER_OFF "com.zeroxjf.ios-cyanide1.location.off"
enum { LOCATION_LISTENER_READY = 1 };

// Both need an open SpringBoard session.
bool locationlistener_apply_in_session(void);
bool locationlistener_stop_in_session(void);

#endif /* location_listener_h */
