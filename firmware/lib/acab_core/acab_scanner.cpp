/*
 * ACAB - Unified scanner implementation.
 *
 * Concurrency (same WiFi-promiscuous + NimBLE combo sky-spy proved out on the
 * XIAO ESP32-S3). Three ingest contexts, none of which may block:
 *   - wifiRxCallback runs on the Wi-Fi driver task (esp_wifi_set_promiscuous_rx_cb).
 *   - AcabAdvCallbacks::onResult runs on the NimBLE host task: NimBLEScan::handleGapEvent
 *     (NimBLEScan.cpp, BLE_GAP_EVENT_DISC) calls it directly, so it shares the task that serves
 *     GATT config writes. bleScanTask only restarts the scan windows. Single-radio builds only.
 *   - The dual-radio board's nRF forward line is parsed on the loop task (uartIngestPoll in
 *     beacon-board/main.cpp) and enters at acabScannerIngestBLE.
 *   All three funnel through handleDetection(), which grabs a short critical section just to
 *   touch the dedup table, then hands off to sinkTask with a zero-wait xQueueSend. The heavy work
 *   (flash append, BLE notify, serial, mesh UART) runs only on sinkTask.
 */
#include "acab_scanner.h"
#include "flock_detect.h"
#include "axon_detect.h"
#include "drone_detect.h"
#include "tracker_detect.h"
#include "glasses_detect.h"
#include "police_detect.h"
#include "netcam_detect.h"
#include "desert_detect.h"
#include "det_log.h"
#include "ble_adv16.h"   // structural 16-bit UUID / company-ID decoding
#include "mark_table.h"  // marker-window accounting (pure, host-tested)
#include "sink_claim.h"   // acabClaimRollbackAllowed: the ABA-safe rollback decision
#include "dedup_key.h"    // acabDedupKey: ONE derivation, shared with the host tests
#include "dedup_evict.h"  // acabDedupEvictRank: eviction tenure tiers (pure, host-tested)
#include "focus_gate.h"   // finder focus: one device's repeats past the firehose gate (pure, host-tested)
#include "acab_ble_service.h"
#ifdef ACAB_CAPTURE_BUILD
#include "alpr_candidates.h"  // exact-width registered-prefix watchlist; never a classifier
#include "vendor_capture.h"   // SIG vendor identifier table + routing (pure, host-tested)
#endif
// Same guard as the shared advName buffer in acabScannerIngestBLE: the capture build's body-cam
// name candidates AND the ACAB_DIAG Pigvision marker both match against it, and ACAB_DIAG can be
// set on its own (nothing forces it to imply a capture build).
#if defined(ACAB_CAPTURE_BUILD) || defined(ACAB_DIAG)
#include "ascii_match.h"      // shared acabAsciiCiContains (capture/diag name annotations)
#endif

#include <Arduino.h>
#include <WiFi.h>
#include "soc/soc_caps.h"      // SOC_WIFI_SUPPORT_5G gates the dual-band hop
#include <esp_wifi.h>
#include <esp_timer.h>   // the finder focus deadline (focus_gate.h) is on the 64-bit clock
#include <NimBLEDevice.h>
#if __has_include(<NimBLECppVersion.h>)
#include <NimBLECppVersion.h>   // NimBLE 2.x only (env:beacon-c5); defines NIMBLE_CPP_VERSION_MAJOR
#endif
#if defined(NIMBLE_CPP_VERSION_MAJOR) && NIMBLE_CPP_VERSION_MAJOR >= 2
#define ACAB_NIMBLE2 1
#else
#define ACAB_NIMBLE2 0
#endif
#include <Preferences.h>
#include <freertos/queue.h>
#include <freertos/semphr.h>
#include <esp_task_wdt.h>   // sinkTask subscribes itself; the mains size the timeout (30 s)
#include <atomic>
#include <stdlib.h>   // qsort for the sorted ignore/watch lists

// ---------------------------------------------------------------------------
// State
// ---------------------------------------------------------------------------
static AcabScannerConfig  gCfg;
static AcabDetectionSink  gSink = nullptr;
static AcabCmdSink        gCmdSink = nullptr;   // dual-radio: mirror radio cmds to the co-processor
static NimBLEScan*        gScan = nullptr;
static QueueHandle_t      gSinkQ = nullptr;   // detections handed off to sinkTask
static volatile bool      gScannerReady = false;

static portMUX_TYPE       gDedupMux = portMUX_INITIALIZER_UNLOCKED;
static std::atomic<uint32_t> gTotal{0};      // both radios write it, so atomic
static std::atomic<uint32_t> gBleSeen{0};    // raw BLE adverts seen (diagnostic)
static std::atomic<uint32_t> gWifiSeen{0};   // raw 802.11 mgmt frames seen (diagnostic)
// Sink-queue drops since boot, split so a saturated sink can be told from a quiet feed on the serial
// [diag] line. Firehose = ACAB_NEARBY_DEVICE / ACAB_NETCAM items refused by the headroom reserve
// (acabSinkAdmitsFirehose) or a full queue; signature = every other type that found the queue full.
// Nothing dropped here is lost for good: the buffer claim rolls back and the `new` edge re-arms.
static std::atomic<uint32_t> gSinkDropFirehose{0};
static std::atomic<uint32_t> gSinkDropSignature{0};
#define ACAB_SINK_Q_LEN 32   // sink queue depth; SinkItem below carries its heap budget
static volatile bool      gBleEnabled = true;   // app-toggleable BLE scan
static volatile bool      gWifiEnabled = true;  // app-toggleable WiFi scan
// Serializes promiscuous-mode transitions between the app toggle and wifiHopTask's eco sleep.
// The driver call cannot run under a spinlock, so use a task mutex and always re-check the desired
// state while holding it before an eco wake re-enables RX.
static SemaphoreHandle_t  gWifiModeMux = nullptr;

static const uint32_t WIFI_HOP_INTERVAL_MS = 300;    // wifiHopTask dwell time per channel
static const uint32_t DEDUP_WINDOW_MS      = 60000;  // re-emit a device as "new" after this gap

// Dedup table -------------------------------------------------------------
// One entry per device we've recently seen, so we don't re-report it every advert.
struct DedupEntry {
    bool          used;
    AcabDeviceType type;
    uint8_t       mac[6];
    uint32_t      firstSeen;
    uint32_t      lastSeen;
    uint16_t      count;
    uint32_t      loggedGen;   // capture generation this entry last buffered in (0 = never)
    uint32_t      logClaim;    // token of the claim that set loggedGen (see sink_claim.h)
    bool          alerted;     // tracker capture debounce: has the post-debounce `new` edge fired
    bool          pendingNew;  // a sighting carrying isNew failed to enqueue: the next one re-fires the edge
    int16_t       hnext;       // next entry index in this slot's hash bucket chain (-1 = end)
};
// NOT sized to hold every device Desert mode sees, and it cannot be: entries are only ever
// dropped by eviction (there is no time-based expiry), and phones rotate their randomized MAC
// every ~15 min, so the key population is unbounded over a deploy and no fixed table survives
// it. The table is a recent-sighting cache that thrashes by design in a dense area; what makes
// that safe is the eviction priority in dedupFind() plus the type gate on buffering, NOT the
// size. Raising this only moves the thrash point.
#define ACAB_DEDUP_MAX     256
#define ACAB_DEDUP_BUCKETS 256   // power of two; MAC-keyed hash index for O(1)-avg lookup
static DedupEntry gDedup[ACAB_DEDUP_MAX];
static int16_t    gDedupBucket[ACAB_DEDUP_BUCKETS];   // per-bucket head index into gDedup (-1 = empty)

// FNV-1a over (type, 6-byte mac). Computed OFF the lock (touches no shared state) so the
// interrupt-disabled critical section only does the short chain walk + slot mutation, not
// the old O(256) linear memcmp scan.
static inline uint32_t dedupHash(AcabDeviceType type, const uint8_t mac[6]) {
    uint32_t h = 2166136261u;
    h ^= (uint8_t)type; h *= 16777619u;
    for (int i = 0; i < 6; i++) { h ^= mac[i]; h *= 16777619u; }
    return h;
}

// CAPTURE DEBOUNCE ONLY. This does NOT decide whether a tracker is following you, and the board
// cannot decide that: judging "following" needs your LOCATION OVER TIME and this board has no GPS
// and no wall clock. That call is made in the app, which has both. See docs/ble-protocol.md.
//
// The name is historical and the buzzer is not what it buys: ACAB_TRACKER's case in alerts.cpp is
// an empty pattern and alertsSignal excludes the type from the reveal sting, so a tracker makes no
// sound whatever this constant does. What this does hold, for the first minute of a tracker's life,
// is the wire `new` flag and the offline-buffer write, so a tag you drift past in a parking lot
// does not spend the board's capture, while the detection is still DELIVERED to the app
// immediately. Delivery and capture are deliberately decoupled (see the gate below) , the app needs
// the early sightings to build its location trail, so suppressing delivery would blind the very
// thing that makes the judgement. The old code returned early here and the phone never saw those
// sightings.
//
// 60s, not the old 5s: five seconds holds back nothing real. It is also not an attempt at a
// follow-me threshold, since Apple's own equivalent runs 8 hours by day and ~30 minutes at night
// against signals we do not have. 60s is simply longer than a traffic light next to a parked car.
// Trackers ONLY: other surveillance gear alerts on first sight, since a Flock/drone/body-cam you
// pass is worth knowing about immediately.
static const uint32_t TRACKER_ALERT_DEBOUNCE_MS = 60000;
// Offline-capture generation: bumped on each BLE disconnect so the first sighting of
// every device AFTER the app leaves buffers once more, not just once per boot.
static volatile uint32_t gCaptureGen = 1;
// Owner/link admission is distinct from capture cadence: authentication publishes a new epoch here
// without re-arming dedup capture, and only disconnect does both. Both publish det_log-owned
// owner-admission epochs under the same dedup lock used to stamp SinkItem claims.
static uint32_t gAdmissionEpoch = 1;
// Reserved by the det_log boundary while authentication or disconnect clears prior-owner state.
// Scanner claims are stamped 0 during that window; only the explicit auth admit or disconnect
// re-arm step publishes this nonzero token.
static uint32_t gPendingAdmissionEpoch = 0;
// Monotonic token stamped on every offline-buffer claim. Only ever read/incremented while holding
// gDedupMux, so a plain uint32_t is correct and an atomic would be misleading about the locking.
// Wraparound is a non-issue: it would take ~4.3 billion buffered claims in one power cycle, and a
// collision would additionally have to land on the same evicted-and-reinserted slot in the same
// generation. See sink_claim.h for what the token defends against.
static uint32_t gLogClaimCounter = 0;

// Whitelist (app-pushed): MACs we drop silently - no report, beep, or mesh.
// An entry is 6 bytes: a MAC, or the dedup key of a row that carries an id (see
// acabIgnoreListDrops in dedup_key.h, the one reader of that second meaning).
#define ACAB_IGNORE_MAX 256
static uint8_t      gIgnore[ACAB_IGNORE_MAX][6];
static volatile int gIgnoreCount = 0;
static portMUX_TYPE gIgnoreMux = portMUX_INITIALIZER_UNLOCKED;

// Ignore/watch MACs are kept sorted (memcmp order over the 6 bytes) so the radio path can
// binary-search them - O(log n) comparisons inside the spinlock instead of a linear O(256)
// memcmp scan with interrupts disabled on every advert. Writers (the config path) sort a
// scratch copy off the lock and publish it under the mux, so the sorted invariant holds for
// every locked read.
static int macCmp(const void* a, const void* b) { return memcmp(a, b, 6); }
static bool macInSorted(const uint8_t list[][6], int count, const uint8_t mac[6]) {
    int lo = 0, hi = count - 1;
    while (lo <= hi) {
        int mid = (lo + hi) >> 1;
        int c = memcmp(list[mid], mac, 6);
        if (c == 0) return true;
        if (c < 0) lo = mid + 1; else hi = mid - 1;
    }
    return false;
}
// Scratch for building a sorted list off the lock before publishing it under the mux. The
// config-write path (BLE GATT) is single-threaded, so one buffer serves both setters.
static uint8_t gMacSortScratch[ACAB_IGNORE_MAX][6];

static bool isIgnored(const uint8_t mac[6]) {
    bool hit;
    portENTER_CRITICAL(&gIgnoreMux);
    hit = macInSorted(gIgnore, gIgnoreCount, mac);   // sorted -> binary search, short ISR-off window
    portEXIT_CRITICAL(&gIgnoreMux);
    return hit;
}

// Watchlist (app-pushed): the inverse of the ignore list. A starred MAC alerts every time
// it is seen even with no signature match. Mirrors the ignore storage exactly.
#define ACAB_WATCH_MAX 256
static uint8_t      gWatch[ACAB_WATCH_MAX][6];
static volatile int gWatchCount = 0;
static portMUX_TYPE gWatchMux = portMUX_INITIALIZER_UNLOCKED;

static bool isWatched(const uint8_t mac[6]) {
    if (!gWatchCount) return false;   // the common case: skip the interrupts-off window entirely
    bool hit;
    portENTER_CRITICAL(&gWatchMux);
    hit = macInSorted(gWatch, gWatchCount, mac);   // sorted -> binary search, short ISR-off window
    portEXIT_CRITICAL(&gWatchMux);
    return hit;
}

// Persist the whitelist to NVS so it survives reboots - the app doesn't have to
// re-push it, and a board keeps ignoring known-friendly tags on its own.
static void saveIgnoreList() {
    Preferences p;
    p.begin("acab-ignore", false);
    p.putInt("n", gIgnoreCount);
    if (gIgnoreCount > 0) p.putBytes("macs", gIgnore, (size_t)gIgnoreCount * 6);
    // An emptied list must not leave its last MACs readable in NVS: the count alone used to go
    // to 0 and the blob stayed. isKey first, because remove() logs an error for a missing key.
    else if (p.isKey("macs")) p.remove("macs");
    p.end();
}

static void loadIgnoreList() {
    // Hold the published count at 0 for the whole load. This runs on the setup task while the GATT
    // server may already be advertising, and every reader (isIgnored, publishIgnoreMirror's merge)
    // walks the array unlocked against the count. A count published before the bytes are in place
    // and sorted lets a reader binary-search garbage.
    gIgnoreCount = 0;
    Preferences p;
    p.begin("acab-ignore", true);
    int n = p.getInt("n", 0);
    if (n < 0) n = 0;
    if (n > ACAB_IGNORE_MAX) n = ACAB_IGNORE_MAX;
    if (n > 0) p.getBytes("macs", gIgnore, (size_t)n * 6);
    p.end();
    // Sort BEFORE the count goes live: isIgnored binary-searches on the other core without
    // taking a lock here, so publishing n first let a boot-time reader bisect a partly-sorted
    // array and answer wrongly for a MAC that is on the list. The comment above promises the
    // count is held at 0 for the whole load; the load includes the sort.
    qsort(gIgnore, n, 6, macCmp);   // keep sorted for binary-search isIgnored (old blobs may be unsorted)
    gIgnoreCount = n;
}

// Persist the watchlist to NVS so starred devices survive reboots (own namespace).
static void saveWatchList() {
    Preferences p;
    p.begin("acab-watch", false);
    p.putInt("n", gWatchCount);
    if (gWatchCount > 0) p.putBytes("macs", gWatch, (size_t)gWatchCount * 6);
    else if (p.isKey("macs")) p.remove("macs");   // see saveIgnoreList
    p.end();
}

static void loadWatchList() {
    gWatchCount = 0;   // see loadIgnoreList
    Preferences p;
    p.begin("acab-watch", true);
    int n = p.getInt("n", 0);
    if (n < 0) n = 0;
    if (n > ACAB_WATCH_MAX) n = ACAB_WATCH_MAX;
    if (n > 0) p.getBytes("macs", gWatch, (size_t)n * 6);
    p.end();
    // Same order rule as loadIgnoreList above: sort first, then publish the count.
    qsort(gWatch, n, 6, macCmp);   // keep sorted for binary-search isWatched (old blobs may be unsorted)
    gWatchCount = n;
}

// The entry for (type, mac), creating/evicting as needed. Caller holds gDedupMux and passes
// the precomputed bucket (dedupHash & mask). The common case (device already tracked) is an
// O(1)-average bucket-chain walk instead of the old O(256) linear memcmp scan, so far less
// runs with interrupts disabled; only a genuinely new device pays the O(256) free/oldest
// search (and only that path mutates the hash chains).
// LOOKUP ONLY: walks the bucket chain and returns nullptr on a miss. dedupFind (below) CREATES
// OR EVICTS on a miss, which is right for ingest and catastrophic for failure recovery - a
// rollback path that mutated the table merely by looking could evict a live entry to re-create one
// the table had already decided to forget. Keep these two separate.
// ---- the real dedup table, behind the injected interface acabSinkClaimRollback takes ----------
// The rollback lives in sink_claim.h and can only see an AcabSinkClaim, so it is structurally
// unable to look an entry up by d.mac. These three functions are the only bridge to the table.
static DedupEntry* gRollbackHit = nullptr;   // set by claimTableLookup, consumed by claimTableRestore

static DedupEntry* dedupLookup(AcabDeviceType type, const uint8_t mac[6], uint32_t bucket) {
    for (int16_t i = gDedupBucket[bucket]; i >= 0; i = gDedup[i].hnext) {
        DedupEntry* e = &gDedup[i];
        if (e->type == type && memcmp(e->mac, mac, 6) == 0) return e;
    }
    return nullptr;
}

// (definitions for the claim-table bridge declared above)
static bool claimTableLookup(void*, uint8_t type, const uint8_t key[6], uint32_t bucket,
                             uint32_t* outLoggedGen, uint32_t* outLogClaim) {
    gRollbackHit = dedupLookup((AcabDeviceType)type, key, bucket);
    if (!gRollbackHit) return false;
    *outLoggedGen = gRollbackHit->loggedGen;
    *outLogClaim  = gRollbackHit->logClaim;
    return true;
}
static void claimTableRestore(void*, uint32_t loggedGen) {
    if (gRollbackHit) gRollbackHit->loggedGen = loggedGen;
}
static uint32_t claimTableGenNow(void*) { return gCaptureGen; }

static bool rollbackBufferClaim(const AcabSinkClaim& claim) {
    static const AcabClaimTable kTable{ claimTableLookup, claimTableRestore,
                                        claimTableGenNow, nullptr };
    portENTER_CRITICAL(&gDedupMux);
    const bool restored = acabSinkClaimRollback(claim, kTable);
    portEXIT_CRITICAL(&gDedupMux);
    return restored;
}

// A sighting that carried isNew failed to reach the sink. Re-arm the edge on the entry it came
// from, so the device's NEXT sighting goes out as new instead of reading as a repeat for
// DEDUP_WINDOW_MS: that was a lost first-sighting alert (buzzer, wire `new`) for a camera, drone or
// body cam heard once. dedupLookup, never dedupFind: recovery must not create or evict. One bit is
// the smaller of the two race-safe options (rolling lastSeen/count/firstSeen back would need its own
// token, like logClaim). If the slot was evicted meanwhile the lookup misses and nothing is needed:
// a re-created entry starts at count 0 and reads as new anyway. If the same device was evicted and
// re-admitted inside the window, the bit lands on its new entry and the worst case is one duplicate
// `new` edge, which is the right failure direction. The next sighting consumes it under this lock.
static void rearmNewEdge(AcabDeviceType type, const uint8_t key[6], uint32_t bucket) {
    portENTER_CRITICAL(&gDedupMux);
    if (DedupEntry* e = dedupLookup(type, key, bucket)) e->pendingNew = true;
    portEXIT_CRITICAL(&gDedupMux);
}

static DedupEntry* dedupFind(AcabDeviceType type, const uint8_t mac[6], uint32_t bucket,
                             uint32_t now) {
    // fast path: already tracked -> walk just this bucket's chain
    for (int16_t i = gDedupBucket[bucket]; i >= 0; i = gDedup[i].hnext) {
        DedupEntry* e = &gDedup[i];
        if (e->type == type && memcmp(e->mac, mac, 6) == 0) return e;
    }
    // not tracked yet: take a free slot, else evict by TENURE TIER, oldest within the tier. The
    // tiers are acabDedupEvictRank (dedup_evict.h): ACAB_NEARBY_DEVICE first, then ACAB_TRACKER,
    // then everything else. Desert keys every phone in range and each MAC rotation mints a fresh
    // key, so an unfiltered LRU would spend the whole table on one-shot phone entries and keep
    // re-admitting (and so re-arming) the cameras/trackers this exists to track. Trackers sit in
    // the middle tier because their keys rotate too (Tile, SmartTag, separated Find My) and a
    // crowd can hold more than ACAB_DEDUP_MAX of them: ranked beside cameras, that crowd evicted a
    // real camera between its own sightings (re-alerting it and re-buffering it with loggedGen
    // reset) and re-admitted every tracker before its TRACKER_ALERT_DEBOUNCE_MS dwell completed,
    // so the `alerted` edge never fired. A non-tracker signature entry is never evicted while a
    // tracker entry exists, and a tracker never while a nearby-device entry does.
    //
    // "Oldest" is measured as ELAPSED AGE (now - lastSeen), never by comparing the raw stamps.
    // millis() wraps every ~49.7 days and this table has NO time-based expiry - entries leave
    // only by eviction - so a raw `<` inverts across the wrap: an entry stamped just before it
    // (~0xFFFFFFxx) reads as the newest forever and is never chosen, while every freshly stamped
    // entry looks oldest and is evicted the moment the next new key arrives. On a deploy-and-
    // leave unit that collapses the table to the handful of post-wrap slots, and a real camera or
    // tracker then gets re-admitted instead of refreshed - which zeroes count (so it re-alerts the
    // buzzer, defeating the tracker dwell gate) and zeroes loggedGen (so the offline flash ring
    // refills with duplicates of one device and wraps away the evidence). The unsigned subtraction
    // below is wrap-correct, matching the `now - e->lastSeen > DEDUP_WINDOW_MS` test in
    // handleDetection that already gets this right.
    int freeIdx = -1, victim = -1;
    uint8_t  victimRank = 0;
    uint32_t victimAge  = 0;
    for (int i = 0; i < ACAB_DEDUP_MAX; i++) {
        DedupEntry* e = &gDedup[i];
        if (!e->used) { freeIdx = i; break; }
        const uint8_t  rank = acabDedupEvictRank(e->type);
        const uint32_t age  = now - e->lastSeen;
        if (victim < 0 || rank < victimRank || (rank == victimRank && age > victimAge)) {
            victim = i; victimRank = rank; victimAge = age;
        }
    }
    int idx = (freeIdx >= 0) ? freeIdx : victim;
    DedupEntry* slot = &gDedup[idx];
    if (slot->used) {                                   // evicting: unlink from its old bucket chain
        uint32_t ob = dedupHash(slot->type, slot->mac) & (ACAB_DEDUP_BUCKETS - 1);
        int16_t* pp = &gDedupBucket[ob];
        while (*pp >= 0 && *pp != idx) pp = &gDedup[*pp].hnext;
        if (*pp == idx) *pp = slot->hnext;
    }
    slot->used = true;
    slot->type = type;
    memcpy(slot->mac, mac, 6);
    slot->firstSeen = 0;
    slot->lastSeen = 0;
    slot->count = 0;
    slot->loggedGen = 0;   // a reused slot re-arms capture for the new device
    slot->alerted = false; // and re-arms the tracker dwell gate
    slot->pendingNew = false;   // count 0 already reads as new; a stale re-arm must not carry over
    slot->hnext = gDedupBucket[bucket];                 // link at the head of its bucket
    gDedupBucket[bucket] = (int16_t)idx;
    return slot;
}

// The sink runs on its own task so heavy work (serial, BLE notify, mesh UART) never runs
// on the Wi-Fi driver task, the NimBLE host task or the loop task's UART ingest (file header) -
// the radios just enqueue and move on. The offline-buffer flash write rides the same task (PERF-2): its 4KB sector erase
// every 64 records used to run INLINE on the radio path and stall scanning, so it moved
// here. `buffer` = append this record to det_log; `deliver` = call the firmware sink. The two
// are separate flags because they gate on different things. This comment used to claim they
// could not both be interesting at once ("a deliver=false item is now always buffer=false too"),
// and that claim is FALSE, so do not restore it: ACAB_NETCAM is a firehose type whose buffering is
// deliberately not gated on deliver. Treat the two flags as genuinely independent - which is what
// the code has always actually done, both here and in sinkTask.
//
// `bufGps` rides BESIDE `d`, never inside it. It is the retained phone fix, the only position a
// board can offer once its owner has walked away, and the notify path must not be able to reach
// it: `d` is the very object gSink hands to acabBleNotifyDetection, and `buffer` and `deliver` are
// resolved on opposite sides of a possible connect. See the stamp in handleDetection and
// DetLogGpsStamp in det_log.h for the failure this shape rules out.
//
// THE COST OF CARRYING IT, since this struct is what sets the queue's heap budget: SinkItem is
// 272 B (224 of AcabDetection, 3 flag bytes, a 12-byte DetLogGpsStamp, the 32-byte ABA-safe claim,
// and padding), so xQueueCreate below takes 32 * 272 = 8,704 B of heap. The claim must travel to
// the sink: a successful queue send is not evidence that the later flash append was accepted.
// The stamp holds StoredDet's own e7/whole-second units rather than the live doubles precisely to
// keep that number down: two doubles plus the age would be 20 B rather than 12, so after padding
// that is a further 16 B per queue item (512 B of heap) for no precision at all, since det_log
// truncates to e7 on the way in regardless.
struct SinkItem {
    AcabDetection d;
    bool isNew;
    bool deliver;
    bool buffer;
    DetLogGpsStamp bufGps;
    AcabSinkClaim claim;
};
// Self-checking, in the same spirit as the sizeof(AcabDetection) assert in detection.h: the two
// figures in the paragraph above are the queue's heap budget, and a silently grown SinkItem is
// exactly how a budget comment goes stale.
static_assert(sizeof(SinkItem) == 272,
              "SinkItem size changed; re-measure the ACAB_SINK_Q_LEN heap budget above "
              "(and the derived figure in detection.h) before bumping this.");

struct SinkDeliveryContext {
    AcabDetectionSink sink;
    const AcabDetection* detection;
    bool isNew;
};

static void deliverSinkItem(void* raw) {
    SinkDeliveryContext* context = static_cast<SinkDeliveryContext*>(raw);
    context->sink(*context->detection, context->isNew);
}

// TASK WATCHDOG. Every detection, BLE notify and det_log append runs here, so a wedged sink is "it
// stopped detecting" while loop() keeps petting the TWDT and status reads healthy. This task
// subscribes itself. The add is retried until it succeeds because both mains size the TWDT (30 s,
// panic) only AFTER acabScannerBegin returns: esp_task_wdt_add fails with ESP_ERR_INVALID_STATE
// until the TWDT exists (the S3 framework sdkconfig initialises it at startup, CONFIG_ESP_TASK_WDT
// with a 5 s timeout; the retry is for a build that does not). The mains then retime it in place:
// IDF 4 esp_task_wdt_init on an initialised TWDT "will update the timeout period and panic
// configurations instead", IDF 5 esp_task_wdt_reconfigure "reconfigures the running TWDT" (both
// esp_task_wdt.h), so a subscription made before the retime stays. The receive is bounded so an
// idle sink still pets every ACAB_SINK_WDT_PET_MS.
// MARGIN against the 30 s the mains set: the longest legitimate block found on this path is a USB
// CDC print with no host reading, ~2 s per print on Arduino 3 before main.cpp's setTxTimeoutMs(0),
// and on Arduino 2 the tx_lock take plus up to tx_timeout_ms of 1 ms retries, about 200 ms per
// write (tx_timeout_ms = 100, HWCDC::write). The flash waits are shorter: detLogAppendClaimed waits
// on det_log's gIoMutex for at most one WIPE_BLOCK erase (64 KB, ~100-250 ms, one per
// detLogEraseTick pass on the loop task) or prepareSlotLocked's own 4 KB sector erase. 30 s is more
// than 10x the worst of those.
#define ACAB_SINK_WDT_PET_MS 1000
static void sinkTask(void*) {
    SinkItem it;
    bool onWdt = false;
    for (;;) {
        if (!onWdt) onWdt = esp_task_wdt_add(NULL) == ESP_OK;
        else        esp_task_wdt_reset();
        if (xQueueReceive(gSinkQ, &it, pdMS_TO_TICKS(ACAB_SINK_WDT_PET_MS)) != pdTRUE) continue;
        // flash write happens HERE, off both radio tasks. det_log no-ops when the app is
        // connected / buffering is disabled / no key - same guards as before, just now
        // evaluated on the sink task a beat later than at ingest.
#ifdef ACAB_BENCH_SINK_STALL
        // BENCH ONLY (capture builds; see the #error guard family in main.cpp). Makes the sink
        // slow enough that the queue actually saturates on demand, so the rollback path can be
        // exercised deliberately instead of waiting for a flash erase to collide with traffic.
        // Never ship: this would drop most of a real capture on the floor.
        vTaskDelay(pdMS_TO_TICKS(50));
#endif
        // bufGps is handed to the RING and is never merged into it.d, so the retained phone fix
        // it may carry cannot reach the sink below - which is where a notify is built. That is the
        // whole reason it travels as a separate argument; see the stamp in handleDetection.
        if (it.buffer) {
            const DetLogAppendResult result =
                detLogAppendClaimed(it.d, &it.bufGps, it.claim.admissionEpoch);
            if (detLogAppendReleasesClaim(result)) {
                // Queue admission was only the first asynchronous boundary. Startup/key/NVS/wipe
                // state can change before this task reaches flash; a retryable refusal must release
                // the exact claim so the same device can buffer later this generation. The claim
                // token prevents a late sink result from undoing a newer successful ABA claim.
                rollbackBufferClaim(it.claim);
            }
            // RATE_LIMITED also lands in the release above (detLogAppendReleasesClaim); the ingest
            // gate in handleDetection, closed by that same refusal, is what stops the next advert
            // from re-enqueueing it before a token is due.
        }
        if (it.deliver && gSink) {
            // Append rejection alone is insufficient: the same queued object feeds BLE/mesh and
            // may carry prior-owner live GPS. Validate at the final delivery boundary and keep the
            // dedicated owner-delivery mutex through the callback, so disconnect/authentication
            // cannot pass a check and then hand the row to the next phone. det_log's flash mutex is
            // released first, preserving the BLE JSON-pool lock order.
            SinkDeliveryContext context{gSink, &it.d, it.isNew};
            detLogDeliverIfCaptureEpochCurrent(it.claim.admissionEpoch,
                                               deliverSinkItem, &context);
        }
    }
}

// Drones rotate their MAC and broadcast on both radios, so key them by UAS-ID
// instead - the stable "one drone = one entry" identity. Everything else keys by
// MAC. Returns d.mac, or a hashed 6-byte key written into scratch.
// Moved to dedup_key.h so the rollback tests exercise the real derivation, not a copy.
#define dedupKey acabDedupKey

// Desert-mode notify gate. Desert mode reports every device in range, so it
// emits a detection for every advert of every nearby device. Streaming all of
// them saturates the single BLE link and starves the inbound config-write path,
// so the app can't even turn the mode back off and the board looks locked up.
// Let a nearby device through only on its isNew edge (first sighting or a
// dedup-window refresh) and cap the burst rate, leaving the link headroom for
// commands. Real detections (Flock/drone/Axon/...) are rare and never gated.
#define ACAB_DESERT_MAX_NOTIFY_PER_SEC 20
static portMUX_TYPE gDesertMux = portMUX_INITIALIZER_UNLOCKED;
// Shared notify token bucket for the per-frame firehoses (Desert's every-advert path and the
// netcam opt-in's every-data-frame path). Repeat sightings never notify; new ones are capped.
static bool desertNotifyAllowed(bool isNew, uint32_t now) {
    if (!isNew) return false;   // repeat sighting inside the dedup window: don't stream it
    static uint32_t windowStart = 0;
    static uint16_t inWindow = 0;
    bool allow;
    portENTER_CRITICAL(&gDesertMux);
    if (now - windowStart >= 1000) { windowStart = now; inWindow = 0; }
    allow = inWindow < ACAB_DESERT_MAX_NOTIFY_PER_SEC;
    if (allow) inWindow++;
    portEXIT_CRITICAL(&gDesertMux);
    return allow;
}

// The finder's focused device (focus_gate.h): its REPEAT sightings pass the firehose gate above at
// a capped rate, and its Wi-Fi channel pins the hop (wifiHopTask). gFocus is guarded by gDesertMux;
// gFocusOn is the unlocked hint that keeps the lock off the per-frame path while no finder is open,
// the same shape as isWatched's count test.
static AcabFocus     gFocus{};
static volatile bool gFocusOn = false;

static bool focusNotifyAllowed(const AcabDetection& d) {
    if (!gFocusOn) return false;
    const uint64_t nowUs = (uint64_t)esp_timer_get_time();
    portENTER_CRITICAL(&gDesertMux);
    const bool allow = acabFocusAdmit(gFocus, d.mac, d.channel, d.rssi, nowUs);
    gFocusOn = gFocus.untilUs != 0;   // a timed-out focus cleared itself in acabFocusAdmit
    portEXIT_CRITICAL(&gDesertMux);
    return allow;
}

// The channel wifiHopTask should sit on for the focus, or 0 to keep hopping (acabFocusPinChannel).
static uint8_t focusPinChannel() {
    if (!gFocusOn) return 0;
    const uint64_t nowUs = (uint64_t)esp_timer_get_time();
    portENTER_CRITICAL(&gDesertMux);
    const uint8_t ch = acabFocusPinChannel(gFocus, nowUs);
    gFocusOn = gFocus.untilUs != 0;
    portEXIT_CRITICAL(&gDesertMux);
    return ch;
}

void acabScannerSetFocus(const uint8_t mac[6]) {
    const uint64_t nowUs = (uint64_t)esp_timer_get_time();
    portENTER_CRITICAL(&gDesertMux);
    acabFocusSet(gFocus, mac, nowUs);
    gFocusOn = gFocus.untilUs != 0;
    portEXIT_CRITICAL(&gDesertMux);
}

bool acabScannerFocusActive() {
    const uint64_t nowUs = (uint64_t)esp_timer_get_time();
    portENTER_CRITICAL(&gDesertMux);
    const bool on = acabFocusLive(gFocus, nowUs);
    gFocusOn = on;
    portEXIT_CRITICAL(&gDesertMux);
    return on;
}

// Where both radios converge.
static void handleDetection(AcabDetection& d) {
    // Watchlist beats the ignore drop for the synthesized ACAB_WATCHED path: a starred
    // device alerts even if its MAC is also on the ignore list. A watched MAC that ALSO
    // matches a built-in signature keeps its specific type and so still honors the ignore
    // drop; the apps prevent that overlap by enforcing star/ignore exclusivity.
    // The drop tests the dedup key as well as the MAC (acabIgnoreListDrops in dedup_key.h): a row
    // that carries an id is muted by that id, whatever address it is heard under.
    uint8_t keyScratch[6];
    const uint8_t* key = dedupKey(d, keyScratch);
    if (d.type != ACAB_WATCHED && acabIgnoreListDrops(d.mac, key, isIgnored)) return;   // muted by the app - drop silently
    acabApplyDurability(&d);        // cap an OUI-only hit on a randomized MAC (durability policy)

    uint32_t now = millis();
    bool isNew;

    // hash the key OFF the lock (no shared state) so the critical section stays short
    uint32_t bucket = dedupHash(d.type, key) & (ACAB_DEDUP_BUCKETS - 1);
    // det_log's signature-row flood gate, read OFF the lock too: it is two volatile loads and some
    // arithmetic, never gIoMutex (held across multi-ms flash erases). Nothing but plain memory
    // access belongs inside portENTER_CRITICAL. See the shouldBuffer term that consumes it.
    const DetLogRateGate rateGate = detLogRateGate(now);

    portENTER_CRITICAL(&gDedupMux);
    DedupEntry* e = dedupFind(d.type, key, bucket, now);
    // pendingNew: an earlier sighting's `new` edge never reached the sink (rearmNewEdge), so this
    // sighting carries it. Consumed here, under the lock, whatever the tracker gate below decides.
    isNew = (e->count == 0) || (now - e->lastSeen > DEDUP_WINDOW_MS) || e->pendingNew;
    e->pendingNew = false;
    if (e->count == 0) e->firstSeen = now;
    e->lastSeen = now;
    if (e->count < 0xFFFF) e->count++;
    // Tracker capture debounce. Named for the buzzer, but the buzzer is not what it buys: the
    // ACAB_TRACKER case in alerts.cpp is an empty pattern and alertsSignal excludes the type from
    // the reveal sting, so a tracker is silent for its whole life whatever this does. What the
    // first TRACKER_ALERT_DEBOUNCE_MS actually holds back is the wire `new` flag and the
    // offline-buffer write (both below); the detection itself is still delivered to the app on
    // every sighting from the very first one.
    //
    // This used to `return` early (see the deleted line below the critical section), which also
    // skipped the GPS stamp and the sink enqueue, so the phone never saw a sub-dwell tracker at
    // all. That was backwards: the app is the thing that decides whether a tag is FOLLOWING you,
    // it needs location-over-time to do it, and the early sightings are exactly the data it needs.
    // Suppressing delivery blinded the judgement it was meant to support.
    //
    // Mechanism: clear isNew while debouncing. isNew is what the sink hands alertsSignal and what
    // acabBleNotifyDetection serializes as `new`, so the row goes out as a repeat sighting; the
    // first sighting past the window sets it true once, via the `alerted` latch. shouldBuffer
    // stays gated on it so the offline flash ring does not fill with tags you merely walked past.
    bool debouncing = false;
    if (d.type == ACAB_TRACKER) {
        if (now - e->firstSeen < TRACKER_ALERT_DEBOUNCE_MS) { debouncing = true; isNew = false; }
        else if (!e->alerted) { e->alerted = true; isNew = true; }
    }
    // Buffer a device once per capture generation: its first sighting this boot AND its
    // first sighting after each link drop (gCaptureGen bumps on disconnect), so capture
    // re-arms when the app leaves instead of firing only once per boot.
    // NEVER buffer a Desert ACAB_NEARBY_DEVICE. The offline buffer exists to capture
    // surveillance hits while the phone is away, and the ring is append-only with no
    // type filter of its own, so letting phones in lets them WRAP it: a dense area churns
    // the dedup table, every re-admitted phone comes back with loggedGen reset to 0 and so
    // reads as a first sighting again, and the resulting flood of duplicate phone records
    // evicts the real ALPR / body-cam records the user synced to get. Live delivery of
    // nearby devices is unaffected; only the flash ring is gated.
    // FLOOD GATE (last term). det_log refuses signature rows past its token bucket and returns
    // DET_LOG_APPEND_RATE_LIMITED, which RELEASES this claim so a real device that keeps
    // transmitting is recorded once a token refills instead of being marked done for the whole
    // generation. Released claims plus a per-advert path would be a hot loop (a streaming netcam
    // is hundreds of frames/s), so after a refusal det_log closes the gate for that row's tier
    // until the bucket is due back over that tier's floor, and a closed gate means DO NOT CLAIM:
    // loggedGen is left alone and nothing is enqueued, so the device simply tries again on a
    // later advert. The tier uses
    // the same detLogRatePersistent rule, on the same entry values, that appendLocked applies to
    // d.count / d.lastSeen - d.firstSeen, which are copied from this entry just below.
    bool shouldBuffer = !debouncing
                     && d.type != ACAB_NEARBY_DEVICE
                     && (e->loggedGen != gCaptureGen)
                     && (detLogRatePersistent(e->count, now - e->firstSeen)
                             ? rateGate.persistentOpen : rateGate.freshOpen);
    // Claim bookkeeping for the rollback path at the enqueue below. The claim is committed HERE,
    // ~50 lines before the item actually reaches the sink queue, so if that send fails the claim
    // has to be undoable - otherwise the device reads as "already buffered this generation" with
    // nothing written. priorLoggedGen is restored rather than 0: gCaptureGen starts at 1 so 0
    // happens to mean "never logged" today, but restoring the real prior value stays correct
    // across generation wraparound and bakes in no sentinel assumption.
    uint32_t priorLoggedGen = e->loggedGen;
    uint32_t logClaim = 0;
    uint32_t claimGen = gCaptureGen;
    // COPY THE KEY THE CLAIM WAS MADE UNDER. The dedup key is NOT always the MAC: dedupKey()
    // hashes the UAS ID for a Remote ID drone, deliberately, because drones rotate MACs across
    // both radios. The rollback used to look the entry up by d.mac, which for exactly that device
    // class never matches the entry it claimed - so entryFound came back false, the rollback
    // refused, and the record stayed marked as already-buffered for the whole capture generation.
    // The evidence-loss bug this whole mechanism exists to fix therefore survived intact for
    // drones.
    //
    // Copy once, here, and reuse the bytes: re-deriving in the rollback path would be a second
    // chance to diverge (d.id could in principle differ by then).
    AcabSinkClaim claim{};
    claim.type           = (uint8_t)d.type;
    memcpy(claim.key, key, 6);
    claim.bucket         = bucket;
    claim.priorLoggedGen = priorLoggedGen;
    claim.captureGen     = claimGen;
    claim.admissionEpoch = gAdmissionEpoch;
    claim.active         = shouldBuffer;
    if (shouldBuffer) {
        e->loggedGen = gCaptureGen;
        logClaim = ++gLogClaimCounter;
        e->logClaim = logClaim;
        claim.token = logClaim;
    }
    d.firstSeen = e->firstSeen;
    d.lastSeen  = e->lastSeen;
    d.count     = e->count;
    portEXIT_CRITICAL(&gDedupMux);
    // (No early return for a debouncing tracker. It falls through to the GPS stamp and the sink
    // exactly like any other detection, just with isNew cleared so it goes out as a repeat
    // sighting and stays out of the offline buffer.)

    // Stamp EVERY non-drone hit with a GPS fix (drones broadcast their own) and record the fix's
    // age, so the app can say "location from a fix N old" instead of implying it is live.
    //
    // One source goes ON the detection:
    //   1. the live phone fix, which exists only while a phone is connected. It is taken at "any
    //      age" - see DET_LOG_GPS_MAX_AGE_MS, which is NOT a bound on this arm.
    //
    // And one source goes BESIDE it, never on it:
    //   2. THE OFFLINE-BUFFER PATH. acabBleGetPhoneGps is cleared on disconnect, and det_log
    //      accepts rows only while the phone is away, so the live fix stamped nothing at all
    //      onto a buffered record: a deploy-and-leave capture recorded what went by and lost
    //      where, which is half of what it was left there to record. The retained fix
    //      (acabBleGetLastPhoneGps) fills that in, but it may reach the encrypted ring and NOTHING
    //      ELSE, so it goes into bufGps rather than into d.
    //
    //      IT IS NOT ENOUGH TO GUARD THE NOTIFY. `d` is the same object sinkTask hands to gSink,
    //      and buffering and delivery are decided here but happen there: an item can sit in the
    //      sink queue while the sink is mid flash-erase, a phone can finish connecting inside
    //      that window, and then detLogAppend correctly REFUSES the row
    //      (the ring only accepts while the app is away) while the notify goes out anyway. That
    //      notify could carry previous-session coordinates across an owner handoff. The final
    //      owner-admission guard now drops the whole stale SinkItem too; keeping the fix out of `d`
    //      makes the coordinate leak unrepresentable even if another delivery call site appears.
    //
    //      Two further conditions, both load-bearing: only while genuinely disconnected (a
    //      connected board with no fix means the app is not sharing location right now, and a fix
    //      from an earlier session must not be passed off as this one's), and only when this row
    //      is actually going to the ring - a Desert row that is delivered but not buffered has no
    //      sanctioned use for the retained fix, so it must not even read it.
    DetLogGpsStamp bufGps{};
    if (d.type != ACAB_DRONE && d.lat == 0 && d.lon == 0) {
        double la, lo; uint32_t ageMs = 0;
        if (acabBleGetPhoneGps(&la, &lo, 0xFFFFFFFFu, &ageMs)) {
            d.lat = la;
            d.lon = lo;
            d.gpsAgeMs = ageMs;
        } else if (shouldBuffer && !acabBleClientConnected() &&
                   acabBleGetLastPhoneGps(&la, &lo, DET_LOG_GPS_MAX_AGE_MS, &ageMs)) {
            // Converted to StoredDet's own units here so det_log stores exactly what was
            // read, and so this struct cannot be mistaken for something a live path may use.
            // The getter's maxAgeMs bound is what makes ageSec fit a uint16 without clamping.
            bufGps.lat_e7 = (int32_t)(la * 1e7);
            bufGps.lon_e7 = (int32_t)(lo * 1e7);
            bufGps.ageSec = (uint16_t)(ageMs / 1000);
            bufGps.valid  = true;
        }
    }

    gTotal++;

    // Throttle the two per-frame firehoses so they can't saturate the BLE link. This is a
    // NOTIFY gate only: a throttled device is simply not delivered to the app. gTotal above still
    // counts it either way.
    //
    // ACAB_NETCAM joins Desert here (2026-07-23). The netcam opt-in widens the promiscuous
    // filter to DATA frames and classifies EVERY delivered one, so a single streaming IP camera
    // produced one detection + one BLE notify per frame, orders of magnitude more than any
    // advert-based source. desertNotifyAllowed is the right gate for both: it drops repeat
    // sightings inside the dedup window outright and caps new ones at ACAB_DESERT_MAX_NOTIFY_PER_SEC.
    // A netcam loses nothing by it, since its OUI and vendor label are identical on every frame,
    // and the dedup window still lets it refresh (so the closest-approach pin keeps improving).
    // Buffering is deliberately NOT gated: a throttled netcam still records to the offline log.
    // The one exception is the finder's focused MAC ({"focus"}, focus_gate.h): its repeats get
    // through at ACAB_FOCUS_MIN_GAP_US, as new:false rows, so they stay silent (alertsSignal), print
    // nothing and never reach the mesh. The new edge still goes through the shared bucket first.
    // The focus verdict is taken on EVERY firehose sighting, ahead of the short circuit, because each
    // one also feeds the focus's channel pin.
    bool firehose = (d.type == ACAB_NEARBY_DEVICE || d.type == ACAB_NETCAM);
    const bool focused = firehose && focusNotifyAllowed(d);
    bool deliver = !firehose || desertNotifyAllowed(isNew, now) || focused;

    // Hand off to the sink task: it (not this radio path) does the det_log flash write
    // (PERF-2) and calls the firmware sink. Only queue when there is something to do.
    if (gSinkQ && (deliver || shouldBuffer)) {
        SinkItem it{d, isNew, deliver, shouldBuffer, bufGps, claim};
        // ZERO WAIT, for every item. This runs on the Wi-Fi driver task, the NimBLE host task or
        // the loop task (file header), and buffer-bearing items used to block here for 10 ms while
        // the sink was mid flash-erase: 802.11 RX buffers dropped and GATT writes waited on a
        // flash erase. A drop is cheap instead: the claim rolls back (so the device buffers on its
        // next sighting) and the `new` edge re-arms (so a first-sighting alert is not spent on a
        // notify that never left). The two firehoses are admitted only while the queue keeps
        // ACAB_SINK_Q_RESERVE slots free, so a Desert or netcam burst cannot fill the queue under
        // a Flock, drone or body cam.
        const bool admit = !firehose || acabSinkAdmitsFirehose(uxQueueSpacesAvailable(gSinkQ));
        const bool sent  = admit && xQueueSend(gSinkQ, &it, 0) == pdTRUE;
        if (!sent) {
            (firehose ? gSinkDropFirehose : gSinkDropSignature)++;
            // Undo the claim so this device buffers again later in this same capture generation,
            // instead of being silently marked done with nothing written. Guarded against the ABA
            // race by the claim token - see sink_claim.h for why every condition is load-bearing.
            // The rollback takes ONLY the claim object, which carries the key copied at claim
            // time; there is no AcabDetection in its scope, so reaching for d.mac (the shipped
            // bug, which made the rollback a no-op for every Remote ID drone) is a compile error.
            if (shouldBuffer) rollbackBufferClaim(claim);
            if (isNew) rearmNewEdge(d.type, key, bucket);
        }
    }
}

// ---------------------------------------------------------------------------
// BLE
// ---------------------------------------------------------------------------
// Is this advertised name one of OUR OWN boards? Two beacons in the same room (a test rig, or a
// user who owns two) otherwise flag each other forever as the strongest nearby device in
// range, burying real hits under a -20 dBm neighbour. Matched on our own advertising name
// rather than an OUI, because the OUI here is Espressif's and is shared with a vast amount
// of unrelated hardware. Only ever consulted AFTER the signature chain, see the call site.
// Covers the whole product family, not just this build's own name: the SKUs advertise
// different names ("beacon" on the dual-radio board, "ACAB" on oui-spy), so matching only
// gCfg.bleDeviceName would still leave a user who owns both, or a bench with both on it,
// staring at the other one pinned at the top of the nearby list.
static const char* const SELF_BLE_NAMES[] = { "beacon", "ACAB" };

static bool isSiblingName(const char* name) {
    if (!name[0]) return false;
    for (size_t i = 0; i < sizeof(SELF_BLE_NAMES) / sizeof(SELF_BLE_NAMES[0]); i++)
        if (strcmp(name, SELF_BLE_NAMES[i]) == 0) return true;
    // Belt and braces: a build configured with some other advertising name still filters itself.
    const char* self = gCfg.bleDeviceName;
    return self && *self && strcmp(name, self) == 0;
}

#ifdef ACAB_CAPTURE_BUILD
static std::atomic<uint32_t> gAlprCandidateBleSeen{0};
static std::atomic<uint32_t> gAlprCandidateWifiSeen{0};
static std::atomic<uint32_t> gAlprCandidateMacs{0};
static std::atomic<uint32_t> gAlprCandidateTableFull{0};

uint32_t acabScannerAlprCandidateBleSeen()  { return gAlprCandidateBleSeen.load(); }
uint32_t acabScannerAlprCandidateWifiSeen() { return gAlprCandidateWifiSeen.load(); }

// Official product documentation confirms that these camera and activation systems use BLE,
// but it does not publish a stable company ID, UUID, payload or advertised name. Do NOT turn
// these strings into production detections: model-like local names are useful capture leads,
// not yet ground truth. The capture build calls them out so a bracketed visit can establish the
// full advert and what disappears when the equipment leaves.
struct BodyCamNameCandidate { const char* needle; const char* label; };
static const BodyCamNameCandidate BODYCAM_NAME_CANDIDATES[] = {
    // Needles are matched as case-insensitive SUBSTRINGS and the loop returns on the FIRST hit, so
    // a needle that contains another row's needle can never be reached. "WV-BWC4000" used to sit
    // here below the bare "BWC4000" and was dead weight. If a future row needs to distinguish a
    // prefixed model, put the LONGER needle first and give it its own label so the match shows up.
    { "BWC4000", "i-PRO BWC4000 camera" },
    { "IPS-BTS", "i-PRO activation accessory" },
    { "BC-02", "Getac BC-02 camera" },
    { "BC-03", "Getac BC-03 camera" },
    { "BC-04", "Getac BC-04 camera" },
    { "TB-02", "Getac vehicle trigger" },
    { "TB-03", "Getac vehicle trigger" },
    { "HS-01", "Getac holster trigger" },
};

// Takes the advert name already parsed by the caller (acabScannerIngestBLE parses it once
// per packet and shares the buffer with every capture/diag consumer).
static void logBodyCamNameCandidate(const uint8_t mac[6], const char* name, int rssi) {
    if (!name[0]) return;
    for (const auto& candidate : BODYCAM_NAME_CANDIDATES) {
        if (!acabAsciiCiContains(name, candidate.needle)) continue;
        Serial.printf("[ble] *** BODYCAM CAPTURE CANDIDATE *** kind=\"%s\" "
                      "%02X:%02X:%02X:%02X:%02X:%02X rssi=%d name=\"%s\"\n",
                      candidate.label, mac[0], mac[1], mac[2], mac[3], mac[4], mac[5],
                      rssi, name);
        return;
    }
}
#endif

// Shared BLE classifier funnel: run every BLE detector on one advert (most-
// specific first) and push any match into handleDetection(). Called by the
// NimBLE scan callback below, and by a dual-radio build for adverts forwarded
// from a companion nRF52840 over UART. Counts toward acabScannerBleSeen().
#ifdef ACAB_CAPTURE_BUILD
// OFFICIAL VENDOR BLE IDENTIFIERS - capture builds only, and deliberately NOT a classifier.
// The table, the group routing, the identifier scan and the per-MAC reservation all live in
// vendor_capture.h so the host suite can exercise them without Arduino or NimBLE
// (test_vendor_capture.cpp). Read that header first: it carries the reasoning for why a SIG
// assigned number is better evidence than an OUI, why solicitation is held apart from
// confirmation, and why each group gets its own reservation. What stays here is the STATE those
// decisions run over: the per-group tables, the counters, and the serial rendering.

static const uint32_t VENDOR_LOG_EVERY_MS = 5000;
// SEPARATE TABLES PER GROUP, because a shared one is not neutral. Motorola rides along in this
// capture for free in CPU terms, but not in SLOTS: twelve Motorola radios at a station car park
// would fill a shared table and the Axon device the trip was made for would never get a row. Axon
// is the first validation target, so it gets its own reservation and cannot be starved by traffic
// from the vendor that is only here opportunistically. Sizes are deliberately lopsided for the
// same reason. An ADVERT carrying identifiers from more than one group is slotted into the
// lowest-numbered group's table (VG_AXON first), which is the correct bias for what this capture
// is for. That is decided per advert, not per device: no lookup spans the tables, so a MAC whose
// adverts route to two groups can hold a row in each (GROUP ROUTING in vendor_capture.h).
//
// PCAM gets its own reservation on the same argument, and it is now sized to the population the
// row ACTUALLY MATCHES rather than to the one its name suggested. The original eight slots were
// sized from ten PCAM_-NAMED devices, but the row matches the COMPANY ID, which is a much larger
// family. That undersizing was recorded here as a pending decision and was taken on 2026-09-19.
//
// THE MEASURED COUNT, distinct MACs carrying 0x087F per capture, counted across every log that
// records advert bytes (the five PRODUCT-image logs carry no adv= hex and can never contribute):
//     drive_to_camarillo_9-7  23        911  21        drive_home_9-4  19
//     913                     16        los_angeles (2026-09-19)  12   aug-9-drive2  3
// 32 slots covers every drive in the archive with room to spare; the worst observed is 23. This is
// capture-build-only storage (the whole block sits under ACAB_CAPTURE_BUILD), so the 24 extra rows
// cost 24 x sizeof(AcabVendorRec) (32 bytes each since the hit mask widened to 32 bits, 768 in
// all) that never ship in a product image.
//
// NO EVICTION IS STILL THE RULE, and widening is not a substitute for it. First-fit with no ageing
// is what keeps captures comparable across a drive, and it is also why arrival order decides who
// gets a row: a device heard late is refused however close it passes. On 2026-09-19 that cost the
// day's strongest 0x087F sighting (-80 dBm, OUI CA:BA:18, capture los_angeles, refused ninth). Widening buys
// headroom, not fairness; if the family keeps growing, the next lever is the reservation argument
// itself, not another literal bump.
//     counts: docs/captures/vendor-cid-087f-2026-09-04.txt
//
// The reservation still earns its place meanwhile: it is what stops a PCAM cluster from eating the
// Axon rows the drive was made for. Overflow is not silent - vendorFind counts it per table and the
// ingest path prints a throttled "[vendor] TABLE FULL (pcam, 32 slots) dropped=N refused=<MAC> - this
// capture is INCOMPLETE". Read that notice to see WHICH table overflowed: each table keeps its own `full`, but
// the wifi_diag line carries only vendor_full, their sum across every table, and no accessor
// returns one table's count. A TABLE'S FIRST REFUSAL ALWAYS PRINTS: acabVendorShouldLogFull passes
// full == 1 through the throttle, which closes the hole where fullLastLogMs starting at 0 swallowed
// any refusal inside the first VENDOR_LOG_EVERY_MS of uptime and left vendor_full non-zero with no
// notice naming the table. The notice also carries the MAC of the advert that triggered it, so a
// refused device can be recovered from the log instead of by re-walking the raw capture.
// dropped=N STILL LAGS: the count keeps rising while the throttle is shut, so the last printed
// value can sit below the final vendor_full, and refusals arriving just behind a printed one are
// never named. Read vendor_full for the total and the notice for WHICH table and a SAMPLE of what
// it refused. dropped=N counts refused ADVERTS, not
// devices: acabVendorFind bumps it on every call that finds no free slot and remembers no refused
// MAC, so one unslotted device on a long dwell can account for all of N. Once any table has
// refused an advert (vendor_full > 0), vendor_macs is only a floor on the rows the capture needed
// and bounds the distinct-MAC count in neither direction: it counts rows, and a MAC whose adverts
// have different lowest groups can hold a row in more than one table. No counter records how many
// MACs got no row at all. The comment on acabScannerVendorMacs in acab_scanner.h owns that rule;
// this block, the PER-MAC RESERVATION and GROUP ROUTING blocks in vendor_capture.h, reservation()
// in test_vendor_capture.cpp and docs/signatures.md all restate it.
struct VendorTable {
    AcabVendorRec* rec;
    size_t      n;
    uint32_t    full;           // adverts refused because every slot was taken (not devices)
    uint32_t    fullLastLogMs;  // throttle for the overflow notice, see below
    const char* what;
};
// ONE OWNER PER SIZE. The array bound is the capacity and VendorTable::n is derived from it, so
// resizing the PCAM table (the pending decision above) is a one-place edit. With the literal
// written twice, an n above the bound would send acabVendorFind (which walks rec[0..n)) past the
// array, and an n below it would strand slots and misreport "N slots" on the overflow notice.
#define VENDOR_SLOTS(arr) (sizeof(arr) / sizeof((arr)[0]))
static AcabVendorRec gVendorAxRec[12];
static AcabVendorRec gVendorMoRec[8];
static AcabVendorRec gVendorPcRec[32];   // sized to the measured 0x087F population, see above
// THE THREE SIZES BELOW ARE GUESSES, added 2026-11-30 with no capture behind them: none of these
// rows has been heard yet, so there is no population to size from. TRK gets the PCAM size on the
// guess that fleet telematics behaves like the 0x087F family did (23 distinct MACs on its worst
// drive, see above); the other two get the Motorola size. A "TABLE FULL (trk|wear|cam ...)"
// notice is the measurement that says to resize one, exactly as it was for PCAM.
static AcabVendorRec gVendorTrRec[32];
static AcabVendorRec gVendorWeRec[8];
static AcabVendorRec gVendorCaRec[8];
// IN VendorGroup ORDER: the ingest site indexes this with a VendorGroup. The bound is left to the
// initialiser so the static_assert can catch a group added to the enum with no table here, which
// would otherwise be a zero-filled entry (no slots, null name) that only shows at run time.
static VendorTable gVendorTab[] = {
    { gVendorAxRec, VENDOR_SLOTS(gVendorAxRec), 0, 0, "axon" },
    { gVendorMoRec, VENDOR_SLOTS(gVendorMoRec), 0, 0, "moto" },
    { gVendorPcRec, VENDOR_SLOTS(gVendorPcRec), 0, 0, "pcam" },
    { gVendorTrRec, VENDOR_SLOTS(gVendorTrRec), 0, 0, "trk" },
    { gVendorWeRec, VENDOR_SLOTS(gVendorWeRec), 0, 0, "wear" },
    { gVendorCaRec, VENDOR_SLOTS(gVendorCaRec), 0, 0, "cam" },
};
static_assert(VENDOR_SLOTS(gVendorTab) == (size_t)VG_N,
              "one VendorTable per VendorGroup, in enum order");
// The marker table stores the same masks in its own plain-integer fields (mark_table.h cannot
// include vendor_capture.h); a narrower field there would drop the high rows silently.
static_assert(sizeof(AcabMarkRec::vendorMask) >= sizeof(AcabVendorMask) &&
              sizeof(AcabMarkRec::solicitMask) >= sizeof(AcabVendorMask),
              "AcabMarkRec's masks must hold every VENDOR_BLE_ID row bit");
// Adverts carrying ANY identifier of the group, indexed by VendorGroup.
static volatile uint32_t gVendorAdv[VG_N];
uint32_t acabScannerVendorAxon() { return gVendorAdv[VG_AXON]; }
uint32_t acabScannerVendorMoto() { return gVendorAdv[VG_MOTO]; }
uint32_t acabScannerVendorPcam() { return gVendorAdv[VG_PCAM]; }
uint32_t acabScannerVendorTrk()  { return gVendorAdv[VG_TRK]; }
uint32_t acabScannerVendorWear() { return gVendorAdv[VG_WEAR]; }
uint32_t acabScannerVendorCam()  { return gVendorAdv[VG_CAM]; }
uint32_t acabScannerVendorFull() {
    uint32_t n = 0;
    for (size_t t = 0; t < VG_N; t++) n += gVendorTab[t].full;
    return n;
}
uint32_t acabScannerVendorMacs() {
    uint32_t n = 0;
    for (size_t t = 0; t < VG_N; t++)
        for (size_t i = 0; i < gVendorTab[t].n; i++) if (gVendorTab[t].rec[i].used) n++;
    return n;
}
// Binds the pure reservation decision (acabVendorFind, vendor_capture.h) to this table's storage
// and to the Arduino clock. The decision itself - first-fit, no eviction, count the overflow - is
// host-tested; this wrapper is only the plumbing.
static AcabVendorRec* vendorFind(VendorTable* tab, const uint8_t* mac) {
    return acabVendorFind(tab->rec, tab->n, mac, millis(), &tab->full);
}


// ---------------------------------------------------------------------------------------------
// GROUND-TRUTH MARKER WINDOWS - capture builds only. {"mark":"<label>"} over the config channel.
//
// A mark CLOSES the previous window (printing its summary) and opens a new one. Bracketing a visit
// therefore takes THREE commands, because a mark only ever prints the window it closes:
//     {"mark":"axon-near"}   opens `axon-near`                (prints nothing yet)
//     {"mark":"left"}        prints `axon-near`, opens `left`
//     {"mark":"end"}         prints `left`
// The pair of summaries is the point: what was present, then what persisted.
//
// SCOPE: THE SUMMARY IS BLE ONLY. markNote is fed from the BLE ingest funnel, so WiFi frames and
// Remote ID never appear in it. The [mark] SWITCH line still brackets those in the RAW capture. An
// empty summary means no BLE advert qualified, NOT that nothing was there.
//
// The accounting itself lives in mark_table.h, off-target-testable and free of Arduino. This file
// owns three things it cannot: the lock, the clock, and the printing.
#define MARK_MAX_MACS   24
#define MARK_NEAR_RSSI  (-70)     // "close enough to plausibly be what I am standing next to"

// The table is touched from more than one task: on the dual-radio board the S3's own NimBLE scan
// callback and the nRF UART forwarder both funnel through acabScannerIngestBLE, while the config
// write that raises a mark arrives on the NimBLE host task.
//
// THE CLOCK IS READ INSIDE THE LOCK, always, and that is load-bearing rather than tidiness. When
// millis() was sampled before acquiring the mutex, an advert could carry a timestamp from before
// the boundary and still land in the NEW window - printing first= as an unsigned underflow - or
// carry a newer one and land in the OLD window, printing last= past the window's own dur=. Taking
// the lock is what orders the mutation, so it must also be what orders the timestamp.
//
// PRINTING happens OUTSIDE the lock, against a static snapshot taken inside it: serial output is
// slow and holding a spinlock across it would stall the other radio's task with interrupts off.
// Two concurrent acabScannerMark() calls cannot happen (config writes serialise on the NimBLE host
// task), so the snapshot buffer needs no second guard.
static portMUX_TYPE gMarkMux = portMUX_INITIALIZER_UNLOCKED;
static AcabMarkRec  gMarkRec[MARK_MAX_MACS];
static AcabMarkRec  gMarkSnap[MARK_MAX_MACS];   // print buffer; static so no 1 KB stack frame
static AcabMarkTable gMarkTab = { gMarkRec, MARK_MAX_MACS, 0, 0, 0, 0, false };
static char gMarkLabel[40] = {0};

static void markPrintSnapshot(const char* label, uint32_t startMs, uint32_t durMs,
                              uint32_t otherObs, uint32_t fullObs, uint32_t totalObs) {
    AcabMarkTable snap = { gMarkSnap, MARK_MAX_MACS, otherObs, fullObs, totalObs, startMs, true };
    const uint32_t macs = acabMarkListedMacs(&snap);
    const uint32_t obs  = acabMarkListedObs(&snap);
    // listed_macs is a DEVICE count; listed_obs, other_obs, full_obs and total_obs are ADVERT
    // counts. Mixing the two units is how an earlier version of this printed an "invariant" that
    // could not balance in principle. accounted= asserts the real one, so a reader never has to
    // take it on trust: listed_obs + other_obs + full_obs must equal total_obs.
    Serial.printf("[mark] SUMMARY \"%s\" dur=%lus listed_macs=%lu listed_obs=%lu other_obs=%lu "
                  "full_obs=%lu total_obs=%lu accounted=%s\n",
                  label, (unsigned long)(durMs / 1000), (unsigned long)macs, (unsigned long)obs,
                  (unsigned long)otherObs, (unsigned long)fullObs, (unsigned long)totalObs,
                  acabMarkAccounted(&snap) ? "yes" : "NO");
    for (size_t i = 0; i < MARK_MAX_MACS; i++) {
        AcabMarkRec* m = &gMarkSnap[i];
        if (!m->used) continue;
        char ids[80]; int q = 0; ids[0] = 0;
        for (size_t k = 0; k < VENDOR_BLE_ID_N && q < (int)sizeof(ids) - 18; k++) {
            if (!(m->vendorMask & (1u << k))) continue;
            q += snprintf(ids + q, sizeof(ids) - q, "%s%s:%04X",
                          q ? "," : "", VENDOR_BLE_ID[k].tag, VENDOR_BLE_ID[k].val);
        }
        char sol[80]; int r = 0; sol[0] = 0;
        for (size_t k = 0; k < VENDOR_BLE_ID_N && r < (int)sizeof(sol) - 22; k++) {
            if (!(m->solicitMask & (1u << k))) continue;
            r += snprintf(sol + r, sizeof(sol) - r, "%s%s-SOLICIT:%04X",
                          r ? "," : "", VENDOR_BLE_ID[k].tag, VENDOR_BLE_ID[k].val);
        }
        // addr=unknown: the mark table stores no address type. The type now reaches
        // acabScannerIngestBLE (AcabBleAddrType) from the native NimBLE scan, but every capture
        // env is dual-radio, where the nRF forward line carries none, so there is nothing true to
        // print here yet. Never derive it from the bytes: the top-two-bits encoding describes the
        // random-address SUBTYPE and only means anything once the controller has said the address
        // is random; a PUBLIC address may hold any pattern. Applied blind it mislabels exactly the
        // devices this capture is for - Axon's public 00:25:DF has top bits 00 and printed as
        // "rand-nonres". Guessing invents a property of the device.
        Serial.printf("[mark]   %02X:%02X:%02X:%02X:%02X:%02X addr=unknown n=%lu best=%d "
                      "first=%lus last=%lus classifier=%s vendor=%s solicit=%s name=\"%s\"\n",
                      m->mac[0], m->mac[1], m->mac[2], m->mac[3], m->mac[4], m->mac[5],
                      (unsigned long)m->n, (int)m->best,
                      (unsigned long)((m->firstMs - startMs) / 1000),
                      (unsigned long)((m->lastMs  - startMs) / 1000),
                      m->matchedType == 0xFF ? "none" : acabTypeLabel((AcabDeviceType)m->matchedType),
                      ids[0] ? ids : "-", sol[0] ? sol : "-", m->name);
    }
    Serial.printf("[mark] END \"%s\"\n", label);
}

void acabScannerMark(const char* label) {
    // Sanitise FIRST, outside the lock: running acabSanitizeAscii on attacker-supplied text with
    // interrupts disabled is not a trade worth making, and the result is needed before the switch.
    char clean[sizeof(gMarkLabel)];
    acabSanitizeAscii(clean, (const uint8_t*)(label ? label : ""),
                      label ? strlen(label) : 0, sizeof(clean));

    char     prevLabel[sizeof(gMarkLabel)] = {0};
    uint32_t prevStart = 0, prevDur = 0, prevOther = 0, prevFull = 0, prevTotal = 0;
    bool     hadOpen = false;
    uint32_t atMs;

    portENTER_CRITICAL(&gMarkMux);
    atMs = millis();                       // inside the lock: THIS instant is the boundary
    hadOpen = gMarkTab.open;
    if (hadOpen) {
        memcpy(gMarkSnap, gMarkRec, sizeof(gMarkRec));
        memcpy(prevLabel, gMarkLabel, sizeof(prevLabel));
        prevStart = gMarkTab.startMs;
        prevDur   = atMs - gMarkTab.startMs;
        prevOther = gMarkTab.otherObs;
        prevFull  = gMarkTab.fullObs;
        prevTotal = gMarkTab.totalObs;
    }
    acabMarkReset(&gMarkTab, atMs);
    memcpy(gMarkLabel, clean, sizeof(gMarkLabel));
    portEXIT_CRITICAL(&gMarkMux);

    // at_ms IS THE AUTHORITATIVE BOUNDARY. Not this line's position in the serial stream.
    //
    // The line is emitted immediately after the unlock, which removes the previous ambiguity (the
    // summary's up-to-24 rows used to print first, so WiFi and Remote ID arriving during them
    // appeared BEFORE the marker despite belonging after it). It does not make serial ordering
    // strict: another task can still slip one line in between the true boundary and this print.
    // Guaranteeing literal line order would mean routing every diagnostic through a single queue,
    // which is not worth it for a bench build.
    //
    // So a reader compares at_ms against the timestamps around it, and never infers the boundary
    // from position alone. The summary that follows is a report about the window just closed.
    Serial.printf("[mark] SWITCH at_ms=%lu closed=\"%s\" opened=\"%s\"\n",
                  (unsigned long)atMs, hadOpen ? prevLabel : "-", clean);
    if (hadOpen) markPrintSnapshot(prevLabel, prevStart, prevDur, prevOther, prevFull, prevTotal);
}

// Feed one advert into the open window. Called AFTER the classifier chain, so the summary can say
// which shipping classifier would have claimed the device - the field that tells you whether a new
// signature is needed at all or an existing one already covers it.
static void markNote(const uint8_t* mac, int rssi, const char* name,
                     AcabVendorMask vendorMask, AcabVendorMask solicitMask,
                     bool matched, uint8_t matchedType) {
    portENTER_CRITICAL(&gMarkMux);
    acabMarkNote(&gMarkTab, mac, rssi, name, vendorMask, solicitMask, matched, matchedType,
                 millis(), MARK_NEAR_RSSI);   // clock sampled under the same lock, see above
    portEXIT_CRITICAL(&gMarkMux);
}
#endif  // ACAB_CAPTURE_BUILD

void acabScannerIngestBLE(const uint8_t mac[6], const uint8_t* payload, size_t plen, int rssi,
                          AcabBleAddrType addrType) {
    gBleSeen++;
#if defined(ACAB_CAPTURE_BUILD) || defined(ACAB_DIAG)
    // Parse the advert's local name ONCE per packet and share the buffer. Capture builds
    // otherwise paid this payload walk up to three times per advert (the body-cam candidate
    // annotation, the [ble] raw line, the marker window) - real money at drive-test advert
    // rates. Live builds (neither define set) compile this out entirely.
    char advName[32];
    acabBleAdvName(payload, plen, advName, sizeof(advName));
#endif
#ifdef ACAB_CAPTURE_BUILD
    // OUI candidates are a capture annotation only. They do not join the classifier chain below,
    // do not fill AcabDetection, and never reach the apps. Keep the pointer for the existing raw
    // [ble] line so annotating a candidate adds no second high-rate serial record.
    const AcabAlprCandidate* alprCandidate = acabAlprCandidateMatch(mac);
    if (alprCandidate) gAlprCandidateBleSeen++;
    if (payload && plen) logBodyCamNameCandidate(mac, advName, rssi);
    // Vendor-identifier scan. Logs, never classifies, never reaches the apps. Runs before the
    // classifier chain so a device that ALSO matches a shipping signature is still recorded here:
    // the co-occurrence (which identifier travels with which existing detection) is one of the
    // more useful things this capture can produce. The mask is hoisted to function scope because
    // the marker window below needs it AFTER the chain has run, to pair the vendor evidence with
    // whichever classifier did or did not claim the device.
    AcabVendorMask vendorHit = 0, vendorSol = 0;
    if (payload && plen) {
        AcabVendorMask hit = 0, sol = 0;
        acabVendorScanAdv(payload, plen, &hit, &sol);
        vendorHit = hit; vendorSol = sol;
        // Only a CONFIRMED identifier opens a vendor record. A solicitation-only advert is carried
        // into the marker window (below) but never counted as this vendor's equipment.
        if (hit) {
            // Count every group the advert named, then slot THIS ADVERT once, into the lowest
            // group present. Per advert, not per device: a MAC whose packets route to two groups
            // can hold a row in both tables (GROUP ROUTING in vendor_capture.h). Both decisions are
            // in vendor_capture.h and host-tested; see acabVendorGroupMask / acabVendorSlotGroup.
            const uint8_t groups = acabVendorGroupMask(hit);   // one bit per GROUP, not per row
            for (uint8_t vg = 0; vg < VG_N; vg++)
                if (groups & (1u << vg)) gVendorAdv[vg]++;
            // g < VG_N is guaranteed here and the index below depends on it: this whole block
            // is under `if (hit)`, every set bit in `hit` names a row (only the header's two
            // callbacks set bits, each at a row index below VENDOR_BLE_ID_N), and every row
            // declares a VendorGroup below VG_N - the header enforces that at compile time, by
            // the typed `group` field and the static_assert over acabVendorGroupsInRange - so
            // acabVendorGroupMask cannot return 0 and acabVendorSlotGroup cannot fall through to
            // VG_N. The header still returns VG_N for an empty mask so the pure decision is
            // total; a future caller that can pass 0 must check before indexing.
            const uint8_t g = acabVendorSlotGroup(groups);
            VendorTable* tab = &gVendorTab[g];
            AcabVendorRec* v = vendorFind(tab, mac);
            const uint32_t nowMs = millis();
            bool emit;
            if (v) {
                v->n++;
                if ((int8_t)rssi > v->best) v->best = (int8_t)rssi;
                const AcabVendorMask hitsBefore = v->hits;
                v->hits |= hit;
                // First sighting always, a change to the row's mask always, everything else
                // throttled: a radio in a car parked next to you would otherwise print on every
                // advert and bury the rest of the capture. The mask-change term is what guarantees
                // the row's FINAL state reaches the log - a time-only test dropped an identifier
                // gained inside the window unless the MAC was heard again after it, and nothing
                // dumps the tables at capture end. The decision is pure and host-tested; the
                // reasoning, and the bound that keeps this off the hot path (hits only gains bits,
                // so at most one extra line per identifier per row for the whole boot), are in
                // acabVendorShouldEmit in vendor_capture.h.
                emit = acabVendorShouldEmit(v->n, hitsBefore, v->hits, nowMs, v->lastLogMs,
                                            VENDOR_LOG_EVERY_MS);
                if (emit) v->lastLogMs = nowMs;
            } else {
                // TABLE FULL. This branch used to leave emit at its `true` initialiser, so the one
                // device that could not get a slot was the only device printed on EVERY advert -
                // the throttle inverted, and the untracked device burying the tracked ones. Throttle
                // the overflow notice itself, and say plainly that the log is now incomplete.
                //
                // NAME THE REFUSED MAC. `mac` is in scope here and is precisely the address that
                // got no row, so printing it costs nothing and turns an unrecoverable loss into a
                // recoverable one: without it, recovering which devices were dropped means
                // re-walking the raw capture, and on a product image (no raw adverts logged) it
                // cannot be done at all. This brings the vendor arm level with the WiFi ALPR
                // candidate arm below, which carries its refused MAC in the diag item.
                // It names ONE address per printed line, not the whole refused set - nothing
                // stores that (see the no-eviction block in vendor_capture.h).
                //
                // The first-refusal term in acabVendorShouldLogFull is what stops a table that
                // fills inside the first VENDOR_LOG_EVERY_MS from overflowing silently.
                emit = acabVendorShouldLogFull(tab->full, nowMs, tab->fullLastLogMs,
                                               VENDOR_LOG_EVERY_MS);
                if (emit) {
                    tab->fullLastLogMs = nowMs;
                    Serial.printf("[vendor] TABLE FULL (%s, %u slots) dropped=%lu refused=%02X:%02X:%02X:%02X:%02X:%02X - this capture is INCOMPLETE\n",
                                  tab->what, (unsigned)tab->n, (unsigned long)tab->full,
                                  mac[0], mac[1], mac[2], mac[3], mac[4], mac[5]);
                }
                emit = false;   // the notice above replaces the per-device line
            }
            if (emit) {
                // TWO masks, deliberately. `packet=` is what THIS advert carried; `seen=` is this
                // table's row for the MAC (AcabVendorRec::hits), every identifier from the adverts
                // that routed to THIS table since the row opened. It is not every identifier the
                // MAC has shown: an advert from the same MAC whose lowest group is a different one
                // lands in that group's table, so the MAC can hold a row there as well, and this
                // line shows only this row (GROUP ROUTING in vendor_capture.h). The two masks
                // differ when this advert lacks an identifier that an earlier advert in the row
                // carried, for example a company ID in one and a service UUID in the next.
                // Rendering only the packet mask (as this did) meant the co-occurrence this
                // capture exists to find could never appear in the log even when the firmware had
                // already accumulated it. The emit rule above is the other half of that: every
                // change to `seen=` prints, so a row's final mask is always in the log. That does
                // NOT make a second line for one MAC proof of a new identifier: the rule's third
                // term is the plain VENDOR_LOG_EVERY_MS throttle, unguarded by any mask condition,
                // so a device that only dwells in range prints again once the window passes.
                // `seen=` is what separates the two when reading a log back - a mask that grew is
                // new evidence, an identical mask is the throttle. Bounded, though: sn below holds
                // 64 bytes and the loop stops while fewer than 14 remain, so about four identifiers
                // render. A row already printing four can gain a fifth and print a byte-identical
                // `seen=`. Only the TEXT is capped; acabVendorShouldEmit tests the mask, so the
                // line still prints. Widening sn (and pk) is the fix if a row ever holds five.
                char pk[64]; int q = 0; pk[0] = 0;
                for (size_t k = 0; k < VENDOR_BLE_ID_N && q < (int)sizeof(pk) - 14; k++) {
                    if (!(hit & (1u << k))) continue;
                    q += snprintf(pk + q, sizeof(pk) - q, "%s%s:%04X",
                                  q ? "," : "", VENDOR_BLE_ID[k].tag, VENDOR_BLE_ID[k].val);
                }
                char sn[64]; int r = 0; sn[0] = 0;
                for (size_t k = 0; k < VENDOR_BLE_ID_N && r < (int)sizeof(sn) - 14; k++) {
                    if (!(v->hits & (1u << k))) continue;
                    r += snprintf(sn + r, sizeof(sn) - r, "%s%s:%04X",
                                  r ? "," : "", VENDOR_BLE_ID[k].tag, VENDOR_BLE_ID[k].val);
                }
                // The NAME is the point: the identifier gives the vendor, the name is the only
                // field likely to separate a Body 4 from a TASER 10 battery. It can legitimately be
                // empty here - this build scans PASSIVELY, so a name carried only in the scan
                // response is never requested. An identifier with no name is a reason to repeat
                // that one test with active scanning, not evidence the device is nameless.
                Serial.printf("[vendor] packet=%s seen=%s %02X:%02X:%02X:%02X:%02X:%02X rssi=%d n=%lu %lus best=%d name=\"%s\"\n",
                              pk[0] ? pk : "-", sn[0] ? sn : "-",
                              mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], rssi,
                              (unsigned long)v->n, (unsigned long)((nowMs - v->firstMs) / 1000),
                              (int)v->best, advName);
            }
        }
    }
#endif
#ifdef ACAB_DIAG
    // Ground-truth trace (bench/drive builds only): one line per advert, matched or not, with
    // the decoded local name if the advert carries one (AD 0x08/0x09) - the nRF-Connect-style name.
    // This is the SHARED path, so it fires for BOTH the S3's own scan (oui-spy) AND the nRF-
    // forwarded adverts (dual-radio board over UART). There is deliberately NO diag block left in
    // AcabAdvCallbacks::onResult: the capture envs that define ACAB_DIAG clear cfg.enableBLE, so
    // that callback is never installed and anything logged from it would be dead code.
    // Scan-response-only names appear here only in a -DACAB_ACTIVE_SCAN capture build (RF-loud).
    {
#ifdef ACAB_CAPTURE_BUILD
        // Candidate annotations add useful context, but raw evidence still comes first. This holds
        // the full hex for a 255-byte scanner payload plus the longest candidate preamble. If a
        // future scanner forwards more, the line says exactly how many bytes were retained.
        char line[768];
#else
        char line[240];
#endif
        int p;
#ifdef ACAB_CAPTURE_BUILD
        if (alprCandidate) {
            p = snprintf(line, sizeof(line),
                         "[ble] %02X:%02X:%02X:%02X:%02X:%02X rssi=%d name=\"%s\" "
                         "note=\"vendor prefix candidate; product unknown\" "
                         "addr_type=unknown candidate=\"%s/%s/%u\" adv=",
                         mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], rssi, advName,
                         alprCandidate->tag,
                         acabAlprCandidateRegistryLabel(alprCandidate->registry),
                         (unsigned)alprCandidate->prefixBits);
        } else
#endif
        {
            p = snprintf(line, sizeof(line),
                         "[ble] %02X:%02X:%02X:%02X:%02X:%02X rssi=%d name=\"%s\" adv=",
                         mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], rssi, advName);
        }
        size_t used = p > 0 ? (size_t)p : 0;
        if (used >= sizeof(line)) used = sizeof(line) - 1;
        const size_t rawRoom = sizeof(line) - 1 - used;
        const size_t truncNoteRoom = 64;
        size_t shown = payload ? plen : 0;
        if (shown > rawRoom / 2)
            shown = rawRoom > truncNoteRoom ? (rawRoom - truncNoteRoom) / 2 : 0;
        static const char HEX_DIGIT[] = "0123456789ABCDEF";
        for (size_t k = 0; k < shown; k++) {
            line[used++] = HEX_DIGIT[payload[k] >> 4];
            line[used++] = HEX_DIGIT[payload[k] & 0x0f];
        }
        line[used] = 0;
        if (shown < plen)
            snprintf(line + used, sizeof(line) - used,
                     " [adv_truncated shown=%lu total=%lu]",
                     (unsigned long)shown, (unsigned long)plen);
        Serial.println(line);
        // "Pigvision" is a candidate Flock BLE name we have not field-confirmed yet, so it is
        // deliberately NOT in the production name table (FLOCK_NAME_PATTERNS, flock_signatures.h).
        // Flag it loudly so a bracketed capture next to a real unit is the signal to promote it.
        // This lives on the SHARED funnel, not in AcabAdvCallbacks::onResult where it started: the
        // only envs that define ACAB_DIAG are the dual-radio capture builds, and those clear
        // cfg.enableBLE (the nRF does the BLE scanning), so the callback is never installed and the
        // marker could not fire in any checked-in configuration. Reuses advName, parsed once above,
        // so the check costs no second payload walk and no per-advert allocation.
        if (acabAsciiCiContains(advName, "pigvision"))
            Serial.printf("[ble] *** PIGVISION CANDIDATE *** %02X:%02X:%02X:%02X:%02X:%02X rssi=%d name=\"%s\"\n",
                          mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], rssi, advName);
    }
#endif
    AcabDetection d;
    // Try most-specific first: drone (standardised) -> Flock -> tracker -> glasses -> Axon, then
    // the broad Motorola/LE-gear OUI last so it never preempts a real match. The || chain
    // short-circuits at the first match, preserving that priority (only the winner fills `d`).
    bool matched = droneClassifyBLE(mac, payload, plen, rssi, &d)
                || flockClassifyBLE(mac, payload, plen, rssi, &d)
                || trackerClassifyBLE(mac, payload, plen, rssi, &d)
                || glassesClassifyBLE(mac, payload, plen, rssi, &d)
                || axonClassifyBLE(mac, payload, plen, rssi, &d)
                || policeClassifyBLE(mac, payload, plen, rssi, &d);
#ifdef ACAB_CAPTURE_BUILD
    // Ground-truth marker window (see acabScannerMark). Placed HERE, after the chain, so the
    // summary can report which shipping classifier claimed the device - "classifier=none beside a
    // confirmed vendor identifier" is precisely the row that justifies a new signature, and
    // "classifier=Body camera" is the row that says one already exists.
    if (payload && plen) {
        // advName may run longer than the mark table's 24-byte field; acabMarkNote clamps on
        // copy, and the sanitizer maps bytes 1:1, so the stored prefix is identical either way.
        markNote(mac, rssi, advName, vendorHit, vendorSol, matched,
                 matched ? (uint8_t)d.type : (uint8_t)0xFF);
    }
#endif
    // Watchlist (AFTER the built-in signatures so a real match keeps its specific type,
    // BEFORE desert): a user-starred MAC alerts even with no signature. Synthesize a
    // ACAB_WATCHED hit and run it through the normal pipeline. Carry the advert name.
    if (!matched && isWatched(mac)) {
        acabInit(&d, ACAB_WATCHED, SRC_BLE, mac, (int16_t)rssi);
        d.method     = M_WATCHLIST;   // exact-MAC user rule; NOT M_OUI, so durability leaves it at 100
        d.confidence = 100;
        acabBleAdvName(payload, plen, d.name, sizeof(d.name));
        matched = true;
    }
    // Our own sibling board, if any: drop Desert's nearby-device row for it before it is delivered.
    // Deliberately AFTER the whole signature chain and the watchlist, so a device that merely
    // names itself "beacon" is still fully classified by every real signature and can still be
    // starred; this only suppresses the generic Desert row. Desert (LAST) catches every remaining
    // device as a generic "nearby device", and the sibling test reads the name Desert already
    // parsed, so an unmatched advert with Desert off pays no name walk at all. See isSiblingName().
    if (!matched && (!desertClassifyBLE(mac, payload, plen, rssi, &d, addrType) ||
                     isSiblingName(d.name))) return;
    // The BLE mfg company ID (SIG assigned #) rides in the advert payload, MAC-independent, so
    // stamp it on whatever matched (read only after a match: most adverts match nothing). It's the
    // field the glasses/tracker detectors key on; surfacing it lets the app show/log why a device
    // did (or didn't) classify.
    if (const uint16_t companyId = acabBleCompanyId(payload, plen)) d.companyId = companyId;
    // The controller's address type outranks the byte test acabInit ran: a resolvable private
    // address has the 0x02 bit clear, so this is the only way randomAddr ever turns true for
    // the rotating BLE addresses that walk through every per-matcher OUI guard, and the only
    // way acabApplyDurability (in handleDetection) can cap such an OUI-only hit. The rule
    // itself lives in acabNoteBleAddrType (detection.h), the single owner.
    acabNoteBleAddrType(&d, addrType);
    handleDetection(d);
}

// NimBLE 2.x: renamed class, const device, vector payload; the no-duplicate-filter scan still gets
// onResult once per advert.
#if ACAB_NIMBLE2
class AcabAdvCallbacks : public NimBLEScanCallbacks {
public:
    void onResult(const NimBLEAdvertisedDevice* dev) override {
#else
class AcabAdvCallbacks : public NimBLEAdvertisedDeviceCallbacks {
public:
    void onResult(NimBLEAdvertisedDevice* dev) override {
#endif
        // NimBLE keeps the address little-endian and getNative() points at a
        // temporary, so copy it AND flip to human order (mac[0] = OUI byte), which
        // is what our OUI tables expect.
        NimBLEAddress addr = dev->getAddress();
#if ACAB_NIMBLE2
        const uint8_t* nat = addr.getVal();
#else
        const uint8_t* nat = addr.getNative();
#endif
        if (!nat) return;
        uint8_t mac[6];
        for (int i = 0; i < 6; i++) mac[i] = nat[5 - i];

        int rssi = dev->getRSSI();
#if ACAB_NIMBLE2
        const std::vector<uint8_t>& adv = dev->getPayload();
        const uint8_t* payload = adv.data();
        size_t         plen    = adv.size();
#else
        uint8_t* payload = dev->getPayload();
        size_t   plen    = dev->getPayloadLength();
#endif

        // No diag here: the "[ble] ... name=... adv=..." line and the Pigvision marker live in the
        // shared acabScannerIngestBLE, which also covers the dual-radio UART path. ACAB_DIAG is set
        // only by the dual-radio capture envs, which clear cfg.enableBLE, so this never runs there.

        // The controller's address type, straight off the advertising report (TxAdd). NimBLE
        // encodes it as BLE_ADDR_PUBLIC (0) / BLE_ADDR_RANDOM (1) plus the *_ID variants for
        // resolved identity addresses (2 / 3); bit 0 is the public/random flag in all four, and
        // an identity address reported with bit 0 set was still received on a random address.
        // This is the ONLY place the type is known: the dual-radio UART line has no field for
        // it, so beacon-board adverts arrive at the funnel as ACAB_BLE_ADDR_UNKNOWN.
        const AcabBleAddrType addrType = (dev->getAddressType() & 0x01) ? ACAB_BLE_ADDR_RANDOM
                                                                        : ACAB_BLE_ADDR_PUBLIC;

        // Hand the advert to the shared classifier chain (kept in one place so the
        // dual-radio UART path runs the exact same detectors).
        acabScannerIngestBLE(mac, payload, plen, rssi, addrType);
    }
};

static void bleScanTask(void*) {
    for (;;) {
        if (gScan && gBleEnabled) {
#if ACAB_NIMBLE2
            gScan->getResults(2000, false);   // 2.x start() is in ms and async; this blocks 2 s
#else
            gScan->start(2, false);   // 2 s windows, then clear results and go again
#endif
            gScan->clearResults();
        } else {
            vTaskDelay(pdMS_TO_TICKS(200));
        }
        vTaskDelay(pdMS_TO_TICKS(50));
    }
}

// ---------------------------------------------------------------------------
// WiFi
// ---------------------------------------------------------------------------
#ifdef ACAB_CAPTURE_BUILD
// Bench diagnostic: log every beacon / probe-response (BSSID + SSID + RSSI), so a
// field test next to a pole-mounted camera can spot its WiFi presence, if any.
// Parsing + serial run off the promiscuous callback via a queue and task.
// The first 33 bytes still hold every legal SSID. Capture-only annotations need enough room to
// state the evidence boundary in the log itself: vendor prefix candidate, product unknown.
struct WifiDiagItem { uint8_t bssid[6]; int8_t rssi; char ssid[128]; };
static QueueHandle_t gWifiDiagQ = nullptr;

// EVERY diagnostic enqueue goes through wifiDiagPush so a full queue is COUNTED, never silently
// swallowed. xQueueSend(..., 0) drops on a full queue by design, because the promiscuous
// callback must not block; the cost is that loss is invisible at the point it happens. That
// matters now: the capture build logs every probe request, which is a large step up in queue
// pressure, and "nothing appeared in the capture" is only evidence of absence if the log can
// also say nothing was dropped. The [diag] line reports both counters.
static volatile uint32_t gWifiDiagSent = 0;
static volatile uint32_t gWifiDiagDropped = 0;
static inline void wifiDiagPush(const WifiDiagItem& it) {
    if (!gWifiDiagQ) return;
    if (xQueueSend(gWifiDiagQ, &it, 0) == pdTRUE) gWifiDiagSent++;
    else                                          gWifiDiagDropped++;
}
uint32_t acabScannerWifiDiagDropped() { return gWifiDiagDropped; }
uint32_t acabScannerWifiDiagSent()    { return gWifiDiagSent; }
static void wifiDiagTask(void*) {
    WifiDiagItem it;
    for (;;)
        if (xQueueReceive(gWifiDiagQ, &it, portMAX_DELAY) == pdTRUE)
            Serial.printf("[wifi] %02X:%02X:%02X:%02X:%02X:%02X rssi=%d ssid=\"%s\"\n",
                          it.bssid[0], it.bssid[1], it.bssid[2], it.bssid[3], it.bssid[4],
                          it.bssid[5], it.rssi, it.ssid);
}

// Registered ALPR-vendor prefixes, capture builds only: exact IEEE widths and a named registrant.
// They never produce a detection.
//
// Data traffic can arrive hundreds of times a second. Keep one record per exact MAC and emit its
// first frame plus one summary every five seconds. The counters remain exact even when output is
// throttled, and alpr_full on the [diag] heartbeat says when the distinct-device count is only a
// floor. Management frames also pass through this throttle because the ordinary [wifi] line still
// preserves every beacon/probe; the extra ALPR line is an index, not the evidence itself.
struct AlprWifiRec {
    uint8_t  mac[6];
    uint32_t count;
    uint32_t data;
    uint32_t mgmt;
    uint16_t subtypes;
    int8_t   best;
    uint8_t  addrMask;
    uint32_t lastLogMs;
    bool     used;
};
static const size_t ALPR_WIFI_MAX = 24;
static const uint32_t ALPR_WIFI_LOG_EVERY_MS = 5000;
static AlprWifiRec gAlprWifi[ALPR_WIFI_MAX];

uint32_t acabScannerAlprCandidateMacs() {
    return gAlprCandidateMacs.load();
}
uint32_t acabScannerAlprCandidateTableFull() { return gAlprCandidateTableFull.load(); }

static AlprWifiRec* alprWifiFind(const uint8_t mac[6]) {
    AlprWifiRec* freeSlot = nullptr;
    for (size_t i = 0; i < ALPR_WIFI_MAX; i++) {
        if (gAlprWifi[i].used && memcmp(gAlprWifi[i].mac, mac, 6) == 0) return &gAlprWifi[i];
        if (!gAlprWifi[i].used && !freeSlot) freeSlot = &gAlprWifi[i];
    }
    if (!freeSlot) { gAlprCandidateTableFull++; return nullptr; }
    memset(freeSlot, 0, sizeof(*freeSlot));
    memcpy(freeSlot->mac, mac, 6);
    freeSlot->best = -127;
    freeSlot->used = true;
    gAlprCandidateMacs++;
    return freeSlot;
}

static bool alprWifiNote(const uint8_t mac[6], uint8_t addressMask, bool data,
                         uint8_t frameControl, int rssi) {
    const AcabAlprCandidate* candidate = acabAlprCandidateMatch(mac);
    if (!candidate) return false;
    gAlprCandidateWifiSeen++;

    AlprWifiRec* rec = alprWifiFind(mac);
    const uint32_t nowMs = millis();
    bool emit = false;
    if (rec) {
        rec->count++;
        if (data) rec->data++;
        else {
            rec->mgmt++;
            rec->subtypes |= (uint16_t)(1u << ((frameControl >> 4) & 0x0f));
        }
        if ((int8_t)rssi > rec->best) rec->best = (int8_t)rssi;
        rec->addrMask |= addressMask;
        emit = (rec->count == 1) || (nowMs - rec->lastLogMs >= ALPR_WIFI_LOG_EVERY_MS);
        if (emit) rec->lastLogMs = nowMs;
    } else {
        // A full table must not make the untracked device the loudest one in the log. Throttle the
        // warning itself.
        static uint32_t fullLastMs = 0;
        if (nowMs - fullLastMs >= ALPR_WIFI_LOG_EVERY_MS) {
            fullLastMs = nowMs;
            WifiDiagItem it; memcpy(it.bssid, mac, 6); it.rssi = (int8_t)rssi;
            snprintf(it.ssid, sizeof(it.ssid),
                     "vendor prefix candidate TABLEFULL product unknown dropped=%lu",
                     (unsigned long)gAlprCandidateTableFull.load());
            wifiDiagPush(it);
        }
    }
    if (emit) {
        WifiDiagItem it; memcpy(it.bssid, mac, 6); it.rssi = (int8_t)rssi;
        snprintf(it.ssid, sizeof(it.ssid),
                 "vendor prefix candidate %s/%s/%u product unknown n=%lu d=%lu m=%lu "
                 "st=%04X best=%d a=%X",
                 candidate->tag, acabAlprCandidateRegistryLabel(candidate->registry),
                 (unsigned)candidate->prefixBits, (unsigned long)rec->count,
                 (unsigned long)rec->data, (unsigned long)rec->mgmt,
                 (unsigned)rec->subtypes, (int)rec->best, (unsigned)rec->addrMask);
        wifiDiagPush(it);
    }
    return true;
}

// Inspect every address the delivered 802.11 header actually carries. addr2 is the transmitter on
// management frames; on data frames the candidate can be addr1, addr2, addr3, or addr4 depending
// on ToDS/FromDS. The log's a= mask preserves where it matched instead of pretending every address
// was the source. Repeated copies of the same MAC in one header count once, while their complete
// union of address-field roles is retained.
static bool alprWifiScanAddresses(const uint8_t* frame, size_t len, bool data, int rssi) {
    if (!frame || len < 24) return false;
    const uint8_t* addr[4] = { frame + 4, frame + 10, frame + 16, nullptr };
    size_t count = 3;
    if (data && len >= 30 && (frame[1] & 0x03) == 0x03) addr[count++] = frame + 24;
    bool any = false;
    for (size_t i = 0; i < count; i++) {
        bool duplicate = false;
        for (size_t j = 0; j < i; j++)
            if (memcmp(addr[i], addr[j], 6) == 0) { duplicate = true; break; }
        if (duplicate) continue;
        uint8_t addressMask = 0;
        for (size_t j = i; j < count; j++)
            if (memcmp(addr[i], addr[j], 6) == 0) addressMask |= (uint8_t)(1u << j);
        if (alprWifiNote(addr[i], addressMask, data, frame[0], rssi)) any = true;
    }
    return any;
}
#endif

// Compute + install the promiscuous frame filter. Production is MGMT-only (beacons + probe
// req/resp): data frames are a firehose whose CPU + 2.4GHz-coexistence cost we refuse to pay
// by default. We widen to DATA ONLY when the network-camera opt-in is on (its source-MAC OUI
// match needs data frames) or in a capture build. When the opt-in is off the driver never
// delivers a data frame at all, so the OFF path is genuinely zero-cost. Callable at runtime:
// netcamSetEnabled() invokes acabScannerRefreshWifiFilter() on every flip.
static void applyWifiPromiscFilter() {
    wifi_promiscuous_filter_t pf;
    uint32_t mask = WIFI_PROMIS_FILTER_MASK_MGMT;
    if (netcamIsEnabled()) mask |= WIFI_PROMIS_FILTER_MASK_DATA;   // opt-in camera data-frame OUI match
#ifdef ACAB_CAPTURE_BUILD
    mask |= WIFI_PROMIS_FILTER_MASK_DATA;                          // bench: also capture data frames
#endif
    pf.filter_mask = mask;
    esp_wifi_set_promiscuous_filter(&pf);
}

// Stamps the frame's channel once for every wifiRxCallback classifier (their acabInit zeroes it).
static void handleWifiDetection(AcabDetection& d, uint8_t ch) {
    d.channel = ch;
    handleDetection(d);
}

static void IRAM_ATTR wifiRxCallback(void* buf, wifi_promiscuous_pkt_type_t type) {
    if (!gWifiEnabled) return;
    wifi_promiscuous_pkt_t* pkt = (wifi_promiscuous_pkt_t*)buf;
    const uint8_t* payload = pkt->payload;
    int len  = pkt->rx_ctrl.sig_len;
    int rssi = pkt->rx_ctrl.rssi;
    const uint8_t ch = pkt->rx_ctrl.channel;   // 8 bits on the C5 (5 GHz), 4 on the S3
    if (len < 24) return;

#ifdef ACAB_CAPTURE_BUILD
    // DATA frames: annotate exact-width ALPR vendor prefixes in any address field, and otherwise
    // sample one frame in 300 so the log proves data frames are arriving at all.
    if (type == WIFI_PKT_DATA && gWifiDiagQ) {
        static uint32_t gDataN = 0; gDataN++;
        const bool loggedAnything = alprWifiScanAddresses(payload, (size_t)len, /*data=*/true, rssi);
        if (!loggedAnything && (gDataN % 300) == 0) {   // sample: proves data frames are arriving
            WifiDiagItem it;
            memcpy(it.bssid, payload + 10, 6);    // addr2 = source
            it.rssi = (int8_t)rssi;
            memcpy(it.ssid, "DATA-sample", 12);
            wifiDiagPush(it);
        }
    }
#endif

    // Production data-frame path: the ONLY thing we do with a data frame is the opt-in
    // network-camera OUI match. It is unreachable unless the user turned the toggle on
    // (the filter above is MGMT-only otherwise, so no data frame is ever delivered), and
    // even then the work is one cheap source-MAC OUI compare. We NEVER serial-log a data
    // frame in production (privacy + firehose). netcamClassifyWiFi self-gates on the toggle.
    if (type == WIFI_PKT_DATA) {
        AcabDetection dc;
        if (netcamClassifyWiFi(payload, len, /*isDataFrame=*/true, rssi, &dc)) handleWifiDetection(dc, ch);
        return;   // data frames never fall through to the mgmt classifiers
    }
    if (type != WIFI_PKT_MGMT) return;
    gWifiSeen++;

#ifdef ACAB_CAPTURE_BUILD
    // probe request (0x40): addr2 is the prober. EVERY prober is logged with the SSID it is
    // asking for, Falcon OUIs included: the shipping Falcon probe rule still prints its own
    // [ACAB] line from the sink.
    //
    // Why this is not gated on a known OUI: that gate made the capture build circular. Its whole
    // job is to discover a signature we do NOT have yet, but a client on an unknown OUI could not
    // reach the log at all - the mgmt path below only records beacons and probe-responses (i.e.
    // APs), and a client's data frames only surface through the 1-in-300 "DATA-sample" heartbeat
    // further up. So a camera that associates to a backhaul network, which is what Falcons do
    // (flock_signatures.h), was effectively invisible unless it already matched a signature we
    // had. Field capture 2026-08-07 was read against that blind spot before it was found. Probe
    // requests are chatty, which is the point here and the reason this stays out of shipping
    // builds. Any label written into ssid must never pass for an SSID the air carried (see
    // FLOCK_SSID_FALCON_SUFFIX for what that once cost).
    if (gWifiDiagQ && payload[0] == 0x40) {
        // "PROBE:<ssid>", or "PROBE:*" for the broadcast (wildcard) probe every client
        // sends. SSID IE sits at [24] for a probe request: tag 0x00, len, then the name.
        WifiDiagItem it;
        memcpy(it.bssid, payload + 10, 6);
        it.rssi = (int8_t)rssi;
        memcpy(it.ssid, "PROBE:", 6);
        uint8_t sl = (len >= 26 && payload[24] == 0x00) ? payload[25] : 0;
        if (sl > sizeof(it.ssid) - 7) sl = sizeof(it.ssid) - 7;
        if (sl && 26 + sl <= len) { memcpy(it.ssid + 6, payload + 26, sl); it.ssid[6 + sl] = 0; }
        else                      { it.ssid[6] = '*'; it.ssid[7] = 0; }
        wifiDiagPush(it);
    }
    // Exact-width ALPR vendor-prefix annotations are an independent capture surface. They never
    // short-circuit the generic probe/beacon trace or any shipping classifier below.
    if (gWifiDiagQ) alprWifiScanAddresses(payload, (size_t)len, /*data=*/false, rssi);

    // beacon (0x80) or probe-response (0x50): grab BSSID + SSID for the bench log
    if (gWifiDiagQ && (payload[0] == 0x80 || payload[0] == 0x50) && len >= 38) {
        WifiDiagItem it;
        memcpy(it.bssid, payload + 10, 6);   // addr2 = transmitter / BSSID
        it.rssi = (int8_t)rssi;
        it.ssid[0] = 0;
        uint8_t sl = payload[37];            // SSID IE: tag at [36]==0, len at [37]
        if (payload[36] == 0x00 && sl <= 32 && 38 + sl <= len) {
            memcpy(it.ssid, payload + 38, sl); it.ssid[sl] = 0;
        }
        wifiDiagPush(it);                    // counted; drops on overflow rather than blocking
    }
#endif

    AcabDetection d;
    if (droneClassifyWiFi(payload, len, rssi, &d)) { handleWifiDetection(d, ch); return; }
    if (flockClassifyWiFi(payload, len, rssi, &d)) { handleWifiDetection(d, ch); return; }
    // Axon OUI on a mgmt frame (2026-07-31). Ordered BEFORE the Motorola proxy so that when a
    // frame could satisfy both, the specific named vendor wins over the broad gear guess.
    // In-car video (Axon Fleet) is a WiFi device, so before this an in-car system could only
    // ever land as a generic Nearby Device. Registry-sourced, UNVALIDATED on WiFi - the
    // rationale and the deliberately-lower confidence are documented in axon_detect.h.
    if (axonClassifyWiFi(payload, len, rssi, &d)) { handleWifiDetection(d, ch); return; }
    if (policeClassifyWiFi(payload, len, rssi, &d)) { handleWifiDetection(d, ch); return; }
    // Network-camera OUI on a mgmt frame (BONUS, opt-in): a branded IP camera acting as its
    // own AP (beacon/probe-resp BSSID) or probing (probe-req) shows its vendor OUI here on the
    // mgmt path we already inspect in production. Self-gates on the opt-in, so it is zero-cost
    // when off. The primary camera signal is the data-frame path above.
    if (netcamClassifyWiFi(payload, len, /*isDataFrame=*/false, rssi, &d)) { handleWifiDetection(d, ch); return; }
    // Watchlist (AFTER the built-in signatures, BEFORE desert): a user-starred MAC alerts
    // even with no signature. addr2 (payload+10) is the transmitter address. No name parse
    // is available on this path, so leave it empty. Runs through the normal pipeline.
    {
        const uint8_t* addr2 = payload + 10;
        if (isWatched(addr2)) {
            acabInit(&d, ACAB_WATCHED, SRC_WIFI, addr2, (int16_t)rssi);
            d.method     = M_WATCHLIST;   // exact-MAC user rule; NOT M_OUI, so durability leaves it at 100
            d.confidence = 100;
            handleWifiDetection(d, ch);
            return;
        }
    }
    // Desert mode (LAST): catch every remaining mgmt-frame source as a "nearby device".
    if (desertClassifyWiFi(payload, len, rssi, &d)) { handleWifiDetection(d, ch); return; }
}

// Channel 6 is the OpenDroneID Wi-Fi "social" channel - Remote-ID NAN/beacon
// frames live there, and sky-spy just parks on it for drones. A plain 1..13 sweep
// would sit on ch6 only ~8% of the time and miss a drone we drive past. So this
// sequence comes back to ch6 between every step (~50% dwell) while still touching
// all 13 (and favouring the 1/6/11 non-overlappers). That keeps Flock Wi-Fi
// covered too, since it can sit anywhere.
static const uint8_t WIFI_HOP_SEQ[] = {
    6, 1, 6, 11, 6, 2, 6, 3, 6, 4, 6, 5, 6, 7, 6, 8, 6, 9, 6, 10, 6, 12, 6, 13
};
static const int WIFI_HOP_SEQ_LEN = sizeof(WIFI_HOP_SEQ) / sizeof(WIFI_HOP_SEQ[0]);

#if SOC_WIFI_SUPPORT_5G
// Dual-band chips (env:beacon-c5): every ACAB_WIFI_5G_EVERY full 2.4 GHz sweeps, dwell once on each
// non-DFS channel below (not UNII-4 169-177); a refused channel (return ignored) keeps the previous
// one. Cost (C5 bench gate, plan passed 2026-10-04): 5 GHz takes 9 of 33 steps, ~30% fewer 2.4 GHz
// frames, ch6 ~50% -> 12/33 of steps, ~2% fewer BLE adverts. EVERY=2 cuts the 5 GHz share to ~16%
// (from ~27%), giving back ~40% of the 2.4 GHz loss (Flock WiFi, drone RID); tune on field data.
// The "5 GHz Wi-Fi" footnote (iOS SettingsView radiosCard, Android DeviceScreen radiosContent) and
// q-capabilities in both faq-content.json assume 1 ("each Wi-Fi sweep" / "on every sweep",
// "about 30%"): change all four.
static const uint8_t WIFI_HOP_SEQ_5G[] = { 36, 40, 44, 48, 149, 153, 157, 161, 165 };
#ifndef ACAB_WIFI_5G_EVERY
#define ACAB_WIFI_5G_EVERY 1
#endif
// App toggle {"wifi5"}: false skips the pass. Default on (bench-gated); restoreWifiEco loads "w5".
static volatile bool gWifi5 = true;
#endif

// The finder focus learns its camera's channel for ACAB_FOCUS_LEARN_US before the hop sits on it
// (focus_gate.h), so the window must span one whole sweep, or the pin could commit before the hop
// had visited the camera's own channel. One second of margin for the channel-switch overhead.
#if SOC_WIFI_SUPPORT_5G
static_assert(ACAB_FOCUS_LEARN_US >= 1000ULL * WIFI_HOP_INTERVAL_MS *
                  (WIFI_HOP_SEQ_LEN * ACAB_WIFI_5G_EVERY + sizeof(WIFI_HOP_SEQ_5G)) + 1000000ULL,
              "raise ACAB_FOCUS_LEARN_US (focus_gate.h) to cover one Wi-Fi sweep");
#else
static_assert(ACAB_FOCUS_LEARN_US >= 1000ULL * WIFI_HOP_INTERVAL_MS * WIFI_HOP_SEQ_LEN + 1000000ULL,
              "raise ACAB_FOCUS_LEARN_US (focus_gate.h) to cover one Wi-Fi sweep");
#endif

// WiFi eco: seconds of promiscuous-OFF sleep inserted after each full channel sweep. 0 = off
// (continuous). Only 0/3/7/15 are offered; the setter snaps a stray value to the ladder so a bad
// write can't make a weird duty cycle. See the header for the tradeoff.
static volatile int gWifiEcoSec = 0;
static const char* WIFI_ECO_NS = "acab-wifi";
void acabScannerSetWifiEco(int sec) {
    int v = (sec <= 0) ? 0 : (sec <= 5) ? 3 : (sec <= 11) ? 7 : 15;
    gWifiEcoSec = v;
    Preferences p; p.begin(WIFI_ECO_NS, false); p.putInt("eco", v); p.end();
}
int acabScannerWifiEco() { return gWifiEcoSec; }
#if SOC_WIFI_SUPPORT_5G
// Eco's namespace; writes on change vs NVS (not gWifi5), so a set before restoreWifiEco persists.
void acabScannerSetWifi5(bool on) {
    gWifi5 = on;
    Preferences p; p.begin(WIFI_ECO_NS, false);
    if (p.getBool("w5", true) != on) p.putBool("w5", on);
    p.end();
}
bool acabScannerWifi5() { return gWifi5; }
#endif
static void restoreWifiEco() {
    Preferences p; p.begin(WIFI_ECO_NS, true); gWifiEcoSec = p.getInt("eco", 0);
#if SOC_WIFI_SUPPORT_5G
    gWifi5 = p.getBool("w5", true);
#endif
    p.end();
#ifdef ACAB_CAPTURE_BUILD
    // Announce the mismatch once, in the capture log itself, so an operator who sees the app
    // report eco>0 knows why the RX never actually sleeps (see wifiHopTask).
    if (gWifiEcoSec > 0)
        Serial.printf("[capture] stored wifiEco=%ds IGNORED - capture builds never sleep the WiFi RX\n",
                      (int)gWifiEcoSec);
#endif
}

static void wifiHopTask(void*) {
    int idx = 0;
    uint8_t pinned = 0;   // the channel a finder focus holds the hop on; 0 = hopping
    for (;;) {
        // Finder focus (focus_gate.h): once the focused camera's strongest channel is learned, sit on
        // it until the focus ends. The whole Wi-Fi receiver stays there, so nothing on any other
        // channel is heard meanwhile; BLE is untouched. Hopping resumes where it left off.
        if (const uint8_t pin = focusPinChannel()) {
            if (pin != pinned) { esp_wifi_set_channel(pin, WIFI_SECOND_CHAN_NONE); pinned = pin; }
            vTaskDelay(pdMS_TO_TICKS(WIFI_HOP_INTERVAL_MS));
            continue;
        }
        pinned = 0;
        esp_wifi_set_channel(WIFI_HOP_SEQ[idx], WIFI_SECOND_CHAN_NONE);
        idx++;
        if (idx >= WIFI_HOP_SEQ_LEN) {
            idx = 0;
#if SOC_WIFI_SUPPORT_5G
            // Dwell on the 2.4 GHz channel just set, then on each 5 GHz one (the bottom delay is
            // the last one's dwell). gWifi5 is re-read per channel, so off applies at the next
            // one; an aborted pass parks on WIFI_HOP_SEQ[0] for that bottom delay.
            static uint32_t sweeps = 0;
            if (gWifi5 && ++sweeps % ACAB_WIFI_5G_EVERY == 0) {
                for (uint8_t ch : WIFI_HOP_SEQ_5G) {
                    vTaskDelay(pdMS_TO_TICKS(WIFI_HOP_INTERVAL_MS));
                    if (!gWifi5) { esp_wifi_set_channel(WIFI_HOP_SEQ[0], WIFI_SECOND_CHAN_NONE); break; }
                    esp_wifi_set_channel(ch, WIFI_SECOND_CHAN_NONE);
                }
            }
#endif
            // A full channel sweep just finished. If eco is on, drop the WiFi RX for
            // gWifiEcoSec before the next sweep - this is where the battery is saved (the
            // promiscuous RX is the board's biggest single draw). BLE keeps running throughout.
            // Skip while the WiFi toggle is off (its own promiscuous(false) owns the radio then),
            // and re-check both flags every 100ms so a config change interrupts the sleep early.
#ifdef ACAB_CAPTURE_BUILD
            // Capture builds never sleep the receiver. The NVS eco level survives the
            // reflash from a shipping image, and honoring it here would punch eco-sized
            // holes in the exact firehose this build exists to record. The stored value
            // is left alone (and still shows in the app) for the shipping image later.
            const int eco = 0;
#else
            int eco = gWifiEcoSec;
#endif
            // No eco sleep while a finder focus is live: a hunt is attended and short, and its
            // learn sweep (focus_gate.h) must not spend its window asleep.
            if (eco > 0 && gWifiEnabled && !gFocusOn) {
                if (gWifiModeMux) xSemaphoreTake(gWifiModeMux, portMAX_DELAY);
                const bool shouldSleep = gWifiEnabled && gWifiEcoSec > 0;
                if (shouldSleep) esp_wifi_set_promiscuous(false);
                if (gWifiModeMux) xSemaphoreGive(gWifiModeMux);
                if (!shouldSleep) continue;
                uint32_t until = millis() + (uint32_t)eco * 1000;
                while ((int32_t)(millis() - until) < 0 && gWifiEcoSec > 0 && gWifiEnabled && !gFocusOn)
                    vTaskDelay(pdMS_TO_TICKS(100));
                // The app toggle may have run after the loop condition was last read. Holding
                // the same mutex for the final check plus driver call makes the desired flag
                // and actual radio state one transition: eco can never re-arm over WiFi-off.
                if (gWifiModeMux) xSemaphoreTake(gWifiModeMux, portMAX_DELAY);
                if (gWifiEnabled) esp_wifi_set_promiscuous(true);
                if (gWifiModeMux) xSemaphoreGive(gWifiModeMux);
            }
        }
        vTaskDelay(pdMS_TO_TICKS(WIFI_HOP_INTERVAL_MS));
    }
}

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------
AcabScannerConfig acabScannerDefaults() {
    AcabScannerConfig c;
    c.enableBLE        = true;
    c.enableWiFi       = true;
    c.bleDeviceName    = "ACAB";
    return c;
}

bool acabScannerBlockCaptureForOwnerSession() {
    // Reserve the det_log epoch first, then publish NO admissible scanner token while prior-owner
    // GPS/config privacy preparation runs. An item queued in either publication window is refused:
    // before this store det_log is already blocked; afterward its claim carries the zero sentinel.
    const uint32_t nextAdmissionEpoch = detLogBlockCaptureForOwnerSession();
    portENTER_CRITICAL(&gDedupMux);
    gPendingAdmissionEpoch = nextAdmissionEpoch;
    gAdmissionEpoch = 0;
    portEXIT_CRITICAL(&gDedupMux);
    return nextAdmissionEpoch != 0;
}

bool acabScannerAdmitCaptureForOwnerSession() {
    uint32_t pending;
    portENTER_CRITICAL(&gDedupMux);
    pending = gPendingAdmissionEpoch;
    portEXIT_CRITICAL(&gDedupMux);
    if (pending == 0 || !detLogAdmitCaptureForOwnerSession(pending)) return false;

    // det_log is now open for this exact owner token. Publish it only after the service has made
    // gConnected=true; a claim stamped in the tiny window before this store still carries 0 and
    // is discarded rather than inheriting pre-authentication GPS/state.
    portENTER_CRITICAL(&gDedupMux);
    if (gPendingAdmissionEpoch != pending) {
        gAdmissionEpoch = 0;
        portEXIT_CRITICAL(&gDedupMux);
        return false;
    }
    gAdmissionEpoch = pending;
    gPendingAdmissionEpoch = 0;
    portEXIT_CRITICAL(&gDedupMux);
    return true;
}

// Finish the two-phase disconnect boundary: publish the already-reserved away-session epoch and
// bump the generation so the next sighting of every device buffers once more. onDisconnect calls
// Block before publishing connection teardown, then calls this only after GPS/replay/key cleanup.
bool acabScannerReArmCapture(volatile bool* ownerCaptureBlocked) {
    if (!ownerCaptureBlocked) return false;
    uint32_t pending;
    portENTER_CRITICAL(&gDedupMux);
    pending = gPendingAdmissionEpoch;
    portEXIT_CRITICAL(&gDedupMux);

    // Ordinarily Block already advanced det_log and left this exact token closed. Admit it only
    // after all link-owned state has been torn down. The fallback repairs a failed/missing reserve
    // without ever treating an unchanged token as live; both det_log calls return a zero/failure
    // sentinel if their owner-delivery or flash-state lock cannot be acquired.
    uint32_t nextAdmissionEpoch = 0;
    if (pending != 0) {
        if (detLogAdmitCaptureForOwnerSession(pending)) nextAdmissionEpoch = pending;
    } else {
        nextAdmissionEpoch = detLogAdvanceCaptureEpoch();
    }

    // Scanner ingest takes this same lock when it snapshots capture generation + admission epoch.
    // Publishing both together closes the old race: nothing can claim the NEW away generation
    // while connected still reads true, receive NOT_ARMED, and stay consumed for the away session.
    bool published = false;
    portENTER_CRITICAL(&gDedupMux);
    gCaptureGen++;
    if (gPendingAdmissionEpoch == pending) {
        gAdmissionEpoch = nextAdmissionEpoch;
        gPendingAdmissionEpoch = 0;
        if (nextAdmissionEpoch != 0) {
            // This store must remain inside gDedupMux and AFTER both publications. Radio ingest
            // uses the same lock, so it cannot claim the new generation until the service-side
            // connected gate is false as well. On failure the caller's true value is untouched.
            *ownerCaptureBlocked = false;
            published = true;
        }
    } else {
        // A superseding owner boundary is not expected because NimBLE serializes its callbacks,
        // but never publish a completion against the wrong reservation if that invariant changes.
        gAdmissionEpoch = 0;
    }
    portEXIT_CRITICAL(&gDedupMux);
    return published;
}

// Single-writer discipline for the co-processor UART line stream. gCmdSink lines are emitted
// from the NimBLE host task (S0/S1 via config writes) AND the loop task (the
// deferred ignore mirror below, otaQuiesce's radio restore via the OTA watchdog), and two
// tasks inside Serial1.println at once can interleave bytes mid-line. Held per line only.
static SemaphoreHandle_t gCmdSinkMux = nullptr;
static void cmdSinkLine(const char* line) {
    if (!gCmdSink) return;
    if (gCmdSinkMux) xSemaphoreTake(gCmdSinkMux, portMAX_DELAY);
    gCmdSink(line);
    if (gCmdSinkMux) xSemaphoreGive(gCmdSinkMux);
}

// Deferred nRF ignore-list mirror (dual-radio). acabScannerSetIgnoreList runs inside the GATT
// config-write callback on the NimBLE host task, and streaming one paced 'IA' line per MAC
// there stalled every GATT op ~300ms on a full 256-entry list (the apps re-push the whole
// list on every single toggle). The commit now snapshots the sorted list here (its own buffer:
// gMacSortScratch is reused by the watchlist path) and acabScannerMirrorTick streams it from
// the loop task. A re-commit mid-stream atomically replaces the snapshot and restarts with a
// fresh 'IC', so a quick ignore-then-unignore never leaves the nRF filtering (= not
// forwarding) a MAC the user just un-ignored.
static uint8_t       gMirrorList[ACAB_IGNORE_MAX][6];
static int           gMirrorCount  = 0;
static int           gMirrorPos    = -1;    // -1 = 'IC' not yet sent; else next gMirrorList index
static volatile bool gMirrorActive = false;
static portMUX_TYPE  gMirrorMux    = portMUX_INITIALIZER_UNLOCKED;
static const int     MIRROR_LINES_PER_TICK = 8;   // ~160B/pass: well inside the nRF's 2KB ring

// Pump the deferred mirror: a few lines per loop pass (via acabBleDrainTick). No-op unless a
// commit is in flight, so single-radio builds pay one flag test.
void acabScannerMirrorTick() {
    if (!gCmdSink || !gMirrorActive) return;
    for (int i = 0; i < MIRROR_LINES_PER_TICK; i++) {
        bool ic = false, ia = false;
        uint8_t mac[6];
        portENTER_CRITICAL(&gMirrorMux);
        if (gMirrorActive) {
            if (gMirrorPos < 0)                 { ic = true; gMirrorPos = 0; }
            else if (gMirrorPos < gMirrorCount) { memcpy(mac, gMirrorList[gMirrorPos], 6); gMirrorPos++; ia = true; }
            else                                gMirrorActive = false;   // snapshot fully mirrored
        }
        portEXIT_CRITICAL(&gMirrorMux);
        if (ic) cmdSinkLine("IC");
        else if (ia) {
            char line[24];
            snprintf(line, sizeof(line), "IA %02X%02X%02X%02X%02X%02X",
                     mac[0], mac[1], mac[2], mac[3], mac[4], mac[5]);
            cmdSinkLine(line);
        } else return;
        // pace the burst: a back-to-back 256-line stream can outrun the nRF's 2 KB RX
        // ring before its loop drains it. delay(1) opens a wire gap between lines;
        // Serial1.flush() would NOT help (it only waits on local TX, adds no gap).
        delay(1);
    }
}

// Publish the co-processor's ignore mirror as (ignore MINUS watch).
//
// WHY THE SUBTRACTION. handleDetection() lets a starred MAC through even when it is also on the
// ignore list ("watchlist beats the ignore drop"). On the SHIPPING dual-radio board that rule was
// unreachable for BLE: cfg.enableBLE is false there (the S3 does WiFi only), every advert arrives
// over UART from the nRF, and the nRF drops ignore-listed MACs before forwarding
// (nrf-ble-scan/src/main.cpp scan_callback). The advert never reached the ESP32, so the rule the
// comment describes could never run. Both apps enforce star/ignore exclusivity, which is why this
// never showed up in testing, but the lists persist per-board and are re-pushed per-phone: phone A
// ignoring a MAC and phone B starring it lands both entries on the same board.
//
// Filtering here rather than teaching the nRF about the watchlist keeps the co-processor protocol
// unchanged (no second mirrored list, no nRF reflash) and keeps ONE definition of the rule.
//
// THE SINGLE PUBLISHER. Every write of gMirrorList goes through here, from all THREE callers: both
// list setters (GATT config-write task) and acabScannerResyncCoProc (loop task, on every nRF boot).
// An earlier version of this let the resync path re-seed the mirror from the raw gIgnore list,
// which silently undid the subtraction on every co-processor reset - including the RESET the S3
// pulses in its own setup(), so the filtered mirror was gone before the board finished booting.
//
// LOCKING. The whole merge runs under gIgnoreMux -> gWatchMux -> gMirrorMux, in that order. That
// is a superset of the only nesting the file already had (gIgnoreMux -> gMirrorMux), so the order
// stays globally consistent and there is no deadlock. Building OUTSIDE the muxes and merely
// clearing gMirrorActive first is NOT sufficient: clearing the flag holds off acabScannerMirrorTick
// but not the resync path, which is a second writer of the same buffer on a different task. Every
// caller releases its own list mux before calling, so this cannot self-deadlock. The walk is a
// sorted merge (<=512 six-byte compares, bounded), the same order of magnitude as the 1536-byte
// memcpy the previous code already did with interrupts disabled.
static void publishIgnoreMirror() {
    if (!gCmdSink) return;
    portENTER_CRITICAL(&gIgnoreMux);
    portENTER_CRITICAL(&gWatchMux);
    portENTER_CRITICAL(&gMirrorMux);
    int n = 0, wi = 0;
    for (int i = 0; i < gIgnoreCount && n < ACAB_IGNORE_MAX; i++) {
        while (wi < gWatchCount && memcmp(gWatch[wi], gIgnore[i], 6) < 0) wi++;
        if (wi < gWatchCount && memcmp(gWatch[wi], gIgnore[i], 6) == 0) continue;   // starred: keep forwarding
        memcpy(gMirrorList[n++], gIgnore[i], 6);
    }
    gMirrorCount  = n;
    gMirrorPos    = -1;      // restart: fresh 'IC', then the new snapshot
    gMirrorActive = true;
    portEXIT_CRITICAL(&gMirrorMux);
    portEXIT_CRITICAL(&gWatchMux);
    portEXIT_CRITICAL(&gIgnoreMux);
}

void acabScannerSetIgnoreList(const uint8_t macs[][6], int count) {
    if (count < 0) count = 0;
    if (count > ACAB_IGNORE_MAX) count = ACAB_IGNORE_MAX;
    // sort a scratch copy OFF the lock (qsort must not run with interrupts disabled), then
    // publish it under the mux with one memcpy - same lock cost as before, but the radio
    // path can now binary-search it.
    for (int i = 0; i < count; i++) memcpy(gMacSortScratch[i], macs[i], 6);
    qsort(gMacSortScratch, count, 6, macCmp);
    portENTER_CRITICAL(&gIgnoreMux);
    if (count > 0) memcpy(gIgnore, gMacSortScratch, (size_t)count * 6);
    gIgnoreCount = count;
    portEXIT_CRITICAL(&gIgnoreMux);
    saveIgnoreList();   // persist outside the critical section - NVS writes are slow

    // Dual-radio: mirror the whitelist to the co-processor so it can skip forwarding
    // ignored MACs (the ESP32 still filters them regardless - this only trims UART).
    // DEFERRED to acabScannerMirrorTick (see above): pacing the burst here, on the NimBLE
    // host task, stalled all GATT traffic for the whole stream.
    publishIgnoreMirror();
}

void acabScannerSetWatchList(const uint8_t macs[][6], int count) {
    if (count < 0) count = 0;
    if (count > ACAB_WATCH_MAX) count = ACAB_WATCH_MAX;
    // sort off the lock, then publish under the mux (see acabScannerSetIgnoreList) so the
    // radio path can binary-search the watchlist.
    for (int i = 0; i < count; i++) memcpy(gMacSortScratch[i], macs[i], 6);
    qsort(gMacSortScratch, count, 6, macCmp);
    portENTER_CRITICAL(&gWatchMux);
    if (count > 0) memcpy(gWatch, gMacSortScratch, (size_t)count * 6);
    gWatchCount = count;
    portEXIT_CRITICAL(&gWatchMux);
    saveWatchList();   // persist outside the critical section - NVS writes are slow
    // The watchlist itself is never mirrored: the watch check runs on the ESP32 over the same
    // classifier chain the dual-radio UART path feeds, so a FORWARDED advert is matched regardless.
    // But the ignore mirror is (ignore MINUS watch), so starring a MAC has to rebuild it - else the
    // nRF keeps dropping the advert and it is never forwarded at all. See publishIgnoreMirror().
    publishIgnoreMirror();
}

uint32_t acabScannerTotalDetections() { return gTotal; }
uint32_t acabScannerBleSeen()  { return gBleSeen; }
uint32_t acabScannerWifiSeen() { return gWifiSeen; }
uint32_t acabScannerSinkDropsFirehose()  { return gSinkDropFirehose; }
uint32_t acabScannerSinkDropsSignature() { return gSinkDropSignature; }

// Co-processor (nRF) stats, fed by the dual-radio UART path.
static std::atomic<uint32_t> gCoAdv{0}, gCoFwd{0};
static std::atomic<uint32_t> gCoLastRx{0};   // millis() of the last nRF UART line (0 = never)
static volatile bool gCoScan = false, gHasCo = false;
// Liveness window: the nRF sends a "D" heartbeat every 5s plus adverts, so ~15s of total
// silence means the co-processor radio is dead and the BLE-detection half has gone dark.
static const uint32_t kCoProcTimeoutMs = 15000;
// Startup grace after an S3 boot (millis() from reset). Right after a reboot - most importantly the
// reboot at the END of an OTA - the nRF still has to reset, boot and send its first UART line (the
// S3 pulses its RESET on boot), so gCoLastRx is legitimately 0 for a few seconds. Report the
// co-processor as alive through this window so a normal reboot never flashes the "nRF radio fault"
// banner on a healthy board (it reads as "my device broke" right after an update). Only a nRF still
// silent PAST the grace - one that never came up - is treated as a real fault. 20s comfortably
// covers S3 boot + nRF reset + nRF boot + its 5s heartbeat interval, with margin for untested
// real-PCB timing (erring long here just delays a genuine dead-nRF warning by a few seconds; erring
// short reintroduces the exact false banner we are killing).
static const uint32_t kCoProcBootGraceMs = 20000;
void acabScannerSetCoProcStats(uint32_t a, uint32_t f, bool s) { gCoAdv = a; gCoFwd = f; gCoScan = s; gHasCo = true; }
void     acabScannerNoteCoProcRx()    { gCoLastRx = millis(); }
bool     acabScannerHasCoProc()       { return gHasCo; }
bool     acabScannerCoProcAlive() {
    // A dead nRF used to look alive: gHasCo latched true on the first stats line and never
    // cleared. Gate on recency instead - once heard, going silent past the timeout reads as a fault.
    uint32_t last = gCoLastRx;
    if (!gHasCo || last == 0) {
        // Never heard from the co-processor yet. Hold "alive" through the boot grace so a fresh S3
        // reboot (notably the one at the end of an OTA) does not flash a radio-fault banner while
        // the nRF is still resetting/booting/re-syncing. A nRF that never speaks by the end of the
        // grace is a genuine fault and falls through to false below.
        if (millis() < kCoProcBootGraceMs) return true;
        return false;
    }
    return (millis() - last) <= kCoProcTimeoutMs;
}
uint32_t acabScannerCoProcAdvSeen()   { return gCoAdv; }
uint32_t acabScannerCoProcForwarded() { return gCoFwd; }
bool     acabScannerCoProcScanning()  { return gCoScan; }
void     acabScannerSendCoProcCmd(const char* cmd) { cmdSinkLine(cmd); }

// Re-assert everything the co-processor holds only in RAM. The nRF loses its scan on/off state
// and its whole ignore-list mirror on ANY reset (power blip, WDT, and most visibly a BLE DFU),
// and we used to push both exactly once, so it came back scanning at its default with an empty
// ignore list and nothing ever corrected it. The nRF announces "V<n>" on every boot, so the
// dual-radio UART parser calls this from that branch: cheap, idempotent, and it also covers the
// first boot, where the ignore list is restored from NVS and was never mirrored at all.
// Single-radio builds have no cmd sink, so this is a no-op there.
void acabScannerResyncCoProc() {
    if (!gCmdSink) return;
    cmdSinkLine(gBleEnabled ? "S1" : "S0");   // same line acabScannerSetBLE emits
    // Re-seed the mirror snapshot from the live lists and restart the deferred stream: gMirrorPos
    // = -1 makes acabScannerMirrorTick send a fresh 'IC' and then the paced 'IA' burst from the
    // loop task. Goes through publishIgnoreMirror so the nRF gets (ignore MINUS watch) here too.
    // This used to memcpy the RAW gIgnore list, which re-armed the co-processor to drop starred
    // MACs on every single nRF boot - the filtered mirror never survived to steady state.
    publishIgnoreMirror();
}

uint32_t acabScannerIgnoreCount() { return (uint32_t)gIgnoreCount; }
uint32_t acabScannerWatchCount()  { return (uint32_t)gWatchCount; }

void acabScannerSetBLE(bool on) {
    gBleEnabled = on;
    if (gScan && !on) gScan->stop();    // cut the in-flight 2 s window short
    cmdSinkLine(on ? "S1" : "S0");      // dual-radio: tell the nRF to scan / stop
}
void acabScannerSetWiFi(bool on) {
    if (gWifiModeMux) xSemaphoreTake(gWifiModeMux, portMAX_DELAY);
    gWifiEnabled = on;
    esp_wifi_set_promiscuous(on);        // stop feeding the RX callback at all
    if (gWifiModeMux) xSemaphoreGive(gWifiModeMux);
}
// Recompute + reinstall the promiscuous filter (see applyWifiPromiscFilter). Called by
// netcamSetEnabled() when the camera opt-in flips, so the data-frame firehose is delivered
// only while the toggle is on. Guarded on WiFi being configured: before acabScannerBegin
// (netcam restore/config can run first) there is no promiscuous mode yet, so skip - Begin
// installs the filter from the current toggle state itself.
void acabScannerRefreshWifiFilter() {
    if (!gCfg.enableWiFi) return;
    applyWifiPromiscFilter();
}
bool acabScannerBLEEnabled()  { return gBleEnabled; }
bool acabScannerWiFiEnabled() { return gWifiEnabled; }
bool acabScannerHealthy()     { return gScannerReady; }
void acabScannerSetCmdSink(AcabCmdSink sink) {
    if (sink && !gCmdSinkMux) gCmdSinkMux = xSemaphoreCreateMutex();   // per-line writer lock (see cmdSinkLine)
    gCmdSink = sink;
}

// Bring up both radios per cfg, register the sink, and launch the scanner tasks.
void acabScannerBegin(const AcabScannerConfig& cfg, AcabDetectionSink sink) {
    gScannerReady = false;
    gCfg  = cfg;
    gSink = sink;
    memset(gDedup, 0, sizeof(gDedup));
    memset(gDedupBucket, 0xFF, sizeof(gDedupBucket));   // all buckets empty (-1); no chain refs the zeroed entries
    gTotal = gBleSeen = gWifiSeen = 0;
    gBleEnabled = gWifiEnabled = true;
    restoreWifiEco();   // honor a persisted eco level from the first sweep
    loadIgnoreList();   // restore the persisted whitelist before any frame arrives
    loadWatchList();    // restore the persisted starred-device watchlist too

    // One sink task drains detections from both radios (see SinkItem above).
    //
    // BOTH RETURNS ARE CHECKED, and failure is fatal rather than tolerated. An unchecked failure
    // here is the worst shape this codebase has: a null queue makes every enqueue a silent no-op,
    // and a created queue with no task to drain it fills once and then swallows everything
    // forever - both look exactly like "nothing is out there" to the user, which is the one lie
    // this product must never tell. Announce and restart; do not limp.
    gSinkQ = xQueueCreate(ACAB_SINK_Q_LEN, sizeof(SinkItem));
    if (!gSinkQ) {
        Serial.println("[fatal] sink queue alloc failed - restarting");
        delay(250); ESP.restart();
    }
    // Last core: 1 on the dual-core S3, 0 on the single-core C5 (IDF 5 asserts on a missing core).
    if (xTaskCreatePinnedToCore(sinkTask, "acabSink", 8192, nullptr, 1, nullptr, portNUM_PROCESSORS - 1) != pdPASS) {
        Serial.println("[fatal] sink task create failed - restarting");
        delay(250); ESP.restart();
    }

    if (cfg.enableWiFi) {
        if (!gWifiModeMux) gWifiModeMux = xSemaphoreCreateMutex();
        if (!gWifiModeMux) {
            Serial.println("[fatal] WiFi mode mutex alloc failed - restarting");
            delay(250); ESP.restart();
        }
        WiFi.mode(WIFI_STA);
        WiFi.disconnect();
#if SOC_WIFI_SUPPORT_5G
        // Only after start (else ESP_ERR_WIFI_NOT_STARTED, c5_sniff.c). AUTO = 2.4 + 5 GHz.
        if (esp_wifi_set_band_mode(WIFI_BAND_MODE_AUTO) != ESP_OK)
            Serial.println("[wifi] set_band_mode(AUTO) failed - 5 GHz hop will not receive");
#endif
        esp_wifi_set_promiscuous(true);
        // Install the frame filter: MGMT-only in production, widened to DATA only when the
        // network-camera opt-in is on (or a capture build). netcamRestoreEnabled() already ran
        // in main() before this, so a persisted opt-in is honored from the first frame.
        applyWifiPromiscFilter();
        esp_wifi_set_promiscuous_rx_cb(&wifiRxCallback);
        esp_wifi_set_channel(6, WIFI_SECOND_CHAN_NONE);
        if (xTaskCreatePinnedToCore(wifiHopTask, "acabWifiHop", 4096, nullptr, 1, nullptr, 0) != pdPASS) {
            Serial.println("[fatal] wifi hop task create failed - restarting");
            delay(250); ESP.restart();
        }
#ifdef ACAB_CAPTURE_BUILD
        gWifiDiagQ = xQueueCreate(64, sizeof(WifiDiagItem));
        if (!gWifiDiagQ ||
            xTaskCreatePinnedToCore(wifiDiagTask, "acabWifiDiag", 4096, nullptr, 1, nullptr, 0) != pdPASS) {
            Serial.println("[fatal] wifi diag task create failed - restarting");
            delay(250); ESP.restart();
        }
#endif
    }

    if (cfg.enableBLE) {
        // hush the lib's warnings about zero-length adverts we ignore anyway
        esp_log_level_set("NimBLEAdvertisedDevice", ESP_LOG_NONE);

        gScan = NimBLEDevice::getScan();
#if ACAB_NIMBLE2
        gScan->setScanCallbacks(new AcabAdvCallbacks(), /*wantDuplicates=*/true);
#else
        gScan->setAdvertisedDeviceCallbacks(new AcabAdvCallbacks(), /*wantDuplicates=*/true);
#endif
        // PERF-1: don't RETAIN scanned devices. wantDuplicates=true already feeds the callback
        // every advert (which is all we consume), but the library ALSO stores each distinct
        // device in its results vector; at the default maxResults (0xFF) that vector grows and
        // pins memory over a long session. 0 = keep nothing - the callback consumed it already.
        gScan->setMaxResults(0);
        // PASSIVE scan by default: active scanning transmits a SCAN_REQ (carrying our own
        // address) to every advertiser heard , including the gear being detected , which
        // contradicts the passive product claim. Detectors key on primary-advert payloads;
        // only scan-response device names are lost. Field-capture/dev builds may re-enable
        // with -DACAB_ACTIVE_SCAN (never ship it).
#ifdef ACAB_ACTIVE_SCAN
        gScan->setActiveScan(true);      // CAPTURE BUILD: RF-loud, fingerprintable
#else
        gScan->setActiveScan(false);
#endif
        // MILLISECONDS, not 0.625 ms controller units: NimBLE-Arduino 1.4.x setInterval/setWindow
        // divide by 0.625 (NimBLEScan.cpp), and the 2.x API on beacon-c5 multiplies by 16/10. So
        // this is a 131 ms interval with a 67 ms window, ~51% duty, the 67/131 that
        // docs/radio-coverage.md states. 131 is prime to dodge sync with advertisers.
        gScan->setInterval(131);
        gScan->setWindow(67);     // leaves the shared radio time for WiFi promiscuous RX
        if (xTaskCreatePinnedToCore(bleScanTask, "acabBleScan", 12288, nullptr, 1,
                                    nullptr, portNUM_PROCESSORS - 1) != pdPASS) {
            Serial.println("[fatal] BLE scan task create failed - restarting");
            delay(250); ESP.restart();
        }
    }
    gScannerReady = true;
}
