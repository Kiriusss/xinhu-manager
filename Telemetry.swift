import AppKit
import Foundation
import UniformTypeIdentifiers

func quantity(_ value: Double?, _ unit: String, digits: Int? = nil) -> String {
    guard let n = value, n.isFinite else { return "—" }
    if unit == "B/s" { return speedText(n) }
    let places = digits ?? (["rpm","次","mAh","mA","MHz"].contains(unit) ? 0 : unit == "ms" ? 3 : unit == "V" ? 2 : 1)
    return String(format: "%.*f", places, n) + (unit == "%" || unit.isEmpty ? "" : " ") + unit
}

func heatStatus(_ state: ProcessInfo.ThermalState) -> String {
    switch state {
    case .nominal: "正常"
    case .fair: "升高"
    case .serious: "严重"
    case .critical: "临界"
    @unknown default: "未知"
    }
}

struct MetricRow: Identifiable, Sendable {
    let id, group, name, unit: String
    var current: Double?
    var minimum: Double?
    var maximum: Double?
    var mean: Double?
    var count = 0
    var currentKey: Double { current ?? -.infinity }
    var minKey: Double { minimum ?? -.infinity }
    var maxKey: Double { maximum ?? -.infinity }
    var meanKey: Double { mean ?? -.infinity }

    mutating func accept(_ value: Double?) {
        guard let value, value.isFinite else { current = nil; return }
        current = value
        minimum = min(minimum ?? value, value)
        maximum = max(maximum ?? value, value)
        count += 1
        let old = mean ?? 0
        mean = old + (value - old) / Double(count)
    }
}
struct ReadingPoint: Sendable {
    let time: Date
    let values: [String: Double]
}

@MainActor
final class Telemetry: ObservableObject {
    @Published private(set) var rows: [MetricRow] = []
    @Published private(set) var profile: [HardwareFact] = []
    private(set) var history: [ReadingPoint] = []
    private(set) var first: Date?
    private(set) var hardware = Readings()
    private(set) var thermal = ProcessInfo.processInfo.thermalState
    private var entries: [String: MetricRow] = [:]
    private var order: [String] = []
    private var profileJob: Task<Void, Never>?
    var latest: ReadingPoint? { history.last }
    subscript(key: String) -> Double? { entries[key]?.current }
    func display(_ key: String) -> String {
        guard let r = entries[key] else { return "—" }
        return quantity(r.current, r.unit)
    }
    func refreshProfile() {
        profileJob?.cancel()
        profileJob = Task { [weak self] in
            let values = await HardwareProfile.load()
            if !Task.isCancelled { self?.profile = values }
        }
    }
    func stop() { profileJob?.cancel(); profileJob = nil }
    func reset() {
        first = nil
        entries.removeAll()
        order.removeAll()
        history.removeAll()
        rows = []
    }
    func ingest(_ data: Readings, _ extra: [ExtraReading]) {
        guard data.timestamp != history.last?.time else { return }
        if let previous = history.last?.time, data.timestamp < previous { reset() }
        if first == nil { first = data.timestamp }
        hardware = data
        thermal = data.sensors.pad?.thermal ?? ProcessInfo.processInfo.thermalState
        let u = data.usage, s = data.sensors
        var values = [String: Double]()
        var seen = Set<String>()
        func add(_ id: String, _ group: String, _ title: String, _ unit: String, _ v: Double?) {
            guard seen.insert(id).inserted else { return }
            if entries[id] == nil {
                order.append(id)
                entries[id] = MetricRow(id: id, group: group, name: title, unit: unit)
            }
            entries[id]?.accept(v)
            if let v, v.isFinite { values[id] = v }
        }
        add("cpu","负载","CPU 总占用","%",u.cpuPercent)
        add("gpu","负载","GPU 总占用","%",u.gpuPercent)
        add("cpuT","温度","CPU 温区均值","°C",s.cpuCelsius)
        add("gpuT","温度","GPU 温区均值","°C",s.gpuCelsius)
        add("cpuMax","温度","CPU 最高温区","°C",s.cpuMaxCelsius)
        add("gpuMax","温度","GPU 最高温区","°C",s.gpuMaxCelsius)
        add("batT","温度","电池","°C",s.batteryCelsius)
        if OPDSample.detected {
            let p = s.pad
            add("perf","频率","Perf 核心簇","MHz",p?.perf)
            add("prime","频率","Prime 核心簇","MHz",p?.prime)
            add("adreno","频率","Adreno 829","MHz",p?.gpuMHz)
            add("pressure","温度","热压力等级","",p.map { Double($0.pressure) })
            add("hot","温度","全芯片热点","°C",p?.hot)
            add("refresh","显示","面板刷新率","Hz",p?.refresh)
            add("batW","电池","电池放电功率","W",p?.watts)
            add("chargeW","电池","电池充电功率（估算）","W",p?.chargeEstimate)
            add("batV","电池","电压","V",p?.volts)
            add("batA","电池","电流（正充负放）","A",p?.amps)
        } else {
        add("fan1","散热","风扇 1","rpm",s.fan0RPM)
        add("fan2","散热","风扇 2","rpm",s.fan1RPM)
        add("totalW","功耗","整机 PSTR","W",s.systemWatts)
        add("cpuW","功耗","CPU","W",s.cpuWatts)
        add("gpuW","功耗","GPU 综合","W",s.gpuWatts)
        add("gpuReport","功耗","GPU Energy","W",s.gpuReportWatts)
        add("gpuClpc","功耗","AppleCLPC","W",s.gpuCLPCWatts)
        add("psvr","功耗","PSVR","W",s.psvrWatts)
        }
        add("memory","内存","已使用","GiB",u.usedGiB)
        if let total = u.totalGiB, total > 0 {
            add("memoryPct","内存","占用率","%",u.usedGiB.map { $0 / total * 100 })
        }
        add("wired","内存","有线内存","GiB",u.wiredGiB)
        add("compressed","内存","已压缩","GiB",u.compressedGiB)
        add("swap","内存","交换使用量","GiB",u.swapUsedGiB)
        add("read","存储","磁盘读取","B/s",u.diskReadBps)
        add("write","存储","磁盘写入","B/s",u.diskWriteBps)
        add("storage","存储","磁盘可用","GiB",u.diskAvailableGiB)
        add("rx","网络","物理网卡下载","B/s",u.networkRxBps)
        add("tx","网络","物理网卡上传","B/s",u.networkTxBps)
        add("bat","电池","剩余电量","%",u.batteryPercent)
        for v in extra { add("ext." + v.id, v.group, v.name, v.unit, v.value) }
        for id in order where !seen.contains(id) { entries[id]?.accept(nil) }
        let time = data.timestamp
        history.append(ReadingPoint(time: time, values: values))
        while let front = history.first, time.timeIntervalSince(front.time) > 900 || history.count > 1000 {
            history.removeFirst()
        }
        rows = order.compactMap { entries[$0] }
    }
}

enum ReportFile {
    static func csv(_ lines: [[String]]) -> String {
        func term(_ field: String) -> String {
            var s = field
            if let ch = s.first, "=+-@".contains(ch), Double(s) == nil { s = "'" + s }
            return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return "\u{feff}" + lines.map { $0.map(term).joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"
    }
    static func samples(_ points: [ReadingPoint], _ rows: [MetricRow]) -> String {
        var lines = [["采样时刻 (UTC)"] + rows.map { "\($0.group) · \($0.name) (\($0.unit))" }]
        for point in points {
            lines.append([point.time.ISO8601Format()] + rows.map { row in
                point.values[row.id].map { String($0) } ?? ""
            })
        }
        return csv(lines)
    }
    @MainActor static func save(_ title: String, csv: Bool = false, make: @escaping @Sendable () -> String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "心狐管理-" + title + (csv ? ".csv" : ".txt")
        panel.allowedContentTypes = [csv ? .commaSeparatedText : .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                try await Task.detached(priority: .utility) {
                    try make().write(to: url, atomically: true, encoding: .utf8)
                }.value
            } catch { NSAlert(error: error).runModal() }
        }
    }
}
