import Foundation
import Darwin

struct ExtraReading: Identifiable, Sendable, Equatable {
    let id, group, name, unit: String
    let value: Double?
}

/// Owned by the desktop monitor. There is no timer, registry subscription or
/// persistent device handle when its window is closed.
actor ExtraSensors {
    private struct Counter {
        let identity: UInt64
        let value: UInt64
    }
    private var counters: [String: Counter] = [:]
    private var ticks: [UInt32] = []
    private var lastUptime: TimeInterval?
    private var lastWall: Date?
    private var interfaces: [String: String] = [:]
    private var interfaceTime: TimeInterval?

    func reset() {
        counters.removeAll()
        ticks.removeAll()
        lastUptime = nil
        lastWall = nil
        interfaceTime = nil
        interfaces.removeAll()
    }

    func sample() -> [ExtraReading] {
        guard !Task.isCancelled else { return [] }
        let now = ProcessInfo.processInfo.systemUptime
        let wall = Date()
        let elapsed = now - (lastUptime ?? now)
        let gap = wall.timeIntervalSince(lastWall ?? wall)
        let valid = (0.08...30).contains(elapsed) && abs(gap - elapsed) < 2
        var output: [ExtraReading] = []
        var next: [String: Counter] = [:]
        func add(_ key: String, _ group: String, _ name: String, _ unit: String, _ value: Double?) {
            output.append(ExtraReading(id: key, group: group, name: name, unit: unit,
                                       value: value.flatMap { $0.isFinite ? $0 : nil }))
        }
        func delta(_ key: String, _ value: UInt64, _ identity: UInt64 = 0) -> Double? {
            next[key] = Counter(identity: identity, value: value)
            guard valid, let old = counters[key], old.identity == identity, old.value <= value else { return nil }
            return Double(value - old.value)
        }

        let current = Self.cpuTicks()
        let states = Int(CPU_STATE_MAX)
        let comparable = valid && ticks.count == current.count
        for cpu in 0..<(current.count / states) {
            var percent: Double?
            if comparable {
                var total = 0.0, idle = 0.0
                for state in 0..<states {
                    let j = cpu * states + state
                    let diff = Double(current[j] &- ticks[j])
                    total += diff
                    if state == CPU_STATE_IDLE { idle = diff }
                }
                if total > 0 { percent = 100 * (total - idle) / total }
            }
            add("core.\(cpu)", "CPU 核心", "逻辑核心 \(cpu + 1)", "%", percent)
        }
        ticks = current

        if let vm = Self.memory() {
            let page = Double(getpagesize())
            let factor = page / 1_073_741_824
            add("vm.active", "内存", "活跃内存", "GiB", Double(vm.active_count) * factor)
            add("vm.inactive", "内存", "非活跃内存", "GiB", Double(vm.inactive_count) * factor)
            add("vm.free", "内存", "空闲页", "GiB", Double(vm.free_count) * factor)
            add("vm.file", "内存", "文件缓存", "GiB", Double(vm.external_page_count) * factor)
            add("vm.purgeable", "内存", "可清除页", "GiB", Double(vm.purgeable_count) * factor)
            for (id, label, count) in [("in", "页调入", vm.pageins), ("out", "页调出", vm.pageouts),
                                        ("swapin", "交换读入", vm.swapins), ("swapout", "交换写出", vm.swapouts)] {
                let key = "vm." + id
                add(key, "内存", label, "B/s", delta(key, count).map { $0 * page / elapsed })
            }
        }

        let gpu = DeviceRegistry.values("IOAccelerator", keys: ["PerformanceStatistics"])
        if let stats = gpu["PerformanceStatistics"] as? [String: Any] {
            for (id, label, source) in [("render", "渲染器负载", "Renderer Utilization %"),
                                        ("tiler", "分块器负载", "Tiler Utilization %")] {
                if let percent = (stats[source] as? NSNumber)?.doubleValue, (0...100).contains(percent) {
                    add("gpu." + id, "GPU", label, "%", percent)
                }
            }
            for (id, label, source) in [("allocated", "GPU 已分配内存", "Alloc system memory"),
                                        ("inuse", "GPU 在用内存", "In use system memory")] {
                if let bytes = (stats[source] as? NSNumber)?.doubleValue, bytes >= 0 {
                    add("gpu." + id, "GPU", label, "GiB", bytes / 1_073_741_824)
                }
            }
        }

        if interfaceTime == nil || now - (interfaceTime ?? now) >= 30 {
            interfaces = DeviceRegistry.interfaces()
            interfaceTime = now
        }
        for link in Self.network() {
            let name = interfaces[link.name].map { "\($0) · " + link.name } ?? link.name
            let prefix = "link." + link.name
            let rx = delta(prefix + ".rx", link.rx, link.index)
            let tx = delta(prefix + ".tx", link.tx, link.index)
            add(prefix + ".rx", "网络接口", name + " 下载", "B/s", rx.map { $0 / elapsed })
            add(prefix + ".tx", "网络接口", name + " 上传", "B/s", tx.map { $0 / elapsed })
        }

        for disk in DeviceRegistry.disks(profile: false) {
            for (key, label, suffix) in [("read", "读取", "Read"), ("write", "写入", "Write")] {
                let prefix = "disk.\(disk.bsd).\(key)"
                let title = disk.bsd + " " + label
                if let bytes = disk.stats["Bytes (\(suffix))"] {
                    let size = delta(prefix + ".bytes", bytes.uint64Value, disk.instance)
                    add(prefix + ".bytes", "磁盘", title + "速率", "B/s", size.map { $0 / elapsed })
                }
                guard let ops = disk.stats["Operations (\(suffix))"] else { continue }
                let operations = delta(prefix + ".ops", ops.uint64Value, disk.instance)
                add(prefix + ".ops", "磁盘", title + "次数", "IOPS", operations.map { $0 / elapsed })
                if let totalNS = disk.stats["Total Time (\(suffix))"] {
                    let ns = delta(prefix + ".time", totalNS.uint64Value, disk.instance)
                    var mean: Double?
                    if let operations, operations > 0, let ns, ns > 0 { mean = ns / operations / 1_000_000 }
                    add(prefix + ".time", "磁盘", title + "平均耗时", "ms", mean)
                }
            }
        }
        for volume in DeviceRegistry.volumes() {
            let key = "volume." + volume.bsd
            let used = Double(volume.total - volume.available)
            add(key + ".used", "存储卷", volume.label + " 已占用", "GiB", used / 1_073_741_824)
            add(key + ".available", "存储卷", volume.label + " 可用", "GiB", Double(volume.available) / 1_073_741_824)
            add(key + ".percent", "存储卷", volume.label + " 占用率", "%", used * 100 / Double(volume.total))
        }
        output += Self.battery()
        counters = next
        lastUptime = now
        lastWall = wall
        return output
    }

    private static func cpuTicks() -> [UInt32] {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var cores: natural_t = 0
        var raw: processor_info_array_t?
        var count: mach_msg_type_number_t = 0
        guard host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &cores, &raw, &count) == KERN_SUCCESS,
              let raw else { return [] }
        let bytes = vm_size_t(count) * vm_size_t(MemoryLayout<integer_t>.stride)
        defer { vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: raw)), bytes) }
        guard Int(count) == Int(cores) * Int(CPU_STATE_MAX) else { return [] }
        return UnsafeBufferPointer(start: raw, count: Int(count)).map { UInt32(bitPattern: $0) }
    }

    private static func memory() -> vm_statistics64_data_t? {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var vm = vm_statistics64_data_t()
        let expected = MemoryLayout.size(ofValue: vm) / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(expected)
        let status = withUnsafeMutablePointer(to: &vm) { storage in
            storage.withMemoryRebound(to: integer_t.self, capacity: expected) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        return status == KERN_SUCCESS && count >= expected ? vm : nil
    }

    private struct Link {
        let name: String
        let index, rx, tx: UInt64
    }

    private static func network() -> [Link] {
        // IFINFO2 gives 64-bit counters. Avoid double counting loopback, VPN
        // tunnels and bridges. Ignore link-layer address bytes altogether.
        var mib = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var length = 0
        guard sysctl(&mib, 6, nil, &length, nil, 0) == 0, (1...16_777_216).contains(length) else { return [] }
        var buffer = [UInt8](repeating: 0, count: length)
        guard sysctl(&mib, 6, &buffer, &length, nil, 0) == 0, length <= buffer.count else { return [] }
        return buffer.withUnsafeBytes { bytes in
            var result: [Link] = []
            let header = MemoryLayout<if_msghdr2>.size
            var offset = 0
            while offset + 4 <= length {
                let size = Int(bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                guard size >= 4, offset + size <= length else { return [] }
                defer { offset += size }
                guard bytes[offset + 3] == RTM_IFINFO2, size >= header else { continue }
                let msg = bytes.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                // Unused Thunderbolt bridges may publish several en* ports
                // which are "up" before any device has ever exchanged data.
                guard msg.ifm_flags & IFF_UP != 0, msg.ifm_flags & IFF_RUNNING != 0,
                      msg.ifm_data.ifi_ipackets > 0 || msg.ifm_data.ifi_opackets > 0 else { continue }
                var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                guard if_indextoname(UInt32(msg.ifm_index), &name) != nil else { continue }
                let bsd = String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                guard bsd.hasPrefix("en"), UInt32(bsd.dropFirst(2)) != nil else { continue }
                result.append(Link(name: bsd, index: UInt64(msg.ifm_index), rx: msg.ifm_data.ifi_ibytes, tx: msg.ifm_data.ifi_obytes))
            }
            return result.sorted { $0.name < $1.name }
        }
    }

    private static func battery() -> [ExtraReading] {
        let snapshot = DeviceRegistry.values("AppleSmartBattery", keys: [
            "BatteryInstalled", "CycleCount", "Voltage", "Amperage", "InstantAmperage", "PowerTelemetryData",
            "AdapterDetails", "ExternalConnected", "BatteryData", "DesignCapacity", "NominalChargeCapacity",
            "AppleRawCurrentCapacity"
        ])
        guard !snapshot.isEmpty, snapshot["BatteryInstalled"] as? Bool != false else { return [] }
        var result: [ExtraReading] = []
        func add(_ key: String, _ label: String, _ unit: String, _ n: Double) {
            guard n.isFinite else { return }
            result.append(ExtraReading(id: "battery." + key, group: "电池", name: label, unit: unit, value: n))
        }
        if let cycles = (snapshot["CycleCount"] as? NSNumber)?.doubleValue, (0...100_000).contains(cycles) {
            add("cycles", "循环次数", "次", cycles)
        }
        if let nominal = DeviceRegistry.capacity(snapshot, key: "NominalChargeCapacity") {
            add("nominal", "标称满充容量", "mAh", Double(nominal))
            if let design = DeviceRegistry.capacity(snapshot, key: "DesignCapacity") {
                let ratio = Double(nominal) * 100 / Double(design)
                if (0...150).contains(ratio) { add("health", "健康度估算 · 标称 / 设计", "%", ratio) }
            }
        }
        if let current = DeviceRegistry.capacity(snapshot, key: "AppleRawCurrentCapacity") {
            add("capacity", "剩余容量", "mAh", Double(current))
        }
        if let mV = (snapshot["Voltage"] as? NSNumber)?.doubleValue, (1...50_000).contains(mV) {
            add("voltage", "电池电压", "V", mV / 1000)
            // Negative discharge current may be encoded as an unsigned integer.
            if let raw = (snapshot["InstantAmperage"] ?? snapshot["Amperage"]) as? NSNumber {
                let milliamps = Double(raw.int32Value)
                if abs(milliamps) <= 30_000 {
                    add("current", "电池电流", "A", milliamps / 1000)
                    add("power", "电池功率 · 充正放负", "W", mV * milliamps / 1_000_000)
                }
            }
        }
        if snapshot["ExternalConnected"] as? Bool == true {
            if let details = snapshot["AdapterDetails"] as? [String: Any],
               let watts = (details["Watts"] as? NSNumber)?.doubleValue, (1...500).contains(watts) {
                add("adapter", "适配器报告功率", "W", watts)
            }
            if let telemetry = snapshot["PowerTelemetryData"] as? [String: Any],
               let mw = (telemetry["SystemPowerIn"] as? NSNumber)?.doubleValue, (0...500_000).contains(mw) {
                add("input", "外部输入功率", "W", mw / 1000)
            }
        }
        return result
    }
}
