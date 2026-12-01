/*
 * ACAB - All Cameras Are Beacons
 * Single source of truth for the firmware version.
 *
 * This default value is what oui-spy, mesh-detect and beacon-c5 report; bump it here for
 * those builds. The beacon board carries its OWN -DACAB_FW_VERSION in platformio.ini (that is
 * the line to bump for a beacon-board release), so it does not read this default.
 *   oui-spy     banner, advertised version, status JSON ("fw")
 *   mesh-detect serial banner
 *   beacon-c5   default (no platformio.ini override)
 *   beacon-board overrides via -DACAB_FW_VERSION (platformio.ini)
 *
 * It's a string literal so it can be glued onto adjacent literals (e.g.
 * "ACAB-ouispy " ACAB_FW_VERSION). Not called version.h, to avoid clashing with
 * the C++ standard <version> header.
 */
#ifndef ACAB_VERSION_H
#define ACAB_VERSION_H

// Default single source of truth. A build env may override it (the beacon-board carries
// its own version via -DACAB_FW_VERSION so OTA's version-guard can compare builds); oui-spy,
// mesh-detect and beacon-c5 leave it at the default. Keep it "a.b[.c]" so OTA can parse and compare.
//
// KEEP EVERY DOTTED FIELD UNDER 1024. acabOtaVersionPack (ota_policy.h) packs the version into
// three 10-BIT FIELDS and REFUSES a field past 1023 as malformed (packs to 0, which every OTA
// gate hard-rejects; it used to clamp, which aliased 2.0.1023 with 2.0.9999). A four-digit
// field above 1023 is therefore un-shippable over the air: the apps compare unclamped, would keep offering
// the update, and the board would refuse it forever. Bump the MINOR when the patch field runs out.
//
// 2.2.5: mutes by id, and one category gate. An ignore-list entry can be a row's dedup key as well as
//        a MAC, so a Remote ID drone or a body cam sent with its serial is dropped by its id
//        whatever address carries it (acabIgnoreListDrops in dedup_key.h); a drone's frames from a
//        new address still alert until one there carries the id. Mesh-Detect no longer relays, or
//        blinks for, a category that is switched off while Desert mode forces its classifier; it
//        asks the gate the buzzer asks (category_gate.h), which also holds a Motorola or WatchGuard
//        OUI hit to its own opt-in. Emptying the ignore or watch list removes its stored entries
//        from NVS. otaFinish arms its deadline under the lock the loop watchdog reads it under.
//        Capture builds only: 15 more Bluetooth SIG numbers and a 32-bit row mask.
//        No partition, fw label, signing key, BLE proto, RING_FORMAT, wire-key or NVS-key change;
//        the OTA receiver changes only in that lock. Older apps send no id keys, so this can go
//        live before the 2.2.9 apps. The other order leaves a body cam muted by its serial
//        sounding until the board updates. nRF app unchanged (v3).
//        beacon-board: RAM 78844 bytes (same as 2.2.4), flash 1035481 bytes (+280).
// 2.2.4: finder focus. The {"focus":"<mac>"} config key lets that one device's repeat sightings
//        past the firehose gate, at most one per 250 ms, so the apps' full-screen finder can walk a
//        network camera down. After 12 s the Wi-Fi hop parks on the channel where the device read
//        strongest, and eco sleep is suspended, until the focus ends ({"focus":""}, a disconnect,
//        or 30 s after the last write). Status "focus" is sent on every frame, so its presence is
//        the capability (focus_gate.h). Body cams: an "Axon Bluetooth ID" advert that carries a
//        serial from a MAC on no known block keys its row on the serial (`id`), so cams sharing one
//        fixed private address get a row each. No partition, fw label, OTA receiver, signing key,
//        BLE proto, RING_FORMAT or NVS-key change; the focus lives in RAM only. Older apps ignore
//        "focus" and still merge those cams into one row (labelling the serial "UAS ID"), so there
//        is no release order. nRF app unchanged (v3).
//        beacon-board: RAM 78844 bytes (+48), flash 1035201 bytes (+1200).
// 2.2.3: power sounds are their own setting. The boot jingle, the rev-B hold-to-start beep and the
//        power-down motif now play through the detection-alert mute (vibrate, silent, Desert), so
//        the owner always hears the board turn on and off; the new {"psnd":false} config key
//        (NVS "psnd" in acab-audio, default on, status "psnd") silences them. Volume 0, lights out
//        and the physical-start-only rule for the boot jingle are unchanged. No partition, fw label,
//        OTA receiver, signing key, RING_FORMAT or existing NVS-key change; the one new key is read
//        with its default. `buzzer` keeps its type and its detection-audio meaning, but no longer
//        covers the power cues. proto stays 2 on purpose: old apps still parse every key, and a bump
//        would make every shipped app refuse to update the board (needsNewerApp gates S3 OTA, nRF
//        DFU and the combined update; connect, status and config still work). The 2.2.1/2.2.2
//        apps call a muted 2.2.3 board fully silent, so the 2.2.3 apps ship first (RELEASE.md).
//        nRF app unchanged (v3).
//        Also from the 2026-10-28 firmware review: the OTA anti-rollback floor compiles
//        unconditionally (the ACAB_OTA_VERSION_FLOOR switch every env set is gone; same code); the
//        live notify stops eliding after CH for a record with no Remote ID fields (same frames,
//        fewer rebuilds); an unmatched BLE advert no longer parses its company ID and name for
//        nothing (one shared acabBleAdvName); the seizure auto-wipe counts physical starts through
//        acabPhysicalStart, the same rule as the pairing window (detLogBegin(bool)).
//        beacon-board: RAM 78796 bytes (same as 2.2.2), flash 1034001 bytes (+344).
// 2.2.2: three detection changes, all in lib/acab_core, so every build gets them. No partition, fw
//        label, OTA receiver, signing key, BLE proto, RING_FORMAT, NVS-key or wire-key change: every
//        OTA-capable board takes it over the air and keeps its bonds, settings and offline log (the
//        beacon-c5 builds have no OTA entry and update by USB reflash). The nRF co-processor app is
//        unchanged (still v3).
//        (1) Body cams: Axon's own Bluetooth SIG numbers match with no OUI, as service data under
//        0xFE6B or manufacturer data under company ID 0x034D, each with a payload, and 0x034D only
//        with its serial shape (0x02 + 9 uppercase letters or digits): conf 75, detail "Axon
//        Bluetooth ID", ranked below the BWCDEVICE tag and above the Axon OUI (axon_detect.cpp,
//        AXON_SIG_* in axon_signatures.h). Own field capture: 7 + 2 devices; the serial gate drops
//        the one off-block 0x034D advert, which leaves 1 on a random address the OUI path cannot see.
//        (2) Network cameras (opt-in): an SSID of "Dash-" plus exactly four digits on a beacon or
//        probe response reports a fleet dashcam at conf 65, detail "fleet dashcam", on any MAC, only
//        when no OUI row named the transmitter (netcam_detect.cpp).
//        (3) Trackers: a Find My offline frame whose status byte declares an AirTag is named "Apple
//        AirTag (offline)"; every other type keeps "Apple Find My (offline)". Display only: every
//        type still matches at 85 (tracker_detect.cpp).
//        beacon-board: RAM 78796 bytes (same as 2.2.1), flash 1033657 bytes (+376).
// 2.2.1: fixes from the 2026-10-11 firmware review. No partition, fw label, OTA receiver, signing
//        key, BLE proto, RING_FORMAT or NVS-key change: every fielded board takes it over the air
//        and keeps its bonds, settings and offline log. The two NVS keys it adds are new
//        ("acab-ble"/"owned", "acab-buf"/"pboot") and read with defaults.
//        SECURITY FIX, EVERY BUILD: a peer replaying a bonded phone's address could start a repeat
//        pairing, and the pinned NimBLE-Arduino's stock REPEAT_PAIRING handler deleted the owner's
//        bond and paired the peer in its place, at any time. tools/patch_nimble_repeat_pairing.py
//        now patches the library at build time (both 1.4.3 and 2.x; the build aborts on unknown
//        text) so a repeat pairing is refused and the link dropped unless the two-minute pairing
//        window is open (acabRepeatPairingAllowed). Auth admission is the pure acabAuthAdmit
//        (pair_window.h, truth-table tested), a refused fresh bond is deleted, and a sticky NVS
//        "owned" flag keeps a board that has held a bond closed to new phones if its bond store
//        empties. USER-VISIBLE: a phone that forgets the beacon must power-cycle it and pair within
//        two minutes, like a new phone.
//        PRODUCTION, EVERY BUILD: (1) the offline buffer's 6-boot auto-wipe counts only physical
//        starts (reset reason POWERON, EXT or DEEPSLEEP); panic, watchdog, brownout and OTA restarts
//        no longer advance it. A wipe also arms the retained core dump's erase and prints
//        "[buf] auto-wipe: ..." on serial. (2) The sink queue never blocks a radio task (zero-wait
//        enqueue for every item), a lost first-sighting edge re-arms, Desert and network-camera rows
//        are admitted only with more than 8 free slots, refusals are counted, and the sink task is
//        on the task watchdog. (3) Dedup eviction tiers: Desert rows first, then trackers, then
//        everything else (dedup_evict.h). (4) Remote ID over Wi-Fi checks the OUI type (0x0D),
//        decodes within the vendor IE, and skips a non-Remote-ID IE instead of stopping there; one
//        track per MAC across two BasicIDs; short IDs are no longer dot-padded. (5) A "Flock-" SSID
//        needs a hex tail of 4+ digits and an "FS-" name 4+ hex digits; the uncaptured glasses
//        company IDs (Luxottica, Snap, Vuzix, and Snap's 0xFE45) report at 49 as vendor-only.
//        beacon-board/main.cpp builds (beacon, oui-spy, beacon-c5): mute silences every cue,
//        including the power-down motif and the rev-B hold-to-start beep (LED flash only); the boot
//        jingle plays only on a physical start; the idle LED heartbeat starts after the soft-power
//        gate commits; otaBootCheck runs before the core-dump probe.
//        Dual-radio beacon only: a stranded nRF is held in reset through deep sleep; the USB
//        "nrfdfu" command needs the pairing window; a 'D' heartbeat whose scan flag disagrees is
//        corrected (scanfix= on [diag]); UART overruns discard to the next newline and are counted
//        (ovf=); an advert line whose AD lengths do not tile its payload is rejected; [diag] adds
//        sinkdrop=. nRF co-processor app v3 (its own image, BLE DFU): a 16-slot bounded dedup probe
//        with age-based eviction (nrf_dedup.h), a per-MAC Remote ID bypass limit, the 'D' line
//        appends the ignore count and the Remote ID forward count after its fixed 0, overruns
//        discard to the newline, the unused 'RS' command is gone.
//        mesh-detect only: no phone-derived coordinates and no boot ping on the public channel 0;
//        the mesh UART write is serialised.
//        beacon-board: RAM 78796 bytes (+432 vs 2.2.0), flash 1033281 bytes (+3124).
// 2.2.0: NEW BOARD env:beacon-c5: one Seeed XIAO ESP32-C5 (Bluetooth plus 2.4 and 5 GHz Wi-Fi on
//        one radio, no nRF) on pioarduino (Arduino 3.3.12 / ESP-IDF 5.5.5, NimBLE-Arduino 2.5.1);
//        S3 envs stay on Arduino 2.0.17 / NimBLE 1.4.3 and the shared core carries version guards.
//        Label "beacon c5", 4 bonds (resolving list holds 5). On the DIY flasher page as a USB
//        image since 2026-10-08 (web/build-flasher.sh), with no OTA manifest entry: updates are
//        USB reflashes. env:beacon-c5-devkitc is the same build for Espressif's ESP32-C5-DevKitC-1
//        (issue #2; label "beacon c5 devkitc", buzzer GPIO23, RGB LED GPIO27 via ACAB_LED_RGB),
//        untested on hardware here. A new board is a minor bump for fw and both apps.
//        PRODUCTION, EVERY BUILD: (1) live Wi-Fi detections carry their frame's channel, wire key
//        "ch" (elided second, after cid; never on replayed rows), shown in the apps and exported as
//        CSV columns; oui-spy, beacon and beacon-c5 serial lines print " ch=N" (mesh-detect's does
//        not). (2) The Wi-Fi drone vendor-OUI fallback fires only on access-point frames (beacon,
//        probe response, NAN Remote ID): every Parrot "drone" in the field logs was a probing
//        client. (3) Desert no longer forces that fallback on BLE or Wi-Fi, and the fallback obeys
//        the drone master toggle (in the owner's logs it labelled 12 DJI Osmo cameras and a
//        Hasselblad as drone gear vs 1 named drone). (4) The advertising start and its supervisor
//        log the outcome ("restart refused (normal while a link opens)" on a reconnect race). (5)
//        New rows: DJI C8:A1:62 (drone fallback); SkyBell 68:F0:D0 and 9C:54:DA, Canary D8:42:E2,
//        Canary MA-M 7C:70:BC:5 (network camera). (6) A link that never passed the encrypted-bond
//        check skips the disconnect teardown (which wiped the retained away-row fix and re-armed
//        capture per refused stranger). (7) The offline buffer's record check no longer
//        range-checks src and method, so a new source or method is not read as corrupt.
//        SECURITY FIX, EVERY BUILD: the new-phone pairing window could reopen. Since 2.0.5 it was a
//        32-bit millis() deadline read through a signed compare, and the latch that held it shut
//        tripped only on a connect, pre-auth or nRF DFU attempt. A board with a bonded owner and
//        no connection attempt for about 25 days after its window closed read the window as open
//        again for about the next 25 days, so a stranger in range could pair with it. The window
//        is now a 64-bit esp_timer deadline with no latch (acabPairWindowRemainingMsAt in
//        pair_window.h, host-tested at expiry, 25 days past it and one 2^32 ms wrap after
//        opening). Enforcement is hard-wired: the acabBlePairGateEnable() opt-in is gone (every
//        target already called it), and acabBleBegin() no longer starts advertising.
//        REMOVED (an older app keeps working: every removed Status key was optional, and the
//        board ignores a removed Config key):
//        - Stationary capture: Config {"bufall"}, Status "bufall" and "bufsat", the 15-minute
//          re-arm tick and the 64-boot undrained-wipe threshold (6 boots now applies to every
//          board). NVS acab-buf "bufall" and "bufsat" are no longer read. Also detLogClearKey(),
//          which had no production caller. UPGRADE: sync a board that ran Stationary capture with
//          the app (an app OTA connects, and the app syncs on connect) before a USB flash to
//          2.2.0, or the 6-boot auto-wipe can erase its undrained log on its first 2.2.0 boot.
//        - The {"diag":true} reply (wseen, bseen, sdrop and the sd*, sqHigh, nElide, nOver, hTrim,
//          hOver and cd* fields), its serial lines, and the sink-drop and high-water counters only
//          it read. The live elide and over-cap counts and the replay over-cap count stay on their
//          rate-limited serial warnings.
//        - The bench nRF black box: Status "nbb", capture-build {"bbdump"} and {"bbclear"}, and
//          the beacon S3's "B" replay parser. The beacon [diag] line lost bb=. The nRF source
//          drops its ring and the never-run ACAB_BLE5_EXT scan; its shipped image is unchanged,
//          still sends 0 as the D line's fourth field, and keeps the first-boot wipe.
//        - Capture builds only: the Falcon-OUI FAL-DATA, FAL-MGMT and fwnote labels and the
//          08:3A:88 WATCH rows (a Falcon-OUI probe logs as PROBE:<ssid>); the capture [diag] line
//          lost watch_data and falcon_*.
//        Tooling: firmware CI has no paths filter, so the drift check's trigger-path guard is gone;
//        tools/stamp_app_desc.py restamps through release_tools.restamp_app_desc (stdlib only),
//        not esptool plus a build-time pip install.
//        beacon-board only: nRF advert lines go through the strict host-tested parser (nrf_line.h);
//        a malformed "A" line is dropped whole and counted as rej= on [diag].
//        beacon-c5 only: the 5 GHz pass and its "wifi5" Status/config key.
//        beacon-board: RAM 78364 bytes (-96 vs 2.1.0), flash 1030157 bytes (-6324).
// 2.1.0: adds WatchGuard Video's block, 00:1D:96, to the opt-in Motorola sub-toggle
//        ({"motorola":bool}, default OFF on every board). A match reports body cam at conf 45,
//        like the Motorola rows, but with its OWN detail string "WatchGuard Video OUI", so the
//        apps name the registrant instead of the parent company. Table and provenance:
//        bodycam_vendor_signatures.h (WATCHGUARD_VIDEO_OUI); evidence: docs/signatures.md.
//        THIS IS A PRODUCTION CHANGE: a board with the sub-toggle on (or Desert on) now reports
//        that block on BLE and WiFi. An app that predates the string still shows the row, as a
//        body cam with the generic fallback vendor and explainer, until it learns the label.
//        The number jumps from 2.0.9 to 2.1.0 so firmware and both apps (2.1.0) share a version
//        again; OTA compares 2.1.0 above 2.0.9 on the board and in both apps.
//        SECOND PRODUCTION CHANGE: a blank core dump partition no longer reads as "erase
//        required". The pinned IDF answers ESP_ERR_INVALID_SIZE for a blank partition, and the
//        probe since 2.0.6 took only ESP_ERR_NOT_FOUND as empty, so every boot printed the
//        UNREADABLE/INVALID line and a board that linked to a phone erased the 64 KB partition
//        once per boot. acabCoredumpProbe now proves emptiness by reading the whole partition
//        (coredumpPartitionBlank in coredump_report.cpp, 13-14 ms per boot on a rev-A board).
//        beacon-board: RAM 78460 bytes (unchanged from 2.0.9), flash 1036481 bytes (-2444; the
//        same release removes dead code, which is more than the new table and probe add).
// 2.0.9: adds a SECOND Axon OUI, D8:1F:65, beside the registry block 00:25:DF. UNLIKE 2.0.8 THIS
//        CUT IS NOT A PRODUCTION NO-OP: axon_detect.cpp's signature goes ouiCount 1 -> 2, so a
//        shipping build now matches that prefix on both paths: at the signature's confidence 75 on
//        BLE, and at the WiFi path's fixed 65. The block was attributed from field capture rather than the registry,
//        which lists its holder only as "Private" - nine MACs carrying two independent Axon
//        identifiers, five of them owner-confirmed by eye on 2026-09-19. Provenance and the
//        standing module-maker caveat are in axon_signatures.h (AXON_OUI_BWC_FIELD).
//        SECOND PRODUCTION CHANGE: the opt-in offline buffer gains a flood limit (det_log.h
//        DET_LOG_RATE_*): a token bucket on signature rows, a persisted "bufrl" Status key when it
//        refuses one, and a {"diag":true} line with this boot's refusal counts.
//        beacon-board with both changes: RAM 78460 bytes (78428 before the flood limit, which was
//        byte-identical to 2.0.8), flash 1038925 bytes.
//        Capture-only: the 0x087F vendor table grows 8 -> 32 slots and its TABLE FULL notice now
//        names the refused MAC and always prints a table's first refusal. That part sits inside
//        ACAB_CAPTURE_BUILD and reaches no product image.
// 2.0.8: closes the OTA key rotation, and reworks the capture-only vendor table. THE SHIPPING
//        IMAGE IS A NO-OP: apart from the version bump itself, the OTA signing-key file and the
//        release tooling, every source change in this cut sits inside ACAB_CAPTURE_BUILD, so no
//        code change reaches a production build of beacon-board or beacon-board-revb. Same
//        flash size, same RAM, identical in every code byte. The .bin is NOT byte-identical to
//        2.0.7: the version string is baked at three sites (esp_app_desc.version, written by
//        tools/stamp_app_desc.py; the boot banner in beacon-board main.cpp; the literal the BLE
//        status fwbuf in acab_ble_service.cpp reads), and the ELF sha256 field of esp_app_desc,
//        the image checksum and the appended image sha256 follow from that. Measured with cmp -l
//        against the published 2.0.7 images: 68 bytes in five ranges on the rev-A beacon-board,
//        mesh-detect and mesh-detect-ch1 (the same three sites: oui-spy builds src/beacon-board/
//        and prints the other branch of that banner pair, the mesh-detect images print their own
//        in src/mesh-detect/main.cpp); 67 in five on beacon-board-revb, where the new ELF sha256
//        starts with the old byte and shortens that run; and 67 in six on oui-spy, where a byte
//        inside the trailing checksum-and-sha256 run matches and splits it. Nothing else differs.
//        The version moves so firmware and both apps stay aligned; there is no detection or
//        behavior change for a user who takes the update.
//        OTA TRUST ROOT: the transition is over. release_tools.OTA_ROTATION is back to None, so
//        the signer must equal the baked root again, and ota_signing/beacon_ota_pub.der now
//        holds the PRODUCTION key (SPKI SHA-256 c5d86430...99e9) in place of the retired
//        development key (39e03b15...3df1). 2.0.7 was the one cut allowed to differ. A board
//        that never installed 2.0.7 still trusts the development key and CANNOT verify a
//        production-signed image, so the 2.0.7 transition build has to stay reachable; see
//        tools/RELEASE.md.
//        CAPTURE ROUTING: the per-vendor table no longer infers its group from the tag's first
//        letter. That inference ("A" meant Axon, anything else Motorola) held only while the
//        list carried exactly two vendors with different initials, and the first row outside
//        that pair would have landed in the Motorola table and inflated moto_ble - a counter
//        whose ZERO is a result worth quoting. Each row now states its VendorGroup. Routing is
//        per advert: a packet naming more than one group is COUNTED under each and slotted once,
//        into the lowest-numbered group present. It is not per device: a device that splits its
//        identifiers across packets can hold a row in more than one table (vendor_capture.h,
//        GROUP ROUTING).
//        CAPTURE TABLE: adds SIG company ID 0x087F as a third group with its own 8-slot
//        reservation and a pcam_ble counter on the wifi_diag line. The registrant was unknown
//        when the row was written; it resolves to Phillips Connect Technologies LLC, a trailer
//        telematics vendor, corroborated inside our own drive data by a PCTGW_ device sharing
//        the population. The advertised "PCAM_" name is a vendor-chosen label and is NOT
//        evidence of a camera. Capture-only: it logs and counts, never classifies, never fills
//        AcabDetection, never reaches the apps. Whether the family belongs in the list at all is
//        an open product question, not a settled one.
//        TESTABILITY: the table, the group routing, the identifier scan and the per-MAC
//        reservation moved to lib/acab_core/vendor_capture.h, which the host suite can compile
//        without Arduino or NimBLE (tools/host-tests/test_vendor_capture.cpp, same reasoning as
//        sink_claim.h). Adds a static_assert that the table fits the uint8_t hit mask, and one
//        that every row's group is below VG_N (the scanner indexes gVendorTab with it); both are
//        evaluated by the host suite as well as by the capture build.
// 2.0.7: network-camera table expansion and a Flock grading correction.
//        NETCAM: 14 more registry-verified MA-L blocks (Blink x6 under its own "Blink by Amazon"
//        registrations, Night Owl, SkyBell, Juan OEM x4, Ezviz 38:F2:5D, Uniview 14:BA:88; the
//        table grows 180 -> 194) plus a new CAMERA_VENDOR_PREFIX table of four MA-M /28 blocks
//        (Amcrest, Wyze, Swann, WUUK) matched at their full 28-bit width after a binary-search
//        miss. Every new row is registry-tier (validated=0, confidence 65); the detector stays
//        opt-in and still reports "<Vendor> on wifi".
//        FLOCK: the anchored BLE name forms (Penguin-, FS-, Flock prefix) rank 80 only with the
//        0x09C8 manufacturer co-signal. The former "public address" co-signal keyed on the
//        802.11 U/L bit, which does not encode BLE address type, so name-only hits now stay at
//        70 on every address. The "FS Ext Battery" literal still ranks 80 on its own.
//        OTA TRUST ROOT: this image bakes in the PRODUCTION signing key and is the transition
//        cut, signed with the retiring development key so every fielded 2.0.5/2.0.6 board
//        accepts it and trusts the production key from its next boot. 2.0.8 onward is signed
//        with the production key only.
//        DESERT: BLE nearby-device rows no longer claim "hardware OUI" from the 802.11 U/L bit,
//        which a resolvable private address leaves clear. The controller's address type is now
//        plumbed through acabScannerIngestBLE (AcabBleAddrType): the native NimBLE scan on the
//        single-radio boards labels public/random exactly, and the dual-radio path, whose nRF
//        forward line carries no type, says "OUI unknown" for a clear-bit BLE address
//        instead of guessing. A RANDOM report also sets randomAddr, so the OUI-on-random
//        durability cap is reachable for the first time on native-BLE boards.
// 2.0.6: adds capture instrumentation for i-PRO BWC4000 activation accessories and Getac
//        BC-02/BC-03 cameras plus TB/HS vehicle triggers. These are capture candidates, not
//        production classifiers, until a ground-truthed advert supplies a stable passive value.
//        Phone companions also expose Live Mode by default and add scoped device mutes.
// 2.0.5: the two-review hardening round. No new detection categories; the wire, the grading and
//        the radio hot path got safer.
//        WIRE: `cid` (BLE manufacturer company ID) is now actually emitted in every detection
//        record - both apps had parsed, rendered and exported it while the firmware never sent
//        it, so the glasses/tracker diagnosability story was fiction. First field elided on a
//        tight-MTU live notify; replay records always carry it.
//        GRADING: the "*-FALCON" SSID branch is gated on self-attestation like its "Flock-"
//        sibling, so a probe REQUEST regrades to M_PROBE/72 instead of earning beacon-tier 85;
//        both remaining raw-strncpy SSID copies clamp through acabSanitizeAscii; a Raven vendor
//        UUID is recognized past the 16-slot svc16 cap (evidence displaces filler).
//        HOT PATH: detLogBufferAll() no longer runs inside the dedup critical section (nothing
//        but plain memory access belongs inside portENTER_CRITICAL; the flag read itself is
//        lock-free, see its definition in det_log.cpp).
//        PAIRING: mesh-detect now enables the connect-time pairing gate (USB replug arms the
//        window, cellAbsent=true); previously any stranger in radio range could bond and reach
//        clearlog/key/toggles.
//        OTA: acabOtaVersionPack refuses a dotted field past 1023 as malformed instead of
//        saturating (2.0.1023 no longer aliases 2.0.5000); both apps validate the running
//        version as ASCII digits only (fullwidth/Arabic-Indic/Devanagari digits could spoof
//        the >= compare and disarm rollback) with cross-platform leading-dash parity.
//        Plus UBSan enum clamp on ODID status, uint32/int16 clamps at every app decode
//        boundary, and the dev-OTA-key fingerprint pinned in the release verifier.
//        ALSO IN THIS CUT (landed in the same tree before the hardening round): BLE proto 1->2
//        (the nrfdfu physical-window re-gating is the breaking part), OTA project-identity
//        binding + health-gated trial confirmation + durable trial records, Desert toggle NVS
//        persistence, det_log fault latches/saturation + record-everything support, and the
//        drone vendor-OUI table rework (MA-M/MA-S prefix narrowing, Autel 18:D7:93 dropped).
// 2.0.4: Arlo, and the first SSID match in the netcam category.
//        DETECTION: Arlo Technology netcam OUIs 59 -> 62 (A4:11:62, FC:9C:98, 48:62:64). Arlo had
//        been named on netcam_signatures.h's "why not" line with NO reason while Nest and Blink
//        each had one, i.e. swept in by association. It holds 3 blocks and ships nothing with a
//        radio but cameras, doorbells and the hubs that serve them, so it passes the narrowness
//        test more cleanly than Wyze. FIRST VENDOR HERE ADMITTED ON OUR OWN CAPTURE rather than a
//        registry pull: the 2026-07-24 drive logged 12 distinct Arlo devices, 3 of them
//        broadcasting an ARLO_VMB_ SSID. Still validated=0 - the SSID proves the hardware, only
//        an eyeball proves a camera.
//        NEW MATCH METHOD: NETCAM_SSID_ARLO_PREFIX ("ARLO_VMB_", plus the uncaptured NETGEAR-era
//        "NTGR_VMB_"), M_SSID at confidence 88 - ABOVE every OUI tier in that table including the
//        eyeball-validated 75, for the same reason the Flock SSID earns 88: the device states its
//        own vendor instead of being inferred from a block. Reports "Arlo base station", NOT
//        "camera", because a hub is what the SSID proves. Checked BEFORE the OUI so a weaker 65 on
//        the same frame cannot win. WiFi-only on purpose (the discontinued Arlo Security Light is
//        BLE, and a porch light must never be labelled a camera).
// 2.0.3: the BLE link round, plus two detection additions.
//        DETECTION: Google Find Hub / FMDN separated trackers (Eddystone service data
//        0xFEAA, frame type 0x41 ONLY - the near-owner 0x40 form is deliberately not
//        matched, see tracker_detect.cpp). This closes the second-largest tracker
//        network in the US and makes the follow-me scorer mean something for the
//        Android ecosystem, which it previously did nothing for. Netcam OUIs 43 -> 59:
//        Ezviz (14 blocks, Hikvision's consumer brand with its OWN registrations, so the
//        Hikvision rows never caught it), Lorex, Swann. TP-Link/Tapo and Foscam were
//        evaluated and REJECTED with the reasoning recorded in netcam_signatures.h.
//        BLE LINK: CCCD slots raised to 32 so the 8 bond slots are real - the store
//        saturated after 2 fully-subscribed bonds, and a CCCD overflow calls
//        ble_gap_unpair_oldest_except(), i.e. IT DELETES A BOND, with nothing on the wire to
//        say so. Bond slots 3 -> 8. The firmware version no longer goes out in the scan
//        response. Advertising re-arms after GAP preemption, so a board cannot end up silently
//        un-advertising and indistinguishable from a dead one. New GAP/pairing serial
//        diagnostics (enc_change status, disconnect reason, peer identity), which are what
//        named every fault in this round instead of guessing. Address privacy (rotating RPA) is
//        implemented and OFF: proven on air and on Android, and iOS cannot connect through it.
//        That build option was removed later; docs/ble-protocol.md holds the bench note.
// 2.0.2: everything in 2.0.1 plus its review round. Network cameras got their own buzzer
//        pattern and now honour their own opt-in; the glasses classifier scores all three
//        match surfaces instead of returning on the first; the WiFi Axon detail strings match
//        the apps' exact-match contract. Also the maker-led row title: both apps now lead an
//        unnamed detection with the manufacturer the device broadcast.
// 2.0.1: glasses 0x01AB un-gated on ground truth, plus the 16-bit member-UUID and HeyCyan
//        UUID surfaces; Ring/Wyze/Anker-eufy camera OUIs; the Axon OUI matched on WiFi.
//        All of it lives in lib/acab_core, so these builds get it too.
// 2.0.0: the Colonel Panic builds pick up the full v2 detection set the beacon board ships
// with (offline buffer, watchlist/custom category, ignore list, refreshed OUIs, glasses).
#ifndef ACAB_FW_VERSION
#define ACAB_FW_VERSION "2.2.5"
#endif

#endif // ACAB_VERSION_H
