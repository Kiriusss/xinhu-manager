import Foundation

@main struct RepairSmoke {
    @MainActor static func main() async throws {
        let fm = FileManager.default
        // The native configuration reader rejects symlinks, including the /var alias.
        let dir = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("config.toml")
        let original = """
        model_provider = "custom"
        [features]
        hooks = true
        [model_providers.custom]
        supports_websockets = true
        """
        let expected = original.replacingOccurrences(of: "[features]", with: "[features]\nrespect_system_proxy = true")
        let model = CodexRepairModel(directory: dir) { home in
            let actual = try String(contentsOf: home.appendingPathComponent("config.toml"), encoding: .utf8)
            precondition(actual == expected)
            return CodexDoctor(httpsOK: true, websocketOK: true, proxyEnabled: true,
                               websocketDisabled: false, durationMS: 100)
        }
        func waitForIdle() async throws {
            for _ in 0..<500 {
                if model.action == nil { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            fatalError("repair timed out")
        }
        model.start(.refresh)
        try await waitForIdle()
        precondition(model.error != nil && model.config == nil && !fm.fileExists(atPath: file.path))
        try original.write(to: file, atomically: true, encoding: .utf8)
        model.start(.refresh)
        try await waitForIdle()
        precondition(model.config?.enabled == false && model.report == nil && model.backup == nil)
        let before = try fm.contentsOfDirectory(atPath: dir.path)
        precondition(before == ["config.toml"])
        try (original + "\n# external edit").write(to: file, atomically: true, encoding: .utf8)
        model.start(.repair)
        try await waitForIdle()
        let preserved = try String(contentsOf: file, encoding: .utf8)
        precondition(model.error != nil && model.backup == nil && preserved.hasSuffix("# external edit"))
        print("PASS refresh is read-only, missing config and stale revision do not write")

        try original.write(to: file, atomically: true, encoding: .utf8)
        model.start(.refresh)
        try await waitForIdle()
        model.start(.repair)
        model.start(.repair)
        try await waitForIdle()
        precondition(model.error == nil && model.config?.enabled == true && model.report?.websocketOK == true)
        let backup = try String(contentsOf: model.backup!, encoding: .utf8)
        precondition(backup == original)
        let version = model.config?.revision
        model.start(.repair)
        model.start(.test)
        try await waitForIdle()
        let after = try fm.contentsOfDirectory(atPath: dir.path)
        precondition(after.count == 2 && model.config?.revision == version && model.report?.httpsOK == true)
        print("PASS automatic repair, backup, verification, repeat without rewriting")
    }
}
