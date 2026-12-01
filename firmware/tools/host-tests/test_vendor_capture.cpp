// Host regression test for the SIG vendor identifier capture table (vendor_capture.h).
//
// WHY THIS SUITE EXISTS. The vendor table, its group routing and its per-MAC reservation lived
// inside acab_scanner.cpp's ACAB_CAPTURE_BUILD block, which no host test can compile: that
// translation unit needs Arduino, NimBLE, WiFi, Preferences and FreeRTOS. So when the routing was
// rewritten - the `tag[0] == 'A'` inference replaced by an explicit per-row group - the change
// went in with a PlatformIO compile as its only evidence. The decisions moved into a header for
// the same reason sink_claim.h did, and this file is the coverage.
//
// THE BUG THE REWRITE WAS FOR. Routing used to read the tag's first letter: 'A' meant Axon,
// anything else meant Motorola. That held only while the list carried exactly two vendors whose
// names began with different letters. The first row added outside that pair - PCAM-CID, whose tag
// begins with 'P' - would have landed in the MOTOROLA table and incremented moto_ble, the one
// counter whose ZERO is currently a result worth quoting. `scanRealAdverts` below is the anchor
// for that: it scans the PCAM field-shape advert through the live entry points (acabVendorScanAdv,
// then acabVendorGroupMask / acabVendorSlotGroup) and fails if the live routing lands in VG_MOTO.
// `groupRouting` then routes every row, hit alone, and checks it against the row's own group.
//
// Read vendor_capture.h first. Every assertion here maps to a stated decision there.
#include "../../lib/acab_core/vendor_capture.h"
#include <cstdio>
#include <cstring>
#include <cstdint>
#include <string>

static int failures = 0;

static void check(bool ok, const char* what) {
    printf("  %-58s %s\n", what, ok ? "PASS" : "FAIL");
    if (!ok) failures++;
}

// Build an advert buffer from a hex string, the way the drive logs record them.
static size_t fromHex(const char* hex, uint8_t* out, size_t cap) {
    size_t n = 0;
    for (const char* p = hex; p[0] && p[1] && n < cap; p += 2) {
        auto nib = [](char c) -> int {
            if (c >= '0' && c <= '9') return c - '0';
            if (c >= 'a' && c <= 'f') return c - 'a' + 10;
            if (c >= 'A' && c <= 'F') return c - 'A' + 10;
            return -1;
        };
        int hi = nib(p[0]), lo = nib(p[1]);
        if (hi < 0 || lo < 0) break;
        out[n++] = (uint8_t)((hi << 4) | lo);
    }
    return n;
}

// Index of the single row carrying a given (kind, value). Fails the suite if the table stops
// holding exactly one, which is itself worth catching: a duplicated row would double-count.
static int rowIndex(uint8_t kind, uint16_t val) {
    int found = -1;
    for (size_t k = 0; k < VENDOR_BLE_ID_N; k++) {
        if (VENDOR_BLE_ID[k].kind == kind && VENDOR_BLE_ID[k].val == val) {
            if (found >= 0) return -2;   // duplicate
            found = (int)k;
        }
    }
    return found;
}

// The PCAM field shape, taken structurally from the 2026-09-04 drive log and re-synthesised with
// a placeholder name and payload bytes (no captured address is committed here):
//   02 01 06                        flags
//   09 FF 7F08 0A01 <4 varying>     company ID 0x087F, 0x0A 0x01 lead-in, 4 varying bytes
//   0C 09 "PCAM_XXXXXX"             complete local name restating the address
// NOTE the manufacturer structure is length 0x09, which is type + 2 company-ID bytes + the
// 0x0A 0x01 lead-in + FOUR varying bytes. vendor_capture.h's FIELD SHAPE block records the same
// four; the 0x09 length byte is what settles it.
static const char* const PCAM_ADV_HEX = "02010609FF7F080A01AABBCCDD0C095043414D5F414141414141";
static const size_t      PCAM_ADV_LEN = 26;

// ---------------------------------------------------------------------------------------------
// TABLE SHAPE
// ---------------------------------------------------------------------------------------------
static void tableShape() {
    printf("\n== table shape ==\n");

    // The header's two static_asserts (row count, group range) are compile-time, so a host build
    // proves them too - but only if this file actually includes the header, which these runtime
    // restatements make visible.
    check(VENDOR_BLE_ID_N <= sizeof(AcabVendorMask) * 8,
          "the table fits in the AcabVendorMask hit mask (one bit per row)");
    check(VENDOR_BLE_ID_N == 23,
          "the table holds the 23 rows this suite was written against");
    check(VG_N == 6, "there are the 6 groups this suite was written against");

    bool groupsValid = true, tagsValid = true, kindsValid = true, tagsFit = true;
    for (size_t k = 0; k < VENDOR_BLE_ID_N; k++) {
        if (VENDOR_BLE_ID[k].group >= VG_N) groupsValid = false;
        if (!VENDOR_BLE_ID[k].tag || !VENDOR_BLE_ID[k].tag[0]) tagsValid = false;
        if (VENDOR_BLE_ID[k].kind > 1) kindsValid = false;
        // The scanner's packet=/seen= buffers budget 14 bytes per ",tag:XXXX" entry, which is an
        // 8-character tag. A longer one is cut mid-entry on the [vendor] line.
        if (VENDOR_BLE_ID[k].tag && strlen(VENDOR_BLE_ID[k].tag) > 8) tagsFit = false;
    }
    check(groupsValid, "every row names a group below VG_N (restates the static_assert)");
    check(tagsValid,   "every row carries a non-empty tag");
    check(tagsFit,     "every tag is 8 characters or fewer (the scanner's 14-byte entry budget)");
    check(kindsValid,  "every row is a company ID (0) or a 16-bit UUID (1)");

    // EVERY ROW pinned by (kind, value) to its declared group, so a row that goes missing, moves
    // to another group, is duplicated, or flips between company ID and UUID fails by name. The
    // rowsPinned count below closes the other direction: a row added to the header without a pin
    // here fails too.
    struct { uint8_t kind; uint16_t val; VendorGroup group; const char* what; } pin[] = {
        { 0, 0x034D, VG_AXON, "0x034D (TASER company ID) is exactly one row, in VG_AXON" },
        { 0, 0x04EC, VG_MOTO, "0x04EC (Motorola company ID) is exactly one row, in VG_MOTO" },
        { 0, 0x087F, VG_PCAM, "0x087F is exactly one row, in VG_PCAM" },
        { 1, 0xFC81, VG_AXON, "0xFC81 (Axon Enterprise UUID) is exactly one row, in VG_AXON" },
        { 1, 0xFE6B, VG_AXON, "0xFE6B (TASER UUID) is exactly one row, in VG_AXON" },
        { 1, 0xFE6C, VG_AXON, "0xFE6C (TASER UUID) is exactly one row, in VG_AXON" },
        { 1, 0xFD8E, VG_MOTO, "0xFD8E (Motorola UUID) is exactly one row, in VG_MOTO" },
        { 1, 0xFE04, VG_MOTO, "0xFE04 (Motorola UUID) is exactly one row, in VG_MOTO" },
        // Added 2026-11-30. Registry-sourced, never heard on the air.
        { 0, 0x08C3, VG_TRK,  "0x08C3 (Chipolo company ID) is exactly one row, in VG_TRK" },
        { 1, 0xFE65, VG_TRK,  "0xFE65 (Chipolo UUID) is exactly one row, in VG_TRK" },
        { 1, 0xFE33, VG_TRK,  "0xFE33 (Chipolo UUID) is exactly one row, in VG_TRK" },
        { 0, 0x0E61, VG_TRK,  "0x0E61 (Queclink company ID) is exactly one row, in VG_TRK" },
        { 0, 0x0FC3, VG_TRK,  "0x0FC3 (Jimi company ID) is exactly one row, in VG_TRK" },
        { 0, 0x089A, VG_TRK,  "0x089A (Teltonika company ID) is exactly one row, in VG_TRK" },
        { 0, 0x064F, VG_TRK,  "0x064F (Digital Matter company ID) is exactly one row, in VG_TRK" },
        { 0, 0x0275, VG_TRK,  "0x0275 (Geotab company ID) is exactly one row, in VG_TRK" },
        { 0, 0x0FB2, VG_WEAR, "0x0FB2 (PLAUD company ID) is exactly one row, in VG_WEAR" },
        { 0, 0x0A67, VG_WEAR, "0x0A67 (SuperHexa company ID) is exactly one row, in VG_WEAR" },
        { 1, 0xFD3B, VG_CAM,  "0xFD3B (Verkada UUID) is exactly one row, in VG_CAM" },
        { 1, 0xFD3A, VG_CAM,  "0xFD3A (Verkada UUID) is exactly one row, in VG_CAM" },
        { 1, 0xFC2C, VG_CAM,  "0xFC2C (Verkada UUID) is exactly one row, in VG_CAM" },
        { 0, 0x075D, VG_CAM,  "0x075D (Rhombus company ID) is exactly one row, in VG_CAM" },
        { 1, 0xFDA9, VG_CAM,  "0xFDA9 (Rhombus UUID) is exactly one row, in VG_CAM" },
    };
    for (const auto& p : pin) {
        int r = rowIndex(p.kind, p.val);
        check(r >= 0 && VENDOR_BLE_ID[r].group == p.group, p.what);
    }
    check(sizeof(pin) / sizeof(pin[0]) == VENDOR_BLE_ID_N,
          "every row in the header has a pin above (rowsPinned == VENDOR_BLE_ID_N)");

    // HELD BACK BY OWNER DECISION 2026-11-30: the DULT service-data UUID. It needs its own group
    // and a way to keep its volume out of the marker window first (vendor_capture.h, VendorGroup).
    // A tripwire, so it cannot ride in with an unrelated batch of rows.
    check(rowIndex(1, 0xFCB2) == -1 && rowIndex(0, 0xFCB2) == -1,
          "0xFCB2 (DULT) is NOT a row yet");
}

// ---------------------------------------------------------------------------------------------
// GROUP MASK AND SLOTTING
// ---------------------------------------------------------------------------------------------
static void groupRouting() {
    printf("\n== group mask and slotting ==\n");

    int axon = rowIndex(0, 0x034D), moto = rowIndex(0, 0x04EC), pcam = rowIndex(0, 0x087F);
    if (axon < 0 || moto < 0 || pcam < 0) { check(false, "table rows resolvable"); return; }

    const AcabVendorMask axonHit = 1u << axon;
    const AcabVendorMask motoHit = 1u << moto;
    const AcabVendorMask pcamHit = 1u << pcam;

    check(acabVendorGroupMask(0) == 0, "no identifiers -> no groups");
    check(acabVendorSlotGroup(0) == VG_N, "no groups -> slot group is VG_N (do not slot)");

    check(acabVendorGroupMask(axonHit) == (1u << VG_AXON), "an Axon identifier names only VG_AXON");
    check(acabVendorGroupMask(motoHit) == (1u << VG_MOTO), "a Motorola identifier names only VG_MOTO");
    check(acabVendorGroupMask(pcamHit) == (1u << VG_PCAM), "a PCAM identifier names only VG_PCAM");

    check(acabVendorSlotGroup(acabVendorGroupMask(pcamHit)) == VG_PCAM,
          "a PCAM-only device slots into the PCAM table");
    check(acabVendorSlotGroup(acabVendorGroupMask(motoHit)) == VG_MOTO,
          "a Motorola-only device slots into the Motorola table");

    // Every row, hit alone, slots into the group its row states (tableShape pins those by value).
    // The check label is the row's tag.
    // This loop is also what fails if acabVendorGroupMask's parameter is ever narrowed again: a
    // row above bit 7 would then name no group at all and slot to VG_N.
    for (size_t k = 0; k < VENDOR_BLE_ID_N; k++)
        check(acabVendorSlotGroup(acabVendorGroupMask((AcabVendorMask)(1u << k))) == VENDOR_BLE_ID[k].group,
              VENDOR_BLE_ID[k].tag);

    // CO-OCCURRENCE WITHIN ONE ADVERT. Every group the packet names is counted, and the packet is
    // slotted ONCE, lowest group first, so one advert cannot take a slot in more than one table.
    // That is the whole guarantee: routing is per advert, and a device that splits its
    // identifiers across packets is routed packet by packet (vendor_capture.h, GROUP ROUTING;
    // the per-table lookup that makes it so is pinned in reservation() below).
    const AcabVendorMask both = axonHit | motoHit;
    check(acabVendorGroupMask(both) == ((1u << VG_AXON) | (1u << VG_MOTO)),
          "a dual-vendor advert names BOTH groups (counters stay honest)");
    check(acabVendorSlotGroup(acabVendorGroupMask(both)) == VG_AXON,
          "...but the packet slots once, biased to Axon");

    const AcabVendorMask motoPcam = motoHit | pcamHit;
    check(acabVendorSlotGroup(acabVendorGroupMask(motoPcam)) == VG_MOTO,
          "Motorola+PCAM slots into Motorola (lowest group present, not Axon)");

    const AcabVendorMask all = axonHit | motoHit | pcamHit;
    check(acabVendorGroupMask(all) == ((1u << VG_AXON) | (1u << VG_MOTO) | (1u << VG_PCAM)),
          "a three-way advert names all three groups");
    check(acabVendorSlotGroup(acabVendorGroupMask(all)) == VG_AXON,
          "...and the packet still slots exactly once");

    // THE GROUPS ADDED 2026-11-30. Every one of their rows sits above bit 7, the old mask's last
    // bit, so these also prove the group mask is fed the whole hit mask.
    int trk = rowIndex(0, 0x0275), wear = rowIndex(0, 0x0FB2), cam = rowIndex(1, 0xFDA9);
    if (trk < 8 || wear < 8 || cam < 8) { check(false, "new rows resolvable above bit 7"); return; }
    const AcabVendorMask trkHit = 1u << trk, wearHit = 1u << wear, camHit = 1u << cam;
    check(acabVendorGroupMask(trkHit)  == (1u << VG_TRK),  "a tracker-maker identifier names only VG_TRK");
    check(acabVendorGroupMask(wearHit) == (1u << VG_WEAR), "a wearable identifier names only VG_WEAR");
    check(acabVendorGroupMask(camHit)  == (1u << VG_CAM),  "a camera-vendor identifier names only VG_CAM");

    // Slot priority is the enum order, so the new groups sit BELOW the three they joined: an
    // advert that also carries an Axon, Motorola or PCAM identifier still lands in that table,
    // and none of the new groups can take a slot the capture was made for.
    check(acabVendorSlotGroup(acabVendorGroupMask(axonHit | camHit)) == VG_AXON,
          "Axon+camera slots into Axon");
    check(acabVendorSlotGroup(acabVendorGroupMask(pcamHit | trkHit)) == VG_PCAM,
          "PCAM+tracker slots into PCAM");
    check(acabVendorSlotGroup(acabVendorGroupMask(trkHit | wearHit | camHit)) == VG_TRK,
          "tracker+wearable+camera slots into the tracker table (lowest of the three)");
    check(acabVendorSlotGroup(acabVendorGroupMask(wearHit | camHit)) == VG_WEAR,
          "wearable+camera slots into the wearable table");
    check(acabVendorGroupMask(trkHit | wearHit | camHit)
              == ((1u << VG_TRK) | (1u << VG_WEAR) | (1u << VG_CAM)),
          "...and all three new groups are still counted");
}

// ---------------------------------------------------------------------------------------------
// IDENTIFIER SCAN OVER REAL ADVERT SHAPES
// ---------------------------------------------------------------------------------------------
static void scanRealAdverts() {
    printf("\n== identifier scan ==\n");
    uint8_t buf[64];
    AcabVendorMask mask = 0, sol = 0;
    size_t n;

    // The PCAM field shape (PCAM_ADV_HEX above).
    n = fromHex(PCAM_ADV_HEX, buf, sizeof buf);
    check(n == PCAM_ADV_LEN, "PCAM fixture decodes to the expected length");
    acabVendorScanAdv(buf, n, &mask, &sol);
    int pcam = rowIndex(0, 0x087F);
    check(pcam >= 0 && mask == (AcabVendorMask)(1u << pcam),
          "the PCAM advert confirms exactly the 0x087F row");
    check(sol == 0, "...and solicits nothing");
    check(acabVendorSlotGroup(acabVendorGroupMask(mask)) == VG_PCAM,
          "...and routes to VG_PCAM, not VG_MOTO");

    // A manufacturer structure carrying the TASER company ID 0x034D (little-endian 4D 03).
    n = fromHex("02010604FF4D0300", buf, sizeof buf);
    acabVendorScanAdv(buf, n, &mask, &sol);
    int axon = rowIndex(0, 0x034D);
    check(axon >= 0 && (mask & (1u << axon)) != 0,
          "a 0x034D manufacturer structure confirms the Axon company-ID row");

    // SOLICITATION IS NOT CONFIRMATION. AD 0x14 is a device asking FOR a service, so an Axon UUID
    // there must land in `solicit` and never in `mask` - otherwise a bystander's handset running
    // Axon's app is counted as Axon equipment, the exact failure this capture design avoids.
    n = fromHex("020106031481FC", buf, sizeof buf);    // AD 0x14, UUID 0xFC81 little-endian
    acabVendorScanAdv(buf, n, &mask, &sol);
    int axonSvc = rowIndex(1, 0xFC81);
    check(axonSvc >= 0 && sol == (AcabVendorMask)(1u << axonSvc),
          "an Axon UUID in AD 0x14 sets ONLY the solicitation mask");
    check(mask == 0, "...and never the confirmation mask");

    // The same UUID in a complete-list (AD 0x03) IS the device saying what it is.
    n = fromHex("020106030381FC", buf, sizeof buf);
    acabVendorScanAdv(buf, n, &mask, &sol);
    check(axonSvc >= 0 && mask == (AcabVendorMask)(1u << axonSvc),
          "the same UUID in AD 0x03 confirms instead");
    check(sol == 0, "...and solicits nothing");

    // ROWS ABOVE BIT 7 SURVIVE THE SCAN, through each of the three ways a bit is set. The mask
    // was a uint8_t until 2026-11-30 and every carrier cast to it, so a row past the eighth read
    // as no hit at all. These are SYNTHETIC adverts built from the registry values alone: none of
    // these identifiers has been captured, so the bytes around them say nothing about what a real
    // unit sends. Each must set exactly its own row's bit.
    //
    // A company ID in manufacturer data (Queclink 0x0E61, little-endian 61 0E).
    n = fromHex("02010604FF610E00", buf, sizeof buf);
    acabVendorScanAdv(buf, n, &mask, &sol);
    int quec = rowIndex(0, 0x0E61);
    check(quec >= 8 && mask == (AcabVendorMask)(1u << quec) && sol == 0,
          "a 0x0E61 manufacturer structure confirms exactly the Queclink row (bit above 7)");
    check(acabVendorSlotGroup(acabVendorGroupMask(mask)) == VG_TRK,
          "...and routes to VG_TRK");

    // A member UUID as service DATA (AD 0x16, Chipolo 0xFE33), the form a tag would use.
    n = fromHex("020106051633FEAABB", buf, sizeof buf);
    acabVendorScanAdv(buf, n, &mask, &sol);
    int chip = rowIndex(1, 0xFE33);
    check(chip >= 8 && mask == (AcabVendorMask)(1u << chip) && sol == 0,
          "0xFE33 as AD 0x16 service data confirms exactly that Chipolo row");

    // A member UUID in AD 0x14 is a device ASKING for the service, and the solicitation mask is a
    // separate carrier that must be just as wide (Verkada 0xFD3B).
    n = fromHex("02010603143BFD", buf, sizeof buf);
    acabVendorScanAdv(buf, n, &mask, &sol);
    int verk = rowIndex(1, 0xFD3B);
    check(verk >= 8 && sol == (AcabVendorMask)(1u << verk) && mask == 0,
          "0xFD3B in AD 0x14 sets ONLY that row's solicitation bit (bit above 7)");

    // One advert carrying identifiers from two of the new groups keeps both bits.
    n = fromHex("02010604FFB20F000303A9FD", buf, sizeof buf);   // PLAUD 0x0FB2 + Rhombus 0xFDA9
    acabVendorScanAdv(buf, n, &mask, &sol);
    int plaud = rowIndex(0, 0x0FB2), rhom = rowIndex(1, 0xFDA9);
    check(plaud >= 8 && rhom >= 8 &&
          mask == ((AcabVendorMask)(1u << plaud) | (AcabVendorMask)(1u << rhom)),
          "a 0x0FB2 + 0xFDA9 advert sets both rows' bits and no other");
    check(acabVendorGroupMask(mask) == ((1u << VG_WEAR) | (1u << VG_CAM)),
          "...names both groups");
    check(acabVendorSlotGroup(acabVendorGroupMask(mask)) == VG_WEAR,
          "...and slots once, into the lower group");

    // A company ID and a UUID are separate namespaces: 0xFD3B as a COMPANY ID is not Verkada's
    // member UUID, and 0x0E61 in a UUID list is not Queclink's company ID.
    n = fromHex("02010604FF3BFD00", buf, sizeof buf);
    acabVendorScanAdv(buf, n, &mask, &sol);
    check(mask == 0 && sol == 0, "0xFD3B as a company ID is not the Verkada UUID row");
    n = fromHex("0201060303610E", buf, sizeof buf);
    acabVendorScanAdv(buf, n, &mask, &sol);
    check(mask == 0 && sol == 0, "0x0E61 in a UUID list is not the Queclink company-ID row");

    // DULT's 0xFCB2 is held back (tableShape), so service data under it is not a hit.
    n = fromHex("0201060516B2FC0100", buf, sizeof buf);
    acabVendorScanAdv(buf, n, &mask, &sol);
    check(mask == 0 && sol == 0, "0xFCB2 service data produces no hit while DULT is held back");

    // An unrelated vendor must produce nothing at all.
    n = fromHex("02010604FF7500AA", buf, sizeof buf);  // Samsung company ID 0x0075
    acabVendorScanAdv(buf, n, &mask, &sol);
    check(mask == 0 && sol == 0, "an unrelated company ID (0x0075) produces no hit");

    // Truncated / empty input must not read past the buffer or invent a hit.
    acabVendorScanAdv(nullptr, 0, &mask, &sol);
    check(mask == 0 && sol == 0, "an empty advert produces no hit");
    n = fromHex("02010609FF7F08", buf, sizeof buf);    // length byte promises 9, only 3 present
    acabVendorScanAdv(buf, n, &mask, &sol);
    check(mask == 0 && sol == 0, "a truncated structure is not decoded as a hit");
}

// ---------------------------------------------------------------------------------------------
// PER-MAC RESERVATION
// ---------------------------------------------------------------------------------------------
static void reservation() {
    printf("\n== per-MAC reservation ==\n");

    // EIGHT SLOTS HERE IS THE TEST'S OWN ARRAY, not the shipped size. acabVendorFind takes the
    // capacity as a parameter, so the decision under test is size-independent and 8 keeps the
    // fixture small; the scanner's PCAM table is 32 (widened 2026-09-19, see acab_scanner.cpp).
    // Distinct MACs beyond capacity get no row, and the overflow is COUNTED rather than silent -
    // that count is what says a table's rows are only a floor on the distinct MACs that reached
    // it, never a count of them (acabScannerVendorMacs in acab_scanner.h owns that rule).
    AcabVendorRec rec[8];
    memset(rec, 0, sizeof rec);
    uint32_t full = 0;

    auto macFor = [](uint8_t i, uint8_t* out) {
        out[0] = 0xC0; out[1] = 0x00; out[2] = 0xFF; out[3] = 0xEE; out[4] = 0x00; out[5] = i;
    };

    uint8_t mac[6];
    bool allSlotted = true;
    for (uint8_t i = 0; i < 8; i++) {
        macFor(i, mac);
        AcabVendorRec* v = acabVendorFind(rec, 8, mac, 1000 + i, &full);
        if (!v) allSlotted = false;
    }
    check(allSlotted, "the first 8 distinct MACs each get a slot");
    check(full == 0, "...with no overflow counted");

    // A repeat of a MAC already holding a slot must return THAT slot, not consume another.
    macFor(3, mac);
    AcabVendorRec* again = acabVendorFind(rec, 8, mac, 5000, &full);
    check(again != nullptr && again == &rec[3], "a repeat sighting returns the existing slot");
    check(again != nullptr && again->firstMs == 1003,
          "...and keeps its original firstMs (the row is not reset)");
    check(full == 0, "...and counts no overflow");

    // The ninth DISTINCT MAC is where a table this size falls short. This is no longer a
    // projection: on the 2026-09-19 Los Angeles drive 12 distinct MACs carried 0x087F against the
    // then-8-slot table and it overflowed for real, printing TABLE FULL three times and refusing
    // the day's strongest sighting (-80 dBm) because it arrived ninth. That drive is why the
    // shipped table is now 32. There is no eviction by design, so the ninth is refused rather
    // than displacing an earlier device.
    macFor(200, mac);
    AcabVendorRec* ninth = acabVendorFind(rec, 8, mac, 6000, &full);
    check(ninth == nullptr, "the 9th distinct MAC gets no slot (no eviction, by design)");
    check(full == 1, "...and the overflow is counted, not silent");

    // The table stays usable for the devices it already holds after it is full.
    macFor(5, mac);
    AcabVendorRec* held = acabVendorFind(rec, 8, mac, 7000, &full);
    check(held == &rec[5], "an already-slotted device still resolves after the table is full");
    check(full == 1, "...without counting a further overflow");

    // Repeated overflow keeps counting, and it counts REFUSED ADVERTS, not refused devices:
    // nothing remembers which MACs were turned away. Distinct MACs cannot tell those two apart,
    // so the same refused MAC is resolved twice more below and must add two. The scanner prints
    // this figure as `dropped=N`; read it as adverts.
    for (uint8_t i = 201; i < 205; i++) { macFor(i, mac); acabVendorFind(rec, 8, mac, 8000, &full); }
    check(full == 5, "every refused advert increments the overflow count");
    macFor(200, mac);
    acabVendorFind(rec, 8, mac, 9000, &full);
    acabVendorFind(rec, 8, mac, 9001, &full);
    check(full == 7, "the same refused MAC heard twice more adds two (adverts, not devices)");

    // THE LOOKUP IS PER TABLE, which is what makes routing per advert rather than per device:
    // acabVendorFind sees one table and one MAC and cannot know the MAC already holds a row in
    // another table. So a device whose packets route to two groups is a distinct MAC in both,
    // and the tally it built in the first table does not travel with it. Pinned because
    // vendor_capture.h states it (GROUP ROUTING, PER-MAC RESERVATION), and because the VendorTable
    // comment in acab_scanner.cpp once said the opposite ("A device carrying BOTH vendors'
    // identifiers lands in the Axon table"). These rows pin acabVendorFind only: a cross-table
    // lookup added inside it would turn them red, but the ingest site in acab_scanner.cpp is not
    // host-compiled, so one added there would not.
    //
    // The free `mo` rows are POISONED (every byte 0xA5, `used` false) rather than zeroed. In the
    // firmware a free slot is always zero, because the scanner's tables are zero-initialised file
    // statics and nothing in the scanner ever clears `used`, so a zeroed fixture passes the
    // fresh-row check even if acabVendorFind stops clearing the slot it hands out. That
    // regression matters the day a row can be freed and reused: stale `hits` would print
    // identifiers this MAC never sent on the scanner's `seen=` field. With the poison that
    // regression reads back n as 0xA5A5A5A5 and hits as 0xA5, and the check fails here.
    AcabVendorRec ax[2], mo[2];
    memset(ax, 0, sizeof ax);
    memset(mo, 0xA5, sizeof mo);
    for (auto& r : mo) r.used = false;
    uint32_t axFull = 0, moFull = 0;
    macFor(9, mac);
    AcabVendorRec* inAxon = acabVendorFind(ax, 2, mac, 100, &axFull);
    if (inAxon) { inAxon->n = 3; inAxon->hits = 0x01; }
    AcabVendorRec* inMoto = acabVendorFind(mo, 2, mac, 101, &moFull);
    check(inAxon != nullptr && inMoto != nullptr && inAxon != inMoto,
          "one MAC routed to two tables holds a row in EACH (per advert, not per device)");
    check(inMoto != nullptr && inMoto->n == 0 && inMoto->hits == 0 && inMoto->firstMs == 101,
          "...and the second row starts fresh: no stale slot bytes, no tally from the first table");
    check(axFull == 0 && moFull == 0,
          "...with no overflow counted in either table");

    // A fresh row starts at the sentinel RSSI so the first real sighting always wins, and with an
    // empty tally. Poisoned for the same reason as `mo` above: `best` and `firstMs` are assigned
    // explicitly, but `n` and `hits` read zero only because acabVendorFind clears the slot.
    memset(rec, 0xA5, sizeof rec);
    for (auto& r : rec) r.used = false;
    full = 0;
    macFor(1, mac);
    AcabVendorRec* fresh = acabVendorFind(rec, 8, mac, 42, &full);
    check(fresh != nullptr && fresh->best == -127, "a fresh row starts at best = -127");
    check(fresh != nullptr && fresh->n == 0 && fresh->hits == 0,
          "...with an empty tally and no identifiers, whatever the slot held");
    check(fresh != nullptr && fresh->firstMs == 42, "...and stamps the caller's clock");
}

// ---------------------------------------------------------------------------------------------
// PER-ROW EMIT DECISION
// ---------------------------------------------------------------------------------------------
static void overflowNoticeDecision() {
    printf("\n== table-full notice decision ==\n");

    // THE DEFECT THIS PINS. The notice used to be a plain time throttle against a per-table stamp
    // that starts at 0, so `nowMs - 0 >= everyMs` was FALSE for the whole first everyMs of uptime
    // and a refusal inside that window was swallowed. If the table was never asked again, nothing
    // in the log ever named it: vendor_full sat non-zero while the reader could not tell WHICH
    // table lost rows. A dense environment that fills a table in its first seconds is exactly
    // where the notice matters most, so that was the wrong case to drop. The first check below is
    // the one that fails if the rule goes back to time-only.
    const uint32_t every = 5000;   // the scanner's VENDOR_LOG_EVERY_MS

    check(acabVendorShouldLogFull(1, 1200, 0, every),
          "a table's FIRST refusal prints even inside the opening window");
    check(!acabVendorShouldLogFull(2, 1300, 1200, every),
          "...and the second, 100 ms later, is throttled");
    check(acabVendorShouldLogFull(9, 6200, 1200, every),
          "a later refusal prints once the window has passed");
    check(!acabVendorShouldLogFull(9, 6199, 1200, every),
          "...and not one millisecond before it");

    // full == 1 is the table's first refusal, not the first advert: a table that never overflows
    // never reaches this decision at all, and one that does reaches it with full already bumped.
    check(acabVendorShouldLogFull(1, 0, 0, every),
          "the first refusal prints even at t=0, where the time term cannot fire");

    // Unsigned subtraction, same as the per-row rule, so the notice survives the millis() wrap at
    // 49.7 days rather than going silent or printing on every refused advert.
    check(acabVendorShouldLogFull(40, 3000, 0xFFFFF000u, every),
          "the window still expires across the millis() wrap (7096 ms elapsed)");
    check(!acabVendorShouldLogFull(40, 500, 0xFFFFF000u, every),
          "...and an unexpired window across the wrap is still throttled (4596 ms)");

    // The notice is throttled, the COUNT is not: dropped=N keeps rising while the throttle is
    // shut, so the last printed value lags the final vendor_full. This is why the header tells the
    // reader to take the total from vendor_full and the notice as a per-table signal plus a
    // sample. Walk 30 refusals inside one window and confirm only the first ever prints.
    int printed = 0;
    uint32_t stamp = 0, full = 0;
    for (int i = 0; i < 30; i++) {
        full++;                                   // acabVendorFind bumps before the caller asks
        uint32_t now = 1000 + (uint32_t)i * 100;  // 100 ms apart: all inside one 5 s window
        if (acabVendorShouldLogFull(full, now, stamp, every)) { printed++; stamp = now; }
    }
    check(printed == 1, "30 refusals inside one window print exactly one notice");
    check(full == 30, "...while the count still reaches 30 (dropped=N lags the notice)");
}

// ---------------------------------------------------------------------------------------------
static void emitDecision() {
    printf("\n== per-row emit decision ==\n");

    // THE DEFECT THIS PINS. The rule used to be time-only - first sighting, then one line per
    // window - while the ingest site ORed each advert's identifiers into the row before deciding.
    // So a row that gained an identifier inside the window printed it only if that MAC was heard
    // again after the window, and nothing dumps the tables at capture end: the co-occurrence this
    // capture build exists to find could sit in the firmware and never reach the log. The second
    // check below is the one that fails if the rule goes back to time-only.
    const uint32_t every = 5000;   // the scanner's VENDOR_LOG_EVERY_MS

    check(acabVendorShouldEmit(1, 0x00, 0x01, 1000, 0, every),
          "a first sighting always emits");
    check(acabVendorShouldEmit(4, 0x01, 0x03, 1200, 1000, every),
          "a new identifier bit emits inside the throttle window");
    check(!acabVendorShouldEmit(4, 0x03, 0x03, 1200, 1000, every),
          "...but a repeat advert that adds no identifier stays throttled");
    check(acabVendorShouldEmit(9, 0x03, 0x03, 6000, 1000, every),
          "an unchanged row prints again once the window has passed");
    check(!acabVendorShouldEmit(9, 0x03, 0x03, 5999, 1000, every),
          "...and not one millisecond before it");
    check(acabVendorShouldEmit(4, 0x01, 0x05, 1000, 1000, every),
          "a mask change in the same millisecond as the last line still emits");

    // The throttle is an unsigned subtraction so it survives the millis() wrap at 49.7 days, which
    // a capture left running would otherwise hit as either a silent row or a line per advert.
    check(acabVendorShouldEmit(7, 0x03, 0x03, 3000, 0xFFFFF000u, every),
          "the window still expires across the millis() wrap (7096 ms elapsed)");
    check(!acabVendorShouldEmit(7, 0x03, 0x03, 500, 0xFFFFF000u, every),
          "...and an unexpired window across the wrap is still throttled (4596 ms)");

    // A bit above 7 is a change too. With the old uint8_t parameters both masks below truncated
    // to 0x01 and the row's new identifier never printed.
    check(acabVendorShouldEmit(4, 0x01, 0x01 | (1u << 22), 1200, 1000, every),
          "a new identifier above bit 7 emits inside the throttle window");

    // THE BOUND THE HEADER CLAIMS, which is what keeps this off the hot path: `hits` only ever
    // gains bits, so mask-change lines are capped at one per identifier per row, VENDOR_BLE_ID_N
    // at most, for the whole boot, however long the device is followed.
    AcabVendorMask hits = 0;
    int emits = 0;
    uint32_t stamp = 0;
    for (size_t k = 0; k < VENDOR_BLE_ID_N; k++) {
        const AcabVendorMask before = hits;
        hits |= (AcabVendorMask)(1u << k);
        const uint32_t now = 1000 + (uint32_t)k * 10;   // every step inside one 5 s window
        if (acabVendorShouldEmit((uint32_t)k + 1, before, hits, now, stamp, every)) {
            emits++;
            stamp = now;
        }
    }
    check(emits == (int)VENDOR_BLE_ID_N,
          "a row learning one identifier per advert emits once for each, and no more");
    int extra = 0;
    // Clocked from the last emit, not from a literal: the loop above ends 10 ms per row later
    // than it did on the 8-row table, and a fixed 1100 fell BEFORE the stamp once the table grew,
    // which the unsigned throttle reads as a wrapped, long-expired window.
    for (uint32_t i = 0; i < 100; i++)
        if (acabVendorShouldEmit(100 + i, hits, hits, stamp + 1 + i, stamp, every)) extra++;
    check(extra == 0,
          "...then 100 repeats inside the window that add nothing emit nothing");
}

int main() {
    printf("vendor capture table (vendor_capture.h)\n");
    tableShape();
    groupRouting();
    scanRealAdverts();
    reservation();
    emitDecision();
    overflowNoticeDecision();
    printf("\n  %s (%d failures)\n\n", failures ? "FAILURES" : "all good", failures);
    return failures ? 1 : 0;
}
