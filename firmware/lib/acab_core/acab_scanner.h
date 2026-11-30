/*
 * ACAB - Unified scanner.
 *
 * Owns the radios and runs every detector at once:
 *   - NimBLE PASSIVE scan           -> drone (RID) + Flock + Axon, per advert
 *   - 802.11 promiscuous + hopping  -> drone (RID) + Flock, per mgmt frame
 *
 * Both radios only listen. The BLE half goes active ONLY in a capture build that opts
 * in with -DACAB_ACTIVE_SCAN, which the #error below refuses to compile without an
 * explicit -DACAB_CAPTURE_BUILD; a shipped image never transmits a SCAN_REQ.
 *
 * De-dupes by (type, dedup key) and calls the firmware-supplied sink on EVERY sighting of
 * every category except the two per-frame firehoses (nearby device under Desert, netcam),
 * which are dropped inside the dedup window and rate-capped when new (the finder's focused MAC,
 * acabScannerSetFocus, is let through at a capped rate); `isNew` marks only the
 * first sighting and each re-sighting after the dedup window, it does not gate delivery. See
 * desertNotifyAllowed and the `deliver` flag in acab_scanner.cpp. The key is the MAC for
 * everything except a Remote ID drone that broadcasts a UAS ID: drones rotate MACs across
 * both radios, so those are keyed by a hash of the UAS ID instead - see dedup_key.h. The
 * two builds (OUI-Spy, Mesh-Detect) differ only in the sink they register.
 */
// Capture-build guard for the ESP32 side, mirroring the one in nrf-ble-scan/src/main.cpp.
// acab_scanner.cpp includes this and every env but odid-sim compiles it, so the guard covers all.
//
// ACAB_ACTIVE_SCAN makes the scanner send requests to nearby targets instead of passively hearing
// their broadcasts. The encrypted phone control link is separate. ACAB_BENCH_NO_SLEEP skips the
// soft-power park so the board ignores SW1 entirely. Both are bench-only. They previously compiled
// clean into a signed release image: the commented
// -DACAB_ACTIVE_SCAN sits in the shared [env] build_flags block every env inherits, one
// uncommented line away from shipping, and neither release script inspects the image before
// signing it. Refuse to compile instead unless the capture intent is explicit.
#if (defined(ACAB_ACTIVE_SCAN) || defined(ACAB_BENCH_NO_SLEEP)) && !defined(ACAB_CAPTURE_BUILD)
#error "ACAB_ACTIVE_SCAN / ACAB_BENCH_NO_SLEEP are bench-only. Set -DACAB_CAPTURE_BUILD to build one on purpose; NEVER ship it."
#endif

#ifndef ACAB_SCANNER_H
#define ACAB_SCANNER_H

#include "detection.h"
#if __has_include("soc/soc_caps.h")
#include "soc/soc_caps.h"   // SOC_WIFI_SUPPORT_5G gates the 5 GHz API below; host tests have no SoC
#endif

struct AcabScannerConfig {
    bool        enableBLE;          // scan BLE advertisements
    bool        enableWiFi;         // 802.11 promiscuous capture
    const char* bleDeviceName;      // this build's own advertised name; isSiblingName reads it
};

// Sensible defaults: both radios on, bleDeviceName "ACAB". The caller inits NimBLE
// (acabBleBegin) before acabScannerBegin.
AcabScannerConfig acabScannerDefaults();

// Start scanning. `sink` fires from scanner task context for each detection.
void acabScannerBegin(const AcabScannerConfig& cfg, AcabDetectionSink sink);

// Clamp an attacker-sourced byte string to printable ASCII (0x20..0x7E) as it is
// copied into dst: any other byte (control chars, high bytes) becomes '.'. Copies
// min(n, cap-1) bytes then null-terminates. Keeps a crafted advert name / WiFi SSID /
// drone ODID id from injecting control bytes that would make the detection JSON
// invalid (iOS silently drops invalid JSON, suppressing the live alert). Shared so
// every ingest path sanitizes identically. Defined inline HERE, not in acab_scanner.cpp,
// so each host test compiles this definition with its classifier (tools/host-tests/run.sh
// never compiles acab_scanner.cpp). Never give a test its own copy: a non-inline copy
// links without an error and can replace this one in that suite.
inline void acabSanitizeAscii(char* dst, const uint8_t* src, size_t n, size_t cap) {
    if (!dst || cap == 0) return;
    size_t m = n;
    if (m > cap - 1) m = cap - 1;
    size_t j = 0;
    for (; j < m; j++) {
        uint8_t c = src ? src[j] : 0;
        dst[j] = (c >= 0x20 && c <= 0x7E) ? (char)c : '.';
    }
    dst[j] = 0;
}

// Pull the advertised local name (AD type 0x08 short / 0x09 complete) out of a BLE advert into
// name[outSz], sanitized like every ingest string. Empty if there is none. The one parser for the
// scanner's watchlist and capture rows and Desert's nearby rows; inline for the host suites, the
// same reason as acabSanitizeAscii above.
inline void acabBleAdvName(const uint8_t* adv, size_t advLen, char* name, size_t outSz) {
    name[0] = 0;
    if (!adv || !advLen) return;
    for (size_t i = 0; i + 1 < advLen; ) {
        uint8_t l = adv[i];
        if (l == 0 || i + 1 + (size_t)l > advLen) break;
        uint8_t t = adv[i + 1];
        if (t == 0x08 || t == 0x09) {                 // shortened / complete local name
            size_t n = (size_t)l - 1;
            if (n >= outSz) n = outSz - 1;
            acabSanitizeAscii(name, adv + i + 2, n, outSz);   // clamp to printable ASCII on ingest
            return;
        }
        i += (size_t)l + 1;
    }
}

// Run the full BLE classifier chain on a single advert and funnel any match
// into the detection pipeline. The NimBLE scan callback calls this for the
// board's own radio; a dual-radio build also calls it for adverts a companion
// nRF52840 forwards over UART. Counts toward acabScannerBleSeen(). mac is in
// human order (mac[0] = OUI first byte); payload is the raw advert AD bytes.
// addrType: the receiving controller's public/random report. The native NimBLE scan passes the
// real value; the dual-radio UART forward has none and takes the default.
void acabScannerIngestBLE(const uint8_t mac[6], const uint8_t* payload, size_t plen, int rssi,
                          AcabBleAddrType addrType = ACAB_BLE_ADDR_UNKNOWN);

// Finish the two-phase app-disconnect boundary. Call Block below before publishing connection
// teardown, clear all link-owned GPS/replay/key state, then call ReArm: it consumes the reserved
// det_log epoch and atomically publishes that away-session admission token with a fresh capture
// generation before clearing the required non-null service-side owner gate through the supplied
// pointer under the same scanner lock. Thus a sighting during teardown cannot consume the
// generation intended for away capture. False leaves that gate true and the scanner admission
// token at the zero fail-closed sentinel.
bool acabScannerReArmCapture(volatile bool* ownerCaptureBlocked);

// Owner-session boundary shared by authentication and disconnect. Block reserves a fresh det_log
// admission epoch but publishes no live scanner stamp while prior-owner state is in flight. During
// authentication, Admit publishes that epoch only after preparation succeeds and does not re-arm
// dedup capture. During disconnect, ReArm above publishes it only after teardown and does re-arm.
// False means the boundary failed; authentication must reject and disconnect remains fail-closed.
bool acabScannerBlockCaptureForOwnerSession();
bool acabScannerAdmitCaptureForOwnerSession();

// Whitelist: silently drop detections from these MACs (no report/beep/mesh). An entry may
// instead be the dedup key of a row that carries an id (acabIgnoreListDrops in dedup_key.h), which
// drops that drone or body cam under any address.
// App-pushed over config; held in RAM + persisted to NVS across boots (the app also
// re-sends on reconnect).
void acabScannerSetIgnoreList(const uint8_t macs[][6], int count);

// How many MACs are currently on the ignore list (for app reconciliation).
uint32_t acabScannerIgnoreCount();

// Watchlist (app-pushed): the inverse of the ignore list. The user stars a specific
// device by exact MAC; from then on the board alerts every time that MAC is seen (normal
// dedup cadence) even when no built-in signature matches it. Held in RAM + persisted to
// NVS across boots (the app also re-sends on reconnect).
void acabScannerSetWatchList(const uint8_t macs[][6], int count);

// How many MACs are currently on the watchlist (for app reconciliation).
uint32_t acabScannerWatchCount();

// Finder focus ({"focus"} over config, focus_gate.h): mac = the one device whose REPEAT sightings
// pass the firehose gate at a capped rate; nullptr clears it. Setting the same MAC again refreshes
// the timeout. RAM only; the BLE service clears it on disconnect.
void acabScannerSetFocus(const uint8_t mac[6]);
// A focus is set and has not timed out (status "focus").
bool acabScannerFocusActive();

// Total detections emitted this session (for status/heartbeat reporting).
uint32_t acabScannerTotalDetections();

// Diagnostics: raw BLE adverts and 802.11 mgmt frames seen since boot, matched
// or not. Lets a field test tell "radio alive, nothing matched" from "radio
// seeing nothing at all."
uint32_t acabScannerBleSeen();
uint32_t acabScannerWifiSeen();

// Sink-queue drops since boot, split by class. Firehose = ACAB_NEARBY_DEVICE / ACAB_NETCAM items
// refused by the headroom reserve (acabSinkAdmitsFirehose, sink_claim.h) or a full queue; signature
// = every other type that found the queue full. Nothing dropped is lost for good (the buffer claim
// rolls back and the device's `new` edge re-arms for its next sighting), but signature > 0 says the
// sink is saturated and live alerts are arriving late. For the serial [diag] line, not a status key.
uint32_t acabScannerSinkDropsFirehose();
uint32_t acabScannerSinkDropsSignature();

// Co-processor (dual-radio nRF) stats, mirrored up over UART for the two-radio
// "is it working?" diagnostic. hasCoProc stays false on a single-board build.
void     acabScannerSetCoProcStats(uint32_t advSeen, uint32_t forwarded, bool scanning);
bool     acabScannerHasCoProc();
// Timestamp the last byte-line heard from the co-processor. The dual-radio UART path calls
// this on EVERY ingested nRF line (adverts, the 5s "D" heartbeat, version replies)
// so liveness can decay. No-op effect on single-board builds (nothing calls it).
void     acabScannerNoteCoProcRx();
// Co-processor liveness: true only if we have heard a line from the nRF within the timeout.
// false = never seen OR gone silent (nRF radio fault -> the BLE detection half is dark). Drives
// the status "co" flag and the A1 recovery reflash. Always false on a single-board build.
bool     acabScannerCoProcAlive();
uint32_t acabScannerCoProcAdvSeen();
uint32_t acabScannerCoProcForwarded();
bool     acabScannerCoProcScanning();
// Send a command line to the co-processor (e.g. "V", "DFU") via the registered cmd sink.
// No-op if no co-processor link is set.
void     acabScannerSendCoProcCmd(const char* cmd);
// Re-push the co-processor state that lives only in its RAM: the BLE scan on/off line and the
// ignore-list mirror. The nRF drops both on ANY reset (power blip, WDT, and most visibly a BLE
// DFU), so the dual-radio UART parser calls this every time the nRF announces its version
// ("V<n>") on boot. Safe to call repeatedly; no-op when no cmd sink is registered, so a
// single-radio build pays one null test.
void     acabScannerResyncCoProc();

// Turn each detection radio on/off at runtime (app-controllable). Disabling BLE
// only stops the *scan* - a GATT link to the app stays up. Both start enabled in
// acabScannerBegin().
void acabScannerSetBLE(bool on);
void acabScannerSetWiFi(bool on);
bool acabScannerBLEEnabled();
bool acabScannerWiFiEnabled();
// True only after the sink and every configured radio task were created successfully. Used by
// OTA trial confirmation so stable uptime cannot bless an image with a missing scanner pipeline.
bool acabScannerHealthy();

// WiFi eco mode (battery SKU): seconds of promiscuous-RX sleep inserted AFTER each full channel
// sweep. 0 = continuous (off). The app offers 0/3/7/15; the setter snaps to that ladder. Persisted
// to NVS. Trades battery for WiFi-only coverage (Flock APs, network cameras) during the gaps; BLE
// is never throttled. No effect while the WiFi radio toggle is off.
void acabScannerSetWifiEco(int sec);
int  acabScannerWifiEco();

#if SOC_WIFI_SUPPORT_5G
// 5 GHz hop pass (env:beacon-c5; compiled out without a 5 GHz radio, so no S3 caller exists): true
// (default) adds WIFI_HOP_SEQ_5G at the cost documented there. Off applies at the next channel.
// Persisted beside eco.
void acabScannerSetWifi5(bool on);
bool acabScannerWifi5();
#endif

// Recompute + reinstall the 802.11 promiscuous frame filter. Production is MGMT-only, but
// the network-camera opt-in (netcamIsEnabled) widens it to also deliver DATA frames so their
// source-MAC can be OUI-matched; turning that toggle off narrows it back so no data-frame
// firehose is delivered at all (zero cost). netcamSetEnabled() calls this on every flip.
// No-op until WiFi is up / when WiFi is disabled in the config.
void acabScannerRefreshWifiFilter();

// Optional out-of-band command sink for a co-processor. A dual-radio build sets
// this so radio commands are mirrored to a companion nRF52840 over UART: it is
// called with a short ASCII line when the BLE radio is toggled ("S1" / "S0") or
// the ignore list changes ("IC" to clear, then "IA <mac12hex>" per entry).
// Default null = no-op, so single-board builds are unaffected.
typedef void (*AcabCmdSink)(const char* line);
void acabScannerSetCmdSink(AcabCmdSink sink);


#ifdef ACAB_CAPTURE_BUILD
// Diagnostic-queue accounting (capture builds). dropped>0 means the promiscuous callback
// produced diag records faster than the serial task drained them, so the log is INCOMPLETE and
// an absent signal proves nothing. Reported on the [diag] line.
uint32_t acabScannerWifiDiagSent();
uint32_t acabScannerWifiDiagDropped();
// Official vendor BLE identifiers (Bluetooth SIG assigned numbers), counted per advert. The
// groups are tallied separately because they sit on different tracks: Axon/TASER is the first
// field-validation target, Motorola Solutions rides along in capture only, and PCAM (company ID
// 0x087F) was added to learn whose a recurring device family was. That is answered: it resolves
// to Phillips Connect Technologies, a trailer-telematics vendor, and whether the family belongs
// in the list at all is an open product question; the 0x087F row in vendor_capture.h carries the
// evidence. A ZERO in any of them is a result in its own right, which is why they are never
// summed into one number.
uint32_t acabScannerVendorAxon();
uint32_t acabScannerVendorMoto();
uint32_t acabScannerVendorPcam();
// Added 2026-11-30, registry-sourced and not yet heard on the air (the VendorGroup comment in
// vendor_capture.h says what each bundles): tracker makers' own numbers, wearable recorders and
// camera glasses, cloud-camera vendors. Each counts several registrants; the row tag on the
// [vendor] line is what tells them apart.
uint32_t acabScannerVendorTrk();
uint32_t acabScannerVendorWear();
uint32_t acabScannerVendorCam();
// vendor_macs counts table ROWS in use, summed over every group's table, not distinct MACs. Routing
// is per advert and no lookup spans the tables (GROUP ROUTING in vendor_capture.h). Adverts from
// one MAC that share a lowest group reach one table and, once the MAC holds a row there, share
// that row. A MAC whose adverts have different lowest groups can hold a row in each table they
// reach, and is then counted once for every row it holds.
// While vendor_full is 0 no table has refused a MAC, so every MAC the vendor scan confirmed holds
// at least one row and the total is never below the distinct-MAC count. Once vendor_full > 0 at
// least one table has refused one, so the total is only a floor on the rows the capture needed
// and bounds the distinct-MAC count in neither direction. No counter records how many MACs got no
// row at all: vendor_full, below, counts refused adverts, not MACs. This comment owns the rule.
// These places restate it and a correction here has to reach all of them, deliberately with no
// count in front of the list so that adding a site cannot make this sentence false: the PER-MAC
// RESERVATION and GROUP ROUTING blocks in vendor_capture.h, the VendorTable comment in
// acab_scanner.cpp, reservation() in test_vendor_capture.cpp, and docs/signatures.md. The 2.0.8
// notes in acab_version.h are deliberately NOT on that list, and the reason is WHAT THEY SAY, not
// that they are old: they restate the per-advert ROUTING, which the GROUP ROUTING block in
// vendor_capture.h owns, and never state the rows-versus-distinct-MACs floor rule this comment
// owns, so a correction here has nothing to reach there. A release-note paragraph is pinned to
// its cut only once that version is tagged, so a ROUTING correction landing while its own cut is
// still open (2.0.8 was, when this was written) belongs in that paragraph as well.
uint32_t acabScannerVendorMacs();
// vendor_full is the SUM of the per-table overflow counts across every group, so a non-zero
// value says capture is incomplete but NOT which table lost rows. The only per-table signal is the
// throttled serial line "[vendor] TABLE FULL (<table>, N slots) dropped=N refused=<mac>" that the
// ingest path prints; read that to learn which group overflowed and to recover one address it
// turned away. A table's FIRST refusal always prints (acabVendorShouldLogFull passes full == 1
// through the throttle), so an early overflow can no longer leave vendor_full above 0 with no
// notice anywhere in the log. dropped=N counts refused ADVERTS, not devices: one unslotted device
// heard N times accounts for all of it. It also LAGS - the count keeps rising while the throttle
// is shut - so vendor_full here is the authoritative total and the notice is the per-table signal
// plus a sample, never a complete list of what was lost.
uint32_t acabScannerVendorFull();
// Exact-width ALPR vendor-prefix annotations. These counters describe capture instrumentation,
// not detections: no candidate enters handleDetection or reaches an app. alpr_full > 0 means the
// WiFi per-MAC table overflowed and alpr_macs is a floor.
uint32_t acabScannerAlprCandidateBleSeen();
uint32_t acabScannerAlprCandidateWifiSeen();
uint32_t acabScannerAlprCandidateMacs();
uint32_t acabScannerAlprCandidateTableFull();

// Ground-truth marker window. {"mark":"<label>"} over config calls this: it CLOSES the open window
// and prints its per-device summary, then opens a new one under the new label.
//
// Bracketing a visit therefore takes THREE commands, not two, because a mark only ever prints the
// window it is closing:
//     {"mark":"axon-near"}   opens `axon-near`                (prints nothing yet)
//     {"mark":"left"}        prints `axon-near`, opens `left`
//     {"mark":"end"}         prints `left`
// Comparing the two summaries is what answers "did the signal disappear when I walked away",
// i.e. device-on-person versus device-on-building.
//
// SCOPE: the summary is BLE ONLY - it is fed from the BLE ingest funnel, so WiFi frames and Remote
// ID never reach it. Those must be read from the RAW capture, which is where a drone or Falcon
// conclusion has to come from. An empty summary means no BLE advert qualified, NOT that nothing
// was there.
//
// BOUNDARIES ARE READ FROM at_ms ON THE [mark] SWITCH LINE, not from where that line sits in the
// serial stream. Diagnostics are printed by several tasks without a shared queue, so a line can
// interleave; at_ms is sampled inside the same lock that closes the window, so it is exact.
//
// Capture builds only; produces no detection and never reaches the apps.
void acabScannerMark(const char* label);
#endif

#endif // ACAB_SCANNER_H
