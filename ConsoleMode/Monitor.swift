import AppKit
import Darwin
import IOKit

/// CPU, memory, GPU, network and disk readouts in the menu bar, with alerts
final class SystemMonitor: NSObject, ObservableObject {
    static let shared = SystemMonitor()

    @Published private(set) var cpu = 0.0          // 0…1
    @Published private(set) var memoryUsed = 0.0   // bytes
    @Published private(set) var gpu: Double?       // 0…1
    @Published private(set) var downRate = 0.0     // bytes / s
    @Published private(set) var upRate = 0.0
    @Published private(set) var diskFree: Int64 = 0

    let memoryTotal = Double(ProcessInfo.processInfo.physicalMemory)
    var alert: (String, String) -> Void = { _, _ in }

    private var item: NSStatusItem?
    private var timer: Timer?
    private var prevTicks: [(user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)] = []
    private var prevNet: (UInt64, UInt64, Date)?
    private var hotSince: Date?
    private var lastAlert: [String: Date] = [:]
    private var pressureSource: DispatchSourceMemoryPressure?

    private var tools: ToolSettings { AppSettings.shared.data.tools }

    func start() {
        timer?.invalidate()
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.sample() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        let src = DispatchSource.makeMemoryPressureSource(eventMask: [.critical], queue: .main)
        src.setEventHandler { [weak self] in self?.raise("memory", "Memory is almost full", "Quit apps you're not using to keep things fast.") }
        src.resume()
        pressureSource = src
        sample()
    }

    // MARK: Sampling

    private func sample() {
        cpu = readCPU()
        memoryUsed = readMemory()
        gpu = tools.monitorGPU ? readGPU() : nil
        readNetwork()
        if let free = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage { diskFree = free }
        updateItem()
        checkAlerts()
    }

    private func readCPU() -> Double {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) == KERN_SUCCESS,
              let info else { return cpu }
        defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.size)) }
        var ticks: [(UInt32, UInt32, UInt32, UInt32)] = []
        for i in 0..<Int(count) {
            let base = i * Int(CPU_STATE_MAX)
            ticks.append((UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]), UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]),
                          UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]), UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)])))
        }
        defer { prevTicks = ticks.map { (user: $0.0, system: $0.1, idle: $0.2, nice: $0.3) } }
        guard prevTicks.count == ticks.count else { return 0 }
        var used = 0.0, total = 0.0
        for (a, b) in zip(prevTicks, ticks) {
            let u = Double(b.0 &- a.user) + Double(b.1 &- a.system) + Double(b.3 &- a.nice)
            used += u
            total += u + Double(b.2 &- a.idle)
        }
        return total > 0 ? used / total : 0
    }

    private func readMemory() -> Double {
        var stats = vm_statistics64()
        var size = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let r = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &size) }
        }
        guard r == KERN_SUCCESS else { return memoryUsed }
        let page = Double(vm_kernel_page_size)
        // Same idea as Activity Monitor's "Memory Used": app memory + wired + compressed
        let app = Double(stats.internal_page_count) - Double(stats.purgeable_count)
        return (app + Double(stats.wire_count) + Double(stats.compressor_page_count)) * page
    }

    private func readGPU() -> Double? {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iter) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iter) }
        var best: Double?
        while case let service = IOIteratorNext(iter), service != 0 {
            defer { IOObjectRelease(service) }
            guard let stats = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any],
                  let util = stats["Device Utilization %"] as? Int ?? stats["GPU Activity(%)"] as? Int else { continue }
            best = max(best ?? 0, Double(util) / 100)
        }
        return best
    }

    private func readNetwork() {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return }
        defer { freeifaddrs(addrs) }
        var inBytes: UInt64 = 0, outBytes: UInt64 = 0
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let a = p {
            let name = String(cString: a.pointee.ifa_name)
            if a.pointee.ifa_addr?.pointee.sa_family == UInt8(AF_LINK), name.hasPrefix("en") || name.hasPrefix("pdp_ip"),
               let data = a.pointee.ifa_data?.assumingMemoryBound(to: if_data.self) {
                inBytes += UInt64(data.pointee.ifi_ibytes)
                outBytes += UInt64(data.pointee.ifi_obytes)
            }
            p = a.pointee.ifa_next
        }
        let now = Date()
        if let (pi, po, pt) = prevNet {
            let dt = now.timeIntervalSince(pt)
            if dt > 0 {
                downRate = Double(inBytes >= pi ? inBytes - pi : 0) / dt
                upRate = Double(outBytes >= po ? outBytes - po : 0) / dt
            }
        }
        prevNet = (inBytes, outBytes, now)
    }

    // MARK: Menu bar

    static func bytes(_ b: Double) -> String { ByteCountFormatter.string(fromByteCount: Int64(b), countStyle: .memory) }
    static func rate(_ b: Double) -> String {
        b < 1024 ? "\(Int(b)) B/s" : ByteCountFormatter.string(fromByteCount: Int64(b), countStyle: .binary) + "/s"
    }

    private func updateItem() {
        guard tools.monitorInMenuBar, tools.monitorCPU || tools.monitorMemory || tools.monitorNetwork || tools.monitorGPU else {
            if let item { NSStatusBar.system.removeStatusItem(item); self.item = nil }
            return
        }
        if item == nil {
            item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            let menu = NSMenu()
            menu.delegate = self
            item?.menu = menu
        }
        var parts: [String] = []
        if tools.monitorCPU { parts.append("CPU \(Int(cpu * 100))%") }
        if tools.monitorGPU, let gpu { parts.append("GPU \(Int(gpu * 100))%") }
        if tools.monitorMemory { parts.append("MEM \(Int(memoryUsed / memoryTotal * 100))%") }
        if tools.monitorNetwork { parts.append("↓\(Self.rate(downRate)) ↑\(Self.rate(upRate))") }
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        item?.button?.attributedTitle = NSAttributedString(string: parts.joined(separator: "  "), attributes: [.font: font])
    }

    // MARK: Alerts

    private func raise(_ key: String, _ title: String, _ detail: String) {
        guard tools.monitorAlerts else { return }
        if let last = lastAlert[key], Date().timeIntervalSince(last) < 30 * 60 { return }
        lastAlert[key] = Date()
        alert(title, detail)
    }

    private func checkAlerts() {
        if cpu > 0.9 {
            if hotSince == nil { hotSince = Date() }
            if let s = hotSince, Date().timeIntervalSince(s) > 60 {
                raise("cpu", "Your Mac is working hard", "The processor has been above 90% for a minute. Activity Monitor shows what's using it.")
            }
        } else { hotSince = nil }
        if diskFree > 0, diskFree < 10_000_000_000 {
            raise("disk", "Disk almost full", "Only \(Self.bytes(Double(diskFree))) left.")
        }
        switch ProcessInfo.processInfo.thermalState {
        case .serious, .critical: raise("heat", "Your Mac is hot", "It may slow down to cool off.")
        default: break
        }
        if let (pct, charging) = SystemControls.macBattery, pct <= 10, !charging {
            raise("battery", "Mac battery low", "\(pct)% left. Plug in soon.")
        }
    }
}

extension SystemMonitor: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func line(_ s: String) { let i = NSMenuItem(title: s, action: nil, keyEquivalent: ""); i.isEnabled = false; menu.addItem(i) }
        line("CPU  \(Int(cpu * 100))%")
        if let gpu = readGPU() { line("GPU  \(Int(gpu * 100))%") }
        line("Memory  \(Self.bytes(memoryUsed)) of \(Self.bytes(memoryTotal))")
        line("Network  ↓ \(Self.rate(downRate))   ↑ \(Self.rate(upRate))")
        line("Disk  \(Self.bytes(Double(diskFree))) free")
        if let (pct, charging) = SystemControls.macBattery { line("Battery  \(pct)%\(charging ? " (charging)" : "")") }
        let heat: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: heat = "Normal"
        case .fair: heat = "Warm"
        case .serious: heat = "Hot"
        case .critical: heat = "Very hot"
        @unknown default: heat = "—"
        }
        line("Temperature  \(heat)")
        menu.addItem(.separator())
        let am = NSMenuItem(title: "Open Activity Monitor", action: #selector(openActivityMonitor), keyEquivalent: "")
        am.target = self
        menu.addItem(am)
    }

    @objc private func openActivityMonitor() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") {
            NSWorkspace.shared.openApplication(at: url, configuration: .init())
        }
    }
}
