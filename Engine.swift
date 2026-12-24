import Foundation
import Darwin

// Only small metadata records enter the polling path. An unreadable, invalid
// or oversized selection is different from a missing legacy selection.
private func readMetadata(_ url: URL, limit: Int) throws -> Data {
    let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_size >= 0, info.st_size <= limit else { throw POSIXError(.EINVAL) }
    var bytes = [UInt8](repeating: 0, count: Int(info.st_size) + 1)
    let count = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
    guard count == info.st_size else { throw POSIXError(.EIO) }
    return Data(bytes.prefix(count))
}

enum ModelProfile: String, Sendable {
    case qat, oq4e, muse

    // oQ4e may still be present in older launch records. Its weights are no
    // longer installed, so it isn't a target for the model switcher.
    static let targets: [Self] = [.qat, .muse]
    var title: String { self == .muse ? "Muse Glimmer 1.5 30B" : "Qwen4 35B-A3B" }
    var modelID: String { self == .muse ? "muse-glimmer-1.5-30b" : "qwen4-35b-a3b" }
    var splashVersion: String { self == .muse ? "1.9.1" : "1.8.1" }
    var levels: [String] { self == .muse ? ["low", "medium", "high", "xhigh"] : ["off", "low", "high", "xhigh"] }
    var names: [String] { self == .muse ? ["低", "中", "高", "极高"] : ["关闭", "低", "高", "极高"] }

    var note: String {
        switch self {
        case .qat: "Uncensored  ·  QAT 5.2-bit  ·  DFlash2"
        case .oq4e: "Uncensored  ·  oQ4e  ·  DFlash2"
        case .muse: "破甲版  ·  Q4_K_M  ·  DFlash2"
        }
    }

    // These are the control script's --model values, not --served-model-name.
    init?(loadedModel: String) {
        switch loadedModel {
        case "local/Qwen4-35B-A3B-QAT-5.2bit-Uncensored-MLX",
             "Qwen4-35B-A3B-QAT-5.2bit-Uncensored-MLX": self = .qat
        case "exa-quants/Qwen4-35B-A3B-Uncensored-oQ4e-mtp",
             "Qwen4-35B-A3B-Uncensored-oQ4e-mtp": self = .oq4e
        default:
            let name = "atomicchat/muse-glimmer-1.5-30b-uncensored-gguf"
            guard [name, name + ":q4_k_m"].contains(loadedModel.lowercased()) else { return nil }
            self = .muse
        }
    }

    static func selection(in home: URL) -> Self? {
        let url = home.appendingPathComponent(".local/share/qwen4-splash/config/active-profile")
        do {
            let data = try readMetadata(url, limit: 128)
            guard let key = String(data: data, encoding: .utf8) else { return nil }
            return Self(rawValue: key.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch let error as POSIXError where error.code == .ENOENT {
            return .qat
        } catch { return nil }
    }
}

struct Options: Equatable, Sendable {
    static let contexts = ["128K", "256K", "384K", "512K"]
    let profile: ModelProfile
    var context: String
    var effort: String
    var arguments: [String] { [context, effort, profile.rawValue] }

    // Preserve the original Qwen defaults and keep Muse's settings separate.
    static func saved(for profile: ModelProfile, in prefs: UserDefaults = .standard) -> Self {
        let prefix = profile == .muse ? "splash.muse." : "splash."
        let old = profile == .muse || prefs !== UserDefaults.standard ? nil : UserDefaults(suiteName: "local.kirius.qwen-server")
        func read(_ key: String, _ choices: [String]) -> String {
            let value = prefs.string(forKey: prefix + key) ?? old?.string(forKey: prefix + key) ?? ""
            return choices.contains(value) ? value : choices[0]
        }
        return Self(profile: profile, context: read("context", contexts), effort: read("effort", profile.levels))
    }

    func persist(in prefs: UserDefaults = .standard) {
        let prefix = profile == .muse ? "splash.muse." : "splash."
        prefs.set(context, forKey: prefix + "context")
        prefs.set(effort, forKey: prefix + "effort")
    }
}

/// A read-only snapshot of the local Splash instance. Throughput, draft acceptance
/// and TTFT come from engine-level metrics; context usage is per active request.
struct EngineSnapshot: Sendable {
    var running = false
    var state = "已停止"
    var context: String?
    var effort: String?
    var tps: Double?
    var acceptancePercent: Double?
    var ttftMS: Double?
    var engineGiB: Double?
    var pressure: String?
    var active = 0
    var released = false
    var promptTokens: Int?
    var outputTokens: Int?
    var contextUsed: Int?
    var busy = false
    var conflict = false

    var profile: ModelProfile?
    var modelNote: String { profile?.note ?? "模型版本待确认" }
    var modelID: String?
    var identity: ModelProfile? {
        profile ?? ModelProfile.targets.first(where: { $0.modelID == modelID })
    }
    var promptProcessed: Int?
    var totalPromptTokens: Int?
    var totalOutputTokens: Int?
    var prefillTPS, ttftP95, cacheHit, itlMS, gpuShare: Double?
    var accepted, drafted, restores: Int?
    var waiting = 0

    enum Reply: Sendable {
        case received(Data), http(Int), refused, unavailable
    }

    // Follow neither redirects nor proxy settings when identifying the local
    // service. No auth is necessary on this loopback-only Splash instance.
    private final class LoopbackDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 1.5
        config.timeoutIntervalForResource = 1.8
        config.waitsForConnectivity = false
        return URLSession(configuration: config, delegate: LoopbackDelegate(), delegateQueue: nil)
    }()

    private static func get(_ path: String) async -> Reply {
        guard !Task.isCancelled, let url = URL(string: "http://127.0.0.1:8000" + path) else {
            return .unavailable
        }
        do {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse else { return .unavailable }
            return http.statusCode == 200 ? .received(data) : .http(http.statusCode)
        } catch let error as URLError where error.code == .cannotConnectToHost {
            return .refused
        } catch {
            return .unavailable
        }
    }

    /// Concurrent probes keep the entire poll within one timeout. An idle
    /// service still answers both routes, without restoring the model.
    static func releaseWeights() async throws {
        let snapshot = await fetch()
        guard snapshot.running && !snapshot.busy && snapshot.active == 0 && snapshot.waiting == 0 else {
            throw URLError(.resourceUnavailable)
        }
        var request = URLRequest(url: URL(string:"http://127.0.0.1:8000/v1/memory/release")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("{}".utf8)
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForResource = 15
        let client = URLSession(configuration: config, delegate: LoopbackDelegate(), delegateQueue: nil)
        defer { client.finishTasksAndInvalidate() }
        let (raw, response) = try await client.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, json(raw)?["released"] as? Bool == true
        else { throw URLError(.resourceUnavailable) }
    }

    static func fetch() async -> Self {
        async let models = get("/v1/models")
        async let status = get("/status")
        let replies = await (models, status)
        guard !Task.isCancelled else { return Self(state: "检查中", busy: true) }
        return parse(models: replies.0, status: replies.1, home: FileManager.default.homeDirectoryForCurrentUser)
    }

    private struct LaunchRecord: Decodable {
        struct Warmup: Decodable { let steps_done, steps: Int }
        let pid: Int32
        let phase: String
        let warmup: Warmup?

        static func current(in runtime: URL) -> Self? {
            let path = runtime.appendingPathComponent("serve-8000.json")
            guard let bytes = try? readMetadata(path, limit: 8192),
                  let record = try? JSONDecoder().decode(Self.self, from: bytes),
                  record.pid > 1, kill(record.pid, 0) == 0 else { return nil }
            return record
        }

        // The launcher writes both records and keeps the same PID across exec.
        // The lock file survives shutdown, so never use its name alone.
        func launchProfile(in runtime: URL, reportedPID: Int32?) -> ModelProfile? {
            struct Owner: Decodable {
                let pid: Int32
                let host, model: String
                let port: Int
            }
            guard reportedPID == nil || reportedPID == pid,
                  phase == "ready" || progress != nil,
                  let bytes = try? readMetadata(runtime.appendingPathComponent("serve-8000.lock"), limit: 2048),
                  let owner = try? JSONDecoder().decode(Owner.self, from: bytes),
                  owner.pid == pid, owner.port == 8000, owner.host == "127.0.0.1" else { return nil }
            return ModelProfile(loadedModel: owner.model)
        }

        var progress: String? {
            switch phase {
            case "starting": return "正在启动"
            case "loading": return "加载模型"
            case "warming":
                guard let warmup, warmup.steps > 0 else { return "正在预热" }
                return "预热 \(warmup.steps_done)/\(warmup.steps)"
            case "recovering": return "恢复引擎"
            default: return nil
            }
        }
    }

    private typealias Object = [String: Any]

    private static func json(_ data: Data) -> Object? {
        (try? JSONSerialization.jsonObject(with: data)) as? Object
    }

    static func parse(models: Reply, status: Reply, home: URL) -> Self {
        let runtime = home.appendingPathComponent("Library/Application Support/Splash/runtime")
        let record = LaunchRecord.current(in: runtime)
        let body: Object?
        if case .received(let data) = status { body = json(data) } else { body = nil }
        var snapshot = state(models: models, status: status, body: body, record: record)
        guard !snapshot.conflict else { return snapshot }

        if !snapshot.running && !snapshot.busy {
            snapshot.profile = ModelProfile.selection(in: home)
        } else {
            // Splash reports the loaded identity in /status even when both
            // profiles advertise the same public alias in /v1/models.
            let instance = body?["instance"] as? Object
            if let loaded = instance?["model"] {
                snapshot.profile = (loaded as? String).flatMap(ModelProfile.init(loadedModel:))
            } else {
                snapshot.profile = record?.launchProfile(in: runtime, reportedPID: instance?["pid"] as? Int32)
            }
            // The two requests can straddle a model switch. Don't copy an
            // inconsistent ID or send commands until the next coherent poll.
            if let profile = snapshot.profile, let id = snapshot.modelID, profile.modelID != id {
                return Self(state: "正在刷新", busy: true)
            }
        }
        return snapshot
    }

    private static func state(models: Reply, status: Reply, body: Object?, record: LaunchRecord?) -> Self {
        let other = Self(state: "端口被占用", conflict: true)
        let progress = record?.progress
        guard case .received(let data) = models else {
            if case .http(let code) = models, code != 503 || record == nil { return other }
            if let progress { return Self(running: record?.phase == "recovering", state: progress, busy: true) }
            if case .refused = models, case .refused = status { return Self() }
            // A slow API is not evidence that a second server may be started.
            return Self(running: record?.phase == "ready", state: "正在重试", busy: true)
        }
        // /v1/models also lists the checkpoint name alongside its served ID.
        guard let list = json(data)?["data"] as? [Object] else { return other }
        let known = list.filter { item in
            item["owned_by"] as? String == "splash" &&
                ModelProfile.targets.contains { $0.modelID == item["id"] as? String }
        }
        guard known.count == 1, let model = known.first, let id = model["id"] as? String else { return other }

        var snapshot = Self(running: true, state: "运行中")
        snapshot.modelID = id
        if body == nil { snapshot.state = "统计暂不可用" }
        let body = body ?? [:]

        let limits = body["capabilities"] as? Object
        if let length = model["max_model_len"] as? Int ?? model["context_length"] as? Int
            ?? limits?["max_context_tokens"] as? Int ?? body["maximum_context_tokens"] as? Int,
           length > 0 {
            snapshot.context = length % 1024 == 0 ? "\(length / 1024)K" : String(length)
        }
        let reasoning = model["reasoning"] as? Object
        let defaultEffort = reasoning?["thinks"] as? Bool == false ? "off" : reasoning?["default"] as? String
        switch body["reasoning_effort"] as? String ?? defaultEffort {
        case "low", "minimal": snapshot.effort = "low"
        case "medium": snapshot.effort = id == ModelProfile.muse.modelID ? "medium" : "high"
        case "high": snapshot.effort = "high"
        case "xhigh", "max": snapshot.effort = "xhigh"
        case "off", "none": snapshot.effort = "off"
        default: snapshot.effort = nil
        }

        let transport = body["transport"] as? Object
        let weights = body["weights"] as? Object
        let restoring = weights?["restoring"] as? Bool == true
        snapshot.released = weights?["released"] as? Bool == true && !restoring
        snapshot.pressure = body["memory_pressure"] as? String
        if let bytes = (body["memory_actual"] as? Object)?["current_bytes"] as? Double, bytes >= 0 {
            snapshot.engineGiB = bytes / 1_073_741_824
        }
        if let progress {
            snapshot.busy = true
            snapshot.state = progress
        } else if transport?["recovering"] as? Bool == true {
            snapshot.busy = true
            snapshot.state = "恢复引擎"
        } else if restoring {
            snapshot.busy = true
            snapshot.state = "恢复模型"
        } else if body["ready"] as? Bool == false {
            snapshot.busy = true
            snapshot.state = "暂未就绪"
        } else if snapshot.released {
            snapshot.state = "待命 · 已释放"
        }
        // Splash may return a cached snapshot while the engine is blocked.
        // Never label its old foreground request as a live generation.
        let stale = transport?["status_stale"] as? Bool == true
        if stale && !snapshot.busy { snapshot.state = "正在刷新" }
        if !stale, let requests = body["active_requests"] as? [Object] {
            snapshot.active = requests.count
            if let request = requests.first(where: { $0["phase"] as? String == "decode" }) ?? requests.first {
                snapshot.promptTokens = request["prompt_tokens"] as? Int
                snapshot.promptProcessed = request["prompt_processed"] as? Int
                snapshot.outputTokens = request["generated_tokens"] as? Int
                if let prompt = snapshot.promptTokens, let output = snapshot.outputTokens,
                   prompt >= 0, output >= 0, prompt <= Int.max - output {
                    snapshot.contextUsed = prompt + output
                }
                if !snapshot.busy {
                    switch request["phase"] as? String {
                    case "prefill": snapshot.state = "处理输入"
                    case "decode": snapshot.state = "生成中"
                    default: snapshot.state = "处理中"
                    }
                }
            }
        }

        let metrics = body["metrics"] as? Object
        snapshot.prefillTPS = metrics?["prefill_tokens_per_second"] as? Double
        snapshot.drafted = metrics?["drafted_tokens"] as? Int
        snapshot.accepted = metrics?["accepted_draft_tokens"] as? Int
        snapshot.gpuShare = (body["gpu_share"] as? Object)?["percent"] as? Double
        snapshot.restores = weights?["restores"] as? Int
        let admission = body["admission"] as? Object
        snapshot.waiting = (admission?["waiting_concurrency"] as? Int ?? 0) + (admission?["waiting_memory"] as? Int ?? 0)
        snapshot.totalPromptTokens = (body["cache"] as? Object)?["prompt_tokens"] as? Int
        snapshot.totalOutputTokens = metrics?["decode_output_tokens"] as? Int
        if let speed = metrics?["decode_tokens_per_second"] as? Double, speed > 0,
           snapshot.totalOutputTokens != 0 { snapshot.tps = speed }
        if let ratio = metrics?["draft_acceptance_rate"] as? Double, (0...1).contains(ratio),
           metrics?["drafted_tokens"] as? Int != 0 { snapshot.acceptancePercent = ratio * 100 }
        if let timing = metrics?["ttft_ms"] as? Object, let median = timing["p50"] as? Double,
           median > 0, timing["samples"] as? Int != 0 { snapshot.ttftMS = median }
        if (snapshot.totalPromptTokens ?? 0) > 0, let rate = (body["cache"] as? Object)?["token_hit_rate"] as? Double { snapshot.cacheHit = rate * 100 }
        if snapshot.ttftMS != nil { snapshot.ttftP95 = (metrics?["ttft_ms"] as? Object)?["p95"] as? Double }
        if (snapshot.totalOutputTokens ?? 0) > 1 { snapshot.itlMS = (metrics?["itl_ms"] as? Object)?["p50"] as? Double }
        return snapshot
    }
}
