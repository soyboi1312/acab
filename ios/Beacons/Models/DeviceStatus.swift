import Foundation

/// One firmware-version policy for offer, install and post-reboot confirmation. The board packs
/// only the numeric core, so suffixes never make an otherwise-equal image newer.
enum FirmwareVersionPolicy {
    static func isValid(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 31 else { return false }
        let pieces = value.split(separator: "-", maxSplits: 1,
                                 omittingEmptySubsequences: false)
        guard let core = pieces.first, !core.isEmpty else { return false }

        if pieces.count == 2 {
            let suffix = pieces[1]
            guard let first = suffix.utf8.first, isASCIIAlphaNumeric(first),
                  suffix.utf8.allSatisfy({ isASCIIAlphaNumeric($0) || $0 == 0x2D || $0 == 0x2E })
            else { return false }
        }

        let fields = core.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(fields.count) else { return false }
        var anyNonzero = false
        for field in fields {
            guard !field.isEmpty, field.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                  let number = UInt64(field), number <= 1023 else { return false }
            anyNonzero = anyNonzero || number != 0
        }
        return anyNonzero
    }

    static func isAtLeast(_ have: String, _ want: String) -> Bool {
        guard isValid(have), isValid(want) else { return false }
        func fields(_ value: String) -> [UInt64] {
            let core = value.split(separator: "-", maxSplits: 1).first ?? Substring(value)
            return core.split(separator: ".").compactMap { UInt64(String($0)) }
        }
        let current = fields(have)
        let target = fields(want)
        for index in 0..<max(current.count, target.count) {
            let lhs = index < current.count ? current[index] : 0
            let rhs = index < target.count ? target[index] : 0
            if lhs != rhs { return lhs > rhs }
        }
        return true
    }

    /// Belt-and-braces OTA revision gate. The PRIMARY defence is that rev-B firmware reports a
    /// distinct fw label ("beacon board rev-B", set in platformio.ini) and the manifest is KEYED by
    /// that label (FirmwareManifest.build(forFwLabel:) is a dictionary lookup), so a rev-B board
    /// cannot resolve the rev-A entry at all. This catches a re-unified label or a hand-edited
    /// manifest: when the board TELLS us its revision ("A" or "B"), the label we would flash from
    /// has to agree. Anything else (absent, an unknown letter) is "not told" and does not block. A
    /// wrong-image flash parks the unit after every boot and is USB-recovery only, so a false
    /// refusal is by far the cheaper error. Callers: BLEManager.startFirmwareUpdate (the engine)
    /// and DeviceView.revisionMatchesManifest (the offer and the card).
    /// TWIN: revisionMatchesManifest in android DeviceScreen.kt, the same rule.
    static func revisionMatches(boardRev: String?, fwLabel: String) -> Bool {
        guard let rev = boardRev, rev == "A" || rev == "B" else { return true }
        return fwLabel.lowercased().contains("rev-b") == (rev == "B")
    }

    private static func isASCIIAlphaNumeric(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x61 && byte <= 0x7A)
    }
}

/// Device status from the Status characteristic (read + notify).
/// JSON keys live in docs/ble-protocol.md.
struct DeviceStatus: Equatable {
    let firmware: String     // "fw"
    let uptime: Int          // seconds ("up")
    let ble: Bool
    let wifi: Bool
    let wifiEco: Int         // WiFi eco sleep, seconds between sweeps (0/3/7/15); 0 = continuous
    let wifi5: Bool?         // 5 GHz pass in the Wi-Fi hop; only beacon-c5 sends it, so nil = no
                             // 5 GHz radio, control hidden. TWIN: Android DeviceStatus.wifi5 (Models.kt)
    let flock: Bool          // ALPR (Flock) detector enabled
    let drone: Bool          // drone (remote ID) detector enabled
    let droui: Bool          // drone vendor-OUI FALLBACK enabled ("droui"). Sub-option of `drone`:
                             // when on, a DJI/Parrot OUI with no Remote ID is flagged too. OFF by
                             // default because a stationary Parrot gadget can't be told from a drone,
                             // so it's a false-positive source; the RID path stays on regardless.
    let axon: Bool           // body-cam (Axon) detector enabled
    let tracker: Bool        // BLE item-tracker detector enabled
    let glasses: Bool        // recording / smart-glasses detector enabled
    let ncam: Bool           // network-camera (branded IP-camera OUI on WiFi) detector enabled ("ncam").
                             // OFF by default, exactly like the drone-OUI opt-in: catching it needs the
                             // 802.11 DATA-frame source-MAC path, which stays disabled unless opted in.
    let buzzer: Bool         // detection/session alert audio on/off; physical power cues are independent
    let volume: Int          // buzzer loudness, 0...100
    let ledEnabled: Bool     // onboard LED / idle heartbeat on ("ledon"; absent = on, the default)
    let powerSounds: Bool?   // startup/shutdown sounds on ("psnd", 2.2.3+). They play through the
                             // alert mute; nil = older firmware or no buzzer (Mesh-Detect), so no
                             // such switch and the toggle is hidden.
                             // TWIN: Android DeviceStatus.psnd (Models.kt)
    let focus: Bool?         // finder focus live ("focus", 2.2.4+). nil = older firmware, which
                             // ignores {"focus"} and drops a network camera's repeats, so the
                             // finder stays off for cameras. TWIN: Android DeviceStatus.focus (Models.kt)
    let bufCount: Int        // detections currently buffered on the board ("buf")
    let bufferingOn: Bool    // offline buffering enabled ("bufon")
    /// The board's signature-row flood limit refused at least one row ("bufrl"), so some real
    /// detections may be missing from the offline log. Persisted by the board until a successful
    /// clear and sent only while true, so absence on each fresh frame means false.
    /// Twin: Android DeviceStatus.bufferRateLimited (Models.kt).
    let bufferRateLimited: Bool
    /// Latched offline-buffer fault mask ("buferr"). Bits 0x01...0x10 are raw-ring failures,
    /// 0x20 is an offline-buffer metadata load/save failure (generation, anchors, privacy lifecycle,
    /// and diagnostic state), and 0x40 is a cryptography failure. Firmware retries eligible work,
    /// but these historical bits remain set until a successful physical clear.
    let bufferFaults: Int
    /// The authenticated phone offered a durable buffer key that does not match the key protecting
    /// this nonempty history generation. Replay is denied and history is preserved. The firmware
    /// emits `keymis:true` only for that authenticated session; absence means false.
    let bufferKeyMismatch: Bool
    let desertMode: Bool     // Desert mode enabled ("desert")
    let ignoreCount: Int     // entries on the board's ignore list ("ign")
    let watchCount: Int      // entries on the board's watch list ("wat")
    let battery: Int?        // battery %, nil unless the board has a sense divider ("bat")
    let coproc: Bool?        // co-processor (nRF) alive on dual-radio boards ("co"); nil = single-radio / unknown
    let nrfUpdating: Bool?   // nRF is in its BLE-DFU window ("nrfup"); the board only emits it while
                             // true, so nil/false = not updating. `co` legitimately reads false for
                             // the whole window (the co-processor is in its bootloader, not answering
                             // UART), and without this the app cried radio fault over a healthy update.
    let nrfVersion: Int?     // running nRF co-processor app version ("nrfv"), a small monotonic int
                             // (NRF_APP_VERSION); nil when absent (single-radio boards, or the co-
                             // processor hasn't reported yet). Compared against the manifest's
                             // nrf.version to decide whether a co-processor update is available.
    let charging: Bool       // battery charging, VBAT sustained high ("chg"); absent = not charging
    let boardRev: String?    // carrier revision the board reports ("A" = the first 250, slide
                             // switch; "B" = button power + VBUS sense). nil on firmware older than
                             // 2026-07-28 and on single-radio builds, which never emit it.
    let wiping: Bool         // a deferred buffer erase is still sweeping ("wiping"); absent = idle
    let moto: Bool?          // broad Motorola-OUI sub-toggle ("moto"); nil = pre-split firmware with
                             // no switch of its own. BLEManager.ingestStatus mirrors both into
                             // bufferWiping / motorolaOn / motorolaSupported.

    /// BLE JSON contract version the board reports; 0 when the firmware predates the key.
    let protoVersion: Int

    /// The newest contract this build knows how to parse. Raise it in the SAME commit that teaches
    /// the app that contract, never ahead of it.
    static let supportedProtoVersion = 2

    /// True when the BOARD speaks a newer contract than this app understands. The honest response
    /// is to say so and stop trusting the parse, rather than keep reading fields whose meaning may
    /// have changed underneath. Mirrors the firmware-update nudge, pointed the other way.
    var needsNewerApp: Bool { protoVersion > DeviceStatus.supportedProtoVersion }
}

extension DeviceStatus: Decodable {
    enum CodingKeys: String, CodingKey {
        case fw, up, ble, wifi, wifiEco, flock, drone, axon, tracker, glasses, buzzer
        case bodycam     // clearer alias for `axon` (ble-protocol.md prefers it); today's firmware
                         // still EMITS only `axon`, so read bodycam first and fall back, exactly
                         // as Android does, so a firmware-side rename cannot strand this app
        case droui       // drone vendor-OUI fallback enabled; absent = off (the default)
        case ncam        // network-camera detector enabled; absent = off (the default)
        case wifi5       // 5 GHz Wi-Fi pass on; absent = no 5 GHz radio (every S3 build)
        case vol         // firmware sends "vol"; we call it `volume`
        case ledon       // onboard LED master; the board omits it when on, so absent = on
        case psnd        // power sounds switch; absent = firmware before 2.2.3, or no buzzer (Mesh-Detect)
        case focus       // finder focus live; absent = firmware before 2.2.4
        case buf, bufon, buferr, keymis  // offline buffer state, faults and key mismatch
        case bufrl       // flood limit refused a row; the board emits it only while true
        case desert      // Desert mode (report every device)
        case ign         // board ignore-list count
        case wat         // board watch-list count
        case bat         // battery %, sense-divider boards only
        case co          // co-processor (nRF) alive, dual-radio boards only; absent on single-radio
        case nrfup       // nRF BLE-DFU in progress; the board emits it only while true
        case nrfv        // running nRF co-processor version (int); absent until the co-proc reports
        case chg         // battery charging flag
        case rev         // carrier revision, "A" or "B"; absent on older/single-radio firmware
        case wiping      // deferred buffer erase still sweeping; the board emits it only while true
        case moto        // broad Motorola-OUI sub-toggle; absent on pre-split firmware
        case proto       // BLE JSON contract version; ABSENT MEANS 0 (see protoVersion)
    }

    init(from decoder: Decoder) throws {
        let k = try decoder.container(keyedBy: CodingKeys.self)
        // ABSENT MEANS 0, not unknown. Every firmware shipped before 2026-08-06 omits this key and
        // is fully compatible with this app, so a missing key must read as "fine", never as a
        // warning. Only a board reporting a HIGHER proto than this app understands is a problem.
        protoVersion = (try? k.decode(Int.self, forKey: .proto)) ?? 0
        firmware = (try? k.decode(String.self, forKey: .fw)) ?? "ESP32"
        uptime   = (try? k.decode(Int.self, forKey: .up)) ?? 0
        ble      = (try? k.decode(Bool.self, forKey: .ble)) ?? false
        wifi     = (try? k.decode(Bool.self, forKey: .wifi)) ?? false
        wifiEco  = (try? k.decode(Int.self,  forKey: .wifiEco)) ?? 0
        wifi5    = try? k.decode(Bool.self, forKey: .wifi5)   // DO NOT default: absent = no 5 GHz radio
        flock    = (try? k.decode(Bool.self, forKey: .flock)) ?? true   // default on, absent = on like glasses
        drone    = (try? k.decode(Bool.self, forKey: .drone)) ?? true   // default on, absent = on like glasses
        droui    = (try? k.decode(Bool.self, forKey: .droui)) ?? false  // default OFF, absent = off like axon
        axon     = (try? k.decode(Bool.self, forKey: .bodycam))
                ?? (try? k.decode(Bool.self, forKey: .axon)) ?? false
        tracker  = (try? k.decode(Bool.self, forKey: .tracker)) ?? false
        glasses  = (try? k.decode(Bool.self, forKey: .glasses)) ?? true   // default on, like the body-cam detector
        ncam     = (try? k.decode(Bool.self, forKey: .ncam)) ?? false  // default OFF, absent = off like droui
        buzzer   = (try? k.decode(Bool.self, forKey: .buzzer)) ?? false
        volume   = (try? k.decode(Int.self, forKey: .vol)) ?? 80
        ledEnabled = (try? k.decode(Bool.self, forKey: .ledon)) ?? true   // absent = on (default)
        powerSounds = try? k.decode(Bool.self, forKey: .psnd)   // DO NOT default: absent = no switch
        focus       = try? k.decode(Bool.self, forKey: .focus)  // DO NOT default: absent = unsupported
        bufCount    = (try? k.decode(Int.self, forKey: .buf)) ?? 0
        bufferingOn = (try? k.decode(Bool.self, forKey: .bufon)) ?? false
        bufferRateLimited = (try? k.decode(Bool.self, forKey: .bufrl)) ?? false
        bufferFaults = max(0, (try? k.decode(Int.self, forKey: .buferr)) ?? 0)
        bufferKeyMismatch = (try? k.decode(Bool.self, forKey: .keymis)) ?? false
        desertMode  = (try? k.decode(Bool.self, forKey: .desert)) ?? false
        ignoreCount = (try? k.decode(Int.self, forKey: .ign)) ?? 0
        watchCount  = (try? k.decode(Int.self, forKey: .wat)) ?? 0
        battery     = try? k.decode(Int.self, forKey: .bat)   // nil when the key is absent
        coproc      = try? k.decode(Bool.self, forKey: .co)    // nil when absent (single-radio boards omit it)
        nrfUpdating = try? k.decode(Bool.self, forKey: .nrfup) // nil when absent (emitted only during a DFU window)
        nrfVersion  = try? k.decode(Int.self, forKey: .nrfv)  // nil when absent (single-radio, or not yet reported)
        charging    = (try? k.decode(Bool.self, forKey: .chg)) ?? false   // absent = not charging
        boardRev    = try? k.decode(String.self, forKey: .rev)  // nil when absent; DO NOT default to
                                                                // "A" - "we were not told" and "this
                                                                // is a rev-A board" must stay
                                                                // distinguishable to the OTA gate.
        wiping      = (try? k.decode(Bool.self, forKey: .wiping)) ?? false   // absent = idle
        moto        = try? k.decode(Bool.self, forKey: .moto)   // nil when absent: DO NOT default
    }
}

/// A user-visible consequence of the board's offline-buffer health fields. Keeping this policy
/// beside the decoded status makes the Log and board control show the same ordered warnings.
enum BufferHealthNotice: Hashable {
    case keyNotAccepted
    case storageFailed
    case floodRefused
    case persistenceErrorRecorded

    var title: String {
        switch self {
        case .keyNotAccepted: return "BUFFER KEY NOT ACCEPTED"
        case .storageFailed: return "OFFLINE LOG INCOMPLETE"
        // Twin: Android BufferHealthNotice.FLOOD_REFUSED (Models.kt). Title and detail must stay
        // byte-identical; both suites pin the full literals.
        case .floodRefused: return "DETECTION FLOOD REFUSED"
        case .persistenceErrorRecorded: return "BUFFER METADATA ERROR RECORDED"
        }
    }

    var detail: String {
        switch self {
        case .keyNotAccepted:
            #if targetEnvironment(macCatalyst)
            return "This Mac’s buffer key was not accepted. Existing history was preserved and was not replayed. Sync with the originating device, or explicitly clear the board buffer to transfer."
            #else
            return "This phone’s buffer key was not accepted. Existing history was preserved and was not replayed. Sync with the originating phone, or explicitly clear the board buffer to transfer."
            #endif
        case .storageFailed:
            return "Offline logging encountered a storage or encryption failure. Some offline detections may be missing or unavailable. Clear the offline buffer after reviewing or exporting it to reset this warning."
        case .floodRefused:
            return "the board refused a burst of detections that looked like a flood, so some real rows may be missing from the offline log. export what synced, then clear the board buffer to reset this warning."
        case .persistenceErrorRecorded:
            return "The board recorded an offline-buffer metadata save/load error. Current status may already reflect a successful retry; confirm buffer state and replay timestamps before relying on them. Clear the board buffer to reset this warning."
        }
    }

    var critical: Bool { self == .storageFailed || self == .keyNotAccepted }
}

extension DeviceStatus {
    /// Most severe first. Unknown future non-NVS bits surface as a storage failure instead of
    /// disappearing; a newer board can independently raise the protocol-version warning.
    var bufferHealthNotices: [BufferHealthNotice] {
        var result: [BufferHealthNotice] = []
        if bufferKeyMismatch { result.append(.keyNotAccepted) }
        if bufferFaults & ~0x20 != 0 { result.append(.storageFailed) }
        if bufferRateLimited { result.append(.floodRefused) }
        if bufferFaults & 0x20 != 0 { result.append(.persistenceErrorRecorded) }
        return result
    }
}

// MARK: - Battery advice

// A staged suggestion to charge the beacon, worked out in the app from the status frame's "bat"
// and "chg": the firmware does nothing of its own at a low battery. Three stages, each starting
// at or under its level. TWIN: android Models.kt BATTERY_ADVICE_LOW_PERCENT,
// BATTERY_ADVICE_SOON_PERCENT, BATTERY_ADVICE_NOW_PERCENT, BATTERY_ADVICE_REARM_MARGIN and the
// three BATTERY_ADVICE_*_MESSAGE strings, the same numbers and the same bytes
// (check-signature-drift.py pins each pair). The FAQ answer q-battlow (both faq-content.json
// copies) and docs/app-guide.md quote the three levels, the margin and where the first stage
// eases (its level plus the margin): change them together.
let batteryAdviceLowPercent = 20
let batteryAdviceSoonPercent = 10
let batteryAdviceNowPercent = 5
/// How far above a stage's level the battery must read before that stage eases. The board's
/// percent is a voltage estimate and climbs a few points when the radios ease off (the FAQ's
/// "Why does the battery percentage jump around?"), so a bare threshold would flap. 7 clears
/// the firmware's own figure for that rebound, about 30 to 50 mV, which is up to 6 points on
/// the 18% to 30% stretch of its curve, where the first stage sits (readBatteryPct in
/// firmware/src/beacon-board/main.cpp). Worked from that curve, not from a bench run of the
/// notice: the knob to turn if the advice still comes and goes, or lingers after a top-up.
let batteryAdviceRearmMargin = 7
let batteryAdviceLowMessage = "beacon battery is getting low. charge it when you get the chance."
let batteryAdviceSoonMessage = "beacon battery is low. charge it soon, or detection will stop."
let batteryAdviceNowMessage = "beacon battery is almost empty. plug it in now to keep detecting."

/// The stage of the charge suggestion, mildest first. TWIN: android Models.kt BatteryAdvice.
enum BatteryAdvice: Int, CaseIterable {
    case low, chargeSoon, chargeNow

    /// The battery level, in percent, at or under which this stage starts.
    var threshold: Int {
        switch self {
        case .low: return batteryAdviceLowPercent
        case .chargeSoon: return batteryAdviceSoonPercent
        case .chargeNow: return batteryAdviceNowPercent
        }
    }

    var message: String {
        switch self {
        case .low: return batteryAdviceLowMessage
        case .chargeSoon: return batteryAdviceSoonMessage
        case .chargeNow: return batteryAdviceNowMessage
        }
    }
}

/// The charge suggestion for a battery reading, given the one showing now (`previous`). None
/// while the board charges or reports no battery. Otherwise the most severe stage whose level
/// the reading is at or under; a stage that is showing eases only once the reading is
/// `batteryAdviceRearmMargin` above its level, and worsens at once.
/// TWIN: android Models.kt batteryAdvice, the same table in BatteryAdviceTest.
func batteryAdvice(percent: Int?, charging: Bool, previous: BatteryAdvice?) -> BatteryAdvice? {
    guard let percent, !charging else { return nil }
    let fresh = BatteryAdvice.allCases.last { percent <= $0.threshold }
    guard let previous, (fresh?.rawValue ?? -1) < previous.rawValue,
          percent < previous.threshold + batteryAdviceRearmMargin else { return fresh }
    return previous
}

extension DeviceStatus {
    /// Latest PUBLISHED beacon-board firmware this app was built knowing about (fw labels
    /// "beacon board" and "beacon board rev-B"): the two beacon entries of
    /// FirmwareManifest.fallback, the LATEST KNOWN value the firmware card prints for a label no
    /// manifest lists (FirmwareManifestStore.latestVersion(forFwLabel:)) and the default compare
    /// target of updateAvailable(latest:). A board with no listing is never called outdated
    /// against it (firmwareOutdated(listed:revisionCompatible:)). The live "update available"
    /// nudge comes from the fetched manifest; bump this on a beacon-board release so the offline
    /// path still matches. The Colonel Panic builds have their own literal,
    /// colonelLatestVersion. TWIN: LATEST_PUBLISHED_FIRMWARE in android FirmwareManifest.kt;
    /// check-signature-drift.py pins the pair.
    static let latestVersion = "2.2.5"

    /// Latest PUBLISHED firmware for the Colonel Panic single-board builds (fw labels
    /// "ACAB-ouispy", "mesh-detect-ACAB" and "mesh-detect-ACAB-ch1"), which the firmware manifest
    /// can list behind the beacon board (2.2.3 against 2.2.4 on 2026-11-26). Only the three
    /// Colonel Panic entries of FirmwareManifest.fallback read it; bump it when the manifest
    /// publishes a newer build for those labels, not when the beacon board moves. TWIN:
    /// LATEST_PUBLISHED_COLONEL_FIRMWARE in android FirmwareManifest.kt;
    /// check-signature-drift.py pins the pair.
    static let colonelLatestVersion = "2.2.3"

    /// Just the version number out of `fw` ("ACAB-ouispy 0.1.0" -> "0.1.0").
    var version: String { firmware.split(separator: " ").last.map(String.init) ?? firmware }

    /// `fw` with the trailing version stripped ("beacon board 1.7" -> "beacon board").
    var firmwareLabel: String {
        let parts = firmware.split(separator: " ")
        return parts.count > 1 ? parts.dropLast().joined(separator: " ") : firmware
    }

    /// The board as people name it: beacon slim or beacon battery for a beacon board, otherwise the
    /// fw label. Never a board revision: rev-C slim boards report "A" like rev-A, and the battery
    /// image's fw label ends in "rev-B" (older firmware may not send `rev`, so the label decides
    /// then). TWIN: Android DeviceStatus.productLabel.
    var productLabel: String {
        switch boardRev {
        case "A": return "beacon slim"
        case "B": return "beacon battery"
        default: return firmwareLabel.lowercased().contains("rev-b") ? "beacon battery" : firmwareLabel
        }
    }

    /// True for a Mesh-Detect board (no buzzer; its fw label starts "mesh-detect").
    var isMeshDetect: Bool { firmware.hasPrefix("mesh-detect") }

    /// The first firmware that applies the alert mute to the power cues too (alerts.cpp
    /// buzzerTone, 2.2.1). Before it a muted board still played the shutdown motif and the rev-B
    /// hold-to-start beep, and only volume 0 silenced them, so the Alerts caption and the Desert
    /// note describe the cues THIS board plays. From 2.2.3 the board sends "psnd" and the power
    /// cues follow that switch instead of the mute (see powerSounds). TWIN:
    /// MUTE_COVERS_POWER_CUES_SINCE and muteCoversPowerCues in AcabBleManager.kt;
    /// check-signature-drift.py pins the literal.
    static let muteCoversPowerCuesSince = "2.2.1"

    /// Does this board's firmware mute every cue, the power cues included? True from 2.2.1 on a
    /// board that sends no "psnd": 2.2.1 and 2.2.2, and a buzzer-less Mesh-Detect at any later
    /// version. A board that sends "psnd" (2.2.3+ with a buzzer) plays the power cues through the
    /// mute.
    /// False for a version that does not parse, which keeps the older description: a caption may
    /// promise less silence than the board delivers, never more.
    var muteCoversPowerCues: Bool {
        powerSounds == nil && FirmwareVersionPolicy.isAtLeast(version, Self.muteCoversPowerCuesSince)
    }

    /// Installed firmware strictly older than `latest`, using the exact validated numeric core
    /// the board packs. A suffix does not make an equal core newer, and malformed input fails
    /// closed instead of presenting an update that the board can only reject.
    func updateAvailable(latest: String = DeviceStatus.latestVersion) -> Bool {
        FirmwareVersionPolicy.isValid(version) && FirmwareVersionPolicy.isValid(latest)
            && !FirmwareVersionPolicy.isAtLeast(version, latest)
    }

    /// Is this board's own firmware behind the build the manifest lists for its fw label?
    /// `listed` is that entry's version, nil when the manifest has no entry for the label. A
    /// board with no listing is never outdated: no build is published for it to be behind, and
    /// measuring it against the app's own latestVersion would offer a version that may not exist
    /// for that board. `revisionCompatible` is the belt-and-braces revision gate
    /// (FirmwareVersionPolicy.revisionMatches). The one caller is SettingsView's `outdated`,
    /// which promotes the banner and offers the browser flasher. TWIN: boardFirmwareOutdated in
    /// android AcabBleManager.kt; OtaVersionGateTests and Android's OtaSafetyPolicyTest run the
    /// same table.
    func firmwareOutdated(listed: String?, revisionCompatible: Bool) -> Bool {
        guard let listed, revisionCompatible else { return false }
        return updateAvailable(latest: listed)
    }
}
