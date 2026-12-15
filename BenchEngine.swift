import Foundation

enum BenchKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case single, multi, gpu, memory, disk

    var id: String { rawValue }
    var title: String {
        switch self {
        case .single: "CPU 单核"
        case .multi: "CPU 多核"
        case .gpu: "Metal GPU"
        case .memory: "内存复制"
        case .disk: "磁盘读写"
        }
    }
    var unit: String {
        switch self {
        case .single, .multi, .gpu: "GFLOP/s"
        case .memory: "GB/s"
        case .disk: "MB/s"
        }
    }

    // Xinhu v1 anchors are fixed numerical references, unrelated to any
    // reference computer or other benchmarking suite. Decimal throughput.
    var baseline: Double {
        switch self {
        case .single: 50
        case .multi: 500
        case .gpu: 5_000
        case .memory: 50
        case .disk: 3_000
        }
    }
    fileprivate var flag: Int32 {
        switch self {
        case .single: Int32(HXBenchSingle)
        case .multi: Int32(HXBenchMulti)
        case .gpu: Int32(HXBenchGPU)
        case .memory: Int32(HXBenchMemory)
        case .disk: Int32(HXBenchDisk)
        }
    }
}

struct BenchResult: Codable, Sendable, Identifiable {
    let kind: BenchKind
    let value: Double
    /// For disks, value is sequential read speed and secondary is sequential write speed.
    let secondary: Double?
    let seconds: Double
    var id: BenchKind { kind }

    fileprivate var ratio: Double {
        guard value.isFinite, value > 0 else { return 0 }
        if kind == .disk {
            guard let secondary, secondary.isFinite, secondary > 0 else { return 0 }
            return sqrt(value * secondary) / kind.baseline
        }
        return value / kind.baseline
    }

    var score: Int { Int(exactly: (ratio * 1_000).rounded()) ?? 0 }
}

enum BenchEngine {
    /// Use the unrounded ratios, giving each of the five tests equal weight.
    static func totalScore(_ results: [BenchResult]) -> Int? {
        guard results.count == BenchKind.allCases.count, Set(results.map(\.kind)).count == results.count,
              results.allSatisfy({ $0.ratio.isFinite && $0.ratio > 0 }) else { return nil }
        let mean = results.reduce(0.0) { $0 + log($1.ratio) } / Double(results.count)
        return Int(exactly: (1_000 * exp(mean)).rounded())
    }

    static func run(_ kind: BenchKind) async throws -> BenchResult {
        let result = try await perform(mask: kind.flag, seconds: 0, duty: 100)
        return BenchResult(kind: kind, value: result.value, secondary: kind == .disk ? result.secondary : nil,
                           seconds: result.seconds)
    }

    /// CPU, GPU and memory workers start together after setup. Load is the
    /// target percentage of a 100 ms work cycle, not a utilization reading.
    static func stress(_ kinds: Set<BenchKind>, seconds: Int, load: Int) async throws {
        guard !kinds.isEmpty, kinds.isSubset(of: [.multi, .gpu, .memory]),
              (1...3_600).contains(seconds), (10...100).contains(load) else {
            throw BenchFailure(code: HXBenchInvalid)
        }
        let flags = kinds.reduce(Int32(0)) { $0 | $1.flag }
        _ = try await perform(mask: flags, seconds: Int32(seconds), duty: Int32(load))
    }

    private static func perform(mask: Int32, seconds: Int32, duty: Int32) async throws -> HXBenchReply {
        try Task.checkCancellation()
        guard let operation = BenchOperation() else { throw BenchFailure(code: HXBenchResource) }
        let result: HXBenchReply = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let reply = HXBenchRun(operation.token, mask, seconds, duty)
                    continuation.resume(returning: reply)
                }
            }
        } onCancel: {
            HXBenchCancel(operation.token)
        }
        try Task.checkCancellation()
        switch Int(result.code) {
        case HXBenchOK: return result
        case HXBenchCancelled: throw CancellationError()
        default: throw BenchFailure(code: Int(result.code))
        }
    }
}

// The token is lifetime-bound to the queued operation and the cancellation
// handler. All access to native cancellation state is atomic.
private final class BenchOperation: @unchecked Sendable {
    let token: UnsafeMutableRawPointer
    init?() {
        guard let token = HXBenchCreate() else { return nil }
        self.token = token
    }
    deinit { HXBenchDestroy(token) }
}

private struct BenchFailure: LocalizedError {
    let code: Int
    var errorDescription: String? {
        switch code {
        case HXBenchBusy: "已有测试在运行，请等它结束后再试。"
        case HXBenchInvalid: "请选择有效的测试项目、时长和负载。"
        case HXBenchThermal: "系统热压力已达严重级别，测试已停止。"
        case HXBenchPressure: "当前内存压力过高，测试已停止。"
        case HXBenchNoGPU: "没有可用的 Metal 设备。"
        case HXBenchMetalError: "Metal 计算任务未能完成，请检查系统和 GPU 状态。"
        case HXBenchVerification: "计算或数据校验未通过，测试已停止，结果无效。"
        case HXBenchDiskSpace: "临时目录所在卷空间不足，请至少留出 2 GiB。"
        case HXBenchDiskError: "临时文件读写或同步失败，无法测量磁盘速度。"
        default: "当前系统资源不足，未能完成测试。"
        }
    }
}
