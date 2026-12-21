import Foundation
import Combine

struct LabRecord: Codable, Identifiable, Sendable {
    let id: UUID
    let start: Date
    let device: String
    let label: String
    let duration: Int?
    let duty: Int?
    var elapsed: Double = 0
    var results: [BenchResult] = []
    var peaks: [String: Double] = [:]
    var sums: [String: Double] = [:]
    var counts: [String: Int] = [:]
    var status = "进行中"
    var complete = false
    var isStress: Bool { duration != nil }
    var total: Int? { complete ? BenchEngine.totalScore(results) : nil }
    var displayedScore: Int? { total ?? (complete && results.count == 1 ? results[0].score : nil) }
    var report: String {
        var text = ["心狐管理  ·  心狐基准 v1",device,start.formatted(),label,status,
                    String(format: "实际用时 %.1f 秒",elapsed)]
        if let duty, let duration { text.append("计划 \(duration) 秒，目标占空比 \(duty)%") }
        if let total { text.append("综合分 \(total)") }
        for r in results {
            let extra = r.secondary.map { "，写入 " + quantity($0,r.kind.unit) } ?? ""
            text.append("\(r.kind.title)  \(r.score) 分  " + (r.kind == .disk ? "读取 " : "") + quantity(r.value,r.kind.unit) + extra)
        }
        for (id,title,unit) in Self.channels {
            guard let peak = peaks[id], let sum = sums[id], let count = counts[id], count > 0 else { continue }
            text.append("\(title)  峰值 " + quantity(peak,unit) + "  均值 " + quantity(sum / Double(count),unit))
        }
        text.append("分数供同版本对比。短时负载与数据校验不能覆盖全部硬件故障。")
        return text.joined(separator:"\n")
    }
    static let channels = [("cpu","CPU 占用","%"),("gpu","GPU 占用","%"),
                          ("cpuMax","CPU 最高温区","°C"),("gpuMax","GPU 最高温区","°C")] +
        (OPDSample.detected ? [("hot","芯片热点","°C"),("batT","电池温度","°C"),
                              ("perf","Perf","MHz"),("prime","Prime","MHz"),("adreno","Adreno","MHz"),
                              ("batW","电池放电","W"),("chargeW","充电估算","W")] : [
                          ("cpuW","CPU 功耗","W"),("gpuW","GPU 功耗","W"),("totalW","整机功耗","W"),
                          ("fan1","风扇 1","rpm"),("fan2","风扇 2","rpm")])
}

@MainActor
final class TestLab: ObservableObject {
    @Published private(set) var recent: [LabRecord] = []
    @Published private(set) var run: LabRecord?
    @Published private(set) var step: BenchKind?
    @Published private(set) var stopping = false
    @Published private(set) var notice: String?
    @Published var chosen: Set<BenchKind> = [.multi,.gpu]
    @Published var duration = 60
    @Published var duty = 80
    @Published var ceiling = 95
    private var job: Task<Void, Never>?
    private var stopReason: String?
    private var uptime: TimeInterval = 0
    private var cutoff: Int?
    private let store: UserDefaults
    private let key = "xinhu.lab.history.v1"
    var busy: Bool { run != nil }
    var activeSeconds: TimeInterval { max(0,ProcessInfo.processInfo.systemUptime - uptime) }
    init(store: UserDefaults = .standard) {
        self.store = store
        if let d = store.data(forKey: key), let list = try? JSONDecoder().decode([LabRecord].self,from:d) {
            recent = Array(list.prefix(40))
        }
    }
    func clear() {
        guard !busy else { return }
        recent.removeAll()
        store.removeObject(forKey:key)
        notice = nil
    }
    func sample(_ point: ReadingPoint) {
        guard var record = run, point.time >= record.start else { return }
        for (id,_,_) in LabRecord.channels {
            guard let value = point.values[id], value.isFinite else { continue }
            record.peaks[id] = max(record.peaks[id] ?? value,value)
            record.sums[id,default:0] += value
            record.counts[id,default:0] += 1
        }
        run = record
        if OPDSample.detected && ((point.values["pressure"] ?? 3) >= 2 || (point.values["hot"] ?? 160) >= 90) {
            stop("平板热压力过高或遥测不可用"); return
        }
        if let cutoff {
            let hottest = [point.values["cpuMax"],point.values["gpuMax"]].compactMap { $0 }.max()
            if let hottest, hottest >= Double(cutoff) { stop("已触发 \(cutoff) °C 温度上限") }
        }
    }
    func stop(_ reason: String = "用户停止") {
        guard busy, !stopping else { return }
        stopReason = reason
        stopping = true
        job?.cancel()
    }
    func shutdown() async {
        stop("应用退出")
        await job?.value
    }
    func score(_ kinds: [BenchKind], device: String) {
        guard !kinds.isEmpty, !busy else { return }
        let name = kinds.count == 1 ? kinds[0].title : "综合跑分"
        start(name,device,nil,nil,nil) {
            for test in kinds {
                try Task.checkCancellation()
                self.step = test
                let result = try await BenchEngine.run(test)
                try Task.checkCancellation()
                self.run?.results.append(result)
            }
        }
    }
    func stress(device: String, point: ReadingPoint?) {
        let selection = chosen, seconds = duration, load = duty
        guard !selection.isEmpty, !busy else { return }
        if let point, let current = [point.values["cpuMax"],point.values["gpuMax"]].compactMap({$0}).max(),
           current >= Double(ceiling) {
            notice = "当前最高温区已达设定上限，未启动。"
            return
        }
        var names: [String] = []
        if selection.contains(BenchKind.multi) { names.append("CPU") }
        if selection.contains(BenchKind.gpu) { names.append("GPU") }
        if selection.contains(BenchKind.memory) { names.append("内存") }
        let name = names.joined(separator: " + ")
        start(name + " 烤机",device,seconds,load,ceiling) {
            try await BenchEngine.stress(selection,seconds:seconds,load:load)
        }
    }
    private func start(_ name:String, _ device:String, _ seconds:Int?, _ duty:Int?, _ limit:Int?,
                       task: @escaping @MainActor () async throws -> Void) {
        guard !busy, job == nil else { return }
        let thermal = ProcessInfo.processInfo.thermalState
        guard thermal != .serious && thermal != .critical else {
            notice = "系统热压力过高，暂不启动测试。"
            return
        }
        if OPDSample.detected {
            guard let p = OPDSample.read(), p.pressure < 2, let t = p.hot, t < 85 else {
                notice = "平板温度过高或遥测不可用，暂不启动测试。"; return
            }
        }
        cutoff = limit
        stopReason = nil
        stopping = false
        notice = nil
        uptime = ProcessInfo.processInfo.systemUptime
        run = LabRecord(id:UUID(),start:Date(),device:device,label:name,duration:seconds,duty:duty)
        job = Task {
            let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated,.idleSystemSleepDisabled],
                                                                 reason:"心狐管理 · " + name)
            defer { ProcessInfo.processInfo.endActivity(activity) }
            let summary: String
            var passed = false
            do {
                try Task.checkCancellation()
                try await task()
                try Task.checkCancellation()
                passed = true
                summary = seconds == nil ? "已完成" : "已完成 · 未检测到计算错误"
            } catch is CancellationError { summary = stopReason ?? "测试已停止" }
              catch { summary = error.localizedDescription }
            if var record = run {
                record.elapsed = activeSeconds
                record.status = summary
                record.complete = passed
                recent.insert(record,at:0)
                recent = Array(recent.prefix(40))
                if let data = try? JSONEncoder().encode(recent) { store.set(data,forKey:key) }
            }
            notice = name + "  ·  " + summary
            step = nil
            stopping = false
            cutoff = nil
            run = nil
            job = nil
        }
    }
}
