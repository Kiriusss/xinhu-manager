import Darwin
import Foundation

// No network, subprocesses or real service settings. All input comes from a
// private directory and synthetic responses with an identical public model ID.
@main struct ModelProfileSmoke {
    static func main() throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appendingPathComponent("xinhu-profile-" + UUID().uuidString)
        try fs.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fs.removeItem(at: home) }
        let config = home.appendingPathComponent(".local/share/qwen4-splash/config/active-profile")
        let runtime = home.appendingPathComponent("Library/Application Support/Splash/runtime")
        for url in [config.deletingLastPathComponent(), runtime] {
            try fs.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let qat = "local/Qwen4-35B-A3B-QAT-5.2bit-Uncensored-MLX"
        let old = "exa-quants/Qwen4-35B-A3B-Uncensored-oQ4e-mtp"
        let newNote = "Uncensored  ·  QAT 5.2-bit  ·  DFlash2"
        let oldNote = "Uncensored  ·  oQ4e  ·  DFlash2"
        let alias = "qwen4-35b-a3b"
        let models = EngineSnapshot.Reply.received(Data("""
            {"data":[{"owned_by":"splash","id":"\(alias)","max_model_len":262144,"reasoning":{"default":"xhigh"}}]}
            """.utf8))
        func snapshot(_ models: EngineSnapshot.Reply = .refused, _ status: EngineSnapshot.Reply = .refused) -> EngineSnapshot {
            EngineSnapshot.parse(models: models, status: status, home: home)
        }
        func serving(_ name: String) -> EngineSnapshot {
            snapshot(models, .received(Data("""
                {"instance":{"model":"\(name)","pid":\(getpid())},"ready":true,
                 "memory_actual":{"current_bytes":3221225472},"memory_pressure":"normal",
                 "active_requests":[{"phase":"decode","prompt_tokens":100,"generated_tokens":8}],
                 "metrics":{"decode_tokens_per_second":42.5,"decode_output_tokens":8,
                            "drafted_tokens":20,"draft_acceptance_rate":0.75,
                            "ttft_ms":{"p50":112,"samples":1}}}
                """.utf8)))
        }
        precondition(!snapshot().running && snapshot().modelNote == oldNote)
        for (id, note) in [("qat\n", newNote), ("  oq4e\r\n", oldNote), ("qat", newNote)] {
            try Data(id.utf8).write(to: config, options: .atomic)
            precondition(snapshot().modelNote == note)
        }
        print("PASS legacy missing selection, whitespace, atomic changes and exact labels")
        for invalid in [Data(), Data("new-qat".utf8), Data([0xff]), Data(repeating: 65, count: 4096)] {
            try invalid.write(to: config, options: .atomic)
            precondition(snapshot().profile == nil && snapshot().modelNote == "模型版本待确认")
        }
        try fs.removeItem(at: config)
        precondition(mkfifo(config.path, 0o600) == 0)
        precondition(snapshot().profile == nil)
        try fs.removeItem(at: config)
        print("PASS invalid, empty, oversized and non-regular selection stays unknown")
        try Data("oq4e".utf8).write(to: config)
        let live = serving(qat)
        precondition(live.running && live.modelNote == newNote && live.modelID == alias)
        precondition(live.context == "256K" && live.effort == "xhigh")
        precondition(live.active == 1 && live.contextUsed == 108 && live.ttftMS == 112)
        precondition(live.tps == 42.5 && live.acceptancePercent == 75 && live.pressure == "normal" && live.engineGiB == 3)
        try Data("qat".utf8).write(to: config, options: .atomic)
        precondition(serving(old).modelNote == oldNote && serving(old).modelID == alias)
        precondition(serving(alias).profile == nil && serving(qat + "-other").profile == nil)
        precondition(snapshot(models, .unavailable).profile == nil)
        precondition(snapshot(.http(404), .unavailable).conflict && snapshot(.http(404), .unavailable).profile == nil)
        print("PASS actual runtime identity wins, alias is ambiguous, context, effort, performance and memory")
        let record = runtime.appendingPathComponent("serve-8000.json")
        let lock = runtime.appendingPathComponent("serve-8000.lock")
        func owner(_ pid: Int32, port: Int = 8000) throws {
            try Data("""
                {"pid":\(pid),"model":"\(old)","host":"127.0.0.1","port":\(port)}
                """.utf8).write(to: lock)
        }
        try Data(#"{"pid":\#(getpid()),"phase":"loading"}"#.utf8).write(to: record)
        try owner(getpid())
        precondition(snapshot().busy && snapshot().modelNote == oldNote)
        try Data(#"{"pid":\#(getpid()),"phase":"ready"}"#.utf8).write(to: record)
        precondition(snapshot(models, .unavailable).modelNote == oldNote)
        precondition(serving(qat).modelNote == newNote && serving("unknown").profile == nil)
        precondition(snapshot().modelNote == newNote)
        precondition(snapshot(models, .received(Data(#"{"instance":{"pid":1}}"#.utf8))).profile == nil)
        try owner(1)
        precondition(snapshot(models, .unavailable).profile == nil)
        try owner(getpid(), port: 8001)
        precondition(snapshot(models, .unavailable).profile == nil)
        try owner(getpid())
        try Data(#"{"pid":2147483647,"phase":"loading"}"#.utf8).write(to: record)
        precondition(!snapshot().busy && snapshot().modelNote == newNote)
        print("PASS live launch fallback, stale PID, port mismatch, unknown runtime, shutdown ignores old identity")
    }
}
