import Foundation
import Darwin
import CoreGraphics
import IOKit
import Metal
import SystemConfiguration

struct HardwareFact: Identifiable, Sendable, Equatable {
    let id, group, name, value: String
}

/// Query only the keys used in the inspector. Never export registry trees, serial
/// numbers, account names, mount paths, network addresses or Wi-Fi identifiers.
enum HardwareProfile {
    static let padName = "OPPO Pad Mini"
    static let padChip = "Snapdragon 8 Gen 5"
    // hw.memsize reports the RAM exposed to this OS, not the installed LPDDR capacity.
    static let padMemory = gib(sysInt("hw.memsize") ?? ProcessInfo.processInfo.physicalMemory)

    static func load() async -> [HardwareFact] {
        await Task.detached(priority: .utility) { collect() }.value
    }

    private static func collect() -> [HardwareFact] {
        var facts: [HardwareFact] = []
        func add(_ id: String, _ group: String, _ name: String, _ value: String?) {
            guard let value, !value.isEmpty else { return }
            facts.append(HardwareFact(id: id, group: group, name: name, value: value))
        }

        let process = ProcessInfo.processInfo
        let os = process.operatingSystemVersion
        let pad = OPDSample.detected
        if pad {
            add("system.device", "系统", "设备", padName)
            add("system.model", "系统", "机型标识", "OPD2515")
            add("system.driver", "系统", "硬件遥测", OPDSample.read() == nil ? "格式不兼容或暂不可用" : "UniXNU · CoreTelemetry v1")
            add("system.profile", "系统", "温控档位（读取时）", sysInt("kern.opd2515.thermal_profile").flatMap { [0:"均衡",1:"性能",2:"传统"][Int($0)] })
        } else {
            add("system.model", "系统", "机型标识", sysString("hw.model"))
        }
        add("system.os", "系统", "操作系统", "macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")
        add("system.build", "系统", "构建版本", sysString("kern.osversion"))
        add("system.kernel", "系统", "Darwin 内核", sysString("kern.osrelease"))
        add("system.arch", "系统", "架构", sysString("hw.machine"))
        add("cpu.brand", "处理器", "芯片", pad ? "Qualcomm " + padChip : sysString("machdep.cpu.brand_string"))
        add("cpu.physical", "处理器", "物理核心", sysInt("hw.physicalcpu").map { "\($0) 核" })
        add("cpu.logical", "处理器", "逻辑核心", sysInt("hw.logicalcpu").map { "\($0) 核" })
        add("cpu.cacheline", "处理器", "缓存行", sysInt("hw.cachelinesize").map { "\($0) B" })
        let isa = ["AES", "SHA256", "SHA512", "SHA3", "FP16", "BF16", "LSE", "SME", "SME2"]
        let supported = isa.filter { sysInt("hw.optional.arm.FEAT_" + $0) == 1 }
        add("cpu.features", "处理器", "指令扩展", supported.joined(separator: " · "))

        // The number and names of performance levels vary across generations.
        // L2 capacity is per shared cache, not a per-core or chip-wide sum.
        for index in 0..<min(16, Int(sysInt("hw.nperflevels") ?? 0)) {
            let prefix = "hw.perflevel\(index)."
            let key = "cpu.level.\(index)"
            let tier = pad && index < 2 ? (index == 0 ? "Prime" : "Perf") : (sysString(prefix + "name") ?? "层级 \(index + 1)")
            add(key, "核心与缓存", tier, sysInt(prefix + "physicalcpu").map { "\($0) 核" })
            if let instruction = sysInt(prefix + "l1icachesize"), let data = sysInt(prefix + "l1dcachesize") {
                add(key + ".l1", "核心与缓存", tier + " · L1", "指令 \(instruction / 1024) KiB · 数据 \(data / 1024) KiB")
            }
            if let l2 = sysInt(prefix + "l2cachesize"), l2 > 0 {
                let sharing = sysInt(prefix + "cpusperl2").map { " · 每 \($0) 核共享" } ?? ""
                add(key + ".l2", "核心与缓存", tier + " · L2", String(format: "%g MiB", Double(l2) / 1_048_576) + sharing)
            }
        }
        if pad {
            add("memory.total", "内存", "macOS 可见总量", padMemory)
        } else {
            add("memory.total", "内存", "物理内存", gib(process.physicalMemory))
            add("memory.usable", "内存", "系统可管理总量", sysInt("hw.memsize_usable").map(gib))
        }
        add("memory.page", "内存", "内存页大小", sysInt("hw.pagesize").map { "\($0 / 1024) KiB" })

        if pad { add("gpu.device", "图形", "图形处理器", "Qualcomm Adreno 829") }
        if let gpu = MTLCreateSystemDefaultDevice() {
            if !pad {
                add("gpu.device", "图形", "图形处理器", gpu.name)
                let info = DeviceRegistry.values("IOAccelerator", keys: ["gpu-core-count"])
                if let cores = info["gpu-core-count"] as? NSNumber, cores.intValue > 0 {
                    add("gpu.cores", "图形", "GPU 核心", "\(cores.intValue) 核")
                }
                add("gpu.memory", "图形", "显存架构", gpu.hasUnifiedMemory ? "统一内存" : "独立显存")
            }
            if gpu.recommendedMaxWorkingSetSize > 0 {
                add("gpu.workingSet", "图形", "Metal 建议工作集上限", gib(gpu.recommendedMaxWorkingSetSize))
            }
            add("gpu.buffer", "图形", "Metal 单缓冲区上限", gib(UInt64(gpu.maxBufferLength)))
            add("gpu.threads", "图形", "线程组内存上限", "\(gpu.maxThreadgroupMemoryLength / 1024) KiB")
            let families: [(MTLGPUFamily, String)] = [(.apple10, "Apple 10"), (.apple9, "Apple 9"),
                (.apple8, "Apple 8"), (.apple7, "Apple 7"), (.apple6, "Apple 6")]
            let family = pad ? nil : families.first { gpu.supportsFamily($0.0) }?.1
            let version = gpu.supportsFamily(.metal4) ? "Metal 4" : gpu.supportsFamily(.metal3) ? "Metal 3" : nil
            add("gpu.family", "图形", "支持的特性集", [family, version].compactMap { $0 }.joined(separator: " · "))
            add("gpu.rt", "图形", "Metal 光线追踪", gpu.supportsRaytracing ? "支持" : "不支持")
        }

        var displays = Array(repeating: CGDirectDisplayID(0), count: 32)
        var active: UInt32 = 0
        if CGGetActiveDisplayList(UInt32(displays.count), &displays, &active) == .success {
            for (index, display) in displays.prefix(Int(active)).enumerated() {
                let key = "display.\(index)"
                let label = CGDisplayIsBuiltin(display) != 0 ? "内建显示器" : "外接显示器"
                let main = CGDisplayIsMain(display) != 0 ? " · 主屏幕" : ""
                add(key, "显示", "显示器 \(index + 1)", label + main)
                guard let mode = CGDisplayCopyDisplayMode(display) else { continue }
                let hz = mode.refreshRate
                let refresh = hz > 0 && hz.isFinite ? String(format: " · %.2f Hz", hz) : ""
                add(key + ".pixels", "显示", "渲染分辨率", "\(mode.pixelWidth) × \(mode.pixelHeight)" + refresh)
                add(key + ".points", "显示", "逻辑分辨率", "\(mode.width) × \(mode.height)")
                if let name = CGDisplayCopyColorSpace(display).name {
                    add(key + ".space", "显示", "色彩空间", (name as String).replacingOccurrences(of: "kCGColorSpace", with: ""))
                }
            }
        }

        for disk in DeviceRegistry.disks(profile: true) {
            let key = "drive.\(disk.bsd)"
            add(key, "存储设备", disk.bsd, disk.model ?? "物理磁盘")
            add(key + ".type", "存储设备", "连接方式", [disk.medium, disk.link].compactMap { $0 }.joined(separator: " · "))
            add(key + ".bytes", "存储设备", "物理容量", String(format: "%.1f GB · ", Double(disk.size) / 1e9) + gib(disk.size))
            if let block = disk.blockSize { add(key + ".block", "存储设备", "首选块大小", "\(block) B") }
        }
        for volume in DeviceRegistry.volumes() {
            add("volume." + volume.bsd, "存储卷", volume.label, volume.format.uppercased() + " · " + gib(volume.total))
        }
        for (name, kind) in DeviceRegistry.interfaces().sorted(by: { $0.key < $1.key }) {
            add("interface." + name, "网络", name, kind)
        }
        guard !pad else { return facts }
        let battery = DeviceRegistry.values("AppleSmartBattery", keys: ["DesignCycleCount9C", "DesignCapacity", "BatteryData"])
        if let capacity = DeviceRegistry.capacity(battery, key: "DesignCapacity") {
            add("battery.design", "电池", "设计容量", "\(capacity) mAh")
        }
        if let cycles = battery["DesignCycleCount9C"] as? NSNumber, cycles.intValue > 0 {
            add("battery.designCycles", "电池", "设计循环次数", "\(cycles.intValue) 次")
        }
        return facts
    }

    private static func gib(_ n: UInt64) -> String { String(format: "%.2f GiB", Double(n) / 1_073_741_824) }

    private static func sysString(_ key: String) -> String? {
        var bytes = [UInt8](repeating: 0, count: 256)
        var size = bytes.count
        guard sysctlbyname(key, &bytes, &size, nil, 0) == 0, size > 1 else { return nil }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }

    private static func sysInt(_ key: String) -> UInt64? {
        var value: UInt64 = 0
        var size = MemoryLayout.size(ofValue: value)
        guard sysctlbyname(key, &value, &size, nil, 0) == 0, size == 4 || size == 8 else { return nil }
        return value
    }
}

/// Small value-only snapshots. All registry handles are scoped to the call.
enum DeviceRegistry {
    static func values(_ serviceName: String, keys: [String]) -> [String: Any] {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(serviceName))
        guard service != IO_OBJECT_NULL else { return [:] }
        defer { IOObjectRelease(service) }
        var result: [String: Any] = [:]
        for key in keys { result[key] = property(service, key) }
        return result
    }

    private static func property(_ entry: io_registry_entry_t, _ name: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, name as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    static func capacity(_ battery: [String: Any], key: String) -> Int? {
        let data = battery["BatteryData"] as? [String: Any]
        guard let n = (data?[key] ?? battery[key]) as? NSNumber, n.intValue > 0, n.intValue < 100_000 else { return nil }
        return n.intValue
    }

    static func interfaces() -> [String: String] {
        var types: [String: String] = [:]
        for interface in SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? [] {
            guard let name = SCNetworkInterfaceGetBSDName(interface) as String?, name.hasPrefix("en"),
                  let type = SCNetworkInterfaceGetInterfaceType(interface) as String? else { continue }
            types[name] = type == "IEEE80211" ? "Wi-Fi" : type
        }
        return types
    }

    struct Volume {
        let bsd, label, format: String
        let total, available: UInt64
    }

    static func volumes() -> [Volume] {
        // MNT_NOWAIT avoids actively probing removable or network file systems.
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0, count <= 4096 else { return [] }
        var mounted = Array(repeating: statfs(), count: Int(count) + 8)
        let capacity = Int32(mounted.count * MemoryLayout<statfs>.stride)
        let actual = getfsstat(&mounted, capacity, MNT_NOWAIT)
        guard actual > 0 else { return [] }
        var result: [Volume] = []
        for var fs in mounted.prefix(Int(actual)) {
            guard fs.f_flags & UInt32(MNT_LOCAL) != 0, fs.f_flags & UInt32(MNT_RDONLY) == 0 else { continue }
            let mount = string(fs.f_mntonname)
            let primary = mount == "/System/Volumes/Data"
            guard primary || (mount.hasPrefix("/Volumes/") && fs.f_flags & UInt32(MNT_DONTBROWSE) == 0) else { continue }
            let disk = string(fs.f_mntfromname)
            guard disk.hasPrefix("/dev/disk") else { continue }
            let bsd = String(disk.dropFirst(5))
            if primary {
                // Only the startup data volume is polled synchronously.
                var fresh = statfs()
                if statfs(mount, &fresh) == 0 { fs = fresh }
            }
            let block = UInt64(fs.f_bsize)
            guard block > 0, fs.f_blocks > 0, fs.f_blocks <= UInt64.max / block, fs.f_bavail <= fs.f_blocks else { continue }
            result.append(Volume(bsd: bsd, label: primary ? "系统数据卷" : bsd, format: string(fs.f_fstypename),
                                 total: fs.f_blocks * block, available: fs.f_bavail * block))
        }
        return result
    }

    private static func string<T>(_ chars: T) -> String {
        withUnsafeBytes(of: chars) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    struct Disk {
        let bsd: String
        let size: UInt64
        let blockSize: Int?
        let link, medium, model: String?
        let instance: UInt64
        let stats: [String: NSNumber]
    }

    static func disks(profile: Bool) -> [Disk] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var result: [Disk] = []
        while true {
            let driver = IOIteratorNext(iterator)
            guard driver != IO_OBJECT_NULL else { break }
            defer { IOObjectRelease(driver) }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(driver, kIOServicePlane, &parent) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(parent) }
            let protocolInfo = property(parent, "Protocol Characteristics") as? [String: Any]
            guard let link = protocolInfo?["Physical Interconnect"] as? String, link != "Virtual Interface" else { continue }
            var instance: UInt64 = 0
            var media: io_registry_entry_t = 0
            guard IORegistryEntryGetRegistryEntryID(driver, &instance) == KERN_SUCCESS,
                  IORegistryEntryGetChildEntry(driver, kIOServicePlane, &media) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(media) }
            guard IOObjectConformsTo(media, "IOMedia") != 0, property(media, "Whole") as? Bool == true,
                  let bsd = property(media, "BSD Name") as? String,
                  let size = property(media, "Size") as? NSNumber, size.int64Value > 0 else { continue }
            let info = profile ? property(parent, "Device Characteristics") as? [String: Any] : nil
            let block = profile ? (property(media, "Preferred Block Size") as? NSNumber)?.intValue : nil
            let stats = profile ? nil : property(driver, "Statistics") as? [String: NSNumber]
            result.append(Disk(bsd: bsd, size: size.uint64Value, blockSize: block, link: link,
                               medium: info?["Medium Type"] as? String, model: info?["Product Name"] as? String,
                               instance: instance, stats: stats ?? [:]))
        }
        return result
    }
}
