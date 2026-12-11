#if targetEnvironment(macCatalyst) && BLE_TRACE
import Darwin
import IOKit
import IOKit.serial
import SwiftUI
import UniformTypeIdentifiers

/// Dev build, Mac only (Debug > USB Console…): a read-only view of a board's USB serial port.
/// Bench diagnostics for slim units and dev firmware. It shows what the board already prints on
/// its USB port: the boot report, the `[ACAB]` detection lines, `[diag]` every 5 s on dual-radio
/// boards, and `[pair]`, `[ota]` and `[pwr]` lines. That is the same text
/// `firmware/tools/capture-log.py` records. Nothing is ever written to the board, and nothing is
/// stored unless Save… is used.
///
/// OPENING MUST NOT RESET THE BOARD. On the ESP32 USB Serial/JTAG, dropping DTR while RTS is
/// asserted resets the chip (rst:0x15 USB_UART_CHIP_RESET). A reset during an update's trial boot
/// counts as a boot, and the second trial boot reverts the update. macOS asserts both lines on
/// open. Clearing RTS first and DTR second never passes through the reset state (bench, rev-A
/// 2026-11-28 and C5 2026-12-06). HUPCL is cleared as well, so closing leaves the lines alone.
@MainActor
final class USBConsole: ObservableObject {
    struct Port: Hashable, Identifiable {
        let path: String
        let serial: String?   // ESP32 USB Serial/JTAG reports the chip's MAC here
        var id: String { path }
        var label: String {
            let name = path.replacingOccurrences(of: "/dev/cu.", with: "")
            return serial.map { "\(name) · \($0)" } ?? name
        }
    }

    struct Line: Identifiable {
        let id: Int
        let text: String
    }

    @Published private(set) var ports: [Port] = []
    @Published private(set) var lines: [Line] = []
    /// The port the user picked. It stays picked through unplugs and board restarts, and the
    /// console reopens it when the same serial number returns. Close is the only thing that clears it.
    @Published private(set) var wanted: Port?
    @Published private(set) var reading = false
    @Published private(set) var problem: String?

    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private var partial = Data()
    private var nextID = 0
    private var timer: Timer?
    private static let maxLines = 20_000
    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    // <sys/ttycom.h> function-like macros, which Swift does not import.
    private static let TIOCEXCL: UInt = 0x2000_740D
    private static let TIOCMBIC: UInt = 0x8004_746B

    /// While the console is on screen: keep the port list current, and reopen the picked port
    /// when it comes back. The ESP32's USB device drops at every reset, so polling every 0.5 s
    /// usually reopens it in time to catch the boot report.
    func start() {
        refreshPorts()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        close()
    }

    func open(_ port: Port) {
        close()
        wanted = port
        attach(port)
    }

    func close() {
        wanted = nil
        problem = nil
        detach()
    }

    func clear() { lines.removeAll() }

    /// Every kept line, for Save….
    var text: String { lines.map(\.text).joined(separator: "\n") + "\n" }

    private func tick() {
        refreshPorts()
        guard let wanted, !reading else { return }
        // Match on the serial number: a replug into another socket changes the path.
        if let back = ports.first(where: { $0.serial != nil ? $0.serial == wanted.serial : $0.path == wanted.path }) {
            attach(back)
        }
    }

    private func refreshPorts() {
        let found = Self.listPorts()
        if found != ports { ports = found }
    }

    private func attach(_ port: Port) {
        let fd = Darwin.open(port.path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else {
            let reason = String(cString: strerror(errno))
            problem = errno == EBUSY ? "\(port.label) is open in another program." : "Can't open \(port.label): \(reason)"
            return
        }
        _ = ioctl(fd, Self.TIOCEXCL)   // a second reader would split the text between the two
        var t = termios()
        tcgetattr(fd, &t)
        cfmakeraw(&t)
        t.c_cflag |= tcflag_t(CLOCAL | CREAD)
        t.c_cflag &= ~tcflag_t(HUPCL)
        cfsetspeed(&t, speed_t(B115200))
        tcsetattr(fd, TCSANOW, &t)
        var rts = TIOCM_RTS
        _ = ioctl(fd, Self.TIOCMBIC, &rts)   // RTS first,
        var dtr = TIOCM_DTR
        _ = ioctl(fd, Self.TIOCMBIC, &dtr)   // then DTR: the other order resets the board

        self.fd = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.readAvailable() }
        }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
        self.source = source
        reading = true
        problem = nil
        wanted = port
        append("--- opened \(port.label) ---")
    }

    private func detach() {
        source?.cancel()   // the cancel handler closes the descriptor
        source = nil
        fd = -1
        reading = false
        partial.removeAll()
    }

    private func readAvailable() {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let n = read(fd, &buffer, buffer.count)
        if n > 0 {
            partial.append(contentsOf: buffer[0..<n])
            while let newline = partial.firstIndex(of: 0x0A) {
                let raw = partial[partial.startIndex..<newline]
                partial.removeSubrange(partial.startIndex...newline)
                append(String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .controlCharacters))
            }
            if partial.count > 16_384 {   // no newline in 16 KiB: show it rather than hold it forever
                append(String(decoding: partial, as: UTF8.self))
                partial.removeAll()
            }
        } else if n == 0 || (errno != EAGAIN && errno != EINTR) {
            // Unplugged, or the board reset and its USB device went away. tick() reopens it.
            detach()
            append("--- \(wanted?.label ?? "port") went away; reopening when it is back ---")
        }
    }

    private func append(_ text: String) {
        lines.append(Line(id: nextID, text: "\(Self.clock.string(from: Date()))  \(text)"))
        nextID += 1
        if lines.count > Self.maxLines { lines.removeFirst(lines.count - Self.maxLines) }
    }

    /// The Mac's USB modem ports (`/dev/cu.usbmodem*`), each with its USB serial number when the
    /// device reports one.
    private static func listPorts() -> [Port] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOSerialBSDServiceValue),
                                           &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var found: [Port] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let path = IORegistryEntryCreateCFProperty(service, kIOCalloutDeviceKey as CFString,
                                                             kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? String,
                  path.hasPrefix("/dev/cu.usbmodem") else { continue }
            let serial = IORegistryEntrySearchCFProperty(
                service, kIOServicePlane, "USB Serial Number" as CFString, kCFAllocatorDefault,
                IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) as? String
            found.append(Port(path: path, serial: serial))
        }
        return found.sorted { $0.path < $1.path }
    }
}

struct USBConsoleView: View {
    @StateObject private var console = USBConsole()
    @Environment(\.dismiss) private var dismiss
    @State private var filter = ""
    @State private var follow = true
    @State private var saving: String?   // the text a Save panel is open for

    private var shown: [USBConsole.Line] {
        filter.isEmpty ? console.lines : console.lines.filter { $0.text.localizedCaseInsensitiveContains(filter) }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Menu {
                        ForEach(console.ports) { port in
                            Button(port.label) { console.open(port) }
                        }
                        if console.ports.isEmpty { Text("No USB serial ports") }
                    } label: {
                        Label(console.wanted?.label ?? "Choose Port", systemImage: "cable.connector")
                    }
                    .fixedSize()
                    if console.wanted != nil {
                        Button("Close") { console.close() }
                    }
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(console.problem == nil ? Color.secondary : Color.red)
                        .lineLimit(1)
                    Spacer()
                    TextField("Filter, e.g. [diag]", text: $filter)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 220)
                    Toggle("Follow", isOn: $follow)
                        .toggleStyle(.button)
                }
                .padding(10)
                Divider()
                if console.wanted == nil {
                    portList
                } else {
                    lineList
                }
            }
            .navigationTitle("USB Console")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("Clear") { console.clear() }
                    Button("Save…") { save() }
                        .disabled(console.lines.isEmpty)
                }
            }
        }
        .macWindowSheet()
        .onAppear { console.start() }
        .onDisappear { console.stop() }
        .fileExporter(isPresented: Binding(get: { saving != nil }, set: { if !$0 { saving = nil } }),
                      item: saving, contentTypes: [.plainText], defaultFilename: saveName) { _ in }
    }

    /// Nothing open yet: the plugged-in ports, one click each.
    private var portList: some View {
        List {
            Section {
                ForEach(console.ports) { port in
                    Button(port.label) { console.open(port) }
                }
                if console.ports.isEmpty {
                    Text("No USB serial ports. Plug in a board; it shows up here.")
                        .foregroundStyle(.secondary)
                }
            } footer: {
                Text("Read-only: nothing is sent to the board. Close capture-log.py or a pio monitor on the same port first, or the two split the text.")
            }
        }
    }

    private var lineList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(shown) { line in
                        Text(line.text)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(line.id)
                    }
                }
                .padding(8)
            }
            .onChange(of: console.lines.last?.id) { _, _ in
                if follow, let last = shown.last { proxy.scrollTo(last.id, anchor: .bottom) }
            }
        }
    }

    private var status: String {
        if let problem = console.problem { return problem }
        guard let port = console.wanted else { return "Pick a port" }
        return console.reading ? "Reading \(port.label)" : "Waiting for \(port.label)"
    }

    /// Every kept line, frozen when Save… is pressed, into a normal Mac Save panel.
    private func save() { saving = console.text }

    /// Local time, like the line stamps: usb-console-2026-12-07-212702.txt.
    private var saveName: String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        return "usb-console-\(f.string(from: Date())).txt"
    }
}
#endif
