import AppKit
import IOKit
import ServiceManagement
import UniformTypeIdentifiers

enum Reading: String, CaseIterable {
    case cpu = "CPU", gpu = "GPU", ram = "RAM", network = "Network"

    var symbol: String {
        switch self {
        case .cpu: "cpu"
        case .gpu: "display"
        case .ram: "memorychip"
        case .network: "arrow.up.arrow.down"
        }
    }

    var color: NSColor {
        switch self {
        case .cpu: .systemBlue
        case .gpu: .systemPurple
        case .ram: .systemOrange
        case .network: .systemGreen
        }
    }
}

// MARK: - System readings

/// mach_host_self() adds a port reference on every call, so call it once.
let host = mach_host_self()

func cpuTicks() -> [UInt32]? {
    var info = host_cpu_load_info()
    var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
        }
    }
    guard result == KERN_SUCCESS else { return nil }
    let t = info.cpu_ticks // user, system, idle, nice
    return [t.0, t.1, t.2, t.3]
}

func sysctlValue(_ name: String) -> UInt64? {
    var value: UInt64 = 0
    var size = MemoryLayout<UInt64>.size
    return sysctlbyname(name, &value, &size, nil, 0) == 0 ? value : nil
}

/// Memory macOS keeps back for hardware. Activity Monitor counts it as used.
let reservedMemory: UInt64 = {
    guard let total = sysctlValue("hw.memsize"), let usable = sysctlValue("hw.memsize_usable"), total > usable else { return 0 }
    return total - usable
}()

/// App (including purgeable) + wired + compressed + reserved. Measured to match "Memory Used" in Activity Monitor.
func usedMemoryGB() -> Double? {
    var info = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics64(host, HOST_VM_INFO64, $0, &count)
        }
    }
    guard result == KERN_SUCCESS else { return nil }
    let pages = UInt64(info.internal_page_count) + UInt64(info.wire_count) + UInt64(info.compressor_page_count)
    return Double(pages * UInt64(getpagesize()) + reservedMemory) / 1_073_741_824
}

/// Undocumented key, so nil (a dash) whenever it is missing.
func gpuPercent() -> Int? {
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS
    else { return nil }
    defer { IOObjectRelease(iterator) }
    var highest: Int?
    while case let service = IOIteratorNext(iterator), service != 0 {
        defer { IOObjectRelease(service) }
        let property = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)
        if let stats = property?.takeRetainedValue() as? [String: Any], let value = stats["Device Utilization %"] as? Int {
            highest = max(highest ?? 0, value)
        }
    }
    return highest.map { min(max($0, 0), 100) }
}

struct Traffic { var received: UInt64, sent: UInt64 }

/// 64-bit byte counters of the en* interfaces (Wi-Fi, Ethernet), keyed by interface index.
/// Recent macOS versions cut these to 32 bits for ordinary apps, so they still wrap every 4 GB.
func trafficCounters() -> [UInt16: Traffic]? {
    var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
    var length = 0
    guard sysctl(&mib, 6, nil, &length, nil, 0) == 0 else { return nil }
    var buffer = [UInt8](repeating: 0, count: length)
    guard sysctl(&mib, 6, &buffer, &length, nil, 0) == 0 else { return nil }

    var counters: [UInt16: Traffic] = [:]
    let headerSize = MemoryLayout<if_msghdr2>.size
    buffer.withUnsafeBytes { raw in
        var offset = 0
        while offset + 4 <= length {
            let messageLength = Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
            guard messageLength >= 4, offset + messageLength <= length else { break }
            // The header is followed by a sockaddr_dl: name length at byte 5, name from byte 8.
            let name = offset + headerSize + 8
            if raw[offset + 3] == UInt8(RTM_IFINFO2), messageLength >= headerSize + 11, raw[name - 3] >= 3,
               raw[name] == UInt8(ascii: "e"), raw[name + 1] == UInt8(ascii: "n"),
               (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(raw[name + 2]) {
                let message = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                counters[message.ifm_index] = Traffic(received: message.ifm_data.ifi_ibytes, sent: message.ifm_data.ifi_obytes)
            }
            offset += messageLength
        }
    }
    return counters
}

/// "1.2" + "MB/s": one decimal below 10, none above.
func formatSpeed(_ bytesPerSecond: Double) -> (number: String, unit: String) {
    var value = bytesPerSecond / 1000
    var units = ["KB/s", "MB/s", "GB/s"]
    while value >= 999.5, units.count > 1 {
        value /= 1000
        units.removeFirst()
    }
    return (String(format: value < 9.95 ? "%.1f" : "%.0f", value), units[0])
}

// MARK: - Apps behind a reading

/// Runs a system tool and returns its output as lines of words.
func run(_ path: String, _ arguments: String...) -> [[Substring]] {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.environment = ["LC_ALL": "C"] // always a decimal point, whatever the region settings
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return [] }
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: output, as: UTF8.self).split(separator: "\n").map { $0.split(separator: " ") }
}

/// Share of the whole Mac's CPU per process, so the list is on the same scale as the menu bar.
func cpuByProcess() -> [pid_t: Double] {
    let cores = Double(ProcessInfo.processInfo.activeProcessorCount)
    var usage: [pid_t: Double] = [:]
    for words in run("/bin/ps", "-Axo", "pid=,pcpu=") where words.count == 2 {
        if let pid = pid_t(words[0]), let percent = Double(words[1]) { usage[pid] = percent / cores }
    }
    return usage
}

/// Memory per process in bytes.
func memoryByProcess() -> [pid_t: Double] {
    let scale: [Character: Double] = ["B": 1, "K": 1024, "M": 1_048_576, "G": 1_073_741_824]
    var usage: [pid_t: Double] = [:]
    for words in run("/usr/bin/top", "-l", "1", "-stats", "pid,mem") where words.count == 2 {
        let size = words[1].prefix { $0.isNumber || $0 == "." }
        guard let pid = pid_t(words[0].prefix { $0.isNumber }), let amount = Double(size),
              let unit = words[1].dropFirst(size.count).first, let factor = scale[unit] else { continue }
        usage[pid] = amount * factor
    }
    return usage
}

struct GPUClient { var pid: pid_t, nanoseconds: UInt64 }

/// GPU time used so far by each open GPU connection, keyed by registry ID. Undocumented, like the total.
func gpuClients() -> [UInt64: GPUClient] {
    var clients: [UInt64: GPUClient] = [:]
    var services: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &services) == KERN_SUCCESS
    else { return clients }
    defer { IOObjectRelease(services) }
    while case let service = IOIteratorNext(services), service != 0 {
        defer { IOObjectRelease(service) }
        var children: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(service, kIOServicePlane, &children) == KERN_SUCCESS else { continue }
        defer { IOObjectRelease(children) }
        while case let child = IOIteratorNext(children), child != 0 {
            defer { IOObjectRelease(child) }
            func property(_ key: String) -> Any? {
                IORegistryEntryCreateCFProperty(child, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
            }
            var id: UInt64 = 0
            // The creator looks like "pid 123, Safari".
            guard IORegistryEntryGetRegistryEntryID(child, &id) == KERN_SUCCESS,
                  let creator = property("IOUserClientCreator") as? String,
                  let pid = pid_t(creator.drop { !$0.isNumber }.prefix { $0.isNumber }),
                  let queues = property("AppUsage") as? [[String: Any]] else { continue }
            let times = queues.compactMap { ($0["accumulatedGPUTime"] as? NSNumber)?.uint64Value }
            clients[id] = GPUClient(pid: pid, nanoseconds: times.reduce(0, &+))
        }
    }
    return clients
}

/// The app a helper process belongs to. Undocumented, so a process counts as its own app if the call is missing.
let responsiblePID: (pid_t) -> pid_t = {
    typealias Function = @convention(c) (pid_t) -> pid_t
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") // RTLD_DEFAULT
    else { return { $0 } }
    let function = unsafeBitCast(symbol, to: Function.self)
    return { pid in
        let owner = function(pid)
        return owner > 0 ? owner : pid
    }
}()

func nameAndIcon(_ pid: pid_t) -> (name: String, icon: NSImage) {
    let app = NSRunningApplication(processIdentifier: pid)
    if let name = app?.localizedName, let icon = app?.icon { return (name, icon) }
    var buffer = [UInt8](repeating: 0, count: 4096)
    let length = max(0, Int(proc_pidpath(pid, &buffer, UInt32(buffer.count))))
    let path = String(decoding: buffer.prefix(length), as: UTF8.self)
    let name = pid == 0 ? "kernel_task" : length > 0 ? (path as NSString).lastPathComponent : "Process \(pid)"
    return (name, length > 0 ? NSWorkspace.shared.icon(forFile: path) : NSWorkspace.shared.icon(for: .unixExecutable))
}

/// Adds helpers to their app and returns the biggest users first.
func topApps(_ usage: [pid_t: Double], count: Int) -> [(pid: pid_t, value: Double)] {
    var apps: [pid_t: Double] = [:]
    for (pid, value) in usage { apps[responsiblePID(pid), default: 0] += value }
    return apps.filter { $0.value >= 0.05 }.sorted { $0.value > $1.value }.prefix(count).map { ($0.key, $0.value) }
}

/// One line of the app list: icon and name on the left, value on the right.
final class AppRow: NSView {
    private let icon = NSImageView(frame: NSRect(x: 14, y: 3, width: 18, height: 18))
    private let name = NSTextField(labelWithString: "")
    private let value = NSTextField(labelWithString: "")

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        name.frame = NSRect(x: 38, y: 3, width: 132, height: 18)
        value.frame = NSRect(x: 172, y: 3, width: 70, height: 18)
        name.font = .menuFont(ofSize: 0)
        name.lineBreakMode = .byTruncatingTail
        value.font = .monospacedDigitSystemFont(ofSize: name.font!.pointSize, weight: .regular)
        value.alignment = .right
        autoresizingMask = .width // the menu may be wider than this row
        name.autoresizingMask = .width
        value.autoresizingMask = .minXMargin
        value.textColor = .secondaryLabelColor
        addSubview(icon)
        addSubview(name)
        addSubview(value)
    }

    required init?(coder: NSCoder) { nil }

    func show(_ name: String, _ value: String = "", icon: NSImage? = nil) {
        self.icon.image = icon
        self.name.stringValue = name
        self.value.stringValue = value
    }
}

/// A small switch. NSSwitch turns grey inside a menu, so on and off would look the same.
final class SwitchButton: NSButton {
    convenience init(_ label: String, target: AnyObject, action: Selector) {
        self.init(frame: NSRect(x: 214, y: 6, width: 32, height: 18))
        setButtonType(.toggle)
        isBordered = false
        title = ""
        self.target = target
        self.action = action
        setAccessibilityRole(.checkBox)
        setAccessibilityLabel(label)
    }

    override func draw(_ dirtyRect: NSRect) {
        let alpha = isEnabled ? 1 : 0.45
        (state == .on ? NSColor.systemGreen : .tertiaryLabelColor).withAlphaComponent(state == .on ? alpha : 0.25).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        let size = bounds.height - 4
        NSColor.white.withAlphaComponent(alpha).setFill()
        NSBezierPath(ovalIn: NSRect(x: state == .on ? bounds.width - size - 2 : 2, y: 2, width: size, height: size)).fill()
    }
}

/// A borderless button with an icon and optional title that lights up under the pointer.
final class HoverButton: NSButton {
    private var isHovered = false { didSet { needsDisplay = true } }

    convenience init(_ symbol: String, _ label: String, showsTitle: Bool = false, frame: NSRect, target: AnyObject, action: Selector) {
        self.init(frame: frame)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?.withSymbolConfiguration(.init(paletteColors: [.labelColor]))
        attributedTitle = NSAttributedString(string: showsTitle ? " " + label : "",
                                             attributes: [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: NSColor.labelColor])
        imagePosition = showsTitle ? .imageLeading : .imageOnly
        isBordered = false
        toolTip = showsTitle ? nil : label
        if showsTitle {
            imageHugsTitle = true
            setFrameSize(NSSize(width: intrinsicContentSize.width + 16, height: frame.height))
        }
        self.target = target
        self.action = action
        setAccessibilityLabel(label)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func viewDidHide() { isHovered = false }

    override func draw(_ dirtyRect: NSRect) {
        if isHovered {
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        }
        super.draw(dirtyRect)
    }
}

/// A reading's icon inside a ring that fills with usage. Clicking it shows that reading's details.
final class RingButton: NSButton {
    let reading: Reading
    private var text = ""
    private var fraction = 0.0
    private var isSelected = false

    init(_ reading: Reading) {
        self.reading = reading
        super.init(frame: NSRect(x: 0, y: 0, width: 62, height: 84))
        title = ""
        isBordered = false
        setAccessibilityLabel(reading.rawValue)
    }

    required init?(coder: NSCoder) { nil }

    func show(_ text: String, fraction: Double, isSelected: Bool) {
        self.text = text
        self.fraction = min(max(fraction, 0), 1)
        self.isSelected = isSelected
        setAccessibilityValue(text)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if isSelected {
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 0), xRadius: 12, yRadius: 12).fill()
        }
        let center = NSPoint(x: bounds.midX, y: isFlipped ? 33 : bounds.height - 33), radius: CGFloat = 23
        func ring(_ color: NSColor, _ amount: Double) {
            let path = NSBezierPath()
            let end = isFlipped ? -90 + 360 * amount : 90 - 360 * amount
            path.appendArc(withCenter: center, radius: radius, startAngle: isFlipped ? -90 : 90, endAngle: end, clockwise: !isFlipped)
            path.lineWidth = 5
            path.lineCapStyle = .round
            color.setStroke()
            path.stroke()
        }
        let track = NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius))
        track.lineWidth = 5
        NSColor.quaternaryLabelColor.setStroke()
        track.stroke()
        if fraction > 0 { ring(reading.color, fraction) }

        let style = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
            .applying(.init(paletteColors: [reading.color]))
        if let icon = NSImage(systemSymbolName: reading.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(style) {
            icon.draw(in: NSRect(x: center.x - icon.size.width / 2, y: center.y - icon.size.height / 2, width: icon.size.width, height: icon.size.height),
                      from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        let label = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.labelColor
        ])
        label.draw(at: NSPoint(x: bounds.midX - label.size().width / 2, y: isFlipped ? bounds.height - 18 : 4))
    }
}

// MARK: - Menu bar app

final class MenuStats: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let interval = 3.0
    private let dash = "–"
    private let defaults = UserDefaults.standard
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private var timer: Timer?

    private let rings = Reading.allCases.map(RingButton.init)
    private let appsHeading = MenuStats.heading("")
    private let appRows = (0..<5).map { _ in AppRow() }
    private var statsItems: [NSMenuItem] = []
    private var speedHiddenItems: [NSMenuItem] = [] // app rows that upload and download do not need
    private var settingsItems: [NSMenuItem] = []
    private var readingSwitches: [(reading: Reading, button: SwitchButton)] = []
    private var loginSwitch: SwitchButton!
    private var isInSettings = false
    private var columns: [(reading: Reading, end: CGFloat)] = []
    private var listed: Reading? // the reading whose apps are on show, only while the menu is open
    private var isListing = false
    private var lastClients: (clients: [UInt64: GPUClient], time: ContinuousClock.Instant)?

    private var visible = Set(Reading.allCases)
    private var values: [Reading: String] = [:] // CPU, GPU, RAM. Missing means a dash.
    private var fractions: [Reading: Double] = [:] // how full each ring is, 0 to 1
    private var speed: (up: Double, down: Double)?
    private var peakSpeed = 0.0
    private var lastTicks: [UInt32]?
    private var lastTraffic: (counters: [UInt16: Traffic], time: ContinuousClock.Instant)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let saved = Set((defaults.stringArray(forKey: "visible") ?? []).compactMap(Reading.init))
        if !saved.isEmpty { visible = saved }

        buildMenu()
        visible.forEach(sample)
        draw()

        let timer = Timer(timeInterval: interval, target: self, selector: #selector(refresh), userInfo: nil, repeats: true)
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common) // .common keeps it running while the menu is open
        self.timer = timer
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    @objc private func refresh() {
        visible.forEach(sample)
        draw()
        listApps()
    }

    @objc private func didWake() {
        reset(.cpu)
        reset(.network)
        draw()
    }

    // MARK: Sampling

    private func sample(_ reading: Reading) {
        switch reading {
        case .cpu:
            let ticks = cpuTicks()
            values[.cpu] = nil
            if let now = ticks, let last = lastTicks {
                let delta = zip(now, last).map { Double($0 &- $1) } // &- handles counter wraparound
                let total = delta.reduce(0, +)
                if total > 0 {
                    fractions[.cpu] = (total - delta[2]) / total
                    values[.cpu] = String(format: "%.0f%%", 100 * (total - delta[2]) / total)
                }
            }
            lastTicks = ticks
        case .gpu:
            let percent = gpuPercent()
            values[.gpu] = percent.map { "\($0)%" }
            fractions[.gpu] = Double(percent ?? 0) / 100
        case .ram:
            let used = usedMemoryGB()
            values[.ram] = used.map { String(format: "%.0f GB", $0) }
            fractions[.ram] = (used ?? 0) * 1_073_741_824 / Double(ProcessInfo.processInfo.physicalMemory)
        case .network:
            let now = trafficCounters().map { (counters: $0, time: ContinuousClock.now) }
            if let now, let last = lastTraffic {
                speed = Self.speed(from: last, to: now) ?? speed // a skipped sample leaves the last value on screen
            } else {
                speed = nil
            }
            lastTraffic = now
            // Speed has no maximum, so the ring compares it with a recent peak that slowly fades.
            let total = speed.map { $0.up + $0.down } ?? 0
            peakSpeed = max(total, peakSpeed * 0.95, 100_000)
            fractions[.network] = total / peakSpeed
        }
    }

    /// Nil when the interfaces changed, a counter went down, or the gap is too long (sleep).
    private static func speed(from last: (counters: [UInt16: Traffic], time: ContinuousClock.Instant),
                              to now: (counters: [UInt16: Traffic], time: ContinuousClock.Instant)) -> (up: Double, down: Double)? {
        let seconds = (now.time - last.time) / .seconds(1)
        guard seconds > 0, seconds < 10, now.counters.keys == last.counters.keys else { return nil }
        var up: UInt64 = 0, down: UInt64 = 0
        for (index, new) in now.counters {
            guard let old = last.counters[index], new.sent >= old.sent, new.received >= old.received else { return nil }
            up += new.sent - old.sent
            down += new.received - old.received
        }
        return (Double(up) / seconds, Double(down) / seconds)
    }

    private func reset(_ reading: Reading) {
        values[reading] = nil
        fractions[reading] = nil
        if reading == .cpu { lastTicks = nil }
        if reading == .network { lastTraffic = nil; speed = nil }
    }

    // MARK: Drawing

    private func draw() {
        let labelFont = NSFont.systemFont(ofSize: 8, weight: .medium)
        let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        let speedFont = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium)
        func width(_ text: String, _ font: NSFont) -> CGFloat {
            ceil((text as NSString).size(withAttributes: [.font: font]).width)
        }

        // Each piece of text sits at a fixed left or right edge, on one of two baselines.
        var pieces: [(text: String, font: NSFont, x: CGFloat, baseline: CGFloat, alignRight: Bool)] = []
        var x: CGFloat = 0
        var description: [String] = []
        columns = []
        for reading in Reading.allCases where visible.contains(reading) {
            if x > 0 { x += 8 }
            if reading == .network {
                let numberEdge = x + width("↓ ", speedFont) + width("999", speedFont)
                for (arrow, rate, baseline) in [("↑", speed?.up, 12.5), ("↓", speed?.down, 3.0)] {
                    let text = rate.map(formatSpeed) ?? (dash, "")
                    pieces.append((arrow, speedFont, x, baseline, false))
                    pieces.append((text.0, speedFont, numberEdge, baseline, true))
                    pieces.append((text.1, speedFont, numberEdge + 2, baseline, false))
                    description.append("\(arrow) \(text.0) \(text.1)")
                }
                x = numberEdge + 2 + (["KB/s", "MB/s", "GB/s"].map { width($0, speedFont) }.max() ?? 0)
            } else {
                let value = values[reading] ?? dash
                x += width(reading == .ram ? "999 GB" : "100%", valueFont)
                pieces.append((reading.rawValue, labelFont, x, 13.5, true))
                pieces.append((value, valueFont, x, 3, true))
                description.append("\(reading.rawValue) \(value)")
            }
            columns.append((reading, x))
        }

        let image = NSImage(size: NSSize(width: x, height: 22), flipped: false) { _ in
            for piece in pieces {
                let text = NSAttributedString(string: piece.text, attributes: [.font: piece.font, .foregroundColor: NSColor.black])
                let left = piece.alignRight ? piece.x - text.size().width : piece.x
                text.draw(at: NSPoint(x: left, y: piece.baseline + piece.font.descender))
            }
            return true
        }
        image.isTemplate = true // macOS picks the colour for light and dark menu bars
        image.accessibilityDescription = description.joined(separator: ", ")
        statusItem.button?.image = image
        updateRings()
    }

    /// Shows a ring for each visible reading, centred in the row.
    private func updateRings() {
        var x = 6 + 62 * CGFloat(rings.count - visible.count) / 2
        for ring in rings {
            ring.isHidden = !visible.contains(ring.reading)
            if ring.isHidden { continue }
            ring.setFrameOrigin(NSPoint(x: x, y: 0))
            x += 62
            var text = values[ring.reading] ?? dash
            if ring.reading == .network, let speed {
                let total = formatSpeed(speed.up + speed.down)
                text = "\(total.number) \(total.unit)"
            }
            ring.show(text, fraction: fractions[ring.reading] ?? 0, isSelected: ring.reading == listed)
        }
    }

    // MARK: Menu

    /// The system's own section heading style, or a plain grey title on macOS 13.
    private static func heading(_ title: String) -> NSMenuItem {
        if #available(macOS 14, *) { return .sectionHeader(title: title) }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func buildMenu() {
        menu.autoenablesItems = false
        menu.delegate = self
        func add(_ item: NSMenuItem) -> NSMenuItem {
            menu.addItem(item)
            return item
        }
        func add(_ views: NSView..., height: CGFloat) -> NSMenuItem {
            let row = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: height))
            views.forEach(row.addSubview)
            let item = NSMenuItem()
            item.view = row
            return add(item)
        }
        func label(_ text: String, x: CGFloat, y: CGFloat = 6, font: NSFont = .menuFont(ofSize: 0), color: NSColor = .labelColor) -> NSTextField {
            let label = NSTextField(labelWithString: text)
            label.font = font
            label.textColor = color
            label.frame = NSRect(x: x, y: y, width: 246 - x, height: 18)
            return label
        }

        // Main page
        let ringRow = add(height: 86)
        for ring in rings {
            ring.target = self
            ring.action = #selector(selectReading)
            ringRow.view?.addSubview(ring)
        }
        let rows = appRows.map { add($0, height: 24) }
        speedHiddenItems = Array(rows[2...])
        menu.insertItem(.separator(), at: 1)
        menu.insertItem(appsHeading, at: 2)
        statsItems = menu.items

        // Settings page
        let back = HoverButton("chevron.left", "Settings", showsTitle: true, frame: NSRect(x: 6, y: 2, width: 92, height: 28),
                               target: self, action: #selector(toggleSettings))
        settingsItems = [add(back, height: 32), add(Self.heading("Show in menu bar"))]
        for reading in Reading.allCases {
            let icon = NSImageView(frame: NSRect(x: 14, y: 6, width: 18, height: 18))
            icon.image = NSImage(systemSymbolName: reading.symbol, accessibilityDescription: nil)
            icon.contentTintColor = reading.color
            let button = SwitchButton(reading.rawValue, target: self, action: #selector(toggleReading))
            readingSwitches.append((reading, button))
            settingsItems.append(add(icon, label(reading.rawValue, x: 38), button, height: 30))
        }
        loginSwitch = SwitchButton("Launch at login", target: self, action: #selector(toggleLogin))
        settingsItems += [
            add(.separator()),
            add(label("Launch at login", x: 14), loginSwitch, height: 30)
        ]

        // Bottom row, on both pages
        menu.addItem(.separator())
        _ = add(HoverButton("waveform.path.ecg", "Activity Monitor", showsTitle: true, frame: NSRect(x: 6, y: 2, width: 150, height: 28),
                            target: self, action: #selector(openActivityMonitor)),
                HoverButton("gearshape", "Settings", frame: NSRect(x: 180, y: 2, width: 32, height: 28), target: self, action: #selector(toggleSettings)),
                HoverButton("power", "Quit MenuStats", frame: NSRect(x: 216, y: 2, width: 32, height: 28), target: self, action: #selector(quit)),
                height: 32)
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        isInSettings = false
        select(clickedReading())
    }

    /// Shows the details of a reading, or of the first visible one.
    private func select(_ reading: Reading?) {
        listed = reading.flatMap { visible.contains($0) ? $0 : nil } ?? Reading.allCases.first(where: visible.contains)
        lastClients = nil
        appsHeading.title = listed == .network ? "Network speed" : "Top apps by \(listed?.rawValue ?? "")"
        showMessage("Loading…")
        updatePage()
        updateRings()
        listApps()
    }

    private func updatePage() {
        statsItems.forEach { $0.isHidden = isInSettings }
        settingsItems.forEach { $0.isHidden = !isInSettings }
        if listed == .network { speedHiddenItems.forEach { $0.isHidden = true } }
        for (reading, button) in readingSwitches {
            button.state = visible.contains(reading) ? .on : .off
            button.isEnabled = visible != [reading] // the last one cannot be turned off
            button.toolTip = button.isEnabled ? nil : "At least one reading stays on"
        }
        loginSwitch.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    func menuDidClose(_ menu: NSMenu) {
        listed = nil
        lastClients = nil
    }

    /// The column under the mouse pointer, or nil if the menu was opened another way.
    private func clickedReading() -> Reading? {
        guard let button = statusItem.button, let frame = button.window?.frame, let image = button.image else { return nil }
        let mouse = NSEvent.mouseLocation
        guard frame.insetBy(dx: -1, dy: -8).contains(mouse) else { return nil }
        let x = mouse.x - frame.midX + image.size.width / 2
        return (columns.first { x <= $0.end + 4 } ?? columns.last)?.reading // 4 is half the gap between columns
    }

    // MARK: App list

    /// Collects in the background, and only while a list is on show.
    private func listApps() {
        guard let reading = listed, !isListing, !isInSettings else { return }
        if reading == .gpu { return listGPUApps() }
        if reading == .network { return showSpeed() }
        isListing = true
        DispatchQueue.global(qos: .userInitiated).async {
            let apps = topApps(reading == .cpu ? cpuByProcess() : memoryByProcess(), count: self.appRows.count)
            DispatchQueue.main.async {
                self.isListing = false
                if self.listed == reading { self.show(apps) } else { self.listApps() }
            }
        }
    }

    /// GPU time only ever counts up, so a percentage needs two samples.
    private func listGPUApps() {
        let now = (clients: gpuClients(), time: ContinuousClock.now)
        guard let last = lastClients else {
            lastClients = now
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { if self.listed == .gpu { self.listApps() } }
            return
        }
        let nanoseconds = (now.time - last.time) / .nanoseconds(1)
        guard nanoseconds > 500_000_000 else { return }
        var usage: [pid_t: Double] = [:]
        for (id, client) in now.clients {
            guard let old = last.clients[id], client.nanoseconds >= old.nanoseconds else { continue }
            usage[client.pid, default: 0] += 100 * Double(client.nanoseconds - old.nanoseconds) / nanoseconds
        }
        lastClients = now
        show(topApps(usage, count: appRows.count))
    }

    private func showSpeed() {
        func text(_ speed: Double?) -> String {
            speed.map(formatSpeed).map { "\($0.number) \($0.unit)" } ?? dash
        }
        appRows[0].show("Upload", text(speed?.up), icon: NSImage(systemSymbolName: "arrow.up", accessibilityDescription: nil))
        appRows[1].show("Download", text(speed?.down), icon: NSImage(systemSymbolName: "arrow.down", accessibilityDescription: nil))
    }

    private func showMessage(_ message: String) {
        for (index, row) in appRows.enumerated() { row.show(index == 0 ? message : "") }
    }

    private func show(_ apps: [(pid: pid_t, value: Double)]) {
        if apps.isEmpty { return showMessage("No data") }
        for (index, row) in appRows.enumerated() {
            if index < apps.count {
                let app = nameAndIcon(apps[index].pid)
                row.show(app.name, format(apps[index].value), icon: app.icon)
            } else {
                row.show("")
            }
        }
    }

    private func format(_ value: Double) -> String {
        guard listed == .ram else { return String(format: "%.1f%%", value) }
        let megabytes = value / 1_048_576
        return megabytes < 1000 ? String(format: "%.0f MB", megabytes) : String(format: "%.1f GB", megabytes / 1024)
    }

    @objc private func selectReading(_ sender: RingButton) {
        select(sender.reading)
    }

    @objc private func toggleSettings() {
        isInSettings.toggle()
        select(listed)
    }

    @objc private func toggleReading(_ sender: SwitchButton) {
        guard let reading = readingSwitches.first(where: { $0.button === sender })?.reading, visible != [reading] else { return updatePage() }
        reset(reading)
        if visible.remove(reading) == nil {
            visible.insert(reading)
            sample(reading)
            timer?.fireDate = Date(timeIntervalSinceNow: interval) // a full interval for the first difference
        }
        defaults.set(visible.map(\.rawValue).sorted(), forKey: "visible")
        draw()
        updatePage()
    }

    @objc private func quit() {
        menu.cancelTracking()
        NSApp.terminate(nil)
    }

    @objc private func openActivityMonitor() {
        menu.cancelTracking()
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") else { return }
        NSApp.activate(ignoringOtherApps: true) // only the active app may bring another one to the front
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            NSLog("Launch at login: \(error.localizedDescription)")
        }
        if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        updatePage()
    }
}

let app = NSApplication.shared
let delegate = MenuStats()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
