import CoreBluetooth
import Foundation
import os

/// Bench trace of the board link, compiled in only by the Dev configuration (the `Beacons Dev`
/// scheme: bundle tech.beacons.app.dev, compilation condition BLE_TRACE). It covers every
/// CoreBluetooth callback BLEManager receives; every scan, connect, cancel, read, write and
/// subscribe it issues, with the app's reason for a disconnect; and the co-processor updater's
/// own log lines (NrfDfuFlasher, the DFU library's steps included). Each line goes to the
/// unified log, subsystem tech.beacons.app.dev, category ble (the full path, because zsh has a
/// `log` builtin):
///
///     /usr/bin/log stream --predicate 'subsystem == "tech.beacons.app.dev"'
///
/// and to a file named for the launch time in Documents/ble-trace/ (on the Mac,
/// ~/Library/Containers/tech.beacons.app.dev/Data/Documents/ble-trace/). Debug and Release keep
/// their own logging: there every function here is empty and `log` never builds its message.
///
/// Never traced: the Config `key` (the offline log's at-rest key) and `lat`/`lon` (the phone's
/// position), blanked from config writes; the watch and ignore lists and the finder focus, which
/// the app keeps out of backups, traced as a count or blanked; and Detections payloads, which
/// carry the position back, so a detection is traced by size only. The file is kept out of
/// backups too.
enum BLETrace {
    #if BLE_TRACE
    private static let logger = Logger(subsystem: "tech.beacons.app.dev", category: "ble")
    private static let queue = DispatchQueue(label: "tech.beacons.app.dev.ble-trace")
    private static let file: FileHandle? = openFile()
    private static let stamp: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = .current
        return f
    }()
    // Main thread only, like the BLEManager delegate callbacks (queue: nil) that touch them.
    private static var pendingReads: [CBUUID: Int] = [:]   // reads in flight, per characteristic
    private static var lastMTU: [UUID: Int] = [:]
    private static var encryptedLinks = Set<UUID>()
    #endif

    static func log(_ message: @autoclosure () -> String) {
        #if BLE_TRACE
        let line = message(), now = Date()
        logger.log("\(line, privacy: .public)")
        queue.async { try? file?.write(contentsOf: Data("\(stamp.string(from: now)) \(line)\n".utf8)) }
        #endif
    }

    /// A new link: forget the last one's MTU, reads and encryption, then log its MTU.
    static func linkUp(_ p: CBPeripheral) {
        #if BLE_TRACE
        lastMTU[p.identifier] = nil
        encryptedLinks.remove(p.identifier)
        pendingReads = [:]
        mtu(p)
        #endif
    }

    /// The ATT payload CoreBluetooth allows on this link, logged whenever it changes. A write
    /// without response carries ATT MTU - 3; a write with response is always 512 (long write).
    static func mtu(_ p: CBPeripheral) {
        #if BLE_TRACE
        let noRsp = p.maximumWriteValueLength(for: .withoutResponse)
        guard lastMTU[p.identifier] != noRsp else { return }
        lastMTU[p.identifier] = noRsp
        log("mtu \(p.identifier) ATT MTU \(noRsp + 3): writeWithoutResponse max \(noRsp) B, " +
            "writeWithResponse max \(p.maximumWriteValueLength(for: .withResponse)) B")
        #endif
    }

    static func read(_ c: CBCharacteristic) {
        #if BLE_TRACE
        pendingReads[c.uuid, default: 0] += 1
        log("read -> \(name(c.uuid))")
        #endif
    }

    static func write(_ c: CBCharacteristic, _ data: Data, _ type: CBCharacteristicWriteType) {
        #if BLE_TRACE
        let body = c.uuid == ACABProfile.config ? " " + redactedConfig(data) : ""
        log("write -> \(name(c.uuid)) \(data.count) B " +
            (type == .withResponse ? "with response" : "without response") + body)
        #endif
    }

    /// A read reply or a notify. CoreBluetooth reports both through one callback, so the label is
    /// a best guess: a notify that lands while a read of the same characteristic is in flight takes
    /// the read's label. A failed read prints no size (c.value is the last good value). The board
    /// sends nothing encrypted until the bond is in place, so the first good Status or Detections
    /// value on a link is where pairing shows as done.
    static func value(_ p: CBPeripheral, _ c: CBCharacteristic, _ error: Error?) {
        #if BLE_TRACE
        let inFlight = pendingReads[c.uuid] ?? 0
        pendingReads[c.uuid] = inFlight > 1 ? inFlight - 1 : nil
        let kind = inFlight > 0 ? "read reply" : "notify"
        let size = error == nil ? "\(c.value?.count ?? 0) B " : ""
        log("\(kind) <- \(name(c.uuid)) \(size)\(err(error))")
        if error == nil, [ACABProfile.status, ACABProfile.detections].contains(c.uuid),
           encryptedLinks.insert(p.identifier).inserted {
            log("encryption: first encrypted \(name(c.uuid)) value on \(p.identifier), the bond is in place")
        }
        mtu(p)
        #endif
    }

    /// "ok", or the error's domain, code and text, flagged when the board refused because the
    /// link is not encrypted. CoreBluetooth pairs inside the request itself, so this error comes
    /// back only after that pairing did not finish: declined, timed out, or refused by the board
    /// (outside its pairing window, for one).
    static func err(_ error: Error?) -> String {
        guard let error else { return "ok" }
        let e = error as NSError
        let pairing: [CBATTError.Code] = [.insufficientAuthentication, .insufficientAuthorization,
                                          .insufficientEncryption, .insufficientEncryptionKeySize]
        let unencrypted = e.domain == CBATTErrorDomain
            && pairing.contains { $0.rawValue == e.code }
        return "error \(e.domain) \(e.code) \"\(e.localizedDescription)\""
            + (unencrypted ? " [link not encrypted: pairing did not finish]" : "")
    }

    static func name(_ uuid: CBUUID) -> String {
        switch uuid {
        case ACABProfile.service:    return "service"
        case ACABProfile.detections: return "detections"
        case ACABProfile.config:     return "config"
        case ACABProfile.status:     return "status"
        case ACABProfile.ota:        return "ota"
        default:                     return uuid.uuidString
        }
    }

    static func name(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOn:    return "poweredOn"
        case .poweredOff:   return "poweredOff"
        case .resetting:    return "resetting"
        case .unauthorized: return "unauthorized"
        case .unsupported:  return "unsupported"
        default:            return "unknown"
        }
    }

    static func name(_ auth: CBManagerAuthorization) -> String {
        switch auth {
        case .allowedAlways: return "allowedAlways"
        case .denied:        return "denied"
        case .restricted:    return "restricted"
        default:             return "notDetermined"
        }
    }

    /// A decoded value as `field=value` pairs with nils left out: what the app understood from the
    /// frame, which can differ from what the board sent.
    static func fields(_ value: Any) -> String {
        Mirror(reflecting: value).children.compactMap { child in
            guard let label = child.label else { return nil }
            let m = Mirror(reflecting: child.value)
            guard m.displayStyle == .optional else { return "\(label)=\(child.value)" }
            return m.children.first.map { "\(label)=\($0.value)" }
        }.joined(separator: " ")
    }

    #if BLE_TRACE
    /// Config JSON with the at-rest key, the phone's position, the device lists and the finder
    /// focus blanked (an empty focus, which clears it, stays visible).
    private static func redactedConfig(_ data: Data) -> String {
        guard var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return "<not a JSON object>"
        }
        for k in ["key", "lat", "lon"] where obj[k] != nil { obj[k] = "<redacted>" }
        for k in ["watch", "ignore"] { if let list = obj[k] as? [Any] { obj[k] = "<\(list.count) addresses>" } }
        if let focus = obj["focus"] as? String, !focus.isEmpty { obj["focus"] = "<redacted>" }
        guard let out = try? JSONSerialization.data(withJSONObject: obj, options: .sortedKeys) else {
            return "<unprintable>"
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func openFile() -> FileHandle? {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        var dir = docs.appendingPathComponent("ble-trace", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var noBackup = URLResourceValues()
        noBackup.isExcludedFromBackup = true
        try? dir.setResourceValues(noBackup)
        let name = DateFormatter()
        name.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let url = dir.appendingPathComponent("ble-\(name.string(from: Date())).log")
        guard fm.createFile(atPath: url.path, contents: nil,
                            attributes: [.protectionKey: FileProtectionType.completeUnlessOpen]),
              let handle = try? FileHandle(forWritingTo: url) else { return nil }
        let info = Bundle.main.infoDictionary ?? [:]
        let header = "# \(Bundle.main.bundleIdentifier ?? "?") " +
            "\(info["CFBundleShortVersionString"] ?? "?") (\(info["CFBundleVersion"] ?? "?")), " +
            "\(ProcessInfo.processInfo.operatingSystemVersionString)\n"
        try? handle.write(contentsOf: Data(header.utf8))
        logger.log("trace file: \(url.path, privacy: .public)")
        return handle
    }
    #endif
}
