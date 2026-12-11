/*
 * ACAB OUI-Spy - BLE GATT service, NimBLE-Arduino 1.4 API (2.x on beacon-c5: ACAB_NIMBLE2).
 */
#include "acab_ble_service.h"
#include "axon_detect.h"
#include "police_detect.h"
#include "desert_detect.h"
#include "tracker_detect.h"
#include "glasses_detect.h"
#include "flock_detect.h"
#include "drone_detect.h"
#include "netcam_detect.h"
#include "acab_scanner.h"
#include "detect_elide.h"   // live-notify field elision order (small-MTU links)
#include "gps_age.h"        // 64-bit monotonic age; retained fixes must not revive at millis wrap
#include "pair_window.h"    // window clock + admission rules (host-tested)
#include "acab_nvs_toggle.h" // the sticky "owned" flag (acabPairAdmit's boardOwned)
#include "replay_session.h" // generation-bound begin/record/end transport state (host-tested)
#include "link_action_lease.h" // check->physical-action ownership across loop/host tasks
#include <atomic>
#include "det_log.h"
#include "ota_update.h"

#include <Arduino.h>
#include "soc/soc_caps.h"   // SOC_WIFI_SUPPORT_5G gates the "wifi5" config and status keys
#include <NimBLEDevice.h>
#if __has_include(<NimBLECppVersion.h>)
#include <NimBLECppVersion.h>   // 2.x only (env:beacon-c5); defines NIMBLE_CPP_VERSION_MAJOR
#endif
#if defined(NIMBLE_CPP_VERSION_MAJOR) && NIMBLE_CPP_VERSION_MAJOR >= 2
#define ACAB_NIMBLE2 1
#else
#define ACAB_NIMBLE2 0
#endif
// env:beacon-c5 runs NimBLE-Arduino 2.x (new callback signatures and advertising-complete hook,
// no subscriber counts); S3 envs stay on 1.4.3. 2.x branches only adapt onto the 1.4.3 bodies.

// NimBLE sizes this file depends on (platformio.ini [env] explains each). On env:beacon-c5 the
// prebuilt sdkconfig.h would override the -D flags; c5_sdkconfig_overrides.h re-sets them, and
// these asserts stop any build with the wrong ones.
#if CONFIG_IDF_TARGET_ESP32C5
// C5: a bond without a resolving-list slot reconnects as a stranger (c5_sdkconfig_overrides.h).
static_assert(CONFIG_BT_NIMBLE_MAX_BONDS == 4, "C5: one controller resolving-list slot per bond");
static_assert(CONFIG_BT_LE_LL_RESOLV_LIST_SIZE == CONFIG_BT_NIMBLE_MAX_BONDS + 1,
              "every bond's IRK needs a slot (NimBLE keeps one for its local entry)");
#else
static_assert(CONFIG_BT_NIMBLE_MAX_BONDS == 8, "bond slots: an evicted bond vanishes silently");
#endif
static_assert(CONFIG_BT_NIMBLE_MAX_CCCDS == 32, "CCCD slots: an overflow deletes a bond");
static_assert(CONFIG_BT_NIMBLE_HOST_TASK_STACK_SIZE >= 12288, "host stack: the OTA ECDSA verify runs on it");
static_assert(CONFIG_BT_NIMBLE_MAX_CONNECTIONS == 1, "one client; also closes the advertising race");
static_assert(CONFIG_BT_NIMBLE_ATT_PREFERRED_MTU == 512, "status + rich drone JSON outgrew 247");
#include <ArduinoJson.h>
#include <freertos/FreeRTOS.h>
#include <freertos/semphr.h>
#include <string.h>
#include <esp_timer.h>

// acab_core-internal loop pumps and hooks driven from acabBleDrainTick below (every build's
// loop() already calls it each pass): the det_log deferred-wipe chunker + drain-resume cursor
// (det_log.cpp) and the scanner's deferred nRF ignore-list mirror (acab_scanner.cpp). Kept out
// of the public headers - the mains never call these directly, this tick is their only driver.
void     detLogEraseTick();
bool     detLogWipePending();
uint32_t detLogDrainFrom();
void     acabScannerMirrorTick();

// ---- outgoing-JSON scratch pool (PERF-6) ----------------------------------------------------
// Every outgoing notify (detection, 5 s status, each drained record) used to heap-allocate and
// free a fresh ArduinoJson pool. That is a lot of malloc/free churn (and fragmentation risk) on
// the hot path. Route all of them through ONE fixed static byte pool via a custom ArduinoJson 7
// Allocator, so building a document does ZERO heap alloc/free.
//
// The pool is bump-allocated and reset before each document build; deallocate is a no-op (the
// whole pool is rewound at the next build). reallocate copies via a per-block size header so the
// pool can grow correctly. These builders run on DIFFERENT tasks (the scanner sink task, loop(),
// and the NimBLE host task all produce JSON), so a single shared pool needs mutual exclusion:
// gJsonMux serializes access. The lock is held only across the (microsecond-scale) build +
// serializeJson into a caller-owned char buffer, never across a BLE notify() call.
alignas(8) static uint8_t gJsonPoolBuf[4096];   // one 128-slot variant pool + strings, with margin
static SemaphoreHandle_t  gJsonMux = nullptr;

class BumpAllocator : public ArduinoJson::Allocator {
  public:
    BumpAllocator(uint8_t* buf, size_t cap) : buf_(buf), cap_(cap), off_(0) {}
    void reset() { off_ = 0; }
    void* allocate(size_t size) override {
        size_t need = kHdr + align8(size);
        if (off_ + need > cap_) return nullptr;      // pool exhausted -> ArduinoJson marks overflow
        uint8_t* base = buf_ + off_;
        *reinterpret_cast<size_t*>(base) = size;     // remember the block size for reallocate()
        off_ += need;
        return base + kHdr;
    }
    void deallocate(void*) override {}               // bulk-rewound in reset() before each build
    void* reallocate(void* ptr, size_t new_size) override {
        if (!ptr) return allocate(new_size);
        size_t old = *reinterpret_cast<size_t*>(static_cast<uint8_t*>(ptr) - kHdr);
        void* np = allocate(new_size);
        if (np && old) memcpy(np, ptr, old < new_size ? old : new_size);
        return np;
    }
  private:
    static size_t align8(size_t n) { return (n + 7) & ~size_t(7); }
    static const size_t kHdr = 8;                    // 8-byte, 8-aligned size header per block
    uint8_t* buf_; size_t cap_; size_t off_;
};
static BumpAllocator gJsonPool(gJsonPoolBuf, sizeof(gJsonPoolBuf));

// RAII lock + rewind for the shared JSON pool. Construct it, build a JsonDocument with .alloc(),
// serialize into a local char buffer, then let it fall out of scope to release. Before the mutex
// exists (only possible ahead of acabBleBegin, when no notify path runs) it degrades to no lock.
struct JsonPoolLock {
    bool locked = false;
    JsonPoolLock() {
        if (gJsonMux && xSemaphoreTake(gJsonMux, portMAX_DELAY) == pdTRUE) locked = true;
        gJsonPool.reset();
    }
    ~JsonPoolLock() { if (locked) xSemaphoreGive(gJsonMux); }
    ArduinoJson::Allocator* alloc() { return &gJsonPool; }
};

// Serializes every characteristic setValue()+notify() PAIR (det/stat/ota) across the tasks that
// emit them: the scanner sink task (live detection), loop() core1 + CfgCb::onWrite core0 (status),
// the OTA host task (ota progress), and loop()'s drain tick (history). Without it two tasks can
// realloc/memcpy the same NimBLEAttValue at once -> torn notify or heap UAF. Created in acabBleBegin
// the same way gJsonMux is. CRITICAL: this lock is taken ONLY around a setValue+notify pair, and
// ONLY after any JsonPoolLock has already been released, so the two mutexes are never held at once
// (no lock-order inversion, no deadlock). notify() does not re-enter these paths, so holding across
// it is safe.
static SemaphoreHandle_t gNotifyMux = nullptr;
struct NotifyLock {
    bool locked = false;
    NotifyLock() { if (gNotifyMux && xSemaphoreTake(gNotifyMux, portMAX_DELAY) == pdTRUE) locked = true; }
    ~NotifyLock() { if (locked) xSemaphoreGive(gNotifyMux); }
};

// Link-owned host-task requests are stamped, checked, and EXECUTED through one lease. A plain token
// check followed by `return true` still had a check->action gap: A could disconnect and B could
// authenticate before loop() actually triggered DFU/power-off. Both link boundaries take this same
// mutex, so an authorized A action either begins entirely before the boundary or is rejected after.
static AcabLinkActionLease gLinkActions;

static bool nrfDfuMayArmNow();
static bool nrfDfuStillAuthorized(void*) { return nrfDfuMayArmNow(); }

bool acabBleRunNrfDfuRequest(AcabBleDeferredLinkAction action, void* context) {
    const AcabLinkActionResult result = gLinkActions.run(
        AcabLinkActionSlot::nrfDfu, nrfDfuStillAuthorized, action, context);
    if (result == AcabLinkActionResult::rejected) {
        Serial.println("[nrf] DFU request expired or link is not secure; power-cycle and retry");
    }
    return result == AcabLinkActionResult::executed;
}

bool acabBleRunPowerOffRequest(AcabBleDeferredLinkAction action, void* context) {
    return gLinkActions.run(AcabLinkActionSlot::powerOff, nullptr, action, context) ==
           AcabLinkActionResult::executed;
}

static void advanceLinkSessionToken() {
    if (!gLinkActions.advance()) {
        // Static allocation should make this unreachable in production. Continue the connection
        // boundary, but every deferred action remains invalid/fail-closed until a later successful
        // boundary; never weaken session isolation because an auxiliary mutex is unavailable.
        Serial.println("[ACAB] deferred link-action lease unavailable; commands disabled");
    }
}
// Tell a connected app the board is deep-sleeping ON PURPOSE (a button-hold or app power-off), so it
// flags the coming link drop as a clean shutdown instead of an error / reconnect spin. Sent by
// powerOffDeepSleep only when it is really about to drop, so the app arms its intent on this and not
// on the mere request - a board that never reaches here never sends it. otaNotify is a no-op with no
// subscriber, and is safe from the loop task (same path acabBleUpdateStatus already notifies from).
static void otaNotify(const char* json);   // defined further down (needs the OTA char handle); fwd-declared for this early caller
void acabBleNotifyPoweringOff() { otaNotify("{\"pwr\":\"off\"}"); }

// The buzzer (alerts) is OUI-Spy hardware; the Mesh-Detect board has none. These
// weak no-ops let this shared service link on a buzzer-less build - oui-spy's
// alerts.cpp provides the strong overrides; mesh-detect falls through to these.
__attribute__((weak)) void    alertsSetBuzzerEnabled(bool) {}
__attribute__((weak)) bool    alertsBuzzerEnabled()         { return false; }
__attribute__((weak)) void    alertsSetPowerSoundsEnabled(bool) {}
__attribute__((weak)) bool    alertsPowerSoundsEnabled()    { return false; }
__attribute__((weak)) bool    alertsHasBuzzer()             { return false; }
__attribute__((weak)) void    alertsSetVolume(uint8_t)      {}
__attribute__((weak)) uint8_t alertsVolume()                { return 0; }
__attribute__((weak)) void    alertsBeepTest()              {}
// LED master switch: no default, every target defines it (beacon-board/alerts.cpp, mesh-detect/main.cpp).
void    alertsSetLedEnabled(bool);
bool    alertsLedEnabled();

// Latest phone GPS the app pushed over the config characteristic. Age is stamped in ESP-IDF's
// 64-bit monotonic microsecond domain, NOT uint32 millis(): a board can remain on external power
// past the 49.7-day millis wrap, and an old owner location must never become "fresh" again then.
static double   gPhoneLat = 0, gPhoneLon = 0;
static uint64_t gPhoneGpsUs = 0;
static bool     gPhoneGpsValid = false;
// The SAME fix, conditionally retained across disconnect ONLY when that session supplied the key
// accepted for the current log generation, and readable only through acabBleGetLastPhoneGps. A
// no-key/mismatched session clears it; every authentication also begins empty. The live triple
// above is always zeroed in onDisconnect. That zeroing otherwise left the
// offline buffer with nothing to stamp: detLogAppend refuses to write while the app is connected,
// so EVERY buffered record is taken during exactly the window in which the live fix has just been
// erased, and landed with lat = lon = 0. This shadow is what the buffer stamps from.
// It is a SEPARATE variable rather than "stop zeroing the live one" on purpose: the live triple
// is what acabBleGetPhoneGps returns, and mesh-detect's transmission boundary calls that. Keeping
// the two apart is what proves the mesh path's behaviour is unchanged.
static double   gLastPhoneLat = 0, gLastPhoneLon = 0;
static uint64_t gLastPhoneGpsUs = 0;
static bool     gLastPhoneGpsValid = false;
// The doubles and uint64 timestamps are not atomic on the 32-bit Xtensa core and they
// cross tasks (BLE host writes them, the scanner task reads them), so a snapshot can tear
// (new high word + old low word). Guard the pair with a short spinlock.
static portMUX_TYPE      gGpsMux = portMUX_INITIALIZER_UNLOCKED;

static void clearPhoneGpsShadow(bool includeRetained) {
    portENTER_CRITICAL(&gGpsMux);
    gPhoneLat = 0; gPhoneLon = 0; gPhoneGpsUs = 0; gPhoneGpsValid = false;
    if (includeRetained) {
        gLastPhoneLat = 0; gLastPhoneLon = 0;
        gLastPhoneGpsUs = 0; gLastPhoneGpsValid = false;
    }
    portEXIT_CRITICAL(&gGpsMux);
}

// Build label for the status "fw" string (oui-spy vs mesh-detect). Set in acabBleBegin.
static const char* gFwLabel = "";
static int gBatteryPct = -1;   // battery %; stays -1 until a sense-divider board reports it
// Pairing-window deadline in esp_timer microseconds (see pair_window.h for why not millis()).
// 0 = never opened, i.e. closed. Written once, before advertising starts, so no reader can see a
// torn 64-bit value. RAM ONLY, deliberately: a power cycle is the documented way to reopen it, so
// persisting it would defeat the whole design.
static volatile uint64_t gPairWindowUntilUs = 0;
// Has advertising been INTENTIONALLY started? False between acabBleBegin() and
// acabBleStartAdvertising(). The advertising supervisor in the tick below must respect this: it
// exists to restart an advertisement that stopped unexpectedly, and without the flag it would
// helpfully start the one we are deliberately holding back.
static volatile bool     gAdvIntended = false;

// Live-notify MTU accounting, reported by the rate-limited serial warnings in
// acabBleNotifyDetection. gNotifyElided: sent after dropping optional enrichment (cid, ch, RID).
// gNotifyOverCap: even the minimal record did not fit, a lost live sighting.
static std::atomic<uint32_t> gNotifyElided{0};
static std::atomic<uint32_t> gNotifyOverCap{0};
// The same for the offline-buffer REPLAY: fully trimmed records that still did not fit, reported by
// the rate-limited serial warning in acabBleDrainTick. The drain peeks and commits only after
// notify, so an over-cap row BLOCKS that attempt and remains replayable instead of destroying
// evidence. The standard iPhone path should never increment it: the final bounded-core rung is
// statically budgeted below 182 B.
static std::atomic<uint32_t> gDrainOverCap{0};
static bool gCharging = false; // battery charging (dual-radio "chg"); set by acabBleSetCharging

static NimBLEServer*         gServer = nullptr;
static NimBLECharacteristic* gDetChar = nullptr;
static NimBLECharacteristic* gCfgChar = nullptr;
static NimBLECharacteristic* gStatChar = nullptr;
static NimBLECharacteristic* gOtaChar = nullptr;
// A physical GAP link is not yet a trusted app session. Keep the two states separate so a peer
// that stalls before encrypted bonding cannot suppress offline logging, receive notifications, or
// make the UI report a connection. gLinkConnected only prevents advertising from being restarted
// underneath the controller while SMP is in flight.
static volatile bool         gLinkConnected = false;
static volatile bool         gConnected = false;       // encrypted and bonded, or known bonded
// This link passed onAuthenticationComplete's encrypted-bond check. A link that never did cannot
// reach CfgCb, OTA or replay (every characteristic is _ENC, and CfgCb also needs gConnected), so
// onDisconnect tears down only the link for it and leaves session state alone.
static volatile bool         gLinkSecured = false;
// Per-link gate established before encrypted config traffic can reach CfgCb. In disabled-buffer
// mode it means the boot-lifetime coredump erase token is already durable.
static volatile bool         gConfigPrivacyReady = false;
static volatile bool         gSessionReplayKeySupplied = false;
// Authentication has crossed the owner boundary but gConnected is not publishable until GPS is
// cleared and the durable config-session privacy token lands. acabBleClientConnected includes this
// temporary gate, so scanner/GPS users never mistake that window for an away session.
static volatile bool         gOwnerCaptureBlocked = false;
// Session-local key handshake state. A mismatch is surfaced in Status only for this authenticated
// link; explicit clear is the sole authority to replace a nonempty generation with another key.
static volatile bool         gSessionKeyMismatch = false;
static volatile bool         gSessionKeyReplacementApproved = false;
static volatile uint16_t     gConnHandle = 0xffff;
static volatile uint32_t     gAuthStartedMs = 0;
static volatile bool         gPeerKnownAtConnect = false;
static volatile bool         gBoardOwnedAtConnect = false;
// The stack ran a pairing on THIS link against an existing bond (REPEAT_PAIRING, allowed only
// while the window is open: acabRepeatPairingAllowed). authBody then treats the link as a fresh
// pairing, not as the owner restoring an LTK. Per link: cleared at connect and disconnect.
static volatile bool         gFreshPairingOnLink = false;
static const uint32_t        AUTH_TIMEOUT_MS = 30000;
// Has this board EVER held a bond: the sticky half of acabPairAdmit's boardOwned, which connectBody
// ORs with the live bond count (pair_window.h says why the flag, not the count, carries
// ownership). Set once, on the first bonded authentication, and in acabBleBegin when the
// bond store is already non-empty, so every fielded board becomes owned on its first boot of this
// build. Nothing in the firmware empties the bond store on purpose (authBody deletes only a bond a
// refused fresh pairing just wrote), so nothing clears this: a full flash erase, which also empties
// the bond store, is the one reset, and that board is out of the box again.
static AcabNvsToggle         gBoardOwned{"acab-ble", "owned", false};

static bool nrfDfuMayArmNow() {
    return acabLegacyDfuMayArm(gConnected, acabBlePairWindowOpen());
}

// RAW GAP TAP. Observer only, returns 0, the normal handlers still run.
//
// WHY THIS EXISTS: NimBLE-Arduino's C++ callbacks DROP the fields that carry the reason.
// onAuthenticationComplete gets only the conn_desc and discards event->enc_change.status, and the
// no-desc onDisconnect discards event->disconnect.reason. So from the board side "the bond
// resolved", "the phone had no bond record", "the board had no bond record" and "the link timed
// out" all look identical: a connect followed by a drop. That ambiguity is what turned this into
// four rounds of hypothesis. setCustomGapHandler registers through ble_gap_event_listener_register,
// which is the same dispatch the wrapper sits on, so it sees the RAW event with .status intact.
//
// It does NOT see REPEAT_PAIRING. In both pinned hosts (1.4.3 and 2.x, nimble/host/src/ble_gap.c)
// ble_gap_repeat_pairing_event calls only ble_gap_call_conn_event_cb, the server callback, and
// never ble_gap_event_listener_call; a REPEAT_PAIRING case here would be a branch that never runs
// (one sat here until 2026-10-11). That event is handled in acabRepeatPairingAllowed below.
static int acabGapTap(ble_gap_event* ev, void*) {
    switch (ev->type) {
    case BLE_GAP_EVENT_ENC_CHANGE:
        Serial.printf("[ACAB] enc_change status=%d (0=ok, 5=ENOENT no bond record, 7=ENOTCONN link gone)\n",
                      ev->enc_change.status);
        break;
    case BLE_GAP_EVENT_DISCONNECT:
        Serial.printf("[ACAB] disconnect reason=%d (0x%02x)\n",
                      ev->disconnect.reason, ev->disconnect.reason & 0xff);
        break;
    default: break;
    }
    return 0;
}

// REPEAT PAIRING: a peer the board already holds a bond for is asking to pair AGAIN, i.e. it has no
// LTK for us. That is the owner's phone after it forgot the beacon, or a stranger replaying the
// owner phone's address (the controller's resolving list accepts any address ever derived from
// that IRK, however old). NimBLE-Arduino's stock BLE_GAP_EVENT_REPEAT_PAIRING handler deletes the
// existing bond and lets the new pairing through ("sacrifices security for convenience",
// NimBLEServer.cpp), which let a replayer evict the owner's bond and Just-Works pair in its place.
//
// tools/patch_nimble_repeat_pairing.py patches that handler on every build to call this first and
// return BLE_GAP_REPEAT_PAIRING_IGNORE when it says no, BEFORE the delete; the SM then drops the
// pairing request without touching the store (ble_sm_chk_repeat_pairing). This is the application's
// only hook for the event (see acabGapTap), so it also drops the link, else the refused peer holds
// the single connection slot (CONFIG_BT_NIMBLE_MAX_CONNECTIONS=1) until the pre-auth timeout. The
// handle is the one connectBody recorded: one slot, one link. ble_gap_terminate is legal here, the
// server callback runs with the host lock released (ble_gap_call_event_cb asserts it).
//
// With the window open the re-pair is the owner's choice (a person just power-cycled the board,
// which is the same ritual a new phone goes through), so the bond IS about to be replaced: flag
// the link, and authBody admits it only if the window still covers the completed pairing.
//
// extern "C" and NON-weak on purpose: a weak default is a fail-open the linker can pick silently.
// odid-sim, which links the patched library without this file, defines its own in its main.cpp.
extern "C" bool acabRepeatPairingAllowed(void) {
    if (!acabBlePairWindowOpen()) {
        Serial.println("[ACAB] repeat pairing refused (window closed)");
        if (gConnHandle != 0xffff) ble_gap_terminate(gConnHandle, BLE_ERR_REM_USER_CONN_TERM);
        return false;
    }
    gFreshPairingOnLink = true;
    Serial.println("[ACAB] repeat pairing allowed: the existing bond is replaced (window open)");
    return true;
}

// Re-arm advertising after the stack preempts it.
//
// ble_gap_preempt() STOPS advertising, and ble_gap_preempt_done then delivers ADV_COMPLETE with
// reason BLE_HS_EPREEMPTED and restarts NOTHING. With no completion callback that event is dropped
// on the floor, and it is left to the supervisor in acabBleDrainTick to bring advertising back.
// In the pinned NimBLE 1.4.3, as this project builds it, the callers of ble_gap_preempt are
// ble_hs_pvcy_add_entry (a bonded peer goes onto the controller resolving list) and ble_hs_stop.
//
// Restarting from inside the callback is legal: preempt_done clears the preempted flag inside the
// lock BEFORE dispatching, so start() here does not return BLE_HS_EPREEMPTED.
static void advCompleteCb(NimBLEAdvertising* a);
static bool advStart(NimBLEAdvertising* a) {
#if ACAB_NIMBLE2
    return a->start(0);   // completion callback set once, in acabBleBegin
#else
    return a->start(0, advCompleteCb);
#endif
}
static void advCompleteCb(NimBLEAdvertising* a) {
    if (!gLinkConnected && a) advStart(a);
}
// The record layer's drainGeneration prevents a stale peek from advancing a replacement drain,
// but the BLE envelope has its OWN cross-task state: begin, end, and the number accepted by the
// host queue. CfgCb/onDisconnect run on NimBLE's host task while acabBleDrainTick runs on loop(),
// so three loose globals here let a new {sync} land between queue/commit/count: the old callback
// then incremented the NEW drain's count, and the remainder of the burst sent new-generation rows
// before its begin sentinel.
//
// The replay mutex makes a transport generation a real transaction. The final generation check,
// queueDetNotify, detLogCommitDrain, and the matching state update occur while it is held; a new
// sync/disconnect therefore happens wholly before or wholly after that boundary. JSON construction
// and flash peek remain outside the lock. Lock order is Replay -> Notify -> NimBLE (the queue path);
// no code may acquire Replay while holding Notify.
static SemaphoreHandle_t     gReplayMux = nullptr;
static AcabReplaySession     gReplaySession;
struct ReplayLock {
    bool locked = false;
    ReplayLock() {
        if (gReplayMux && xSemaphoreTake(gReplayMux, portMAX_DELAY) == pdTRUE) locked = true;
    }
    ~ReplayLock() { if (locked) xSemaphoreGive(gReplayMux); }
};

static void invalidateReplayLocked() {
    gReplaySession.invalidate();
    detLogStopDrain();
}

static void stopReplaySession() {
    ReplayLock rl;
    if (!rl.locked) { detLogStopDrain(); return; } // pre-init only; fail closed at the record layer
    invalidateReplayLocked();
}

static void startReplaySession(uint32_t lastSeq, uint32_t clientLogGeneration) {
    ReplayLock rl;
    if (!rl.locked) { detLogStopDrain(); return; } // never stream without a protected envelope
    const DetLogDrainStartResult result = detLogStartDrain(lastSeq, clientLogGeneration);
    if (result == DET_LOG_DRAIN_REJECTED) {
        // A keyless/unavailable record layer did not accept the sync. Do not leave a transport
        // session active forever waiting for a begin that can never be produced.
        gReplaySession.invalidate();
    } else {
        // STARTED, EMPTY, and PENDING are all accepted sessions. EMPTY still emits a truthful
        // begin(n=0)/end(n=0); PENDING waits for the loop-side NVS/startup retry.
        gReplaySession.start();
    }
}

// Destructive/key-lifecycle config writes can invalidate det_log's generation just as surely as a
// new {sync}. Run them under the transport mutex too, and invalidate BEFORE touching the record
// layer, so a burst cannot queue an old-key/cleared row in the gap. A key push always aborts an
// existing envelope: the documented handshake immediately follows it with epoch + sync, while a
// surprise key write mid-drain is safer as an explicit retry than as a mixed-key envelope.
static DetLogKeyResult installReplayKey(const uint8_t key[32],
                                        bool allowDestructiveReplacement) {
    ReplayLock rl;
    if (!rl.locked) {
        detLogStopDrain();
        return DET_LOG_KEY_REJECTED;
    }
    invalidateReplayLocked();
    return detLogSetKey(key, allowDestructiveReplacement);
}

static void clearReplayLog() {
    ReplayLock rl;
    if (!rl.locked) { detLogStopDrain(); detLogClear(); return; }
    invalidateReplayLocked();
    detLogClear();
}

static void disableReplayLog() {
    ReplayLock rl;
    if (!rl.locked) { detLogStopDrain(); detLogSetEnabled(false); return; }
    // Stop while the decrypting key still exists. detLogSetEnabled(false) deliberately zeros it
    // but retains the encrypted rows for a later same-key replay.
    invalidateReplayLocked();
    detLogSetEnabled(false);
}
// Replay back-pressure. NimBLECharacteristic::notify() is void in the pinned NimBLE 1.4.x, so
// the replay path uses the underlying ble_gatts_notify_custom() result (see queueDetNotify) and
// commits its flash cursor only when the host accepted the mbuf. We still pace by the shared mbuf
// pool: blasting into a full pool creates needless rejects and can starve live notification
// traffic. A notification remains unacknowledged on air; seq + begin/end still detect that class.
extern "C" int os_msys_num_free(void);
#if ACAB_NIMBLE2
// C5: the controller owns msys (CONFIG_BT_LE_MSYS_INIT_IN_CONTROLLER), one shared 24x128 +
// 24x320 B heap, and os_msys_num_free() reports free bytes / 128, so compare bytes, not blocks:
// 14 x 128 B ~ the S3's 6 x 292 B. A 0xFFFF (unbudgeted) report would blind this guard;
// acabBleBegin prints the idle value to check.
static const int             DRAIN_MBUF_MIN = 14;
#else
static const int             DRAIN_MBUF_MIN = 6;   // hold this many mbufs free for the live path
#endif
// Records per loop pass while the pool keeps headroom. One-per-tick pinned the replay to the
// loop rate (~50/s at delay(20): a full ring took 8-10 minutes of screen-on syncing); a bounded
// burst drains it in about a minute, and the per-notify mbuf re-check in the burst loop still
// yields to live traffic the moment the pool tightens.
static const int             DRAIN_BURST_MAX = 8;

#if ACAB_NIMBLE2
// NimBLE 2.x notify rules (env:beacon-c5):
//  - NEVER the no-argument notify(): its ble_gatts_chr_updated flags EVERY stored CCCD, so phone
//    A's last detection (location included) reaches phone B on its next encrypted reconnect. It
//    also sends later, from the host task (an OTA "done" frame was lost to the reboot; a progress
//    frame could carry the next image chunk).
//  - Use linkNotify: notify(v, n, handle) sends these bytes now to the one secured link but checks
//    no CCCD, so gate on the value onSubscribe recorded (a write or a bond's restored CCCD;
//    zeroed on disconnect).
// 2.x keeps no per-characteristic subscriber count either, which queueDetNotify needs.
static volatile uint16_t gDetSubVal = 0, gStatSubVal = 0, gOtaSubVal = 0;
class SubCb : public NimBLECharacteristicCallbacks {
    volatile uint16_t* m_sub;
public:
    explicit SubCb(volatile uint16_t* sub) : m_sub(sub) {}
    void onSubscribe(NimBLECharacteristic*, NimBLEConnInfo&, uint16_t subValue) override { *m_sub = subValue; }
};
// Read gConnHandle ONCE: a reload can see 0xffff while connectBody rejects a stranger, and 2.x
// sends a 0xffff notify to EVERY peer. Check encryption as 1.4.3's notify() did for READ_ENC:
// a CCCD write needs none.
static void linkNotify(NimBLECharacteristic* c, volatile uint16_t& sub, const uint8_t* v, size_t n) {
    const uint16_t h = gConnHandle;
    ble_gap_conn_desc d;
    if (gConnected && h != 0xffff && sub && ble_gap_conn_find(h, &d) == 0 && d.sec_state.encrypted)
        c->notify(v, n, h);
}
static bool detSubscribed() { return gDetSubVal != 0; }

// At the bond cap, 2.x's eviction (ble_gap_unpair) returns EBUSY for an IRK bond while a scan runs
// (bleScanTask: ~97% of the time), so the new phone's keys are not saved; 1.4.3 has no such check.
// Stop the scan so eviction lands (also frees the getResults() waiter); bleScanTask restarts it.
struct StoreCb : NimBLEDeviceCallbacks {
    int onStoreStatus(ble_store_status_event* e, void* arg) override {
        if (e->event_code == BLE_STORE_EVENT_OVERFLOW) NimBLEDevice::getScan()->stop();
        return ble_store_util_status_rr(e, arg);
    }
};
static StoreCb gStoreCb;
#else
static bool detSubscribed() { return gDetChar->getSubscribedCount() > 0; }
#endif

// Push an OTA progress/result JSON to the app (the ota_update module calls this).
static void otaNotify(const char* json) {
    if (!gOtaChar) return;
    NotifyLock nl;   // serialize the setValue+notify pair against the other characteristic writers
    gOtaChar->setValue((uint8_t*)json, strlen(json));
#if ACAB_NIMBLE2
    linkNotify(gOtaChar, gOtaSubVal, (const uint8_t*)json, strlen(json));
#else
    if (gConnected) gOtaChar->notify();
#endif
}

// While an OTA is streaming, quiet the radios so flash writes don't fight the scan load, then
// put them back the way the user had them.
//
// RESTORE, never force-on: only the success path reboots (otaFinish OK). Six failure paths
// resume in place - disconnect mid-update, a write/begin/finish error, an explicit abort, the
// stall watchdog - and an unconditional resume silently switches radios ON for a user who had
// turned them off. gOtaPaused also makes the resume a no-op when nothing was paused, so a
// stray un-quiesce can't do it either.
//
// The BLE half goes through acabScannerSetBLE rather than poking "S0"/"S1" directly, so
// gBleEnabled and the co-processor command cannot diverge: on the beacon board cfg.enableBLE
// is false, gScan is never created, and that command is the ONLY BLE gate, so a raw send
// restarts the nRF scan while the status the app reads still says BLE is off. Disabling the
// BLE *scan* does not touch the GATT link the update itself rides on.
//
// Returns whether this call actually changed the pause state, and the begin path must honour
// that. A duplicate "begin" arriving while an update is already streaming quiesces nothing (the
// saved state belongs to the live update and must not be clobbered), otaBegin then answers
// OTA_ERR_BUSY, and un-quiescing from that error branch would switch the LIVE update's radios
// back on. Only un-quiesce from an error path that did the quiescing itself.
//
// CALLED FROM TWO TASKS, WHICH IS WHY IT LOCKS. The NimBLE host task reaches it through
// OtaCb::onWrite, handleOtaControl's begin/end/abort and ServerCb::onDisconnect; the loop task
// reaches it through acabBleOtaWatchdog (both the stall abort and the expired deferred finish).
// The three statics below are a single transaction - read gOtaPaused, snapshot the radio state,
// set the flag, drive the radios - and interleaving two of those across tasks can save the
// QUIESCED state as the user's state. The board then finishes the update, restores WiFi and BLE
// scanning to OFF, and goes on advertising, connecting and reporting itself healthy while
// detecting nothing. The window is sub-millisecond and needs a hand-timed retry to hit (both
// apps give up at 20 s, the board watchdog fires at 30 s), and the damage is RAM-only, reported
// truthfully in the status frame and cleared by a reboot - but the fix is one mutex, and this
// file already keeps gJsonMux and gNotifyMux for exactly this class of problem.
//
// Held across acabScannerSetWiFi/SetBLE deliberately: those calls ARE the transition, and
// nothing they touch takes this mutex, so there is no inversion. The host task can now wait on
// a radio transition the loop task started, which it already did that work for itself anyway.
static bool gOtaPaused    = false;
static bool gOtaSavedBle  = true;
static bool gOtaSavedWifi = true;
static SemaphoreHandle_t gOtaQuiesceMux = nullptr;   // created in acabBleBegin, like the others

static bool otaQuiesce(bool pause) {
    // Before the mutex exists no OTA path can run (every caller is a BLE callback or the loop
    // watchdog, all of them post-acabBleBegin), so degrade to no lock rather than refuse.
    const bool locked = gOtaQuiesceMux &&
                        xSemaphoreTake(gOtaQuiesceMux, portMAX_DELAY) == pdTRUE;
    bool changed = true;
    if (pause) {
        if (gOtaPaused) changed = false;             // already quiesced: don't clobber the saved state
        else {
            gOtaSavedBle  = acabScannerBLEEnabled();
            gOtaSavedWifi = acabScannerWiFiEnabled();
            gOtaPaused    = true;
            acabScannerSetWiFi(false);
            acabScannerSetBLE(false);                // also stops the nRF's scan ("S0") on the dual board
        }
    } else {
        if (!gOtaPaused) changed = false;            // nothing to restore
        else {
            gOtaPaused = false;
            acabScannerSetWiFi(gOtaSavedWifi);
            acabScannerSetBLE(gOtaSavedBle);
        }
    }
    if (locked) xSemaphoreGive(gOtaQuiesceMux);
    return changed;
}

// Cap on the JSON we put in one notify. Raised past the old 244 (247-MTU) limit because the
// status frame grew (every detector toggle + the diagnostics) past it: we ASK for a 512 MTU
// (setMTU below, and Android's requestMtu(512); iOS never asks and lands near 185) and cap at
// 500, which fits the STATUS_JSON_MAX scratch buffers and the 509-byte wire limit of MTU 512
// (and the 512-byte attribute cap) with margin, carrying the status and a fully-populated
// drone/history record. NOTIFY_MAX is only the CEILING - what a given peer can actually receive
// is notifyCap() below, which is usually the smaller number.
static const size_t          NOTIFY_MAX = 500;

// Length budget for the STATUS-characteristic builders, and the size gStatChar's value buffer is
// warmed to in acabBleBegin. The memory-safety invariant binds this constant to
// acabBleUpdateStatus specifically, because that is the ONLY builder that setValues: once the
// NimBLEAttValue capacity has been ratcheted to STATUS_JSON_MAX, no later setValue can grow it and
// no realloc can race an ATT READ. Warming to NOTIFY_MAX was NOT enough - only the notify() is
// size-gated, and that setValue was unconditional at the time - so a 501..512 byte status frame
// reallocated the buffer a peer might be reading.
//
// THE SCRATCH IS DECLARED ONE BYTE LARGER, AND len >= STATUS_JSON_MAX MEANS OVERFLOW. That extra
// byte exists only so truncation is DETECTABLE: ArduinoJson's StaticStringWriter stops at the end
// of the buffer it is given and returns what it wrote, appending the NUL only when the document
// was shorter, so serializeJson returning exactly the buffer size is indistinguishable from an
// exact fit. Sizing the scratch AT the cap therefore let a >= 512-byte document be stored as JSON
// cut mid-token, which both apps drop unparsed - and because 512 is already past notifyCap()'s
// NOTIFY_MAX ceiling, the corrupt READ value was the only delivery path left, so the status simply
// froze. Rejecting a document that reaches the cap (rather than only one that passes it) costs at
// most a single legal 512-byte frame and buys one predicate that firmware, the warm capacity and
// the host-test budget all state the same way: a published status is < STATUS_JSON_MAX and whole.
// 512 is BLE_ATT_ATTR_MAX_LEN, the largest an ATT attribute may be, so this cannot be raised.
static const size_t          STATUS_JSON_MAX = 512;
static_assert(STATUS_JSON_MAX <= BLE_ATT_ATTR_MAX_LEN,
              "STATUS_JSON_MAX exceeds the ATT attribute cap; setValue would refuse the frame");

// Rate-limited (5 s, same gate as the other status-path warnings) console line for a document that
// did not fit its builder. Overflow is a STICKY condition - the counters that push the status over
// only grow - so an ungated line would print on every build for the rest of the session.
static void statusJsonOverflowWarn() {
    static uint32_t sLastOverflowWarn = 0;
    if (millis() - sLastOverflowWarn > 5000) {
        sLastOverflowWarn = millis();
        Serial.printf("[ACAB] status JSON overflowed the %u B builder - frame DROPPED, last good "
                      "value left in place\n", (unsigned)STATUS_JSON_MAX);
    }
}

// Live negotiated ATT MTU with the connected peer. Starts at the BLE default 23 and is updated
// on the MTU-exchange callback (ServerCb::onMTUChange); reset to 23 on each new connect. Every
// notify path caps its frame at notifyCap() below, so a peer that negotiates a small MTU (e.g.
// iPhone 185) gets frames sized to what it can actually receive instead of a silently dropped
// notify. A small MTU never costs the READ path its freshness: acabBleUpdateStatus stores every
// COMPLETE frame before it consults notifyCap(). Only an OVERFLOWING frame skips the store, and
// that is a size fault, not an MTU one - see STATUS_JSON_MAX.
static volatile uint16_t     gPeerMtu = 23;

// Per-notify size cap: the smaller of NOTIFY_MAX and the peer's usable payload (MTU - 3 bytes of
// ATT notify header). gPeerMtu is always >= 23 so (gPeerMtu - 3) >= 20.
static size_t notifyCap() {
    size_t mtuCap = (gPeerMtu > 3) ? (size_t)(gPeerMtu - 3) : 0;
    return (mtuCap < NOTIFY_MAX) ? mtuCap : NOTIFY_MAX;
}

// Queue one Detection-characteristic notification and report whether the NimBLE HOST accepted
// ownership of its mbuf. NimBLECharacteristic::notify() discards this return code, which is not
// sufficient for replay: advancing the durable cursor after BLE_HS_ENOMEM would irretrievably
// skip evidence. There is only one server connection; detSubscribed() guards the CCCD state
// that the raw host call does not inspect for us. Notify remains unacknowledged by the peer, so
// the app's sequence-gap/resync contract is still required after a successful queue operation.

static bool queueDetNotify(const uint8_t* value, size_t len) {
    NotifyLock nl;
    if (!nl.locked || !gDetChar || !gConnected || gConnHandle == 0xffff ||
        !detSubscribed() || len == 0 || len > UINT16_MAX) return false;
    gDetChar->setValue(value, len);   // preserve the characteristic's existing READ value contract
    struct os_mbuf* om = ble_hs_mbuf_from_flat(value, (uint16_t)len);
    if (!om) return false;
    // ble_gatts_notify_custom owns/frees `om` on both success and error.
    return ble_gatts_notify_custom(gConnHandle, gDetChar->getHandle(), om) == 0;
}

// Chunked ignore/watch staging. The app may split a long list across several config writes:
// a non-final chunk carries {"more":true} and is appended here WITHOUT committing; the final
// chunk (no "more", or "more":false) appends then commits the whole staged list to the scanner.
// A single small write with no "more" stages then immediately commits, i.e. behaves as before.
// Config writes are serialized on the BLE host task, so plain file-scope state is safe here.
// Reset on every connect/disconnect (see ServerCb) so an interrupted chunk sequence can't leak
// stale MACs into the next connection's committed list. NOTE: a chunked write carries at most ONE
// of ignore/watch (the apps split only one list per write), so the single "more" flag is unambiguous.
static uint8_t  gIgnoreStage[256][6];
static int      gIgnoreStageN = 0;
static uint8_t  gWatchStage[256][6];
static int      gWatchStageN  = 0;
// Has this PEER committed a NON-EMPTY list for that key on THIS connection? See the empty-commit
// rule below. Reset with the stage counters on every connect/disconnect, which is what makes it
// per-peer: a second phone starts the connection having proved nothing.
static bool     gIgnoreHadContent = false;
static bool     gWatchHadContent  = false;

// ---- server connection lifecycle ----
class ServerCb : public NimBLEServerCallbacks {
#if ACAB_NIMBLE2
    void onConnect(NimBLEServer* srv, NimBLEConnInfo& ci) override {
        // Never hand the body a null descriptor: it would skip the pairing-window gate (fail-open).
        ble_gap_conn_desc d;
        if (ble_gap_conn_find(ci.getConnHandle(), &d) != 0) {
            Serial.println("[pair] no connection descriptor -> rejecting");
            if (srv) srv->disconnect(ci.getConnHandle());
            return;
        }
        connectBody(srv, &d);
    }
    void onAuthenticationComplete(NimBLEConnInfo& ci) override {
        ble_gap_conn_desc d;
        authBody(ble_gap_conn_find(ci.getConnHandle(), &d) == 0 ? &d : nullptr);   // body fails closed on null
    }
    void onMTUChange(uint16_t mtu, NimBLEConnInfo&) override { mtuBody(mtu); }
    void onDisconnect(NimBLEServer*, NimBLEConnInfo&, int) override {
        gDetSubVal = 0; gStatSubVal = 0; gOtaSubVal = 0;
        disconnectBody();
    }
#else
    void onConnect(NimBLEServer* srv, ble_gap_conn_desc* d) override { connectBody(srv, d); }
    void onAuthenticationComplete(ble_gap_conn_desc* desc) override { authBody(desc); }
    void onMTUChange(uint16_t mtu, ble_gap_conn_desc*) override { mtuBody(mtu); }
    void onDisconnect(NimBLEServer*) override { disconnectBody(); }
#endif
    void connectBody(NimBLEServer* srv, ble_gap_conn_desc* d) {
        // Host-task requests belong to one physical link. Never let a command queued by phone A
        // survive long enough for loop() to consume it while phone B owns the connection.
        advanceLinkSessionToken();
        gConfigPrivacyReady = false;
        gSessionReplayKeySupplied = false;
        // Do not clear gOwnerCaptureBlocked here. A healthy disconnect released it atomically with
        // the away generation; if that publication failed, its true value is a deliberate
        // fail-closed latch which only a later successful auth/disconnect boundary may release.
        gSessionKeyMismatch = false;
        gSessionKeyReplacementApproved = false;
        // desc overload: peer_id_addr is the RESOLVED identity when the bond resolved, and still
        // the rotating RPA when it did not. That one field separates the two cases at connect
        // time, before security has had a chance to fail.
        if (d) Serial.printf("[ACAB] peer_id type=%d %02x:%02x:%02x:%02x:%02x:%02x\n",
                             d->peer_id_addr.type, d->peer_id_addr.val[5], d->peer_id_addr.val[4],
                             d->peer_id_addr.val[3], d->peer_id_addr.val[2],
                             d->peer_id_addr.val[1], d->peer_id_addr.val[0]);
        // ---- PAIRING WINDOW GATE -------------------------------------------------------------
        // A peer we have never bonded with may only proceed while the post-power-on window is open.
        // Rejecting HERE, before any SMP traffic, is the first line: a stranger never reaches the
        // pairing exchange at all. The second line is acabRepeatPairingAllowed, for a peer whose
        // address resolves to a bond (so it passes here as known) and then asks to pair again. See
        // the pairing-window notes in acab_ble_service.h.
        //
        // Both addresses are checked because a bonded phone can present either: peer_id_addr is the
        // resolved identity once the controller matched its IRK, peer_ota_addr is what is on air
        // (still the rotating RPA when resolution has not happened). Treating "known" as the OR of
        // the two is what lets an existing iPhone reconnect outside the window.
        bool known = false;
        // The sticky flag, OR the live store: the store can only ADD protection here (a bond the
        // flag somehow missed), never remove it, so an emptied store leaves an owned board owned.
        const bool boardOwned = gBoardOwned.on || acabBleBondCount() > 0;
        if (d) {
            known = NimBLEDevice::isBonded(NimBLEAddress(d->peer_id_addr)) ||
                    NimBLEDevice::isBonded(NimBLEAddress(d->peer_ota_addr));
            // See acabPairAdmit for what each input means and why. Short version: the only peer
            // ever refused is a stranger, outside the window, on a board that ALREADY has an owner.
            // A board never owned pairs freely, so an out-of-box unit never makes the customer
            // learn the recovery step on their very first connect.
            if (!acabPairAdmit(boardOwned, known, acabBlePairWindowOpen())) {
                Serial.println("[pair] window CLOSED and peer is not bonded -> rejecting. "
                               "Power-cycle the board to open a fresh 2-minute window.");
                // Disconnect, and do NOT touch the bond store: the existing owner's bond is
                // untouched by this path, which is the property the whole gate exists to preserve.
                if (srv) srv->disconnect(d->conn_handle);
                return;
            }
        }
        gLinkConnected = true;
        gConnected = false;
        gConnHandle = d ? d->conn_handle : 0xffff;
        gAuthStartedMs = millis();
        gPeerKnownAtConnect = known;
        gBoardOwnedAtConnect = boardOwned;
        gFreshPairingOnLink = false;
        gPeerMtu = 23;   // reset to the BLE default; the MTU exchange bumps it right after connect
        gIgnoreStageN = 0; gWatchStageN = 0;   // fresh connection: drop any half-staged chunk sequence
        gIgnoreHadContent = false; gWatchHadContent = false;   // and this peer has proved nothing yet
        // Connection lifecycle on the wire. Added because the board previously said nothing when a
        // phone attached or left, which made "did the bond survive the update" impossible to answer
        // from the board side: a working reconnect and a silent failure looked identical here.
        Serial.println("[ACAB] BLE link connected; waiting for encrypted bond");
    }
    // Pairing outcome, which is the ONLY way to tell "the bond resolved" from "the link came up and
    // then security failed". Added 2026-08-02 after a bonded phone connected, chirped, and dropped:
    // from the board side those two look identical without this.
    void authBody(ble_gap_conn_desc* desc) {
        if (!desc) {
            Serial.println("[ACAB] pairing failed: no connection descriptor");
            if (gServer && gConnHandle != 0xffff) gServer->disconnect(gConnHandle);
            return;
        }
        Serial.printf("[ACAB] pairing: encrypted=%d authenticated=%d bonded=%d peer_id_type=%d "
                      "peer_id=%02x:%02x:%02x:%02x:%02x:%02x\n",
                      desc->sec_state.encrypted, desc->sec_state.authenticated,
                      desc->sec_state.bonded, desc->peer_id_addr.type,
                      desc->peer_id_addr.val[5], desc->peer_id_addr.val[4],
                      desc->peer_id_addr.val[3], desc->peer_id_addr.val[2],
                      desc->peer_id_addr.val[1], desc->peer_id_addr.val[0]);
        // No-I/O Just Works pairing does not provide MITM authentication, so `authenticated` is
        // expected to be false. The security boundary this product can enforce is encryption plus
        // a persistent bond, and acabAuthAdmit (pair_window.h, truth-table tested) says who gets
        // in: the owner restoring an LTK at any time; a FRESH pairing only inside the window on an
        // owned board. The old rule here (encrypted && (bonded || known)) admitted a fresh pairing
        // from any peer whose address matched the owner's, which was the bond-takeover hole.
        if (!acabAuthAdmit(gBoardOwnedAtConnect, gPeerKnownAtConnect, gFreshPairingOnLink,
                           acabBlePairWindowOpen(), desc->sec_state.encrypted,
                           desc->sec_state.bonded)) {
            // An encrypted AND bonded link that was still refused is a fresh pairing on an owned
            // board outside the window (acabAuthAdmit admits every LTK restore), so the bond under
            // peer_id_addr is the one this pairing just wrote: delete it, or the peer comes back
            // as "known" and restores it at leisure. A stranger that connected inside the window
            // and stalled SMP past its close used to leave exactly that bond behind. The owner's
            // EXISTING bond is never on this path, but the owner's late re-pair is: a person who
            // tapped the phone's pairing prompt after the window ran out loses this new bond on
            // the board while the phone keeps its half, so the phone must forget the beacon
            // before the next window. The line below says so; the connect-gate line already says
            // power-cycle.
            //
            // ble_store_util_delete_peer (host/ble_store.h, the primitive the library's own
            // REPEAT_PAIRING case uses), not NimBLEDevice::deleteBond: on the C5 envs deleteBond
            // is NimBLE 2.x ble_gap_unpair, which returns BLE_HS_EBUSY before touching the store
            // whenever the bond carries an IRK (phones distribute one) and a scan or advert is
            // active, and acab_scanner's bleScanTask keeps the on-chip scan running through the
            // connection, so there it deleted nothing. The resolving-list entry the primitive
            // leaves behind is harmless: that RPA then resolves to an identity with no bond,
            // isBonded says false, and the connect gate treats the peer as a stranger.
            const bool freshBond = desc->sec_state.encrypted && desc->sec_state.bonded;
            Serial.println(freshBond
                ? "[ACAB] pairing finished after the window closed; its bond is dropped. Forget the "
                  "beacon in the phone's Bluetooth settings, power-cycle, then pair within two minutes"
                : "[ACAB] pairing failed to establish an encrypted bond; disconnecting");
            if (freshBond) {
                const int rc = ble_store_util_delete_peer(&desc->peer_id_addr);
                if (rc != 0) Serial.printf("[ACAB] refused fresh bond NOT deleted (rc=%d)\n", rc);
            }
            if (gServer && gConnHandle != 0xffff) gServer->disconnect(gConnHandle);
            return;
        }
        // First bond ever: the board is owned from here on, whatever later happens to the store.
        if (desc->sec_state.bonded && gBoardOwned.set(true))
            Serial.println("[pair] board is now owned: a new phone needs the power-cycle window");
        gLinkSecured = true;   // every later failure below needs the full disconnect teardown
        // Close offline append admission BEFORE clearing prior-session GPS or entering the NVS
        // pre-arm. gConnected intentionally remains false until that work succeeds, so without this
        // separate owner boundary a queued A-era SinkItem could land during B's authentication.
        // Raise the service-side view first: it makes acabBleClientConnected true in the tiny window
        // before det_log advances its mutex-owned epoch. The block is cleared only after
        // gConnected=true, or by disconnect after another epoch publication, so there is no gap.
        gOwnerCaptureBlocked = true;
        if (!acabScannerBlockCaptureForOwnerSession()) {
            Serial.println("[ACAB] config session denied: capture admission boundary unavailable");
            if (gServer && gConnHandle != 0xffff) gServer->disconnect(gConnHandle);
            return;
        }
        // A retained fix belongs to the session that supplied it, not merely to "some bonded
        // peer". Boards can hold multiple bonds, so an already-known phone B is just as capable of
        // following phone A as a newly paired phone. Start EVERY authenticated session location-
        // empty before config admission; this phone can immediately repopulate its own fix. The
        // retained shadow still serves its purpose between disconnect and the next authentication.
        clearPhoneGpsShadow(true);
        // Only an authenticated owner may cause the destructive privacy token/boot hold. NimBLE
        // serializes these host callbacks, and CfgCb checks this flag before getValue(), so queued
        // writes remain inert until the synchronous durable pre-arm succeeds.
        gConfigPrivacyReady = detLogPrepareConfigSession();
        if (!gConfigPrivacyReady) {
            Serial.println("[ACAB] config session denied: privacy erase token unavailable");
            if (gServer && gConnHandle != 0xffff) gServer->disconnect(gConnHandle);
            return;
        }
        gConnected = true;
        if (!acabScannerAdmitCaptureForOwnerSession()) {
            // Keep both public connection views blocked while rejecting. Scanner claims remain at
            // the zero sentinel until onDisconnect publishes a fresh away-session epoch.
            gConnected = false;
            Serial.println("[ACAB] config session denied: capture admission publish failed");
            if (gServer && gConnHandle != 0xffff) gServer->disconnect(gConnHandle);
            return;
        }
        gOwnerCaptureBlocked = false;
        // The Status characteristic retains its prior value across links. Rebuild it now so a new
        // owner cannot read the preceding session's transient keymis:true before its first write.
        acabBleUpdateStatus();
        Serial.println("[ACAB] BLE peer secure and ready");
    }
    // Track the negotiated MTU so every notify path can size to what the peer accepts (see
    // notifyCap). Fires after connect once the client exchanges MTU.
    void mtuBody(uint16_t mtu) {
        gPeerMtu = mtu;
        Serial.printf("[ACAB] MTU negotiated: %u\n", (unsigned)mtu);
    }
    void disconnectBody() {
        // NimBLE calls this for EVERY link, including a stranger onConnect refused at the pairing
        // gate. A link that never passed the encrypted-bond check owns no session state, so the
        // full teardown below must not run for it: it wiped the retained away-row fix and re-armed
        // capture (duplicate rows that drain the flood bucket) on every unauthenticated attempt.
        // Keyed on gLinkSecured, not gLinkConnected: a peer replaying the owner phone's RPA
        // passes the gate as known, fails encryption (no LTK), and its re-pairing is refused by
        // acabRepeatPairingAllowed outside the window.
        if (!gLinkSecured) {
            gLinkConnected = false;
            gConnHandle = 0xffff;
            gAuthStartedMs = 0;
            gPeerKnownAtConnect = false;
            gBoardOwnedAtConnect = false;
            gFreshPairingOnLink = false;
            Serial.println("[ACAB] unauthenticated BLE link closed; session state untouched");
            advStart(NimBLEDevice::getAdvertising());
            return;
        }
        gLinkSecured = false;
        const bool retainGpsForAwayRows = gSessionReplayKeySupplied;
        // Invalidate link-owned actions immediately, before the slower scanner/replay cleanup.
        // A delayed loop drain must never execute A's DFU or shutdown request under phone B.
        advanceLinkSessionToken();
        // Disconnect is deliberately two-phase. Reserve a fresh det_log owner epoch and publish
        // the scanner's zero sentinel BEFORE connected=false becomes visible. Any radio item
        // claimed during teardown therefore belongs to the old capture generation and carries no
        // admissible owner token. ReArm below publishes the away epoch and bumps that generation
        // only after GPS/replay/key cleanup, so such an item cannot consume the whole away window.
        // Keep the service-side gate raised too: detLogEndConfigSession may still be scrubbing a
        // disabled-session key, and no away append may enter on that stale key in the meantime.
        gOwnerCaptureBlocked = true;
        if (!acabScannerBlockCaptureForOwnerSession()) {
            Serial.println("[ACAB] disconnect capture reserve unavailable; retrying after teardown");
        }
        gLinkConnected = false;
        gConnected = false;
        gConfigPrivacyReady = false;
        gSessionReplayKeySupplied = false;
        gSessionKeyMismatch = false;
        gSessionKeyReplacementApproved = false;
        gConnHandle = 0xffff;
        gAuthStartedMs = 0;
        gPeerKnownAtConnect = false;
        gBoardOwnedAtConnect = false;
        gFreshPairingOnLink = false;
        // The live fix always ends with its authenticated connection. The retained half may feed
        // only encrypted away-window rows, and only if this session proved the key for the current
        // log generation. A mismatched/no-key phone's location must never be stamped onto rows the
        // prior key owner can later decrypt.
        clearPhoneGpsShadow(!retainGpsForAwayRows);
        gIgnoreStageN = 0; gWatchStageN = 0;   // drop any half-staged chunk sequence on link drop
        gIgnoreHadContent = false; gWatchHadContent = false;
        acabScannerSetFocus(nullptr);   // the finder's focus belongs to this link (focus_gate.h)
        // A link drop mid-update must not leave OTA stuck BUSY with the radios paused:
        // abort the session and un-quiesce so the next connect can start fresh.
        if (otaInProgress()) { otaAbort(); otaQuiesce(false); }
        // Abort any in-flight replay drain. The record cursor and complete BLE transport session
        // are invalidated together under gReplayMux, so a loop-task completion captured on this
        // link cannot mutate (or queue into) the next authenticated link even if its handle is
        // reused. Without this, a reconnect that races ahead of the app's re-arming {sync} could
        // resume streaming hist frames from the stale cursor with NO fresh {"hist":"begin"}
        // lead-in (orphan records outside any begin/end envelope). Force the next drain to wait
        // for a {sync}.
        stopReplaySession();
        // This is intentionally unconditional. detLogEndConfigSession is a no-write no-op while
        // buffering is enabled (and preserves enable-owned staged state), but while disabled it
        // scrubs any replay-only key accepted earlier on this link even if a later mismatched offer
        // revoked gSessionReplayKeySupplied before disconnect.
        detLogEndConfigSession();
        // Complete the reserved disconnect boundary LAST. This atomically publishes a fresh
        // scanner generation with its away-session admission epoch, then clears the service gate
        // under that same scanner lock. Claims made during cleanup remain in the prior generation
        // and are eligible again on their next sighting. A failed completion deliberately leaves
        // both the scanner zero sentinel and service gate in their fail-closed states.
        if (!acabScannerReArmCapture(&gOwnerCaptureBlocked)) {
            Serial.println("[ACAB] disconnect capture completion failed; away capture fail-closed");
        }
        Serial.println("[ACAB] BLE peer disconnected");
        advStart(NimBLEDevice::getAdvertising());   // become discoverable again
    }
};

// Parse "aa:bb:cc:dd:ee:ff" into 6 bytes. Returns false if malformed.
static bool parseMac6(const char* s, uint8_t out[6]) {
    unsigned b[6];
    if (!s || sscanf(s, "%x:%x:%x:%x:%x:%x",
                     &b[0], &b[1], &b[2], &b[3], &b[4], &b[5]) != 6) return false;
    for (int i = 0; i < 6; i++) out[i] = (uint8_t)b[i];
    return true;
}

// Decode n*2 hex chars into n bytes (for the offline-buffer at-rest key). False on bad input.
static int hexNib(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}
static bool hexToBytes(const char* hex, uint8_t* out, size_t n) {
    if (!hex || strlen(hex) != n * 2) return false;
    for (size_t i = 0; i < n; i++) {
        int hi = hexNib(hex[i * 2]), lo = hexNib(hex[i * 2 + 1]);
        if (hi < 0 || lo < 0) return false;
        out[i] = (uint8_t)((hi << 4) | lo);
    }
    return true;
}
static void zeroSecret(void* value, size_t n) {
    volatile uint8_t* p = (volatile uint8_t*)value;
    while (n--) *p++ = 0;
}

// ---- OTA image bytes from the app (raw, write-no-response for throughput) ----
class OtaCb : public NimBLECharacteristicCallbacks {
#if ACAB_NIMBLE2
    void onWrite(NimBLECharacteristic* c, NimBLEConnInfo&) override { writeBody(c); }
    void onSubscribe(NimBLECharacteristic*, NimBLEConnInfo&, uint16_t subValue) override { gOtaSubVal = subValue; }
#else
    void onWrite(NimBLECharacteristic* c) override { writeBody(c); }
#endif
    void writeBody(NimBLECharacteristic* c) {
        std::string v = c->getValue();
        if (v.empty()) return;
        OtaResult r = otaWrite((const uint8_t*)v.data(), v.size());
        if (r != OTA_OK) {
            char j[64]; snprintf(j, sizeof(j), "{\"ota\":\"err\",\"e\":\"%s\"}", otaResultStr(r));
            otaNotify(j);
            otaQuiesce(false);   // failed mid-stream: bring the radios back
        }
    }
};

// Handle the {"ota":{...}} control object from a config write. Kept out of CfgCb::onWrite
// for readability; returns after acting.
static void handleOtaControl(JsonObject o) {
    // Detached image signature (hex DER), pushed on its OWN control message BEFORE begin to
    // keep each JSON small. Store it now; otaFinish verifies it against the baked-in pubkey.
    // Independent of begin/end/abort/confirm - handled first so order on the wire is free.
    if (o["sig"].is<const char*>()) {
        const char* hex = o["sig"].as<const char*>();
        size_t hlen = hex ? strlen(hex) : 0;
        uint8_t der[80];                          // P-256 DER sig is ~70-72 B; bounds it
        if (hlen > 0 && (hlen % 2) == 0 && (hlen / 2) <= sizeof(der) &&
            hexToBytes(hex, der, hlen / 2)) {
            otaSetSignature(der, hlen / 2);
        }
    }
    if (o["begin"].is<bool>() && o["begin"].as<bool>()) {
        uint32_t size = o["size"] | 0u;
        uint32_t crc  = o["crc"].is<const char*>()
                          ? (uint32_t)strtoul(o["crc"].as<const char*>(), nullptr, 16) : 0u;
        const char* ver = o["ver"] | "";
        bool force = o["force"] | false;
        bool quiescedHere = otaQuiesce(true);
        OtaResult r = otaBegin(size, crc, ver, force);
        if (r != OTA_OK) {
            char j[64]; snprintf(j, sizeof(j), "{\"ota\":\"err\",\"e\":\"%s\"}", otaResultStr(r));
            otaNotify(j);
            // Only when this begin owns the quiesce. On OTA_ERR_BUSY the radios belong to the
            // update already streaming, and resuming them here would un-quiesce it mid-flash.
            if (quiescedHere) otaQuiesce(false);
        }
    } else if (o["end"].is<bool>() && o["end"].as<bool>()) {
        OtaResult r = otaFinish();
        // A late-arriving final chunk may still be queued behind this control on the SAME host task.
        // otaFinish returns OTA_PENDING in that case: leave the session (and the radio quiesce) intact
        // and do nothing - the trailing otaWrite completes the image, or the loop watchdog fails it.
        if (r == OTA_PENDING) return;
        if (r == OTA_OK) { delay(250); ESP.restart(); }   // boot the new image
        char j[64]; snprintf(j, sizeof(j), "{\"ota\":\"err\",\"e\":\"%s\"}", otaResultStr(r));
        otaNotify(j);
        otaQuiesce(false);
    } else if (o["abort"].is<bool>() && o["abort"].as<bool>()) {
        otaAbort();
        otaQuiesce(false);
    } else if (o["confirm"].is<bool>() && o["confirm"].as<bool>()) {
        // "ok" is a durable acknowledgement, not merely "the new image is running." A fresh
        // trial must satisfy the product-health gate before otaMarkHealthy can commit and disarm
        // rollback. Tell the app to retry until that succeeds; claiming ok here used to let both
        // apps report completion while a quick power cycle could still revert the board.
        if (otaMarkHealthy()) otaNotify("{\"ota\":\"ok\"}");
        else otaNotify("{\"ota\":\"health-wait\"}");
    }
}

// ---- config writes from the app ----
class CfgCb : public NimBLECharacteristicCallbacks {
#if ACAB_NIMBLE2
    void onWrite(NimBLECharacteristic* c, NimBLEConnInfo&) override { writeBody(c); }
#else
    void onWrite(NimBLECharacteristic* c) override { writeBody(c); }
#endif
    void writeBody(NimBLECharacteristic* c) {
        // Fail before getValue()/JSON allocation: denied, unauthenticated, or disconnecting links
        // must not copy attacker/app bytes into callback stacks or execute a queued config action.
        if (!gConnected || !gConfigPrivacyReady || !c) return;
        std::string v = c->getValue();
        if (v.empty()) return;
        JsonDocument doc;
        if (deserializeJson(doc, v) != DeserializationError::Ok) return;

        // ECHO ONLY WHEN SOMETHING THE STATUS DOCUMENT REPORTS ACTUALLY MOVED.
        //
        // This handler used to end with an unconditional acabBleUpdateStatus(), so EVERY config
        // write rebuilt and notified the whole status frame - including the writes that change
        // nothing it reports. A connect with full 256-entry ignore and watch lists is 26 staging
        // chunks (20 MACs per write on both platforms) plus the handshake writes, i.e. around
        // thirty back-to-back status notifies drawn from the same 20-block msys pool the
        // replay drain deliberately backs off from with DRAIN_MBUF_MIN - and these have no such
        // guard. They do not LOSE replay records (the drain re-checks os_msys_num_free() every
        // tick and every burst iteration and simply skips), but they spend airtime and slow the
        // drain the user is waiting on. Worse, a pre-commit chunk echoes the STALE ign/wat count,
        // and both apps turn a behind-count into another full list push.
        //
        // The apps reconcile buzzer, alert mode and list state off this echo, so every branch that
        // genuinely mutates a reported field must set the flag - including lat/lon, which flips
        // doc["gps"]. When in doubt, set it: a missing echo desynchronises the app, a spare one
        // only costs a frame.
        bool statusDirty = false;

        // Body-cam detector (Axon OUIs 00:25:DF and D8:1F:65, plus the BWCDEVICE tag; the
        // table and its per-value provenance live in axon_signatures.h). Accept both the new
        // "bodycam" key and the legacy "axon" key, so older app builds keep working.
        if (doc["bodycam"].is<bool>() || doc["axon"].is<bool>()) {
            bool on = doc["bodycam"].is<bool>() ? doc["bodycam"].as<bool>()
                                                : doc["axon"].as<bool>();
            axonSetEnabled(on);
            // NOTE: deliberately does NOT touch policeSetEnabled. The broad Motorola
            // match is a SUB-toggle ({"motorola"}) underneath this category, so the
            // category switch no longer clobbers the user's broad-match preference.
            // police_detect gates on axonIsEnabled() anyway, so turning the category
            // off still silences Motorola - it just does not FORGET the sub-setting.
            Serial.printf("[ACAB] Body-cam detector %s\n", on ? "ENABLED" : "disabled");
            statusDirty = true;
        }
        // The plain on/off keys, one row each: same is<bool>() gate, setter, log line and echo.
        static const struct { const char* key; void (*set)(bool); const char* what; } kToggles[] = {
            // Broad Motorola Solutions OUI match (WatchGuard Video's block included): sub-toggle
            // of the body-cam category.
            // Lets a user quiet the noisy corporate-OUI proxy while keeping the conf-90
            // Axon BWCDEVICE tag and Utility BodyWorn running.
            {"motorola", policeSetEnabled,       "Motorola broad-OUI match"},
            {"tracker",  trackerSetEnabled,      "Tracker detector"},
            {"glasses",  glassesSetEnabled,      "Glasses detector"},      // recording-glasses detector (BLE mfg company ID)
            {"flock",    flockSetEnabled,        "Flock/ALPR detector"},   // Flock/ALPR detector (BLE + WiFi)
            {"drone",    droneSetEnabled,        "Drone detector"},        // drone Remote ID detector (BLE + WiFi)
            // drone vendor-OUI fallback opt-in (default OFF; may false-positive on stationary drone-vendor gear)
            {"droneoui", droneOuiSetEnabled,     "Drone OUI fallback"},
            // network-camera opt-in (default OFF; widens WiFi to data frames, see netcam_detect.cpp)
            {"netcam",   netcamSetEnabled,       "Network-camera detector"},
            {"desert",   desertSetEnabled,       "Desert mode"},           // Desert mode: report EVERY device in range
            {"buzzer",   alertsSetBuzzerEnabled, "Buzzer"},
            // startup/shutdown sounds, which play through the buzzer mute above (2.2.3)
            {"psnd",     alertsSetPowerSoundsEnabled, "Power sounds"},
            {"led",      alertsSetLedEnabled,    "LED"},                   // off = lights out
            {"ble",      acabScannerSetBLE,      "BLE scan"},
            {"wifi",     acabScannerSetWiFi,     "WiFi scan"},
        };
        for (const auto& t : kToggles) {
            if (!doc[t.key].is<bool>()) continue;
            const bool on = doc[t.key].as<bool>();
            t.set(on);
            Serial.printf("[ACAB] %s %s\n", t.what, on ? "on" : "off");
            statusDirty = true;
        }
        if (doc["volume"].is<int>()) {
            int v = doc["volume"].as<int>();
            if (v < 0) v = 0;
            if (v > 100) v = 100;
            alertsSetVolume((uint8_t)v);
            Serial.printf("[ACAB] Volume %d\n", v);
            statusDirty = true;
        }
        if (doc["wifiEco"].is<int>()) {   // 0/3/7/15 s of WiFi RX sleep between sweeps (battery SKU)
            int sec = doc["wifiEco"].as<int>();
            acabScannerSetWifiEco(sec);
            Serial.printf("[ACAB] WiFi eco = %ds\n", acabScannerWifiEco());
            statusDirty = true;
        }
#if SOC_WIFI_SUPPORT_5G
        if (doc["wifi5"].is<bool>()) {    // 5 GHz pass of the WiFi hop on/off; compiled out without a 5 GHz radio
            acabScannerSetWifi5(doc["wifi5"].as<bool>());
            Serial.printf("[ACAB] WiFi 5 GHz = %s\n", acabScannerWifi5() ? "on" : "off");
            statusDirty = true;
        }
#endif
        if (doc["beep"].is<bool>() && doc["beep"].as<bool>()) {
            alertsBeepTest();             // volume preview at the level just set above
        }
        // THE EMPTY-COMMIT RULE. An empty list only commits when EITHER the write says so
        // explicitly with {"clr":true}, OR this peer has already committed a NON-EMPTY list for
        // the same key on this connection.
        //
        // WHY AT ALL. Both apps re-push their whole list on every connect, and an empty commit used
        // to zero the count and rewrite NVS. So a reinstalled app, or any SECOND phone that had
        // never starred anything, silently wiped every star on the board the moment it connected.
        // The watchlist is user-authored data (a starred MAC is a deliberate act, and its label
        // lives only in the app), so losing it is destruction, not something the user can redo from
        // memory.
        //
        // WHY THE SECOND CLAUSE, rather than requiring "clr" outright. Boards update over the air,
        // so the board is routinely NEWER than the app talking to it: an app already in someone's
        // hands does not know about "clr" and would permanently lose the ability to clear a list.
        // That trades a wipe bug for a never-clears bug. But a peer that has already committed a
        // non-empty list this connection has, by definition, already replaced whatever the board
        // held, so letting it then empty that list grants no destructive power it did not just
        // exercise. The wipe case is exactly the one this excludes: an app with nothing to say
        // whose FIRST word on the connection is "empty". Version negotiation would be the obvious
        // alternative and is worse - it needs a version the old app never sends.
        //
        // The flag is per-write like "more", and a chunked write carries at most one of
        // ignore/watch, so one flag serves both without ambiguity.
        const bool listClr = doc["clr"].is<bool>() && doc["clr"].as<bool>();
        // Ignore list. Supports chunking: {"ignore":[...],"more":true} stages more MACs without
        // committing; a chunk with "more" absent/false appends then commits the whole staged list.
        // A single small write with no "more" stages then commits immediately (unchanged behavior).
        if (doc["ignore"].is<JsonArray>()) {
            // An explicit clear means "the list is empty", so a stale staged chunk sequence for
            // THIS key must not survive into the commit below. Per-key on purpose: zeroing both
            // would truncate an in-flight chunk sequence on the other list.
            if (listClr) gIgnoreStageN = 0;
            for (JsonVariant v : doc["ignore"].as<JsonArray>()) {
                if (gIgnoreStageN >= 256) break;
                if (parseMac6(v.as<const char*>(), gIgnoreStage[gIgnoreStageN])) gIgnoreStageN++;
            }
            if (doc["more"].is<bool>() && doc["more"].as<bool>()) {
                Serial.printf("[ACAB] ignore list: staged %d device(s), awaiting more\n", gIgnoreStageN);
            } else if (gIgnoreStageN == 0 && !listClr && !gIgnoreHadContent) {
                Serial.println("[ACAB] ignore list: empty first commit, no clr - keeping the stored list");
            } else {
                acabScannerSetIgnoreList(gIgnoreStage, gIgnoreStageN);
                Serial.printf("[ACAB] ignore list: %d device(s)\n", gIgnoreStageN);
                if (gIgnoreStageN > 0) gIgnoreHadContent = true;
                gIgnoreStageN = 0;
                statusDirty = true;   // "ign" moved; a staging chunk above deliberately does not
            }
        }
        // Watchlist: inverse of the ignore list. Same MAC string format, same 256 cap, same chunked
        // "more" protocol. The app pushes it right after the ignore push on connect; a starred MAC
        // alerts every time it is seen even with no signature match.
        if (doc["watch"].is<JsonArray>()) {
            if (listClr) gWatchStageN = 0;   // see the ignore block
            for (JsonVariant v : doc["watch"].as<JsonArray>()) {
                if (gWatchStageN >= 256) break;
                if (parseMac6(v.as<const char*>(), gWatchStage[gWatchStageN])) gWatchStageN++;
            }
            if (doc["more"].is<bool>() && doc["more"].as<bool>()) {
                Serial.printf("[ACAB] watch list: staged %d device(s), awaiting more\n", gWatchStageN);
            } else if (gWatchStageN == 0 && !listClr && !gWatchHadContent) {
                Serial.println("[ACAB] watch list: empty first commit, no clr - keeping the stored list");
            } else {
                acabScannerSetWatchList(gWatchStage, gWatchStageN);
                Serial.printf("[ACAB] watch list: %d device(s)\n", gWatchStageN);
                if (gWatchStageN > 0) gWatchHadContent = true;
                gWatchStageN = 0;
                statusDirty = true;   // "wat" moved; a staging chunk above deliberately does not
            }
        }
        // Finder focus: {"focus":"<mac>"} lets that one device's repeat sightings past the firehose
        // gate at a capped rate, {"focus":""} ends it (focus_gate.h). An unparseable MAC changes
        // nothing. Echoes only when the reported state flips, so the apps' ~10 s refresh while the
        // finder is open costs no Status frame.
        if (doc["focus"].is<const char*>()) {
            const char* s = doc["focus"].as<const char*>();
            uint8_t mac[6];
            const bool was = acabScannerFocusActive();
            if (!s || !s[0]) acabScannerSetFocus(nullptr);
            else if (parseMac6(s, mac)) acabScannerSetFocus(mac);
            const bool on = acabScannerFocusActive();
            if (on != was) {
                Serial.printf("[ACAB] Finder focus %s\n", on ? "on" : "off");
                statusDirty = true;
            }
        }
        // Phone GPS from the app: where we are, stamped onto detections, and onto the mesh line on
        // a private channel only (buildText in mesh_link.cpp).
        if (doc["lat"].is<float>() && doc["lon"].is<float>()) {
            double la = doc["lat"].as<double>(), lo = doc["lon"].as<double>();
            if (la >= -90.0 && la <= 90.0 && lo >= -180.0 && lo <= 180.0) {
                const uint64_t nowUs = (uint64_t)esp_timer_get_time();
                portENTER_CRITICAL(&gGpsMux);
                gPhoneLat = la; gPhoneLon = lo; gPhoneGpsUs = nowUs; gPhoneGpsValid = true;
                // Same write feeds the disconnect-surviving shadow the offline buffer stamps
                // from; see the declaration and ServerCb::onDisconnect.
                gLastPhoneLat = la; gLastPhoneLon = lo;
                gLastPhoneGpsUs = nowUs; gLastPhoneGpsValid = true;
                portEXIT_CRITICAL(&gGpsMux);
                statusDirty = true;   // flips doc["gps"] from false, and refreshes its 60 s window
            }
        }
        // --- offline detection buffer (det_log) ---
        if (doc["buffer"].is<bool>()) {
            bool on = doc["buffer"].as<bool>();
            if (on) detLogSetEnabled(true);
            else disableReplayLog();
            Serial.printf("[ACAB] Offline buffer %s\n", on ? "ENABLED" : "disabled");
            statusDirty = true;
        }
#ifdef ACAB_CAPTURE_BUILD
        // {"mark":"<label>"} - ground-truth marker for field validation. CAPTURE BUILDS ONLY, and
        // that is the point: it exists to justify signatures, not to be one. It changes no
        // classification, emits no detection and returns nothing to the app; the output goes to
        // the serial capture. Ignored entirely by a shipping build, so an app that sends it to a
        // production board simply gets no effect rather than an error.
        if (doc["mark"].is<const char*>()) acabScannerMark(doc["mark"].as<const char*>());
#endif
        // Process explicit clear before a key in the same object. It is the user's destructive
        // ownership-transfer authorization; an ordinary multi-bond handshake must never erase a
        // nonempty generation merely because phone B has a different app-installation key.
        if (doc["clearlog"].is<bool>() && doc["clearlog"].as<bool>()) {
            gSessionKeyReplacementApproved = true;
            clearReplayLog();
            Serial.println("[ACAB] Offline buffer erased");
            statusDirty = true;   // "buf" -> 0, "wiping" -> true, "bufrl" cleared
        }
        if (doc["key"].is<const char*>()) {            // 64 hex chars -> 32-byte at-rest key
            uint8_t k[32] = {};
            if (hexToBytes(doc["key"].as<const char*>(), k, 32)) {
                const DetLogKeyResult keyResult =
                    installReplayKey(k, gSessionKeyReplacementApproved);
                // Replay authorization belongs to THIS authenticated session, not to whatever key
                // happens to remain in det_log RAM from a prior bonded phone. Only a verified key
                // that det_log installed or safely staged proves that boundary. PENDING/REJECTED
                // fail closed; MISMATCH additionally tells the app that explicit clear is required.
                gSessionReplayKeySupplied = keyResult == DET_LOG_KEY_ACCEPTED;
                gSessionKeyMismatch = keyResult == DET_LOG_KEY_MISMATCH;
                if (keyResult == DET_LOG_KEY_MISMATCH) {
                    // This peer has not proved ownership of the retained generation. Drop even a
                    // GPS fix parsed earlier in this same JSON object; later writes are cleared at
                    // disconnect unless this session eventually supplies an accepted key.
                    clearPhoneGpsShadow(true);
                }
                if (keyResult == DET_LOG_KEY_ACCEPTED)
                    gSessionKeyReplacementApproved = false;
                // Status storage survives links. Rebuild on EVERY valid key offer so an accepted
                // KA clears a prior session's keymis:true just as promptly as KB sets it.
                statusDirty = true;
                Serial.printf("[ACAB] Offline buffer key result=%u\n", (unsigned)keyResult);
            }
            zeroSecret(k, sizeof(k));
        }
        if (doc["epoch"].is<uint32_t>()) detLogSetEpoch(doc["epoch"].as<uint32_t>());
        if (doc["sync"].is<uint32_t>()) {
            // seq values restart after a clear. Missing/invalid syncgen therefore means legacy or
            // unknown state and intentionally requests the full retained window; only an exact
            // durable generation match is allowed to resume at the supplied cursor.
            const uint32_t syncGeneration = doc["syncgen"].is<uint32_t>()
                ? doc["syncgen"].as<uint32_t>() : 0;
            if (!gSessionReplayKeySupplied) {
                // Retained KA may still be needed for phone A's next reconnect, but it proves
                // nothing about this peer. Never emit even a begin envelope until this session has
                // supplied a key det_log accepted against the published generation.
                stopReplaySession();
                Serial.println("[ACAB] Offline replay denied: current session key not accepted");
            } else {
                startReplaySession(doc["sync"].as<uint32_t>(), syncGeneration);
            }
        }
        // The stock legacy nRF bootloader cannot authenticate an image. In addition to the app's
        // signed-package verification, require the encrypted bonded link and the short RAM-only
        // physical-start window before arming it. The drain re-checks both so a delayed request
        // cannot escape the session that authorized it.
        if (doc["nrfdfu"].is<bool>() && doc["nrfdfu"].as<bool>()) {
            if (nrfDfuMayArmNow() && gLinkActions.arm(AcabLinkActionSlot::nrfDfu)) {
                otaNotify("{\"ota\":\"nrf-ready\"}");
            } else {
                Serial.println("[nrf] DFU denied: power-cycle, reconnect securely, then retry");
                otaNotify("{\"ota\":\"nrf-denied\",\"e\":\"physical\"}");
            }
        }
        // App power-off ({"poweroff":true}). Latch ONLY - the real deep-sleep shutdown runs from the
        // beacon-board loop(), never here: powerOffDeepSleep blocks on the nRF park handshake and then
        // never returns, which on the NimBLE host task would freeze the whole BLE stack. The rev-B gate
        // and the mid-OTA guard are applied by the loop drain. The {"pwr":"off"} heads-up to the app is
        // sent from powerOffDeepSleep itself, and ONLY when the board is genuinely about to drop - so a
        // board that ignores this key (older firmware) never tells the app "off", and the app therefore
        // never mis-arms its intentional-disconnect flag against a board that will keep running.
        if (doc["poweroff"].is<bool>() && doc["poweroff"].as<bool>()) {
            if (!gLinkActions.arm(AcabLinkActionSlot::powerOff)) {
                Serial.println("[pwr] request denied: deferred link-action lease unavailable");
            }
        }
        // Firmware update control. Handled last: an {"ota":{"end"}} reboots the board.
        // An OTA begin QUIESCES both radios and every failure path restores them (otaQuiesce),
        // so this branch moves doc["ble"] / doc["wifi"] even though it never names them.
        if (doc["ota"].is<JsonObject>()) { handleOtaControl(doc["ota"].as<JsonObject>()); statusDirty = true; }
        // Deliberately NOT dirty, and each for its own reason:
        // {"beep"} is a sound, not a setting; {"epoch"} and {"sync"} touch no reported field (and
        // {"sync"} fires at the exact moment the drain starts, which is the worst moment to spend
        // an unnecessary notify); a "more":true staging chunk has not committed anything yet;
        // {"mark"} is a capture-build bench key; {"nrfdfu"}/{"poweroff"}
        // only hand work to another task or radio, and whatever they change shows up in the next
        // ~5 s periodic status anyway.
        if (statusDirty) acabBleUpdateStatus();
    }
};

void acabBleBegin(const char* deviceName, const char* fwLabel) {
    gFwLabel = fwLabel;
    if (!gLinkActions.initialize()) {
        Serial.println("[ACAB] deferred link-action lease init failed; commands disabled");
    }
    if (!gJsonMux) gJsonMux = xSemaphoreCreateMutex();   // guards the shared JSON scratch pool
    if (!gNotifyMux) gNotifyMux = xSemaphoreCreateMutex();   // serializes every setValue+notify pair
    if (!gReplayMux) gReplayMux = xSemaphoreCreateMutex();   // host callbacks vs replay burst; see ReplayLock
    if (!gOtaQuiesceMux) gOtaQuiesceMux = xSemaphoreCreateMutex();   // host task vs loop task, see otaQuiesce

#if ACAB_NIMBLE2
    NimBLEDevice::setDeviceCallbacks(&gStoreCb);   // before init: init installs the store hook
#endif
    NimBLEDevice::init(deviceName ? deviceName : "ACAB");
    NimBLEDevice::setCustomGapHandler(acabGapTap);   // raw reason codes, see acabGapTap
    // Sticky ownership (see gBoardOwned). The bond store is readable once init has synced the
    // host; a fielded board with bonds becomes owned here on its first boot of this build.
    gBoardOwned.restore(false);
    if (!gBoardOwned.on && acabBleBondCount() > 0 && gBoardOwned.set(true))
        Serial.printf("[pair] board owned: bond store holds %d phone(s)\n", acabBleBondCount());

    NimBLEDevice::setMTU(512);   // roomy ATT payload: the status + rich drone JSON outgrew 247 (see NOTIFY_MAX)
    // Encrypted, bonded link for the whole service, so a stranger can't silence the
    // scanner (config write) or watch what you're detecting (detection/status stream).
    // Pairing is "Just Works" (no passkey) because the board has no display/keypad, so
    // there is NO MITM protection AT THE ONE-TIME BOND: an active attacker present during
    // that first pairing could interpose. Passive sniffers and later unbonded strangers
    // are fully shut out regardless. THREAT-MODEL NOTE: first-pair the board in a trusted
    // RF environment (not in public) - a no-I/O device can't do better without OOB pairing.
    NimBLEDevice::setSecurityAuth(true, false, true);            // bonding, no MITM, LE Secure Connections
    NimBLEDevice::setSecurityIOCap(BLE_HS_IO_NO_INPUT_OUTPUT);
    // DISTRIBUTE THE ID KEYS EXPLICITLY (BLE_SM_PAIR_KEY_DIST_ID), do not inherit a default.
    //
    // A phone connects from a Resolvable Private Address that rotates. The board can match a
    // bonded phone across that rotation only if it holds the phone's Identity Resolving Key, and
    // it holds that key only if the pairing distributed it. ServerCb::onConnect's known-peer check
    // reads the resolved peer_id_addr. Rely on whatever NimBLE's default key distribution happens
    // to be and the outcome is version-dependent: on a build that omits ID, a bonded phone on a
    // new address looks like a brand-new stranger.
    NimBLEDevice::setSecurityInitKey(BLE_SM_PAIR_KEY_DIST_ENC | BLE_SM_PAIR_KEY_DIST_ID);
    NimBLEDevice::setSecurityRespKey(BLE_SM_PAIR_KEY_DIST_ENC | BLE_SM_PAIR_KEY_DIST_ID);

#if ACAB_NIMBLE2
    // +9 dBm, the C5 controller default (CONFIG_BT_LE_DFT_TX_POWER_LEVEL_DBM_EFF), pinned so a
    // framework change cannot raise it. The S3 has always run at its controller default.
    NimBLEDevice::setPower(9);
#endif

    gServer = NimBLEDevice::createServer();
    gServer->setCallbacks(new ServerCb());

    NimBLEService* svc = gServer->createService(ACAB_BLE_SVC_UUID);
    gDetChar  = svc->createCharacteristic(ACAB_BLE_DET_UUID,
                    NIMBLE_PROPERTY::NOTIFY | NIMBLE_PROPERTY::READ_ENC);
#if ACAB_NIMBLE2
    gDetChar->setCallbacks(new SubCb(&gDetSubVal));   // the only way 2.x reports these CCCDs (linkNotify)
#endif
    gCfgChar  = svc->createCharacteristic(ACAB_BLE_CFG_UUID,
                    NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::WRITE_ENC);
    gStatChar = svc->createCharacteristic(ACAB_BLE_STAT_UUID,
                    NIMBLE_PROPERTY::READ | NIMBLE_PROPERTY::NOTIFY | NIMBLE_PROPERTY::READ_ENC);
#if ACAB_NIMBLE2
    gStatChar->setCallbacks(new SubCb(&gStatSubVal));
#endif
    // UAF guard: pre-grow gStatChar's value buffer to STATUS_JSON_MAX now, before any client can
    // connect. NimBLE's setValue reallocs-to-grow OUTSIDE its read critical section
    // (NimBLEAttValue.h), so a growth realloc racing a peer ATT READ is a use-after-free.
    //
    // The warm must match the SERIALIZATION BUFFER, not the notify cap. It used to be NOTIFY_MAX
    // (500) on the premise that every frame is <= NOTIFY_MAX, and that premise was wrong: only
    // the notify() is size-gated, while the periodic status writer serializes into a
    // STATUS_JSON_MAX buffer and setValues the result, so a READ is served from whatever that
    // writer last stored. A 501..512 byte frame - reachable then on a fully loaded dual-radio
    // rev-B board - therefore grew the value past the warmed capacity and reallocated it, which is
    // exactly the race the warm exists to prevent. Capacity only ever ratchets UP in NimBLE, so warming to STATUS_JSON_MAX means no
    // later setValue on this characteristic can move the block again.
    //
    // The other half of the same fix, and the reason "a READ is served from what the writer last
    // stored" is NOT the same as "a READ always returns the freshest status": acabBleUpdateStatus
    // now REFUSES to setValue any frame that reaches STATUS_JSON_MAX (its scratch is deliberately
    // one byte larger so the overflow is visible - see the constant). An overflowing build leaves
    // the previous complete frame in place, which is the right trade against publishing a
    // truncated document, but it means a stale READ is a state this code can reach: a board whose
    // every build overflows keeps serving its last good frame, and one that overflows on the first
    // build of a boot keeps serving the "{}"-plus-spaces placeholder below.
    // The placeholder is valid empty JSON ("{}" + trailing spaces) so a read landing before the
    // first real status still decodes clean.
    { uint8_t warm[STATUS_JSON_MAX]; memset(warm, ' ', sizeof(warm)); warm[0] = '{'; warm[1] = '}';
      gStatChar->setValue(warm, sizeof(warm)); }
    // OTA: image bytes arrive here (write-no-response, encrypted); progress notifies back.
    gOtaChar  = svc->createCharacteristic(ACAB_BLE_OTA_UUID,
                    NIMBLE_PROPERTY::WRITE_NR | NIMBLE_PROPERTY::WRITE |
                    NIMBLE_PROPERTY::WRITE_ENC | NIMBLE_PROPERTY::NOTIFY);
    gOtaChar->setCallbacks(new OtaCb());
    gCfgChar->setCallbacks(new CfgCb());
    otaSetNotifier(otaNotify);
    svc->start();

    NimBLEAdvertising* adv = NimBLEDevice::getAdvertising();
    adv->addServiceUUID(ACAB_BLE_SVC_UUID);
#if ACAB_NIMBLE2
    adv->enableScanResponse(true);
    adv->setAdvertisingCompleteCallback(advCompleteCb);
#else
    adv->setScanResponse(true);
#endif

    NimBLEAdvertisementData scanResp;
    scanResp.setName(deviceName ? deviceName : "ACAB");

    adv->setScanResponseData(scanResp);
    // NOT on air yet: the target calls acabBleStartAdvertising after its power and pairing-window
    // decisions, so no phone can connect to a board that has not made them.
#if ACAB_NIMBLE2
    Serial.printf("[ACAB] msys free at idle: %d (C5: 128 B units; above 65535 the drain guard is blind)\n",
                  os_msys_num_free());
#endif

    acabBleUpdateStatus();
    Serial.println("[ACAB] BLE service up (advertising deferred)");
    // The public address is the one the board advertises from. firmware/BENCH-BOARDS.md tells the
    // bench to confirm a board against this line, because a USB port does not identify a board.
    Serial.printf("[ACAB] BLE public=%s\n", NimBLEDevice::getAddress().toString().c_str());
}

// ---- REPLAY TRIM LADDER (small-MTU peers) ----------------------------------------------------
// DEGRADE, DO NOT DROP, applied to the offline-buffer replay - the same rule the live path has
// followed since detect_elide.h, and for a sharper reason: a live sighting that will not fit is
// one missed alert from a device that is usually still transmitting, while a replay record is
// evidence. detLogPeekForDrain leaves its cursor parked until a fitting frame has been handed to
// notify and detLogCommitDrain succeeds, so no size/schema failure can consume an unseen row.
//
// The live path's elide order buys nothing here: StoredDet persists none of the elidable RID
// fields, so a replay frame is mandatory fields only. These five steps are what a replay frame
// actually has to give up, cheapest first. They apply ONLY when the full frame exceeds the peer's
// notifyCap(), so an Android link (MTU 512) still gets every field, unchanged.
//
//   HIST_TRIM_NEW    drop "new". It is always false on a replay row, and both apps default it to
//                    false when the key is absent. Costs nothing at all.
//   HIST_TRIM_ANCHOR drop "ms"/"boot", but ONLY when "at" is resolved: they are the raw inputs
//                    the app uses to VERIFY or redo a reconstruction the board already did, so
//                    losing them on an anchored row costs a cross-check and (on iOS) this row's
//                    contribution to that boot's anchored span. An APPROX row keeps them, because
//                    for an unanchored boot they are the only dating information that exists.
//   HIST_TRIM_NAME   drop "name". StoredDet's truncated 6-char label; "t" still carries the class
//                    and "mac" the identity.
//   HIST_TRIM_FIX    drop "lat", "lon" AND "gage" - the last quality rung before the bounded
//                    identity fallback. Both halves of that are load-bearing; see below.
//   HIST_TRIM_ID     last-resort bounded core: drop the stored UAS ID. The drone remains a real
//                    history row keyed by t/mac/seq, but loses its rotation-stable identity. This
//                    is cheaper than losing the row and makes the remaining envelope independent
//                    of attacker-controlled string escaping.
//
// "GAGE" LEAVES WITH THE COORDINATE, NEVER BEFORE IT. It used to be step 2, ahead of the two keys
// it qualifies, and that made a small-MTU replay actively misleading rather than merely short. A
// buffered non-drone position is ALWAYS a stale phone fix - up to DET_LOG_GPS_MAX_AGE_MS, about
// 18h12m - and "gage" is the only thing that says so. Both apps gate their staleness wording on
// it (Detection.gpsFixAgeMagnitude returns nil with no gpsAgeSec, so "fix 4m" and "location from
// a fix 4m old" never render), and a coordinate arriving without it therefore reads as a pin
// taken on the spot. The old order produced that confident lie on exactly the rows the offline
// buffer exists to create, and on iPhones only, since an Android link at MTU 512 never trims at
// all. Tying the three keys to one step makes an unqualified stale coordinate unrepresentable.
//
// POSITION IS THE LAST QUALITY RUNG, because with "gage" bound to it this step costs more context
// than the earlier metadata rungs. The anchor pair is a cross-check on a time the app already has, and "name" is a
// 6-char truncation of a label whose class is already in "t" and whose identity is already in
// "mac"; WHERE something was heard is the half of a deploy-and-leave capture the buffer was added
// to recover. Ordering it after those two also means an anchored GPS-stamped row now gives up only
// "new" and the anchor pair, and keeps a properly qualified position, where the old ladder took
// the qualifier away first. HIST_TRIM_ID follows only as the guaranteed-size alternative to
// losing the entire row.
//
// One knock-on, in the right direction: a drone row's "lat"/"lon" is the aircraft's own broadcast
// position and carries no "gage", so the old step 2 could not shrink it and was skipped. An
// UNANCHORED drone row (ms/boot cannot go) could therefore exhaust the whole ladder and still be
// destroyed by the transport. It now gives up position, then (only if still necessary) the UAS ID.
// Losing where/which aircraft was there is bad; losing that a drone was there at all is worse.
//
// Measured against an iPhone link (MTU 185 -> notifyCap 182): a FULL ALPR row with a GPS stamp is
// 211 B and a full drone row with a 19-char UAS id is 212 B. Both were lost outright before this
// ladder existed. The per-step byte counts that used to be quoted here were measured against the
// old order and are not restated, because the steps no longer shed the same keys.
// The final core has no attacker-controlled variable-length field. At the widest legal value for
// every retained integer, an UNANCHORED row is 159 B of compact JSON; an anchored row is shorter.
// That is a hard guarantee under the iPhone-class 182 B cap, not a measurement of one fixture.
// Keep the source-parsing host budget beside this constant in test_acab_ble_service.cpp.
static const size_t HIST_MIN_ENVELOPE_WORST = 159;
static_assert(HIST_MIN_ENVELOPE_WORST <= 182,
              "minimal replay envelope must fit an iPhone-class 182-byte notify payload");

enum : uint8_t {
    HIST_TRIM_NONE = 0,
    HIST_TRIM_NEW,
    HIST_TRIM_ANCHOR,
    HIST_TRIM_NAME,
    HIST_TRIM_FIX,
    HIST_TRIM_ID,
    HIST_TRIM_MAX
};

// The final replay rung is deliberately a fixed-format envelope rather than another generic JSON
// rebuild. That makes its cap guarantee structural: no later optional AcabDetection field can
// accidentally leak back into this path and widen it. Every substituted value is numeric except
// the fixed-width, already-formatted MAC. The unanchored variant is the wider one at 159 bytes;
// test_acab_ble_service.cpp independently fills every integer with its widest legal value.
static size_t serializeMinimalReplay(const AcabDetection& d, const char* macStr, char* buf,
                                     size_t bufsz, uint32_t seq, uint32_t atUnix,
                                     uint32_t whenMs, uint32_t bootCount) {
    const int n = atUnix
        ? snprintf(buf, bufsz,
                   "{\"t\":%u,\"s\":%u,\"meth\":%u,\"c\":%u,\"mac\":\"%s\",\"rssi\":%d,"
                   "\"n\":%u,\"hist\":true,\"seq\":%u,\"at\":%u}",
                   (unsigned)d.type, (unsigned)d.src, (unsigned)d.method,
                   (unsigned)d.confidence, macStr, (int)d.rssi, (unsigned)d.count,
                   (unsigned)seq, (unsigned)atUnix)
        : snprintf(buf, bufsz,
                   "{\"t\":%u,\"s\":%u,\"meth\":%u,\"c\":%u,\"mac\":\"%s\",\"rssi\":%d,"
                   "\"n\":%u,\"hist\":true,\"seq\":%u,\"approx\":true,\"ms\":%u,\"boot\":%u}",
                   (unsigned)d.type, (unsigned)d.src, (unsigned)d.method,
                   (unsigned)d.confidence, macStr, (int)d.rssi, (unsigned)d.count,
                   (unsigned)seq, (unsigned)whenMs, (unsigned)bootCount);
    return n > 0 ? (size_t)n : 0;
}

// Build a detection record into `buf` (returns length). For replay set hist=true and
// pass seq + atUnix (atUnix==0 -> "approx":true), plus whenMs/bootCount so the app can verify or
// redo the time reconstruction and bracket an unanchored boot. NOTE: mirrors the field set in
// acabBleNotifyDetection below - keep the two in sync (or consolidate later).
// `elide` trims optional cid/ch/RID fields for a small-MTU live notify; see detect_elide.h for the
// order and why. 0 (the default) is the full record. `trim` is the REPLAY-side equivalent and is
// ignored unless hist is true; see the HIST_TRIM ladder just above for what each step costs.
// The two never overlap: a replayed record carries none of the elidable RID fields (StoredDet
// does not persist them), and a live record has no hist envelope to trim.
static size_t serializeDetection(const AcabDetection& d, bool isNew, char* buf, size_t bufsz,
                                 bool hist, uint32_t seq, uint32_t atUnix,
                                 uint32_t whenMs = 0, uint32_t bootCount = 0,
                                 uint8_t elide = ACAB_ELIDE_NONE,
                                 uint8_t trim = HIST_TRIM_NONE) {
    char macStr[18];
    acabFormatMac(d.mac, macStr);
    if (hist && trim >= HIST_TRIM_ID)
        return serializeMinimalReplay(d, macStr, buf, bufsz, seq, atUnix, whenMs, bootCount);
    JsonPoolLock jp;
    JsonDocument doc(jp.alloc());
    doc["t"]    = (int)d.type;
    doc["s"]    = (int)d.src;
    doc["meth"] = (int)d.method;
    doc["c"]    = d.confidence;
    doc["mac"]  = macStr;
    doc["rssi"] = d.rssi;
    const bool histTrim = hist && trim > HIST_TRIM_NONE;   // replay ladder, see HIST_TRIM above
    if (d.name[0] && !(histTrim && trim >= HIST_TRIM_NAME)) doc["name"] = d.name;
    if (d.id[0] && !(histTrim && trim >= HIST_TRIM_ID)) doc["id"] = d.id;
    if (d.detail[0]) doc["det"]  = d.detail;
    // BLE mfg-specific company ID, for diagnosability (ble-protocol.md): the glasses and tracker
    // detectors key on it, so the detail screen can show which company ID the board actually saw.
    if (d.companyId && acabElideKeeps(ACAB_FIELD_CID, elide)) doc["cid"] = d.companyId;
    // WiFi channel (1-14 = 2.4 GHz; 36-165 = 5 GHz, beacon-c5 only) from handleWifiDetection; the
    // app derives the band. Elided second, after cid. Never on a hist row: StoredDet has no byte.
    if (d.channel && acabElideKeeps(ACAB_FIELD_CH, elide)) doc["ch"] = d.channel;
    // The position and its age share ONE trim step, so a coordinate can never outlive the key that
    // says how stale it is. See the HIST_TRIM ladder above.
    if ((d.lat || d.lon) && !(histTrim && trim >= HIST_TRIM_FIX))
                                  { doc["lat"]  = d.lat;  doc["lon"]  = d.lon; }
    if (d.gpsAgeMs && !(histTrim && trim >= HIST_TRIM_FIX))
        doc["gage"] = (uint32_t)(d.gpsAgeMs / 1000);   // GPS fix age (s)
    if ((d.pilotLat || d.pilotLon) && acabElideKeeps(ACAB_FIELD_PILOT, elide)) {
        doc["plat"] = d.pilotLat; doc["plon"] = d.pilotLon;
    }
    if (d.altitude)  doc["alt"]  = d.altitude;   // aircraft altitude is NOT elidable
    if (d.speedH   && acabElideKeeps(ACAB_FIELD_SPD,  elide)) doc["spd"]  = (int)d.speedH;
    if (d.speedV   && acabElideKeeps(ACAB_FIELD_VSPD, elide)) doc["vspd"] = (int)d.speedV;
    if (d.heading  && acabElideKeeps(ACAB_FIELD_HDG,  elide)) doc["hdg"]  = (int)d.heading;
    if (d.heightAGL&& acabElideKeeps(ACAB_FIELD_HGT,  elide)) doc["hgt"]  = (int)d.heightAGL;
    if (d.pilotAlt && acabElideKeeps(ACAB_FIELD_PALT, elide)) doc["palt"] = d.pilotAlt;
    if (d.ridStatus&& acabElideKeeps(ACAB_FIELD_STA,  elide)) doc["sta"]  = d.ridStatus;
    doc["n"]   = d.count;
    if (!(histTrim && trim >= HIST_TRIM_NEW)) doc["new"] = isNew;
    if (hist) {
        doc["hist"] = true;
        doc["seq"]  = seq;
        if (atUnix) doc["at"] = atUnix; else doc["approx"] = true;
        // The raw reconstruction inputs, normally sent whether or not the board could resolve "at"
        // itself. "at" is never a clock reading: the board has no RTC, so it is always derived from
        // a per-boot anchor. Shipping the inputs lets the app verify that derivation, redo it
        // against its own anchor history (which outlives board reboots and factory resets), and
        // bracket a record whose boot was never anchored instead of showing a bare "time unknown".
        //
        // HIST_TRIM_ANCHOR gives them up on a small-MTU peer, and ONLY when "at" is resolved: then
        // they are a cross-check on a time the app already has. When "at" is absent this row IS the
        // unanchored case the inputs exist for, so they stay and the row rides the ladder's other
        // steps instead.
        if (!(atUnix && histTrim && trim >= HIST_TRIM_ANCHOR)) {
            doc["ms"]   = whenMs;
            doc["boot"] = bootCount;
        }
    }
    return serializeJson(doc, buf, bufsz);
}

// Drive the offline-buffer replay: a bounded burst per call, paced by loop(). On {sync}
// the app starts a drain; we stream each stored record tagged hist/seq/at, then a
// {"hist":"end","n":N} sentinel so the app can spot drops and re-sync from its lastSeq.
// Also pumps the acab_core deferred work that must run off the NimBLE host task.
void acabBleDrainTick() {
    // Pumps first, BEFORE the connectivity guard: a latched buffer wipe must finish even if
    // the phone that triggered it walks away (one 64KB block per pass), and an in-flight nRF
    // ignore-mirror stream must complete after a disconnect too.
    detLogEraseTick();
    acabScannerMirrorTick();

    // ADVERTISING SUPERVISOR, belt and braces to advCompleteCb above. A board that has silently
    // stopped advertising is indistinguishable from a dead board to the user, and this class of
    // stop is not unique to a GAP preemption: a controller reset, or a start() that fails
    // transiently, would strand it the same way. Cheap enough to run unconditionally
    // (one bool read on a tick loop() already calls), and it covers the window where a preemption
    // lands while the callback pointer is momentarily unset. Rate-limited so a genuinely failing
    // start() cannot spin, and it logs, because a board recovering itself in silence teaches
    // nobody anything.
    // Drop an unauthenticated link promptly. Besides bounding an SMP resource hold, this keeps a
    // raw connection from parking the radio indefinitely. The physical pairing decision is
    // re-evaluated so a stranger cannot connect just before the window closes and authenticate
    // later. Offline logging continues throughout this state because gConnected remains false.
    if (gLinkConnected && !gConnected) {
        const uint32_t elapsed = (uint32_t)(millis() - gAuthStartedMs);
        if (!acabPairPreAuthMayContinue(gBoardOwnedAtConnect,
                                        gPeerKnownAtConnect,
                                        acabBlePairWindowOpen(),
                                        elapsed, AUTH_TIMEOUT_MS)) {
            Serial.println(elapsed >= AUTH_TIMEOUT_MS
                ? "[ACAB] BLE authentication timed out; disconnecting"
                : "[ACAB] pairing window closed before authentication; disconnecting");
            if (gServer && gConnHandle != 0xffff) gServer->disconnect(gConnHandle);
        }
    }

    if (!gLinkConnected && gAdvIntended) {
        NimBLEAdvertising* adv = NimBLEDevice::getAdvertising();
        static uint32_t lastKick = 0;
        const uint32_t now = millis();
        if (adv && !adv->isAdvertising() && (uint32_t)(now - lastKick) >= 2000) {
            lastKick = now;
            // Most reconnects land here (advertising stops before connectBody sets gLinkConnected)
            // and the 1-slot pool refuses (ENOMEM). "restarted" before a connect is the bad case.
            Serial.println(advStart(adv)
                ? "[ACAB] advertising had stopped, restarted (see advCompleteCb)"
                : "[ACAB] advertising had stopped; restart refused (normal while a link opens)");
        }
    }

    if (!gDetChar || !gConnected) return;

    // Snapshot only enough state to choose this pass's stage. The snapshot is a capability, not
    // authority to publish: every queue below reacquires ReplayLock and validates the token at the
    // final prequeue boundary. A sync/disconnect in between therefore cancels this work cleanly.
    enum ReplayStage : uint8_t { REPLAY_INACTIVE, REPLAY_BEGIN, REPLAY_RECORD, REPLAY_END };
    ReplayStage stage = REPLAY_INACTIVE;
    uint64_t stageToken = 0;
    uint32_t stageSent = 0;
    {
        ReplayLock rl;
        if (!rl.locked || !gReplaySession.active()) return;
        stageToken = gReplaySession.token();
        if (gReplaySession.endPending()) {
            stage = REPLAY_END;
            stageSent = gReplaySession.sent();
        } else if (!gReplaySession.beginSent()) {
            stage = REPLAY_BEGIN;
        } else {
            stage = REPLAY_RECORD;
        }
    }

    // A rejected closing sentinel is retryable even though det_log has no record left and has
    // already dropped its draining flag. Queue and close it only if this is still the session that
    // produced stageSent; an old end can never close a replacement envelope.
    if (stage == REPLAY_END) {
        char endBuf[64];
        size_t endLen;
        { JsonPoolLock jp; JsonDocument doc(jp.alloc());
          doc["hist"] = "end";
          doc["n"]    = stageSent;
          endLen = serializeJson(doc, endBuf, sizeof(endBuf)); }
        if (endLen <= notifyCap()) {
            ReplayLock rl;
            if (!rl.locked || !gReplaySession.mayQueueEnd(stageToken)) return;
            if (queueDetNotify((const uint8_t*)endBuf, endLen))
                gReplaySession.noteEndQueued(stageToken);
        }
        return;
    }
    if (!detLogDraining()) {
        if (detLogDrainStartPending()) return;
        if (stage == REPLAY_RECORD) {
            // An accepted empty drain (or the tick after the last commit) still needs a closing
            // sentinel. Begin has already queued, so move directly to END without waiting for a
            // record-layer draining flag that is correctly false for zero rows.
            ReplayLock rl;
            if (rl.locked && gReplaySession.mayQueueRecord(stageToken))
                gReplaySession.noteEndPending(stageToken);
            return;
        }
        // REPLAY_BEGIN continues below so an accepted empty sync emits begin(n=0) before end.
    }
    // Wait for the MTU exchange before draining. At the 23-byte default gPeerMtu, notifyCap() is
    // 20 bytes - smaller than any replay frame (and the hist:begin lead-in). The peek/commit API
    // now prevents consumption at that size, but waiting still avoids a futile begin/retry loop
    // before the negotiated capacity is known.
    //
    // This waits for the exchange to HAPPEN. It does not wait for a big MTU, and the comment here
    // used to claim "the app always negotiates 512", which is false and was the premise behind
    // treating the over-cap branch below as unreachable: only Android asks (requestMtu(512)).
    // iOS never asks, and CoreBluetooth settles an iPhone near 185, i.e. notifyCap() == 182 - a
    // number smaller than most GPS-stamped replay frames. That is the link the HIST_TRIM ladder
    // and the gDrainOverCap counter below exist for.
    if (gPeerMtu <= 23) return;
    // Back-pressure: only push a replay frame while the mbuf pool has headroom, so we avoid an
    // enqueue rejection from a full pool. This also yields to live
    // notifies (which draw from the same pool), so a crowd just slows the drain instead of breaking
    // it. If we're low, skip this tick and let the pool drain (delay(20) in loop paces the retry).
    if (os_msys_num_free() < DRAIN_MBUF_MIN) return;

    char buf[512];
    DetLogReplay r;
    if (stage == REPLAY_BEGIN) {
        // Lead-in so the app can show a determinate "X of N". N is the exact pending count (not
        // status "buf", which is total ring occupancy). The {"hist":"end","n":N} sentinel closes it.
        // "from" is the resume point (first seq this drain will send): after a board-side wipe
        // reset the seq generation, the app rebases its persisted cursor to from-1 so the
        // end-of-drain checkpoint lands in the new generation instead of re-replaying forever.
        size_t len;
        { JsonPoolLock jp; JsonDocument doc(jp.alloc());
          doc["hist"] = "begin";
          doc["n"]    = detLogPendingDrain();
          doc["from"] = detLogDrainFrom();
          doc["gen"]  = detLogGeneration();
          len = serializeJson(doc, buf, sizeof(buf)); }
        if (len <= notifyCap()) {
            ReplayLock rl;
            if (!rl.locked || !gReplaySession.mayQueueBegin(stageToken) ||
                detLogDrainStartPending() ||
                (!detLogDraining() && detLogPendingDrain() != 0)) return;
            if (queueDetNotify((const uint8_t*)buf, len))
                gReplaySession.noteBeginQueued(stageToken);
        }
        return;
    }
    // Burst: up to DRAIN_BURST_MAX records per pass. Re-check the mbuf headroom before EVERY
    // notify - one 200-500B frame can consume several ~292B msys blocks, so a single up-front
    // check could still blast the pool - and re-check the connection/drain state each
    // iteration, since a disconnect callback on the NimBLE host task can land mid-burst.
    // NotifyLock stays per-record so live detections and OTA notifies interleave with the burst.
    for (int i = 0; i < DRAIN_BURST_MAX; i++) {
        // A sync can land between burst iterations. Re-snapshot the token AND require that its
        // begin has already been accepted; otherwise this pass must yield so the next one queues
        // the replacement begin before touching replacement records.
        uint64_t recordToken = 0;
        {
            ReplayLock rl;
            if (!rl.locked) return;
            recordToken = gReplaySession.token();
            if (!gReplaySession.mayQueueRecord(recordToken)) return;
        }
        if (!gConnected || !detLogDraining()) return;
        if (os_msys_num_free() < DRAIN_MBUF_MIN) return;
        if (detLogPeekForDrain(&r)) {
            // Peek leaves the durable cursor parked. Build down the HIST_TRIM ladder, queue the
            // fitting frame, and only then commit this exact seq. A size or host-queue failure
            // therefore leaves the record available to this or a later sync.
            uint8_t trim = HIST_TRIM_NONE;
            size_t len = serializeDetection(r.d, false, buf, sizeof(buf), true, r.seq, r.atUnix,
                                            r.whenMs, r.bootCount, ACAB_ELIDE_NONE, trim);
            while (len > notifyCap() && trim + 1 < HIST_TRIM_MAX) {
                trim++;
                // Skip a step that cannot shrink THIS record. Rebuilding a byte-identical frame
                // only to fail the same comparison is pure cost, and this is a per-record path -
                // a full drain is thousands of records. A skipped step still counts as reached,
                // which is correct: its output IS the frame we already hold.
                if ((trim == HIST_TRIM_ANCHOR && !r.atUnix)    ||
                    (trim == HIST_TRIM_NAME   && !r.d.name[0]) ||
                    (trim == HIST_TRIM_FIX    && !r.d.lat && !r.d.lon && !r.d.gpsAgeMs) ||
                    (trim == HIST_TRIM_ID     && !r.d.id[0])) continue;
                len = serializeDetection(r.d, false, buf, sizeof(buf), true, r.seq, r.atUnix,
                                         r.whenMs, r.bootCount, ACAB_ELIDE_NONE, trim);
                if (len == 0) break;
            }
            if (len > 0 && len <= notifyCap()) {     // never send truncated JSON
                bool queueRejected = false;
                bool committed = false;
                {
                    // The token check, NimBLE acceptance, record-layer commit, and end.n update
                    // are one generation transaction. startReplaySession/stopReplaySession take
                    // this same mutex, so none can splice itself into the middle.
                    ReplayLock rl;
                    if (!rl.locked || !gReplaySession.mayQueueRecord(recordToken)) return;
                    if (!queueDetNotify((const uint8_t*)buf, len)) {
                        queueRejected = true;
                    } else if (detLogCommitDrain(r.seq, r.drainGeneration)) {
                        committed = gReplaySession.noteRecordCommitted(recordToken);
                    }
                }
                if (queueRejected) {
                    static uint32_t sLastQueueWarn = 0;
                    if ((uint32_t)(millis() - sLastQueueWarn) > 5000) {
                        sLastQueueWarn = millis();
                        Serial.printf("[ACAB] replay seq %u notify queue rejected - retained for retry\n",
                                      (unsigned)r.seq);
                    }
                    return;
                }
                // A record-layer invalidation that does not start a replacement BLE session can
                // still reject commit. The notify is then a conservative duplicate, never a count
                // or cursor advance. Sync/disconnect cannot hit this branch: ReplayLock serialized
                // them across queue+commit above.
                if (!committed) return;
            } else {
                // Unreachable for the supported iPhone-class 182 B payload: HIST_TRIM_ID makes the
                // widest minimal core 159 B, pinned by the host budget. A smaller peer or future
                // schema drift still cannot destroy the row: stop this drain WITHOUT committing,
                // close its envelope with a shortfall, and leave seq available for a later sync.
                gDrainOverCap++;
                static uint32_t sLastDrainWarn = 0;
                if (millis() - sLastDrainWarn > 5000) {
                    sLastDrainWarn = millis();
                    Serial.printf("[ACAB] replay seq %u is %uB over MTU cap %u fully trimmed - "
                                  "NOT consumed; drain stopped (%u attempts, peer MTU %u)\n",
                                  (unsigned)r.seq, (unsigned)len, (unsigned)notifyCap(),
                                  (unsigned)gDrainOverCap, (unsigned)gPeerMtu);
                }
                {
                    ReplayLock rl;
                    if (!rl.locked || !gReplaySession.mayQueueRecord(recordToken)) return;
                    detLogStopDrain();
                    gReplaySession.noteEndPending(recordToken);
                }
                return;
            }
        } else {
            // The record layer is complete; the BLE layer owns retrying the unacknowledged
            // envelope close if the host queue is momentarily full. A stale false result from an
            // invalidated peek cannot arm end on the replacement session.
            ReplayLock rl;
            if (rl.locked && gReplaySession.mayQueueRecord(recordToken))
                gReplaySession.noteEndPending(recordToken);
            return;
        }
    }
}

// OTA stall watchdog. Belt-and-suspenders to the disconnect handler: if a session sits
// idle (no otaBegin/otaWrite) longer than the timeout - a stalled uploader, a drop the
// callback missed - abort it and bring the radios back so OTA can't wedge BUSY forever.
void acabBleOtaWatchdog() {
    // A deferred finish (end arrived before the last chunk) whose grace window lapsed without the
    // straggler completing the image: fail it here off the host task, bring the radios back, and
    // report the size error the end handler deferred.
    if (otaPendingFinishExpired()) {
        otaQuiesce(false);
        otaNotify("{\"ota\":\"err\",\"e\":\"size\"}");
        return;
    }
    static const uint32_t kOtaStallMs = 30000;
    if (otaInProgress() && otaIdleMs() > kOtaStallMs) {
        otaAbort();
        otaQuiesce(false);
        otaNotify("{\"ota\":\"err\",\"e\":\"stall\"}");
    }
}

// Pack one detection into compact JSON and NOTIFY the connected app.
void acabBleNotifyDetection(const AcabDetection& d, bool isNew) {
    if (!gDetChar || !gConnected) return;

    // ONE builder for both paths. This function used to carry its OWN copy of the field assembly,
    // with a comment on serializeDetection asking whoever edited one to remember the other; that is
    // not a contract, it is a countdown. serializeDetection(hist=false) produces the identical
    // record, so the live path now calls it.
    char buf[512];
    size_t len = serializeDetection(d, isNew, buf, sizeof(buf), /*hist=*/false, 0, 0, 0, 0,
                                    ACAB_ELIDE_NONE);
    if (len == 0) return;

    // DEGRADE, DO NOT DROP. Over the peer's usable MTU budget (an iPhone negotiating 185 leaves
    // ~182 usable bytes, and a fully-populated drone Remote ID record exceeds that), give up the
    // optional enrichment one field at a time in the documented order until it fits, instead of
    // skipping the sighting. An elided field is LOST, not deferred: StoredDet persists none of
    // the elidable fields, so replay cannot restore them. The live notify's job is the alert,
    // not the archive, and the fields it depends on are never elidable. See detect_elide.h.
    uint8_t used = ACAB_ELIDE_NONE;
    // Levels past CH only drop Remote ID fields, each guarded by its own truthiness test in
    // serializeDetection, so a record with none of them stops after CH instead of rebuilding the
    // same bytes seven more times (a GPS-stamped Desert Nearby row is the common case).
    const bool rid = d.pilotLat || d.pilotLon || d.pilotAlt || d.heightAGL || d.speedH ||
                     d.speedV || d.heading || d.ridStatus;
    while (len > notifyCap() && used < (rid ? ACAB_ELIDE_MAX : ACAB_ELIDE_CH)) {
        used++;
        // Skip a level that cannot shrink THIS record (cid is BLE-only, ch WiFi-only), as the
        // replay ladder in acabBleDrainTick does: this runs per sighting. len is unchanged, so the
        // loop goes on to the next level.
        if ((used == ACAB_ELIDE_CID && !d.companyId) || (used == ACAB_ELIDE_CH && !d.channel)) continue;
        len = serializeDetection(d, isNew, buf, sizeof(buf), /*hist=*/false, 0, 0, 0, 0, used);
        if (len == 0) return;
    }
    if (len > notifyCap()) {
        // Even the minimal record does not fit. Rare, not impossible: on an iPhone link (182 B)
        // a GPS-stamped Nearby row has nothing to elide, and with a 12-byte detail the name
        // budget is about 24 chars, so a longer BLE local name (one such device in the
        // 2026-09-02 Santa Barbara log) lands here. That is why every Desert label is held to
        // its pre-2.0.7 width (test_desert.cpp). A gap in the live feed must stay visible rather than
        // becoming silence. The serial warning below carries the running count.
        gNotifyOverCap++;
        static uint32_t sLastWarn = 0;
        if (millis() - sLastWarn > 5000) {
            sLastWarn = millis();
            Serial.printf("[ACAB] detection %uB over MTU cap %u even fully elided - skipped "
                          "(%u total, peer MTU %u)\n",
                          (unsigned)len, (unsigned)notifyCap(), (unsigned)gNotifyOverCap,
                          (unsigned)gPeerMtu);
        }
        return;
    }
    if (used != ACAB_ELIDE_NONE) {
        gNotifyElided++;
        static uint32_t sLastElideWarn = 0;
        if (millis() - sLastElideWarn > 5000) {
            sLastElideWarn = millis();
            Serial.printf("[ACAB] live notify elided through %s to fit MTU cap %u (%u total)\n",
                          acabElideKey((AcabElidableField)(used - 1)), (unsigned)notifyCap(),
                          (unsigned)gNotifyElided);
        }
    }
#if ACAB_NIMBLE2
    { NotifyLock nl; gDetChar->setValue((uint8_t*)buf, len); linkNotify(gDetChar, gDetSubVal, (uint8_t*)buf, len); }
#else
    { NotifyLock nl; gDetChar->setValue((uint8_t*)buf, len); gDetChar->notify(); }
#endif
}

void acabBleStartAdvertising() {
    if (gAdvIntended) return;                       // idempotent
    NimBLEAdvertising* adv = NimBLEDevice::getAdvertising();
    if (!adv) return;
    gAdvIntended = true;                            // set BEFORE start so the supervisor can help
    // Report the result: advStart can fail (on the C5 the supervisor restarted advertising ~20 ms
    // after every boot).
    Serial.println(advStart(adv)
        ? "[ACAB] advertising started (deferred until the power + pairing gates settled)"
        : "[ACAB] advertising start FAILED; the supervisor retries it");
}

void acabBleOpenPairingWindow() {
    gPairWindowUntilUs = acabPairWindowUntilUsAt((uint64_t)esp_timer_get_time());
    Serial.printf("[pair] window OPEN for %lus - a new phone may bond now\n",
                  (unsigned long)(ACAB_PAIR_WINDOW_MS / 1000));
}
bool acabBlePairWindowOpen() { return acabBlePairWindowRemainingMs() != 0; }
uint32_t acabBlePairWindowRemainingMs() {
    return acabPairWindowRemainingMsAt((uint64_t)esp_timer_get_time(), gPairWindowUntilUs);
}

int acabBleBondCount() { return NimBLEDevice::getNumBonds(); }

void acabBleSetBatteryPct(int pct) { gBatteryPct = pct; }
void acabBleSetCharging(bool charging) { gCharging = charging; }

// Rebuild the status JSON and update the characteristic (notify if connected).
void acabBleUpdateStatus() {
    if (!gStatChar) return;
    char buf[STATUS_JSON_MAX + 1];   // +1 makes truncation detectable; see STATUS_JSON_MAX
    size_t len;
    {
    JsonPoolLock jp;
    JsonDocument doc(jp.alloc());
    // fwbuf's size IS the declared "fw" width in the host-test budget (test_acab_ble_service.cpp),
    // so the two must move together. 33 holds every real emission with zero truncation: the
    // longest label is mesh-detect's, bounded by its fwLabel[24] to 23 chars (the compile-time
    // labels are 11/12/18 chars, and ACAB_FW_LABEL is static_asserted <= 23 at its use in
    // beacon-board/main.cpp), plus one space, plus the version, asserted below - 23 + 1 + 8 = 32.
    // Truncation would not just look wrong: both apps parse the VERSION off the end of this string
    // (DeviceStatus.version), so the tail is the load-bearing half.
    static_assert(sizeof(ACAB_FW_VERSION) <= 9,
                  "ACAB_FW_VERSION grew past 8 chars: fwbuf and the host-test fw width assume "
                  "label(<=23) + ' ' + version(<=8) fits 32 chars - re-size both together");
    char fwbuf[33];
    snprintf(fwbuf, sizeof(fwbuf), "%s %s", gFwLabel, ACAB_FW_VERSION);
    doc["fw"]     = fwbuf;
    doc["proto"]  = ACAB_BLE_PROTO_VERSION;   // BLE JSON contract version; absent = 0 = compatible
    // Seconds left in the new-phone pairing window, emitted ONLY while it is open (absent = closed,
    // which is the normal steady state and costs no MTU). Lets the app show a countdown during
    // setup instead of the user guessing how long they have.
    if (uint32_t rem = acabBlePairWindowRemainingMs()) doc["pairw"] = rem / 1000;
    // 64-bit timer: millis() is 32-bit and wraps at 49.7 days, which reset the apps' uptime.
    doc["up"]     = (uint32_t)(esp_timer_get_time() / 1000000);
    doc["total"]  = acabScannerTotalDetections();
    doc["ble"]    = acabScannerBLEEnabled();
    doc["wifi"]   = acabScannerWiFiEnabled();
    doc["wifiEco"]= acabScannerWifiEco();   // 0/3/7/15 s WiFi-sweep sleep; apps show the eco picker
#if SOC_WIFI_SUPPORT_5G
    // 5 GHz hop pass on. Dual-band builds only: an ABSENT key = no 5 GHz radio, so the apps hide
    // the toggle. Budget: the #error below.
    doc["wifi5"]  = acabScannerWifi5();
#endif

    doc["axon"]   = axonIsEnabled();   // body-cam toggle state; both apps read "bodycam" first and fall back to this
    doc["moto"]   = policeIsEnabled(); // broad Motorola-OUI sub-toggle; apps treat an absent key as true (pre-split firmware)
    doc["tracker"]= trackerIsEnabled();
    doc["glasses"]= glassesIsEnabled();
    doc["flock"]  = flockIsEnabled();  // Flock/ALPR toggle state; apps treat an absent key as true
    doc["drone"]  = droneIsEnabled();  // drone Remote ID toggle state; absent key = true
    doc["droui"]  = droneOuiIsEnabled();  // drone vendor-OUI fallback opt-in state; absent key = false (default off)
    doc["ncam"]   = netcamIsEnabled();  // network-camera opt-in state; absent key = false (default off)
    // Finder focus live (focus_gate.h). Sent on every frame, so PRESENCE is the capability: absent =
    // firmware that ignores {"focus"}, and the apps keep the finder off for network cameras.
    doc["focus"]  = acabScannerFocusActive();
    doc["buzzer"] = alertsBuzzerEnabled();
    doc["vol"]    = alertsVolume();
    // Power sounds (2.2.3+). Only a build with a buzzer sends it: absent = older firmware or no
    // buzzer (Mesh-Detect), and both apps read absent as "no such switch".
    if (alertsHasBuzzer()) doc["psnd"] = alertsPowerSoundsEnabled();
    if (!alertsLedEnabled()) doc["ledon"] = false;   // only when off; absent = on (default), saves MTU bytes
    doc["gps"]    = acabBleGetPhoneGps(nullptr, nullptr, 60000);
    doc["buf"]    = detLogCount();          // stored offline records
    doc["bufon"]  = detLogEnabled();        // buffering opt-in state
    // Session-only ownership conflict. Absent means false. A second bonded phone's different key
    // cannot silently destroy the first phone's nonempty history; the app must ask for an explicit
    // clear/ownership transfer, then re-send its key. Reset/rebuilt at every authentication.
    if (gSessionKeyMismatch) doc["keymis"] = true;
    // Latched flash fault bitmask. A nonzero value means the ring stopped accepting writes rather
    // than pretending evidence was stored; only a fully successful physical wipe clears it.
    if (uint32_t faults = detLogFaults()) doc["buferr"] = faults;
    // Deferred buffer erase still sweeping; absent = idle.
    // "bufrl": the board refused signature rows past its flood limit, so some real rows may be
    // missing (det_log.h, DET_LOG_RATE_*). Persisted, sent only when true, absent = false.
    // The two are EXCLUSIVE BY THIS else-if, and that is a deliberate status-budget trade, not a
    // tidy-up: when bufrl was added the worst-case document had 3 B spare, and no key fits in 3 B.
    // test_acab_ble_service.cpp counts the pair as one slot only because it finds this exact
    // else-if. It loses nothing: a sweep is erasing the very rows bufrl qualifies, and it ends by
    // clearing the marker (an explicit clear also drops it when the wipe is armed), so while one
    // runs the only true statement about that log is "clearing".
    if (detLogWipePending()) doc["wiping"] = true;
    else if (detLogRateLimited()) doc["bufrl"] = true;
    doc["desert"] = desertIsEnabled();      // Desert mode (report every device in range)
    doc["ign"]    = acabScannerIgnoreCount();  // ignore-list size, for app reconciliation
    doc["wat"]    = acabScannerWatchCount();    // watchlist size, for app reconciliation
    // wseen / bseen left this document on 2026-08-26 for the {"diag":true} reply, which 2.2.0
    // removed; neither shipped app parses them. The ingest counts now print only on the dual-radio
    // [diag] line and mesh-detect's alive line (oui-spy and beacon-c5 print neither). A key added
    // here must first pass the host-test budget's hard ceiling (test_acab_ble_service.cpp).
    if (gBatteryPct >= 0)       doc["bat"] = gBatteryPct;                 // battery %, sense-divider boards only
    // "wifi5" and the dual-radio keys are budgeted as two builds (test_acab_ble_service.cpp,
    // KeyBudget::onlyIf) and were never measured in one document, so a board with both must
    // re-budget first.
#if SOC_WIFI_SUPPORT_5G && defined(ACAB_DUAL_RADIO)
#error "status budget: wifi5 and the ACAB_DUAL_RADIO keys were never measured in one document"
#endif
#ifdef ACAB_DUAL_RADIO
    // Co-processor (nRF) liveness for the app's "bluetooth detection offline" warning. Always
    // emitted on the dual board: the app only warns when it is present AND false, so an absent
    // key (older firmware / single-radio) never trips it. See the cross-target contract.
    doc["co"]  = acabScannerCoProcAlive();
    // Companion nRF app version, for the app's "nRF update available" check (BLE DFU). Emit only
    // once heard (>=0) so single-radio builds and a not-yet-announced nRF never send a stray -1.
    // Capped at 9999 (4 digits): the value originates as atoi of an UNTRUSTED UART line, and the
    // real domain is a small monotonic int (currently 3). parseAdvLine (beacon-board main.cpp)
    // already clamps what it stores; this re-cap makes the host-test budget's 4-digit "nrfv"
    // width provable from THIS file alone, whatever a future board's acabNrfVersion returns.
    { int nrfv = acabNrfVersion(); if (nrfv > 9999) nrfv = 9999; if (nrfv >= 0) doc["nrfv"] = nrfv; }
    // Carrier revision so the app (and support) can see which board is in the case without opening
    // it: "A" = the first 250 (slide switch), "B" = button power + VBUS sense. Fixed at build time.
    doc["rev"] = acabBoardIsRevB() ? "B" : "A";   // was `if (acabBoardIsRevB)`: a function-ADDRESS
                                                  // truthiness test, never false, so the guard did
                                                  // nothing. The emit is unconditional by design.
    // "nRF is updating over BLE DFU" - emit only while true. The app uses it to show "updating
    // co-processor" instead of the co-proc fault banner during the window the nRF is in DFU.
    if (acabNrfDfuActive()) doc["nrfup"] = true;
    // Battery charging: emit only when true (absent = draining/unknown = normal battery UI), to
    // keep this JSON compact under the ATT budget.
    if (gCharging) doc["chg"] = true;
#endif
    // The nRF's detailed view (adv/fwd/scan) rides the [diag] serial line, not the status
    // notify, to keep this JSON safely under the BLE ATT MTU.

    len = serializeJson(doc, buf, sizeof(buf));
    }   // release the JSON pool before touching the BLE stack below
    // OVERFLOW: keep the last COMPLETE frame rather than publishing a truncated one. This is the
    // one case where a stale READ value beats a fresh one - serializeJson cut the document
    // mid-token, both apps drop unparseable JSON silently, and a frame this size can never notify
    // (STATUS_JSON_MAX > NOTIFY_MAX), so storing it would leave the apps with no status at all
    // instead of a slightly old one. Since 2026-08-26 the DECLARED worst case fits under
    // STATUS_JSON_MAX (the host-test budget holds it there as a hard ceiling), so this guard is
    // defense in depth against a width that budget missed, not an expected path - which is
    // exactly why the console line below must stay: a hit now means the budget is wrong.
    const bool overflowed = (len >= STATUS_JSON_MAX);
    if (overflowed) statusJsonOverflowWarn();
    // Every COMPLETE frame is stored, before the notify guard and regardless of MTU: the status is
    // READable, and the apps poll it (~every 5 s) as a fallback, so a READ must always return the
    // freshest WHOLE status even when the notify below is skipped for a small negotiated MTU.
    // Overflow is the only thing that skips the store, and it does so to keep the previous whole
    // frame - see above.
    // Notify only a connected peer (no client = nothing to notify, and no misleading "skipped" spam on a
    // USB-only bench). A fuller status must never ride out truncated past the peer's negotiated MTU, which
    // would hand the app invalid JSON; skip only the notify then - the READ value set above stays fresh and
    // the apps' ~5 s status poll covers it. The setValue+notify pair is serialized against the other
    // characteristic writers (see NotifyLock).
    if (len > 0 && !overflowed) {
        NotifyLock nl;
        gStatChar->setValue((uint8_t*)buf, len);
#if ACAB_NIMBLE2
        if (len <= notifyCap()) linkNotify(gStatChar, gStatSubVal, (uint8_t*)buf, len);
#else
        if (gConnected && len <= notifyCap()) gStatChar->notify();
#endif
    }
    if (gConnected && len > 0 && !overflowed && len > notifyCap()) {
        // RATE-LIMITED, same 5 s gate as the live-notify warnings above. On a small-MTU peer this
        // branch is the STEADY STATE, not an exception: a full status document on a dual-radio
        // board is comfortably past an iPhone's 182-byte cap, so ungated it printed once per
        // status BUILD, and every build a config write drove added another line on top of the
        // periodic one, burying the [diag] line, the pairing-window lines and the genuinely rare
        // detection warnings a bench operator is watching the console for.
        //
        // BE CLEAR ABOUT WHAT THIS GATE BUYS, because the window is the same number as the
        // cadence: beacon-board's periodic caller fires on now - lastStatus > 5000 (main.cpp), so
        // consecutive periodic builds are already more than 5 s apart and every one of them still
        // clears this gate - about twelve lines a minute on an iPhone link, unchanged. What
        // collapses is only the EXTRA builds landing inside the same 5 s window as a periodic one,
        // and the statusDirty gate in CfgCb has already removed most of those. Actually thinning
        // the periodic line needs a much longer window (30-60 s) or a log-once-per-connection off
        // the MTU-change callback; neither is done here, so do not read this as taming it.
        // The READ value is still fresh and both apps poll it every 5 s (iOS statusPollInterval,
        // Android STATUS_POLL_MS), so a skipped notify here is not a fault to shout about.
        static uint32_t sLastStatusWarn = 0;
        if (millis() - sLastStatusWarn > 5000) {
            sLastStatusWarn = millis();
            Serial.printf("[ACAB] status JSON %u B over MTU cap %u - notify skipped, READ stays "
                          "fresh (peer MTU %u)\n",
                          (unsigned)len, (unsigned)notifyCap(), (unsigned)gPeerMtu);
        }
    }
}

bool acabBleClientConnected() { return gConnected || gOwnerCaptureBlocked; }

// Latest phone GPS the app pushed, if it arrived within maxAgeMs. Returns false
// (leaving lat/lon untouched) when there's no fresh fix.
bool acabBleGetPhoneGps(double* lat, double* lon, uint32_t maxAgeMs, uint32_t* ageMs) {
    portENTER_CRITICAL(&gGpsMux);
    const bool valid = gPhoneGpsValid;
    const uint64_t fixUs = gPhoneGpsUs;
    const double la = gPhoneLat, lo = gPhoneLon;
    portEXIT_CRITICAL(&gGpsMux);
    if (!valid) return false;
    uint32_t age = 0;
    if (!acabGpsAgeMs((uint64_t)esp_timer_get_time(), fixUs, maxAgeMs, &age)) return false;
    if (lat)   *lat   = la;
    if (lon)   *lon   = lo;
    if (ageMs) *ageMs = age;
    return true;
}

// OFFLINE BUFFER ONLY. The last fix the app pushed this boot, surviving disconnect only for a
// session whose key was accepted for the current ring generation. Same age contract: false,
// outputs untouched, when there is no fix or it is older than maxAgeMs.
//
// WHY THIS IS NOT THE SAME FUNCTION AS acabBleGetPhoneGps: the fix is erased on disconnect so no
// outward-facing path can attach the owner's position to traffic seen after they left, and
// mesh-detect's transmission boundary depends on exactly that. But detLogAppend refuses to write
// while the app is connected, so the offline buffer only ever runs inside that erased window and
// every buffered record was being stored with lat = lon = 0 - the whole point of a deploy-and-leave
// capture, silently absent. Two readers with two different rules, so two functions.
//
// THE RULE FOR ANY NEW CALLER: this is the only fix a board can offer while its owner is away, so
// it may be written into the AES-CTR encrypted ring and nothing else. Do not notify it, do not
// send it over the mesh, do not put it in the status document. If a second caller ever appears,
// re-derive the leak argument in ServerCb::onDisconnect from scratch.
//
// HOW THE ONE CALLER OBEYS THAT, and why a guard on the notify would not have been enough. The
// stamp in handleDetection does NOT set d.lat/d.lon from this: it fills a DetLogGpsStamp that
// rides beside the record on the sink queue, and only detLogAppend reads it. Setting it on the
// detection would have been a transmissible shape - the SAME AcabDetection is both buffered and
// delivered, a buffer-bearing item can sit in the sink queue while the sink is mid flash-erase,
// and a phone connecting inside that window makes detLogAppend refuse the row (it only accepts
// while the app is away) while the sink still notifies it. The coordinate
// could otherwise have gone to a later phone. The queue's owner-admission epoch now independently
// drops the whole stale delivery at its final sink boundary; keeping the retained fix out of the
// live detection remains structural defense in depth.
//
// WHAT DOES STILL LEAVE THE BOARD: the stored record itself, on replay, once the current session
// supplies the exact accepted generation key. A different-key phone gets keymis and no replay.
// That authorized replay is the buffer's purpose (docs/ble-protocol.md, "Offline detection
// buffer"); the boundary above is about everything that is NOT that replay.
bool acabBleGetLastPhoneGps(double* lat, double* lon, uint32_t maxAgeMs, uint32_t* ageMs) {
    portENTER_CRITICAL(&gGpsMux);
    const bool valid = gLastPhoneGpsValid;
    const uint64_t fixUs = gLastPhoneGpsUs;
    const double la = gLastPhoneLat, lo = gLastPhoneLon;
    portEXIT_CRITICAL(&gGpsMux);
    if (!valid) return false;
    uint32_t age = 0;
    // Unlike uint32 millis subtraction, this stays stale after one or many 49.7-day wraps. The
    // retained owner position therefore cannot re-enter the encrypted ring after its consented
    // age window has passed, even on a continuously powered stationary deployment.
    if (!acabGpsAgeMs((uint64_t)esp_timer_get_time(), fixUs, maxAgeMs, &age)) return false;
    if (lat)   *lat   = la;
    if (lon)   *lon   = lo;
    if (ageMs) *ageMs = age;
    return true;
}
