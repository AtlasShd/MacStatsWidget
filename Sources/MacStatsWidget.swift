// MacStatsWidget.swift — Native macOS desktop hardware monitor for Apple Silicon
// Single-file SwiftUI app: no Xcode project, no macros, no sudo.
// Build: swiftc -O -framework Cocoa -framework SwiftUI -framework IOKit -framework ServiceManagement MacStatsWidget.swift -o MacStatsWidget

import Cocoa
import SwiftUI
import IOKit
import IOKit.ps
import ServiceManagement
import Darwin

// ═══════════════════════════════════════════════════════════════════════════════
// MARK: - Health Status & Thresholds
// ═══════════════════════════════════════════════════════════════════════════════

enum HealthLevel: Comparable {
    case normal
    case elevated
    case critical

    var color: Color {
        switch self {
        case .normal:   return Color(red: 0.32, green: 0.76, blue: 0.44)
        case .elevated: return Color(red: 0.95, green: 0.68, blue: 0.22)
        case .critical: return Color(red: 0.92, green: 0.32, blue: 0.28)
        }
    }

    var tempTextColor: Color {
        self == .normal ? .secondary : color
    }

    var needsAttention: Bool { self != .normal }
}

enum Threshold {
    static func load(_ pct: Double) -> HealthLevel {
        if pct >= 90 { return .critical }
        if pct >= 75 { return .elevated }
        return .normal
    }

    static func cpuTemp(_ t: Double?) -> HealthLevel {
        guard let t else { return .normal }
        if t >= 95 { return .critical }
        if t >= 80 { return .elevated }
        return .normal
    }

    static func gpuTemp(_ t: Double?) -> HealthLevel {
        guard let t else { return .normal }
        if t >= 85 { return .critical }
        if t >= 70 { return .elevated }
        return .normal
    }

    static func ssdTemp(_ t: Double?) -> HealthLevel {
        guard let t else { return .normal }
        if t >= 73 { return .critical }
        if t >= 63 { return .elevated }
        return .normal
    }

    static func batteryTemp(_ t: Double?) -> HealthLevel {
        guard let t else { return .normal }
        if t >= 45 { return .critical }
        if t >= 38 { return .elevated }
        return .normal
    }

    static func batteryLevel(_ level: Int?, charging: Bool) -> HealthLevel {
        guard let level, !charging else { return .normal }
        if level < 10 { return .critical }
        if level < 20 { return .elevated }
        return .normal
    }

    static func swap(_ gb: Double) -> HealthLevel {
        if gb >= 4.0 { return .critical }
        if gb >= 1.5 { return .elevated }
        return .normal
    }

    static func fan(_ pct: Double?) -> HealthLevel {
        guard let pct else { return .normal }
        if pct >= 85 { return .critical }
        if pct >= 60 { return .elevated }
        return .normal
    }
}

// ═══════════════════════════════════════════════════════════════════════════════
// MARK: - Data Model
// ═══════════════════════════════════════════════════════════════════════════════

struct FanInfo: Equatable {
    let id: Int
    let rpm: Double
    let minRPM: Double
    let maxRPM: Double

    var percentOfMax: Double {
        guard maxRPM > 0 else { return 0 }
        return (rpm / maxRPM * 100.0).clamped(0, 100)
    }
}

struct SystemMetrics: Equatable {
    var chipName: String = "Apple Silicon"
    var pCoreCount: Int = 0
    var eCoreCount: Int = 0

    var cpuUsage: Double = 0
    var gpuUsage: Double = 0
    var gpuVRAMUsedMB: Double = 0

    var ramUsedGB: Double = 0
    var ramTotalGB: Double = 16
    var ramPercent: Double = 0
    var swapUsedGB: Double = 0

    var cpuTemp: Double? = nil
    var gpuTemp: Double? = nil
    var nandTemp: Double? = nil
    var batteryTemp: Double? = nil

    var batteryLevel: Int? = nil
    var isCharging: Bool = false
    var powerSource: String = "Battery"
    var isLowPowerMode: Bool = false

    var diskReadRate: Double = 0   // MB/s
    var diskWriteRate: Double = 0  // MB/s
    var netRxRate: Double = 0      // MB/s
    var netTxRate: Double = 0      // MB/s

    var fans: [FanInfo] = []

    var peakFanPercent: Double? {
        fans.map(\.percentOfMax).max()
    }

    var overallHealth: HealthLevel {
        [
            Threshold.load(cpuUsage),
            Threshold.load(gpuUsage),
            Threshold.load(ramPercent),
            Threshold.cpuTemp(cpuTemp),
            Threshold.gpuTemp(gpuTemp),
            Threshold.ssdTemp(nandTemp),
            Threshold.batteryTemp(batteryTemp),
            Threshold.batteryLevel(batteryLevel, charging: isCharging),
            Threshold.swap(swapUsedGB),
            Threshold.fan(peakFanPercent)
        ].max() ?? .normal
    }
}

// ═══════════════════════════════════════════════════════════════════════════════
// MARK: - IOHID Private API Bridge
// ═══════════════════════════════════════════════════════════════════════════════

private final class IOHIDBridge {
    private typealias CreateFn       = @convention(c) (CFAllocator?) -> Unmanaged<AnyObject>?
    private typealias SetMatchingFn  = @convention(c) (OpaquePointer, CFDictionary) -> Void
    private typealias CopyServicesFn = @convention(c) (OpaquePointer) -> Unmanaged<CFArray>?
    private typealias CopyPropertyFn = @convention(c) (OpaquePointer, CFString) -> Unmanaged<CFTypeRef>?
    private typealias CopyEventFn    = @convention(c) (OpaquePointer, Int64, Int32, Int64) -> Unmanaged<AnyObject>?
    private typealias GetFloatFn     = @convention(c) (OpaquePointer, Int32) -> Double

    private let handle: UnsafeMutableRawPointer
    private let client: AnyObject // ARC-managed CF object
    private let fnCopyServices: CopyServicesFn
    private let fnCopyProperty: CopyPropertyFn
    private let fnCopyEvent: CopyEventFn
    private let fnGetFloat: GetFloatFn

    private static let kEventTypeTemp: Int64 = 15
    private static let kFieldTempLevel: Int32 = 15 << 16

    init?() {
        guard let h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW) else { return nil }
        handle = h

        guard let pCreate       = dlsym(h, "IOHIDEventSystemClientCreate"),
              let pSetMatching  = dlsym(h, "IOHIDEventSystemClientSetMatching"),
              let pCopyServices = dlsym(h, "IOHIDEventSystemClientCopyServices"),
              let pCopyProperty = dlsym(h, "IOHIDServiceClientCopyProperty"),
              let pCopyEvent    = dlsym(h, "IOHIDServiceClientCopyEvent"),
              let pGetFloat     = dlsym(h, "IOHIDEventGetFloatValue")
        else { dlclose(h); return nil }

        let fnCreate      = unsafeBitCast(pCreate,       to: CreateFn.self)
        let fnSetMatching = unsafeBitCast(pSetMatching,  to: SetMatchingFn.self)
        fnCopyServices    = unsafeBitCast(pCopyServices, to: CopyServicesFn.self)
        fnCopyProperty    = unsafeBitCast(pCopyProperty, to: CopyPropertyFn.self)
        fnCopyEvent       = unsafeBitCast(pCopyEvent,    to: CopyEventFn.self)
        fnGetFloat        = unsafeBitCast(pGetFloat,     to: GetFloatFn.self)

        guard let c = fnCreate(kCFAllocatorDefault)?.takeRetainedValue() else {
            dlclose(h)
            return nil
        }
        client = c
        let clientPtr = OpaquePointer(Unmanaged.passUnretained(c).toOpaque())
        fnSetMatching(clientPtr, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as NSDictionary)
    }

    deinit {
        dlclose(handle)
    }

    struct Temperatures {
        var cpu: Double? = nil
        var gpu: Double? = nil
        var soc: Double? = nil
        var nand: Double? = nil
        var battery: Double? = nil
    }

    func read() -> Temperatures {
        let clientPtr = OpaquePointer(Unmanaged.passUnretained(client).toOpaque())
        guard let arr = fnCopyServices(clientPtr)?.takeRetainedValue() as? [AnyObject] else {
            return Temperatures()
        }

        var cpuT: [Double] = [], gpuT: [Double] = [], socT: [Double] = []
        var nandT: [Double] = [], batT: [Double] = []

        for obj in arr {
            let svc = OpaquePointer(Unmanaged.passUnretained(obj).toOpaque())
            guard let name = fnCopyProperty(svc, "Product" as CFString)?.takeRetainedValue() as? String,
                  !name.isEmpty,
                  let ev = fnCopyEvent(svc, Self.kEventTypeTemp, 0, 0)?.takeRetainedValue() else { continue }

            let evPtr = OpaquePointer(Unmanaged.passUnretained(ev).toOpaque())
            let temp = fnGetFloat(evPtr, Self.kFieldTempLevel)
            guard temp > 5.0 && temp < 125.0 else { continue }

            if name.hasPrefix("pACC MTR Temp") || name.hasPrefix("eACC MTR Temp") { cpuT.append(temp) }
            else if name.hasPrefix("GPU MTR Temp") { gpuT.append(temp) }
            else if name.hasPrefix("PMGR SOC Die") || name.hasPrefix("SOC MTR Temp") { socT.append(temp) }
            else if name.hasPrefix("NAND") { nandT.append(temp) }
            else if name.lowercased().contains("battery") { batT.append(temp) }
        }

        func avg(_ a: [Double]) -> Double? { a.isEmpty ? nil : a.reduce(0, +) / Double(a.count) }
        return Temperatures(cpu: avg(cpuT), gpu: avg(gpuT), soc: avg(socT),
                            nand: avg(nandT), battery: avg(batT))
    }
}

// ═══════════════════════════════════════════════════════════════════════════════
// MARK: - AppleSMC Bridge (Fan Telemetry)
// ═══════════════════════════════════════════════════════════════════════════════

private final class SMCBridge {
    private struct KeyInfo {
        let dataSize: UInt32
        let dataType: String
    }

    private struct FanSlot {
        let id: Int
        let key: String
        let info: KeyInfo
        let minRPM: Double
        let maxRPM: Double
    }

    // AppleSMC's SMCKeyData_t is 80 bytes with C alignment (keyInfo at 28, result at 40, data8 at 42, bytes at 48).
    private static let structSize = 80
    private static let selectorHandleYPCEvent: UInt32 = 2
    private static let cmdReadKey: UInt8 = 5
    private static let cmdGetKeyInfo: UInt8 = 9

    private let conn: io_connect_t
    private var fanSlots: [FanSlot] = []

    init?() {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard svc != 0 else { return nil }
        defer { IOObjectRelease(svc) }

        var c: io_connect_t = 0
        guard IOServiceOpen(svc, mach_task_self_, 0, &c) == KERN_SUCCESS, c != 0 else { return nil }
        conn = c

        let fanCount = Int((readValue("FNum") ?? 0).rounded())
        guard fanCount > 0 else {
            IOServiceClose(conn)
            return nil
        }

        for i in 0..<min(fanCount, 8) {
            let actualKey = "F\(i)Ac"
            guard let info = readKeyInfo(actualKey) else { continue }
            let minRPM = readValue("F\(i)Mn") ?? 0
            let maxRPM = readValue("F\(i)Mx") ?? 0
            fanSlots.append(FanSlot(id: i, key: actualKey, info: info, minRPM: minRPM, maxRPM: maxRPM))
        }

        if fanSlots.isEmpty {
            IOServiceClose(conn)
            return nil
        }
    }

    deinit {
        IOServiceClose(conn)
    }

    func readFans() -> [FanInfo] {
        fanSlots.compactMap { slot in
            guard let rpm = readValue(slot.key, info: slot.info),
                  rpm >= 0, rpm < 20_000 else { return nil }
            return FanInfo(id: slot.id, rpm: rpm, minRPM: slot.minRPM, maxRPM: slot.maxRPM)
        }
    }

    private func readKeyInfo(_ key: String) -> KeyInfo? {
        var inp = [UInt8](repeating: 0, count: Self.structSize)
        var out = [UInt8](repeating: 0, count: Self.structSize)
        Self.storeU32LE(&inp, offset: 0, Self.fourCC(key))
        inp[42] = Self.cmdGetKeyInfo

        var outSize = Self.structSize
        guard IOConnectCallStructMethod(conn, Self.selectorHandleYPCEvent, &inp, Self.structSize, &out, &outSize) == KERN_SUCCESS,
              out[40] == 0 else { return nil }

        let size = Self.loadU32LE(out, offset: 28)
        let type = Self.fromFourCC(Self.loadU32LE(out, offset: 32))
        guard size > 0, size <= 32 else { return nil }
        return KeyInfo(dataSize: size, dataType: type)
    }

    private func readValue(_ key: String, info knownInfo: KeyInfo? = nil) -> Double? {
        guard let info = knownInfo ?? readKeyInfo(key) else { return nil }
        var inp = [UInt8](repeating: 0, count: Self.structSize)
        var out = [UInt8](repeating: 0, count: Self.structSize)
        Self.storeU32LE(&inp, offset: 0, Self.fourCC(key))
        Self.storeU32LE(&inp, offset: 28, info.dataSize)
        inp[42] = Self.cmdReadKey

        var outSize = Self.structSize
        guard IOConnectCallStructMethod(conn, Self.selectorHandleYPCEvent, &inp, Self.structSize, &out, &outSize) == KERN_SUCCESS,
              out[40] == 0 else { return nil }

        let end = 48 + Int(info.dataSize)
        guard end <= out.count else { return nil }
        return Self.decode(Array(out[48..<end]), dataType: info.dataType)
    }

    private static func decode(_ raw: [UInt8], dataType: String) -> Double? {
        let val: Double
        switch dataType {
        case "flt " where raw.count == 4:
            val = Double(Float(bitPattern: loadU32LE(raw, offset: 0)))
        case "fpe2" where raw.count == 2:
            val = Double((UInt16(raw[0]) << 8) | UInt16(raw[1])) / 4.0
        case "ui8 " where raw.count >= 1:
            val = Double(raw[0])
        case "ui16" where raw.count >= 2:
            val = Double((UInt16(raw[0]) << 8) | UInt16(raw[1]))
        case "ui32" where raw.count >= 4:
            val = Double(loadU32LE(raw, offset: 0))
        default:
            return nil
        }
        return val.isFinite ? val : nil
    }

    private static func fourCC(_ s: String) -> UInt32 {
        s.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static func fromFourCC(_ v: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff),
            UInt8((v >> 8) & 0xff),  UInt8(v & 0xff)
        ]
        return String(bytes: bytes, encoding: .ascii) ?? ""
    }

    private static func storeU32LE(_ buf: inout [UInt8], offset: Int, _ val: UInt32) {
        buf[offset]     = UInt8(val & 0xff)
        buf[offset + 1] = UInt8((val >> 8) & 0xff)
        buf[offset + 2] = UInt8((val >> 16) & 0xff)
        buf[offset + 3] = UInt8((val >> 24) & 0xff)
    }

    private static func loadU32LE(_ buf: [UInt8], offset: Int) -> UInt32 {
        UInt32(buf[offset])
            | (UInt32(buf[offset + 1]) << 8)
            | (UInt32(buf[offset + 2]) << 16)
            | (UInt32(buf[offset + 3]) << 24)
    }
}

// ═══════════════════════════════════════════════════════════════════════════════
// MARK: - Telemetry Monitor
// ═══════════════════════════════════════════════════════════════════════════════

@MainActor
final class TelemetryMonitor: ObservableObject {
    @Published private(set) var metrics = SystemMetrics()

    private let hidBridge = IOHIDBridge()
    private let smcBridge = SMCBridge()
    private let pageSize: UInt64 = TelemetryMonitor.readPageSize()
    private var pollTask: Task<Void, Never>?
    private var powerObserver: NSObjectProtocol?

    private var currentInterval: TimeInterval {
        ProcessInfo.processInfo.isLowPowerModeEnabled ? 5.0 : 2.0
    }

    private var prevCPUInfo: processor_info_array_t?
    private var prevCPUInfoCount: mach_msg_type_number_t = 0
    private var prevDiskRead: UInt64 = 0
    private var prevDiskWrite: UInt64 = 0
    private var prevNetRx: UInt64 = 0
    private var prevNetTx: UInt64 = 0
    private var lastSampleInstant: ContinuousClock.Instant?

    private var cpuHistory: [Double] = []
    private var gpuHistory: [Double] = []
    private static let smoothWindow = 3

    init() {
        metrics.chipName = Self.readChipName()
        metrics.ramTotalGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
        (metrics.pCoreCount, metrics.eCoreCount) = Self.readCoreTopology()

        _ = readCPUUsage()
        (prevDiskRead, prevDiskWrite) = Self.readDiskIO()
        (prevNetRx, prevNetTx) = Self.readNetIO()
        lastSampleInstant = .now

        powerObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.poll()
                self.startPolling()
            }
        }

        poll()
        startPolling()
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
        if let observer = powerObserver {
            NotificationCenter.default.removeObserver(observer)
            powerObserver = nil
        }
        if let prev = prevCPUInfo {
            vm_deallocate(Self.taskSelf(),
                          vm_address_t(bitPattern: prev),
                          vm_size_t(Int(prevCPUInfoCount) * MemoryLayout<integer_t>.stride))
            prevCPUInfo = nil
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                let isLPM = ProcessInfo.processInfo.isLowPowerModeEnabled
                let delay: Duration = isLPM ? .seconds(5) : .seconds(2)
                let tol: Duration   = isLPM ? .milliseconds(500) : .milliseconds(250)
                try? await Task.sleep(for: delay, tolerance: tol)
                guard !Task.isCancelled, let self else { break }
                self.poll()
            }
        }
    }

    private func smooth(_ value: Double, into buffer: inout [Double]) -> Double {
        buffer.append(value)
        if buffer.count > Self.smoothWindow { buffer.removeFirst() }
        return buffer.reduce(0, +) / Double(buffer.count)
    }

    private func poll() {
        let now = ContinuousClock.Instant.now
        let activeInterval = currentInterval
        let dt: Double = lastSampleInstant.map {
            let d = $0.duration(to: now)
            return Double(d.components.seconds) + Double(d.components.attoseconds) * 1e-18
        } ?? activeInterval
        lastSampleInstant = now

        // Reset throughput deltas if Mac slept or RunLoop stalled significantly
        let validDelta = dt > 0.2 && dt < activeInterval * 4.0

        var m = metrics
        m.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        m.cpuUsage = smooth(readCPUUsage(), into: &cpuHistory)

        let gpu = Self.readGPU()
        m.gpuUsage = smooth(gpu.device, into: &gpuHistory)
        m.gpuVRAMUsedMB = gpu.vramMB

        let ram = Self.readRAM(pageSize: pageSize)
        m.ramUsedGB = ram.usedGB
        m.ramPercent = ram.percent
        m.swapUsedGB = ram.swapGB

        let temps = hidBridge?.read() ?? IOHIDBridge.Temperatures()
        m.cpuTemp = temps.cpu ?? temps.soc
        m.gpuTemp = temps.gpu
        m.nandTemp = temps.nand
        m.batteryTemp = temps.battery

        let bat = Self.readBattery()
        m.batteryLevel = bat.level
        m.isCharging = bat.charging
        m.powerSource = bat.source

        m.fans = smcBridge?.readFans() ?? []

        let (dr, dw) = Self.readDiskIO()
        if validDelta {
            m.diskReadRate  = Double(dr &- prevDiskRead) / dt / 1_048_576.0
            m.diskWriteRate = Double(dw &- prevDiskWrite) / dt / 1_048_576.0
        } else {
            m.diskReadRate = 0
            m.diskWriteRate = 0
        }
        prevDiskRead = dr; prevDiskWrite = dw

        let (nr, nt) = Self.readNetIO()
        if validDelta {
            m.netRxRate = Double(nr &- prevNetRx) / dt / 1_048_576.0
            m.netTxRate = Double(nt &- prevNetTx) / dt / 1_048_576.0
        } else {
            m.netRxRate = 0
            m.netTxRate = 0
        }
        prevNetRx = nr; prevNetTx = nt

        if m != metrics {
            metrics = m
        }
    }

    private static func taskSelf() -> mach_port_t {
        mach_task_self_
    }

    private static func readPageSize() -> UInt64 {
        var size: vm_size_t = 0
        if host_page_size(mach_host_self(), &size) == KERN_SUCCESS {
            return UInt64(size)
        }
        return 16384
    }

    private static func readChipName() -> String {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        guard size > 0 else { return "Apple Silicon" }
        var buf = [CChar](repeating: 0, count: size)
        sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0)
        return String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func readCoreTopology() -> (Int, Int) {
        func sysInt(_ key: String) -> Int {
            var val = 0; var sz = MemoryLayout<Int>.size
            sysctlbyname(key, &val, &sz, nil, 0)
            return val
        }
        return (sysInt("hw.perflevel0.logicalcpu"), sysInt("hw.perflevel1.logicalcpu"))
    }

    private func readCPUUsage() -> Double {
        var numCPUs: natural_t = 0
        var info: processor_info_array_t?
        var cnt: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &numCPUs, &info, &cnt) == KERN_SUCCESS,
              let info else { return metrics.cpuUsage }

        var usage: Double = 0
        if let prev = prevCPUInfo {
            var busy: Int64 = 0, total: Int64 = 0
            for i in 0..<Int(numCPUs) {
                let b = i * Int(CPU_STATE_MAX)
                let dU = Int64(info[b + Int(CPU_STATE_USER)])   - Int64(prev[b + Int(CPU_STATE_USER)])
                let dS = Int64(info[b + Int(CPU_STATE_SYSTEM)]) - Int64(prev[b + Int(CPU_STATE_SYSTEM)])
                let dN = Int64(info[b + Int(CPU_STATE_NICE)])   - Int64(prev[b + Int(CPU_STATE_NICE)])
                let dI = Int64(info[b + Int(CPU_STATE_IDLE)])   - Int64(prev[b + Int(CPU_STATE_IDLE)])
                let w = max(0, dU + dS + dN)
                busy += w
                total += w + max(0, dI)
            }
            if total > 0 { usage = Double(busy) / Double(total) * 100 }
            vm_deallocate(Self.taskSelf(), vm_address_t(bitPattern: prev),
                          vm_size_t(Int(prevCPUInfoCount) * MemoryLayout<integer_t>.stride))
        }
        prevCPUInfo = info
        prevCPUInfoCount = cnt
        return usage.clamped(0, 100)
    }

    private static func readGPU() -> (device: Double, vramMB: Double) {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iter) == KERN_SUCCESS else {
            return (0, 0)
        }
        defer { IOObjectRelease(iter) }

        var svc = IOIteratorNext(iter)
        while svc != 0 {
            var props: Unmanaged<CFMutableDictionary>?
            let ok = IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS
            IOObjectRelease(svc)

            if ok,
               let d = props?.takeRetainedValue() as? [String: Any],
               let p = d["PerformanceStatistics"] as? [String: Any] {
                let util = (p["Device Utilization %"] as? NSNumber)?.doubleValue
                    ?? (p["Renderer Utilization %"] as? NSNumber)?.doubleValue ?? 0
                let vram = ((p["Alloc system memory"] as? NSNumber)?.doubleValue ?? 0) / 1_048_576.0
                return (util.clamped(0, 100), vram)
            }
            svc = IOIteratorNext(iter)
        }
        return (0, 0)
    }

    private static func readRAM(pageSize: UInt64) -> (usedGB: Double, percent: Double, swapGB: Double) {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let res = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard res == KERN_SUCCESS else { return (0, 0, 0) }
        let used = (UInt64(stats.active_count) + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)) * pageSize
        let total = ProcessInfo.processInfo.physicalMemory
        var xsw = xsw_usage(); var sz = MemoryLayout<xsw_usage>.size
        sysctlbyname("vm.swapusage", &xsw, &sz, nil, 0)
        return (Double(used) / 1_073_741_824,
                (Double(used) / Double(total) * 100).clamped(0, 100),
                Double(xsw.xsu_used) / 1_073_741_824)
    }

    private static func readBattery() -> (level: Int?, charging: Bool, source: String) {
        guard let snap = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(snap)?.takeRetainedValue() as? [CFTypeRef] else {
            return (nil, false, "Unknown")
        }
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(snap, ps)?.takeUnretainedValue() as? [String: Any] else { continue }
            return (d[kIOPSCurrentCapacityKey] as? Int,
                    d[kIOPSIsChargingKey] as? Bool ?? false,
                    d[kIOPSPowerSourceStateKey] as? String ?? "Battery")
        }
        return (nil, false, "Unknown")
    }

    private static func readDiskIO() -> (UInt64, UInt64) {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iter) == KERN_SUCCESS else {
            return (0, 0)
        }
        defer { IOObjectRelease(iter) }

        var r: UInt64 = 0, w: UInt64 = 0
        var svc = IOIteratorNext(iter)
        while svc != 0 {
            var props: Unmanaged<CFMutableDictionary>?
            let ok = IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS
            IOObjectRelease(svc)

            if ok,
               let d = props?.takeRetainedValue() as? [String: Any],
               let s = d["Statistics"] as? [String: Any] {
                r += (s["Bytes (Read)"] as? UInt64) ?? 0
                w += (s["Bytes (Write)"] as? UInt64) ?? 0
            }
            svc = IOIteratorNext(iter)
        }
        return (r, w)
    }

    private static func readNetIO() -> (UInt64, UInt64) {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0 else { return (0, 0) }
        defer { freeifaddrs(ifap) }

        var rx: UInt64 = 0, tx: UInt64 = 0
        var cur = ifap
        while let ifa = cur {
            let n = String(cString: ifa.pointee.ifa_name)
            if n.hasPrefix("en"),
               let addr = ifa.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_LINK),
               let data = ifa.pointee.ifa_data?.assumingMemoryBound(to: if_data.self) {
                rx += UInt64(data.pointee.ifi_ibytes)
                tx += UInt64(data.pointee.ifi_obytes)
            }
            cur = ifa.pointee.ifa_next
        }
        return (rx, tx)
    }
}

extension Double {
    func clamped(_ lo: Double, _ hi: Double) -> Double { min(hi, max(lo, self)) }
}

// ═══════════════════════════════════════════════════════════════════════════════
// MARK: - SwiftUI Views
// ═══════════════════════════════════════════════════════════════════════════════

struct VibrancyBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

struct StatusPill: View {
    let text: String
    let health: HealthLevel
    var muted: Bool = false
    let tooltip: String

    var body: some View {
        HStack(spacing: 3) {
            if muted {
                Circle()
                    .strokeBorder(Color.secondary.opacity(0.6), lineWidth: 1)
                    .frame(width: 5, height: 5)
            } else if health.needsAttention {
                Image(systemName: health == .critical ? "flame.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundColor(health.color)
            } else {
                Circle()
                    .fill(health.color)
                    .frame(width: 5, height: 5)
            }
            Text(text)
                .font(.system(size: 10.5, weight: health.needsAttention ? .bold : .medium).monospacedDigit())
                .foregroundColor(muted ? .secondary : health.tempTextColor)
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 1.5)
        .background(
            muted
                ? Color.primary.opacity(0.05)
                : (health.needsAttention ? health.color.opacity(0.16) : Color.primary.opacity(0.06))
        )
        .clipShape(Capsule())
        .help(tooltip)
    }
}

struct TempTag: View {
    let temp: Double?
    let health: HealthLevel
    let tooltip: String

    var body: some View {
        if let t = temp {
            StatusPill(text: String(format: "%.0f°C", t), health: health, tooltip: tooltip)
        }
    }
}

struct SubsystemBar: View {
    let icon: String
    let title: String
    let subtitle: String?
    let pct: Double
    let loadHealth: HealthLevel
    let temp: Double?
    let tempHealth: HealthLevel
    let tempTooltip: String
    let barTooltip: String
    let animate: Bool
    var statusText: String? = nil
    var statusMuted: Bool = false
    var segmented: Bool = false

    private static let segmentCount = 20

    var body: some View {
        let barColor = max(loadHealth, tempHealth).color
        let clampedPct = pct.clamped(0, 100)
        let litSegments = clampedPct <= 0 ? 0 : max(1, Int((clampedPct / 100.0 * Double(Self.segmentCount)).rounded()))

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(statusMuted ? .secondary : barColor)
                    .frame(width: 14)

                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.primary.opacity(0.9))

                if let sub = subtitle {
                    Text(sub)
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if let statusText {
                    StatusPill(text: statusText, health: loadHealth, muted: statusMuted, tooltip: tempTooltip)
                } else {
                    TempTag(temp: temp, health: tempHealth, tooltip: tempTooltip)
                }

                Text(String(format: "%.0f%%", pct))
                    .font(.system(size: 12, weight: .bold).monospacedDigit())
                    .foregroundColor(statusMuted ? .secondary : (loadHealth.needsAttention ? loadHealth.color : .primary))
                    .frame(minWidth: 30, alignment: .trailing)
            }

            if segmented {
                HStack(spacing: 2) {
                    ForEach(0..<Self.segmentCount, id: \.self) { idx in
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .fill(idx < litSegments
                                ? AnyShapeStyle(barColor.gradient)
                                : AnyShapeStyle(Color.primary.opacity(0.09)))
                            .animation(animate ? .easeOut(duration: 0.25) : nil, value: litSegments)
                    }
                }
                .frame(height: 5)
                .help(barTooltip)
            } else {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.09))
                        Capsule()
                            .fill(barColor.gradient)
                            .frame(width: max(4, geo.size.width * (clampedPct / 100.0)))
                            .animation(animate ? .easeOut(duration: 0.35) : nil, value: pct)
                    }
                }
                .frame(height: 5)
                .help(barTooltip)
            }
        }
    }
}

struct ActivityRow: View {
    let icon: String
    let label: String
    let temp: Double?
    let tempHealth: HealthLevel
    let tempTooltip: String
    let readText: String
    let writeText: String

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(tempHealth.needsAttention ? tempHealth.color : .secondary)
                .frame(width: 14)

            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.primary.opacity(0.8))

            TempTag(temp: temp, health: tempHealth, tooltip: tempTooltip)

            Spacer(minLength: 4)

            HStack(spacing: 2) {
                Image(systemName: "arrow.down").font(.system(size: 8, weight: .bold))
                Text(readText)
            }
            .font(.system(size: 10, weight: .medium).monospacedDigit())
            .foregroundColor(.secondary)

            HStack(spacing: 2) {
                Image(systemName: "arrow.up").font(.system(size: 8, weight: .bold))
                Text(writeText)
            }
            .font(.system(size: 10, weight: .medium).monospacedDigit())
            .foregroundColor(.secondary)
        }
    }
}

struct WidgetBody: View {
    @ObservedObject var monitor: TelemetryMonitor

    private func fmtRate(_ mbps: Double) -> String {
        if mbps < 0.001 { return "0 KB/s" }
        if mbps < 1.0   { return String(format: "%.0f KB/s", mbps * 1024) }
        return String(format: "%.1f MB/s", mbps)
    }

    private func fanStatus(rpm: Double, pct: Double) -> (text: String, muted: Bool) {
        if rpm < 50  { return ("Off", true) }
        if pct >= 85 { return ("Max", false) }
        if pct >= 60 { return ("High", false) }
        if pct >= 30 { return ("Active", false) }
        return ("Quiet", false)
    }

    var body: some View {
        let m = monitor.metrics
        let overall = m.overallHealth

        let cpuLoadH = Threshold.load(m.cpuUsage)
        let cpuTempH = Threshold.cpuTemp(m.cpuTemp)
        let gpuLoadH = Threshold.load(m.gpuUsage)
        let gpuTempH = Threshold.gpuTemp(m.gpuTemp)
        let ramLoadH = Threshold.load(m.ramPercent)
        let swapH    = Threshold.swap(m.swapUsedGB)
        let ssdTempH = Threshold.ssdTemp(m.nandTemp)
        let batH     = Threshold.batteryLevel(m.batteryLevel, charging: m.isCharging)
        let batTempH = Threshold.batteryTemp(m.batteryTemp)

        let ramDetail: String = {
            let base = String(format: "%.1f/%.0f GB", m.ramUsedGB, m.ramTotalGB)
            return m.swapUsedGB >= 0.1
                ? base + String(format: " · %.1fG swap", m.swapUsedGB)
                : base
        }()

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(overall.color)
                    .frame(width: 7, height: 7)
                    .shadow(color: overall.color.opacity(0.6), radius: 3)

                Text(m.chipName.uppercased())
                    .font(.system(size: 10.5, weight: .bold))
                    .tracking(0.6)
                    .foregroundColor(.primary.opacity(0.85))

                Spacer()

                Text("\(m.pCoreCount)P+\(m.eCoreCount)E")
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundColor(.secondary)
            }
            .help("Green: normal · Amber: high load/temp · Red: critical")

            Divider().opacity(0.18)

            SubsystemBar(
                icon: "cpu",
                title: "CPU",
                subtitle: nil,
                pct: m.cpuUsage,
                loadHealth: cpuLoadH,
                temp: m.cpuTemp,
                tempHealth: cpuTempH,
                tempTooltip: "CPU temp — Normal: <80°C · Hot: 80–94°C · Throttle: 95°C+",
                barTooltip: "CPU load — Normal: <75% · High: 75–89% · Maxed: 90%+",
                animate: !m.isLowPowerMode
            )

            SubsystemBar(
                icon: "cube.transparent",
                title: "GPU",
                subtitle: m.gpuVRAMUsedMB > 0 ? String(format: "%.0f MB", m.gpuVRAMUsedMB) : nil,
                pct: m.gpuUsage,
                loadHealth: gpuLoadH,
                temp: m.gpuTemp,
                tempHealth: gpuTempH,
                tempTooltip: "GPU temp — Normal: <70°C · Hot: 70–84°C · Critical: 85°C+",
                barTooltip: "GPU load — Normal: <75% · High: 75–89% · Maxed: 90%+",
                animate: !m.isLowPowerMode
            )

            SubsystemBar(
                icon: "memorychip",
                title: "RAM",
                subtitle: ramDetail,
                pct: m.ramPercent,
                loadHealth: max(ramLoadH, swapH),
                temp: nil,
                tempHealth: .normal,
                tempTooltip: "",
                barTooltip: "Memory pressure — Normal: <75% · High: 75–89% · Full: 90%+ (Swap: \(String(format: "%.2f", m.swapUsedGB)) GB)",
                animate: !m.isLowPowerMode
            )

            if !m.fans.isEmpty {
                let peakFan = m.fans.max(by: { $0.percentOfMax < $1.percentOfMax })!
                let fanPct = peakFan.percentOfMax
                let fanHealth = Threshold.fan(fanPct)
                let state = fanStatus(rpm: peakFan.rpm, pct: fanPct)
                let fanSubtitle: String = m.fans.count > 1
                    ? m.fans.map { String(format: "%.0f", $0.rpm) }.joined(separator: " · ") + " RPM"
                    : String(format: "%.0f RPM", peakFan.rpm)
                let fanTooltip = m.fans.map {
                    let range = $0.maxRPM > 0 ? String(format: " (%.0f–%.0f RPM)", $0.minRPM, $0.maxRPM) : ""
                    return m.fans.count > 1
                        ? String(format: "Fan %d: %.0f RPM%@", $0.id + 1, $0.rpm, range)
                        : String(format: "Fan: %.0f RPM%@", $0.rpm, range)
                }.joined(separator: "\n") + String(format: "\n%.0f%% of max", fanPct)

                SubsystemBar(
                    icon: state.muted ? "fanblades" : "fanblades.fill",
                    title: m.fans.count > 1 ? "Fans" : "Fan",
                    subtitle: fanSubtitle,
                    pct: fanPct,
                    loadHealth: fanHealth,
                    temp: nil,
                    tempHealth: .normal,
                    tempTooltip: "Fan speed — Off: 0 RPM · Quiet: <30% · Active: 30–59% · High: 60–84% · Max: 85%+",
                    barTooltip: fanTooltip,
                    animate: !m.isLowPowerMode,
                    statusText: state.text,
                    statusMuted: state.muted,
                    segmented: true
                )
            }

            Divider().opacity(0.18)

            VStack(spacing: 6) {
                ActivityRow(
                    icon: "internaldrive",
                    label: "SSD",
                    temp: m.nandTemp,
                    tempHealth: ssdTempH,
                    tempTooltip: "SSD temp — Normal: <63°C · Hot: 63–72°C · Critical: 73°C+",
                    readText: fmtRate(m.diskReadRate),
                    writeText: fmtRate(m.diskWriteRate)
                )

                ActivityRow(
                    icon: "network",
                    label: "Net",
                    temp: nil,
                    tempHealth: .normal,
                    tempTooltip: "",
                    readText: fmtRate(m.netRxRate),
                    writeText: fmtRate(m.netTxRate)
                )
            }

            if let bat = m.batteryLevel {
                Divider().opacity(0.18)
                HStack(spacing: 6) {
                    Image(systemName: m.isCharging ? "battery.100.bolt" : batteryIcon(bat))
                        .font(.system(size: 11.5))
                        .foregroundColor(batH.needsAttention ? batH.color : .green)

                    Text("\(bat)%")
                        .font(.system(size: 11, weight: .bold).monospacedDigit())
                        .foregroundColor(batH.needsAttention ? batH.color : .primary)

                    Text(m.isCharging ? "Charging" : (m.powerSource == "AC Power" ? "AC" : "Battery"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.secondary)

                    if m.isLowPowerMode {
                        Image(systemName: "leaf.fill")
                            .font(.system(size: 9.5))
                            .foregroundColor(.yellow)
                            .help("Low Power Mode active — 5s refresh, animations paused")
                    }

                    Spacer()

                    TempTag(
                        temp: m.batteryTemp,
                        health: batTempH,
                        tooltip: "Battery temp — Optimal: <38°C · Warm: 38–44°C · Hot: 45°C+"
                    )
                }
            }
        }
        .padding(14)
        .frame(width: 268)
        .background(VibrancyBackground())
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    overall == .critical
                        ? overall.color.opacity(0.45)
                        : Color.white.opacity(0.16),
                    lineWidth: overall == .critical ? 1.0 : 0.5
                )
        )
        .shadow(color: .black.opacity(0.24), radius: 12, y: 4)
    }

    private func batteryIcon(_ level: Int) -> String {
        switch level {
        case 0..<13:  return "battery.0"
        case 13..<38: return "battery.25"
        case 38..<63: return "battery.50"
        case 63..<88: return "battery.75"
        default:      return "battery.100"
        }
    }
}

// ═══════════════════════════════════════════════════════════════════════════════
// MARK: - App Delegate
// ═══════════════════════════════════════════════════════════════════════════════

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var window: NSWindow!
    private var statusItem: NSStatusItem!
    private let monitor = TelemetryMonitor()

    private enum Key: String {
        case posX = "widgetPosX", posY = "widgetPosY"
        case floating = "widgetAlwaysOnTop", visible = "widgetVisible"
    }

    private var alwaysOnTopItem: NSMenuItem!
    private var toggleVisibleItem: NSMenuItem!
    private var loginItem: NSMenuItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        createWindow()
        createStatusBar()
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(onWindowMove),
                       name: NSWindow.didMoveNotification, object: window)
        nc.addObserver(self, selector: #selector(onScreenChange),
                       name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitor.stop()
    }

    private func createWindow() {
        let hosting = NSHostingView(rootView: WidgetBody(monitor: monitor))
        let size = hosting.fittingSize
        let origin = restoredOrigin(for: size)
        window = NSWindow(contentRect: NSRect(origin: origin, size: size),
                          styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = hosting
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = true
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        applyLevel()
        if UserDefaults.standard.object(forKey: Key.visible.rawValue) as? Bool ?? true {
            window.orderFront(nil)
        }
    }

    private func restoredOrigin(for size: NSSize) -> NSPoint {
        let d = UserDefaults.standard
        if d.object(forKey: Key.posX.rawValue) != nil {
            let candidate = NSPoint(x: d.double(forKey: Key.posX.rawValue), y: d.double(forKey: Key.posY.rawValue))
            let rect = NSRect(origin: candidate, size: size)
            if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(rect) }) {
                return candidate
            }
        }
        guard let r = NSScreen.main?.visibleFrame else { return NSPoint(x: 100, y: 100) }
        return NSPoint(x: r.maxX - size.width - 24, y: r.maxY - size.height - 24)
    }

    private func applyLevel() {
        window.level = UserDefaults.standard.bool(forKey: Key.floating.rawValue)
            ? .floating
            : NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
    }

    @objc private func onWindowMove(_ n: Notification) {
        UserDefaults.standard.set(window.frame.origin.x, forKey: Key.posX.rawValue)
        UserDefaults.standard.set(window.frame.origin.y, forKey: Key.posY.rawValue)
    }

    @objc private func onScreenChange(_ n: Notification) {
        if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(window.frame) }) {
            snap(right: true, top: true)
        }
    }

    private func createStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "cpu", accessibilityDescription: "MacStats Widget")
        let menu = NSMenu()
        menu.delegate = self

        toggleVisibleItem = NSMenuItem(title: "Show Widget", action: #selector(toggleVisible), keyEquivalent: "")
        menu.addItem(toggleVisibleItem)

        alwaysOnTopItem = NSMenuItem(title: "Always on Top", action: #selector(toggleFloating), keyEquivalent: "")
        menu.addItem(alwaysOnTopItem)

        let posMenu = NSMenu()
        for (t, s) in [("Top Right", #selector(snapTR)), ("Bottom Right", #selector(snapBR)),
                       ("Top Left", #selector(snapTL)), ("Bottom Left", #selector(snapBL))] {
            posMenu.addItem(NSMenuItem(title: t, action: s, keyEquivalent: ""))
        }
        let posItem = NSMenuItem(title: "Screen Position", action: nil, keyEquivalent: "")
        posItem.submenu = posMenu
        menu.addItem(posItem)

        menu.addItem(.separator())
        loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        toggleVisibleItem.state = window.isVisible ? .on : .off
        alwaysOnTopItem.state = UserDefaults.standard.bool(forKey: Key.floating.rawValue) ? .on : .off
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func toggleVisible() {
        let show = !window.isVisible
        UserDefaults.standard.set(show, forKey: Key.visible.rawValue)
        show ? window.orderFront(nil) : window.orderOut(nil)
    }

    @objc private func toggleFloating() {
        let next = !UserDefaults.standard.bool(forKey: Key.floating.rawValue)
        UserDefaults.standard.set(next, forKey: Key.floating.rawValue)
        applyLevel()
    }

    private func snap(right: Bool, top: Bool) {
        guard let r = NSScreen.main?.visibleFrame else { return }
        let s = window.frame.size; let p: CGFloat = 24
        window.setFrameOrigin(NSPoint(x: right ? r.maxX - s.width - p : r.minX + p,
                                      y: top ? r.maxY - s.height - p : r.minY + p))
    }

    @objc private func snapTR() { snap(right: true, top: true) }
    @objc private func snapBR() { snap(right: true, top: false) }
    @objc private func snapTL() { snap(right: false, top: true) }
    @objc private func snapBL() { snap(right: false, top: false) }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { NSLog("Launch-at-login: \(error)") }
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

// ═══════════════════════════════════════════════════════════════════════════════
// MARK: - Entry Point
// ═══════════════════════════════════════════════════════════════════════════════

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
