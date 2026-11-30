// Host regression test for the mute rule and the key it is enforced on (dedup_key.h).
//
// WHY THIS SUITE EXISTS. The board used to drop a muted device on its MAC alone, while a Remote ID
// drone and a serial-keyed body cam are identified by the id they broadcast: a muted drone heard
// under another address alerted again, and muting one body cam on a shared address silenced every
// cam on it. A muted device that sounds is the defect this project ranks above a crash.
//
// The apps derive the same 6-byte key from the `id` they are sent and push it on the `ignore` list
// (for a drone together with the address it was muted on, see the last "muted" block), so the KEY
// BYTES below are a cross-platform contract. The same two vectors are pinned in
// ios/BeaconsTests/MuteAndNearbyPolicyTests.swift and android MuteIdentityTest.kt; change one and
// the other two must move with it.
#include "../../lib/acab_core/dedup_key.h"
#include <algorithm>
#include <array>
#include <cctype>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

static int gFail = 0, gRun = 0;
static void chk(const char* name, bool got, bool want) {
    gRun++;
    bool ok = (got == want);
    if (!ok) gFail++;
    printf("  %-66s %s\n", name, ok ? "PASS" : "**FAIL**");
    if (!ok) printf("      got %s, wanted %s\n", got ? "true" : "false", want ? "true" : "false");
}

static AcabDetection det(AcabDeviceType type, const uint8_t mac[6], const char* id) {
    AcabDetection d{};
    d.type = type;
    memcpy(d.mac, mac, 6);
    if (id) strncpy(d.id, id, sizeof(d.id) - 1);
    return d;
}

// The board's ignore list as the app pushes it: 6-byte entries, each a MAC or a key.
typedef std::vector<std::array<uint8_t, 6>> IgnoreList;
static void push(IgnoreList& list, const uint8_t e[6]) {
    std::array<uint8_t, 6> a; memcpy(a.data(), e, 6); list.push_back(a);
}
// Put ONE entry on the list: the row's dedup key (the MAC when it has no id). This is the key rule
// in isolation, which is the whole of what an app sends for a body cam. It is NOT the whole of what
// an app sends for a drone: that list also carries the drone's address, and muteDroneAsTheAppsDo
// below builds it. The blocks that use this helper state properties of the key entry alone.
static void pushKey(IgnoreList& list, const AcabDetection& d) {
    uint8_t scratch[6];
    push(list, acabDedupKey(d, scratch));
}
// The list an app sends when the user mutes a drone: its id key, then the address it had when it
// was muted (boardMuteEntries in the apps). Firmware that predates the key rule matched the MAC
// only, so the second entry is what such a board acts on; that firmware is not in this tree, so
// nothing here tests it.
static void muteDroneAsTheAppsDo(IgnoreList& list, const AcabDetection& d) {
    pushKey(list, d);
    push(list, d.mac);
}
// handleDetection's drop, through the production rule. `asked` counts membership tests.
static bool dropped(const IgnoreList& list, const AcabDetection& d, int* asked = nullptr) {
    uint8_t scratch[6];
    const uint8_t* key = acabDedupKey(d, scratch);
    return acabIgnoreListDrops(d.mac, key, [&](const uint8_t e[6]) {
        if (asked) ++*asked;
        return std::any_of(list.begin(), list.end(),
                           [&](const std::array<uint8_t, 6>& a) { return memcmp(a.data(), e, 6) == 0; });
    });
}
static std::string keyText(const AcabDetection& d) {
    uint8_t scratch[6];
    char buf[18];
    acabFormatMac(acabDedupKey(d, scratch), buf);
    return buf;
}

int main() {
    const uint8_t macA[6]   = {0x60, 0x60, 0x1F, 0x11, 0x22, 0x33};
    const uint8_t macB[6]   = {0x4A, 0x9C, 0x00, 0x7E, 0x51, 0x08};   // the same aircraft, later
    const uint8_t shared[6] = {0xC2, 0x10, 0x20, 0x30, 0x40, 0x50};   // one address, several cams

    printf("\n=== key bytes (the contract the apps derive too) ===\n");
    chk("drone serial 1581F5FKD229C00A1234 -> 8d:ef:e2:65:31:dd",
        keyText(det(ACAB_DRONE, macA, "1581F5FKD229C00A1234")) == "8d:ef:e2:65:31:dd", true);
    chk("body cam serial X6039A7K2 -> 14:0a:ba:5b:58:dd",
        keyText(det(ACAB_AXON_BODYCAM, shared, "X6039A7K2")) == "14:0a:ba:5b:58:dd", true);
    chk("the key does not depend on the address",
        keyText(det(ACAB_DRONE, macA, "1581F5FKD229C00A1234")) ==
        keyText(det(ACAB_DRONE, macB, "1581F5FKD229C00A1234")), true);
    chk("a row with no id keys on its MAC",
        keyText(det(ACAB_DRONE, macA, nullptr)) == "60:60:1f:11:22:33", true);
    chk("an id on any other type is not an identity",
        keyText(det(ACAB_FLOCK_CAMERA, macA, "1581F5FKD229C00A1234")) == "60:60:1f:11:22:33", true);

    printf("\n=== the id key entry, alone ===\n");
    {
        IgnoreList list;
        pushKey(list, det(ACAB_DRONE, macA, "1581F5FKD229C00A1234"));
        chk("an id key drops its drone under the address it was heard on",
            dropped(list, det(ACAB_DRONE, macA, "1581F5FKD229C00A1234")), true);
        chk("muted by id survives a MAC change",
            dropped(list, det(ACAB_DRONE, macB, "1581F5FKD229C00A1234")), true);
        chk("an id key does not cover another id heard on the same address",
            dropped(list, det(ACAB_DRONE, macA, "1581F5FKD229C00A9999")), false);
        chk("an id key does not cover a row with no id on the same address",
            dropped(list, det(ACAB_FLOCK_CAMERA, macA, nullptr)), false);
        chk("nor the drone's own frames heard before its id (a row keyed on the MAC)",
            dropped(list, det(ACAB_DRONE, macB, nullptr)), false);
    }
    {
        // A body cam is sent as its key alone, so this IS what the board holds after a cam mute.
        IgnoreList list;
        pushKey(list, det(ACAB_AXON_BODYCAM, shared, "X6039A7K2"));
        chk("the muted body cam is dropped",
            dropped(list, det(ACAB_AXON_BODYCAM, shared, "X6039A7K2")), true);
        chk("a second cam on the same shared address still alerts",
            dropped(list, det(ACAB_AXON_BODYCAM, shared, "X6039A7K3")), false);
    }

    printf("\n=== a muted drone, as the apps send it: id key + address ===\n");
    {
        IgnoreList list;
        muteDroneAsTheAppsDo(list, det(ACAB_DRONE, macA, "1581F5FKD229C00A1234"));
        chk("the list holds two entries for the one drone", list.size() == 2, true);
        chk("the drone is dropped at the address it was muted on",
            dropped(list, det(ACAB_DRONE, macA, "1581F5FKD229C00A1234")), true);
        chk("and at a new address, once a frame there carries its id",
            dropped(list, det(ACAB_DRONE, macB, "1581F5FKD229C00A1234")), true);
        chk("its frames heard before its id are dropped at the muted address",
            dropped(list, det(ACAB_DRONE, macA, nullptr)), true);
        chk("but not at a new address, until the id is heard there",
            dropped(list, det(ACAB_DRONE, macB, nullptr)), false);
        chk("everything else heard from the muted address is dropped too",
            dropped(list, det(ACAB_FLOCK_CAMERA, macA, nullptr)), true);
        chk("including another drone that later uses that address",
            dropped(list, det(ACAB_DRONE, macA, "1581F5FKD229C00A9999")), true);
    }

    printf("\n=== muted by MAC (every list an app pushed before this rule) ===\n");
    {
        IgnoreList list;
        push(list, macA);
        chk("a MAC entry drops a row with no id",
            dropped(list, det(ACAB_FLOCK_CAMERA, macA, nullptr)), true);
        chk("a MAC entry still drops an id row heard from that address",
            dropped(list, det(ACAB_DRONE, macA, "1581F5FKD229C00A1234")), true);
        chk("and not the same drone under another address",
            dropped(list, det(ACAB_DRONE, macB, "1581F5FKD229C00A1234")), false);
        int asked = 0;
        dropped(IgnoreList(), det(ACAB_FLOCK_CAMERA, macA, nullptr), &asked);
        chk("a row with no id costs one list lookup, not two", asked == 1, true);
    }

    // acab_scanner.cpp is not host-compiled, so the statement that applies the rule is pinned in
    // its source text (line comments stripped, whitespace collapsed), the same way
    // test_sink_claim.cpp pins its wiring. The whole statement, so an added `&&` term fails it.
    printf("\n=== acab_scanner.cpp wiring (source pin) ===\n");
    {
        std::string src;
        if (std::FILE* f = std::fopen("../../lib/acab_core/acab_scanner.cpp", "rb")) {
            char buf[8192]; size_t got;
            while ((got = std::fread(buf, 1, sizeof(buf), f)) > 0) src.append(buf, got);
            std::fclose(f);
        }
        std::string flat;
        for (size_t i = 0; i < src.size(); ++i) {
            if (src.compare(i, 2, "//") == 0) while (i < src.size() && src[i] != '\n') ++i;
            const char ch = i < src.size() ? src[i] : ' ';
            if (!std::isspace((unsigned char)ch)) flat += ch;
            else if (!flat.empty() && flat.back() != ' ') flat += ' ';
        }
        chk("acab_scanner.cpp was read", !flat.empty(), true);
        chk("handleDetection drops on the MAC or the dedup key, before anything else",
            flat.find("static void handleDetection(AcabDetection& d) { uint8_t keyScratch[6]; "
                      "const uint8_t* key = dedupKey(d, keyScratch); "
                      "if (d.type != ACAB_WATCHED && acabIgnoreListDrops(d.mac, key, isIgnored)) return;")
                != std::string::npos, true);
    }

    printf(gFail ? "\n  REGRESSION DETECTED (%d failure%s of %d)\n\n" : "\n  all good (0 failures of %d)\n\n",
           gFail ? gFail : gRun, gFail == 1 ? "" : "s", gFail ? gRun : 0);
    return gFail ? 1 : 0;
}
