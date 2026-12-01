/*
 * ACAB - is this row's category switched on? One owner for every sink that alerts or relays.
 *
 * In Desert mode the classifiers run regardless of their toggle (so real types still show in the
 * app), which leaves the toggle one remaining job: deciding whether the board ALERTS. flock,
 * drone, glasses, tracker, axon and police all self-gate with `!enabled && !desertIsEnabled()`,
 * so with Desert on they emit with their category off and the sink is the only place the toggle
 * can still be honoured.
 *
 * This lived in beacon-board/main.cpp as alertTypeEnabled until 2026-11-30. mesh-detect had no
 * copy, so with Desert on it relayed rows from switched-off categories to the mesh, public
 * channel included. Both sinks call this now: the beacon board before alertsSignal, mesh-detect
 * before meshLinkSend and its detection blink.
 *
 * It takes the whole detection, not the type, because Motorola Solutions / WatchGuard OUI hits
 * report as ACAB_AXON_BODYCAM (there is no separate type) behind their own opt-in. Gating on the
 * type alone let a Desert-forced Motorola hit sound the body-cam alert with that opt-in off.
 *
 * ACAB_NEARBY_DEVICE and ACAB_WATCHED stay on the default on purpose: Desert itself and starring
 * a MAC ARE the opt-in, so there is no separate toggle to honour.
 */
#ifndef ACAB_CATEGORY_GATE_H
#define ACAB_CATEGORY_GATE_H

#include "detection.h"
#include "tracker_detect.h"
#include "axon_detect.h"
#include "police_detect.h"
#include "flock_detect.h"
#include "drone_detect.h"
#include "glasses_detect.h"
#include "netcam_detect.h"

inline bool acabCategoryEnabled(const AcabDetection& d) {
    // A new device class must be considered here, not silently inherit "alert anyway". This trips
    // the build rather than letting the next type ship as a muted-category beep.
    static_assert(ACAB_TYPE_COUNT == 11,
                  "new AcabDeviceType: give it an arm in acabCategoryEnabled, or confirm that "
                  "alerting regardless of any toggle is right for it, then bump this count");
    switch (d.type) {
        case ACAB_TRACKER:      return trackerIsEnabled();
        // The category, and for the broad OUI proxy its sub-toggle too (police_detect.h).
        case ACAB_AXON_BODYCAM: return axonIsEnabled() &&
                                       (!policeOwnsDetection(d) || policeIsEnabled());
        case ACAB_FLOCK_CAMERA:                       // one "ALPR cameras" toggle covers both
        case ACAB_FLOCK_RAVEN:  return flockIsEnabled();
        case ACAB_DRONE:        return droneIsEnabled();
        case ACAB_GLASSES:      return glassesIsEnabled();
        // Network cameras are opt-in and Desert does not force them, so the detector's own gate
        // should keep these from arriving with the opt-in off. This layer does not depend on
        // that: an alert for a category the user switched off only ever shows up as "why is it
        // beeping at my house".
        case ACAB_NETCAM:       return netcamIsEnabled();
        default:                return true;
    }
}

#endif // ACAB_CATEGORY_GATE_H
