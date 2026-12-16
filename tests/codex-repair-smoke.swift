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
        let missing = CodexRepairModel(directory: dir, findTool: { nil })
        precondition(missing.error == nil && missing.config == nil && missing.action == nil && missing.proxy.isEmpty)
        missing.start(.refresh)
        precondition(missing.error == CodexDoctor.Failure.notInstalled.localizedDescription)
        precondition(missing.config == nil && missing.action == nil && missing.proxy.isEmpty)
        print("PASS inactive by default, missing desktop tool detected before configuration read")

        // A stub diagnostic never touches the real installation or network.
        let marker = dir.appendingPathComponent("diagnosed")
        let model = CodexRepairModel(directory: dir, findTool: { dir }) { home, tool in
            precondition(tool == dir)
            try Data().write(to: marker)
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
        model.start(.test)
        model.start(.repair)
        precondition(model.action == nil && model.proxy.isEmpty && model.error == nil && !fm.fileExists(atPath: marker.path))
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
        precondition(model.error == nil && model.config?.enabled == true && model.report == nil)
        precondition(!fm.fileExists(atPath: marker.path))
        let backup = try String(contentsOf: model.backup!, encoding: .utf8)
        precondition(backup == original)
        let version = model.config?.revision
        model.start(.repair)
        model.start(.test)
        try await waitForIdle()
        let after = try fm.contentsOfDirectory(atPath: dir.path)
        precondition(after.count == 3 && fm.fileExists(atPath: marker.path))
        precondition(model.config?.revision == version && model.report?.httpsOK == true && model.report?.websocketOK == true)
        print("PASS local-only repair, backup, repeat without rewriting, separate network opt-in")
        model.start(.test)
        model.deactivate()
        try await waitForIdle()
        precondition(model.config == nil && model.report == nil && model.error == nil)
        precondition(model.proxy.isEmpty && model.backup == nil)
        let remaining = try fm.contentsOfDirectory(atPath: dir.path)
        precondition(Set(remaining) == Set(after))
        model.start(.refresh)
        try await waitForIdle()
        precondition(model.config?.enabled == true && model.report == nil && model.error == nil)
        print("PASS opt-out cancels pending work and clears state without removing local backups")
    }
}
