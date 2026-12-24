import Darwin
import Foundation

// No network, subprocesses or real service settings. All input comes from a
// private directory and synthetic responses. Qwen's two profiles share an ID.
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
        let muse = "AtomicChat/Muse-Glimmer-1.5-30B-Uncensored-GGUF:Q4_K_M"
        let museNote = "破甲版  ·  Q4_K_M  ·  DFlash2"
        let museID = "muse-glimmer-1.5-30b"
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
        precondition(!snapshot().running && snapshot().modelNote == newNote)
        for (id, note) in [("qat\n", newNote), ("  oq4e\r\n", oldNote), ("muse\n", museNote), ("qat", newNote)] {
            try Data(id.utf8).write(to: config, options: .atomic)
            precondition(snapshot().modelNote == note)
        }
        print("PASS QAT default, legacy selection, Muse, whitespace, atomic changes and exact labels")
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
        let museModels = EngineSnapshot.Reply.received(Data("""
            {"data":[{"owned_by":"splash","id":"\(museID)","max_model_len":131072,"reasoning":{"default":"medium"}},
                    {"owned_by":"splash","id":"\(muse)","root":"\(museID)"}]}
            """.utf8))
        let museStatus = EngineSnapshot.Reply.received(Data("""
            {"instance":{"model":"\(muse.uppercased())"},"ready":true,"admission":{"waiting_concurrency":1}}
            """.utf8))
        precondition(ModelProfile(loadedModel: "AtomicChat/Muse-Glimmer-1.5-30B-Uncensored-GGUF") == .muse)
        precondition(ModelProfile(loadedModel: "Other/Muse-Glimmer-1.5-30B") == nil)
        let activeMuse = snapshot(museModels, museStatus)
        precondition(activeMuse.running && activeMuse.modelID == museID && activeMuse.modelNote == museNote)
        precondition(activeMuse.context == "128K" && activeMuse.effort == "medium" && activeMuse.waiting == 1)
        precondition(activeMuse.profile == .muse && activeMuse.identity?.splashVersion == "1.9.1")
        precondition(snapshot(museModels, .unavailable).identity == .muse)
        precondition(snapshot(models, museStatus).busy && snapshot(models, museStatus).identity == nil)
        for badList in [
            #"{"data":[{"owned_by":"other","id":"muse-glimmer-1.5-30b"}]}"#,
            #"{"data":[{"owned_by":"splash","id":"muse-glimmer-1.5-30b-other"}]}"#,
            #"{"data":[{"owned_by":"splash","id":"muse-glimmer-1.5-30b"},{"owned_by":"splash","id":"qwen4-35b-a3b"}]}"#
        ] {
            precondition(snapshot(.received(Data(badList.utf8)), museStatus).conflict)
        }
        print("PASS Muse alias and checkpoint, medium effort, queue, partial status and cross-switch conflict guards")
        let domain = "test.xinhu-model." + UUID().uuidString
        let prefs = UserDefaults(suiteName: domain)!
        defer { prefs.removePersistentDomain(forName: domain) }
        precondition(ModelProfile.targets == [.qat, .muse])
        precondition(Options.saved(for: .muse, in: prefs).arguments == ["128K", "low", "muse"])
        precondition(Options.saved(for: .qat, in: prefs).arguments == ["128K", "off", "qat"])
        Options(profile: .qat, context: "256K", effort: "xhigh").persist(in: prefs)
        Options(profile: .muse, context: "384K", effort: "medium").persist(in: prefs)
        precondition(Options.saved(for: .qat, in: prefs).arguments == ["256K", "xhigh", "qat"])
        precondition(Options.saved(for: .muse, in: prefs).arguments == ["384K", "medium", "muse"])
        prefs.set("off", forKey: "splash.muse.effort")
        prefs.set("medium", forKey: "splash.effort")
        precondition(Options.saved(for: .qat, in: prefs).effort == "off")
        precondition(Options.saved(for: .muse, in: prefs).effort == "low")
        print("PASS isolated Qwen and Muse options, profile-specific validation and controller arguments")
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
