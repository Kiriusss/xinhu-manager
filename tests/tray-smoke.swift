import Foundation

private enum TestFailure: Error { case blocked }

// All reads/writes are in memory. Only byte-sized coordination files touch
// disk, under the fresh test directory supplied by test-tray.sh.
private final class FakePreferences {
    static let other = "test.unrelated"
    var reads = 0, writes = 0
    var onRead: ((Int) throws -> Void)?
    var deny = false, reject = false
    var bytes: Data
    let root: URL

    init(_ base: URL, _ rows: [[String: Any]]) throws {
        root = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        bytes = try Self.encode(rows)
    }

    static func entry(_ bundleID: String, _ flag: Any) -> [[String: Any]] {
        let key = ["bundle": ["_0": bundleID]]
        return [key, ["isAllowed": flag, "location": key, "menuItemLocations": [key], "custom": Data([1, 2])]]
    }

    static func encode(_ rows: [[String: Any]]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: rows, format: .binary, options: 0)
    }

    var rows: [[String: Any]] {
        try! PropertyListSerialization.propertyList(from: bytes, format: nil) as! [[String: Any]]
    }

    var flags: [Bool] {
        rows.compactMap { $0["isAllowed"] as? Bool }
    }

    @MainActor func client() -> TrayVisibility {
        TrayVisibility(root: root, read: {
            self.reads += 1
            if self.deny { throw TestFailure.blocked }
            try self.onRead?(self.reads)
            return self.bytes
        }, write: {
            self.writes += 1
            if !self.reject { self.bytes = $0 }
        })
    }
}

@main
private struct TraySmoke {
    @MainActor static func main() async throws {
        typealias Fixture = FakePreferences
        guard CommandLine.arguments.count == 2 else { fatalError("Pass a temporary directory") }
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let cc = Fixture.entry(TrayApp.usage.bundleID, true)
        let verge = Fixture.entry(TrayApp.verge.bundleID, true)
        let hidden = Fixture.entry(TrayApp.usage.bundleID, false)
        let other = Fixture.entry(Fixture.other, false)
        let initial = cc + verge + other

        // Exercise the real defaults binary only against a disposable plist.
        let file = root.appendingPathComponent("fixture.plist")
        let listKey = "trackedApplications"
        let dictionary: [String: Any] = [listKey: try Fixture.encode(initial), "keepMe": "sentinel"]
        try PropertyListSerialization.data(fromPropertyList: dictionary, format: .binary, options: 0).write(to: file)
        let cli = TrayVisibility.fixture(in: root)
        func checkFile(_ expected: [[String: Any]]) throws {
            let domain = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as! [String: Any]
            precondition(domain.count == 2 && domain["keepMe"] as? String == "sentinel")
            let decoded = try PropertyListSerialization.propertyList(from: domain[listKey] as! Data, format: nil) as! NSArray
            precondition(decoded.isEqual(to: expected))
        }
        cli.apply([.usage])
        cli.waitForUpdate()
        try checkFile(hidden + verge + other)
        cli.restore()
        try checkFile(initial)
        print("PASS temporary defaults domain, single key only, no unrelated changes")

        let prefs = try Fixture(root, hidden + verge + other)
        let tray = prefs.client()
        tray.apply([])
        tray.restore()
        precondition(prefs.reads == 0 && !FileManager.default.fileExists(atPath: prefs.root.path))
        tray.apply([.verge, .usage])
        tray.waitForUpdate()
        precondition(prefs.writes == 1 && prefs.flags == [false, false, false])
        let expected = hidden + Fixture.entry(TrayApp.verge.bundleID, false) + other
        precondition(NSArray(array: prefs.rows).isEqual(to: expected))
        tray.apply([.usage, .verge])
        tray.waitForUpdate()
        precondition(prefs.writes == 1)
        tray.restore()
        precondition(prefs.writes == 2 && prefs.flags == [false, true, false])
        let count = prefs.reads
        tray.restore()
        precondition(prefs.reads == count)
        print("PASS inactive, exact mutation, already-hidden icon, no duplicate writes, idempotent restore")

        let shared = try Fixture(root, initial)
        let a = shared.client(), b = shared.client()
        a.apply([.usage, .verge])
        a.waitForUpdate()
        b.apply([.usage])
        b.waitForUpdate()
        a.restore()
        precondition(shared.flags == [false, true, false])
        b.restore()
        precondition(shared.flags == [true, true, false])
        print("PASS shared ownership, only final release restores each icon")

        let crash = try Fixture(root, initial)
        var dead: TrayVisibility? = crash.client()
        dead?.apply([.verge])
        dead?.waitForUpdate()
        precondition(crash.flags == [true, false, false])
        dead = nil
        let restart = crash.client()
        restart.apply([])
        restart.waitForUpdate()
        precondition(crash.flags == [true, true, false])
        let external = try Fixture(root, initial)
        let editor = external.client()
        editor.apply([.usage])
        editor.waitForUpdate()
        external.bytes = try Fixture.encode(initial)
        editor.restore()
        precondition(external.writes == 1 && external.flags == [true, true, false])
        print("PASS crash recovery and external restoration")

        let conflicts = try Fixture(root, initial)
        let safe = conflicts.client()
        conflicts.onRead = { [weak conflicts] n in
            if n == 2 { conflicts?.bytes = try Fixture.encode(hidden + verge + other) }
        }
        safe.apply([.usage])
        safe.waitForUpdate()
        safe.restore()
        precondition(conflicts.writes == 0 && conflicts.flags == [false, true, false])

        for rows in [cc + cc, [cc[0]], other, Fixture.entry(TrayApp.usage.bundleID, 1),
                     Fixture.entry(TrayApp.usage.bundleID, "true"), [cc[0], [:]]] {
            let invalid = try Fixture(root, rows)
            let guarded = invalid.client()
            guarded.apply([.usage])
            guarded.waitForUpdate()
            guarded.restore()
            precondition(invalid.writes == 0)
        }
        let refused = try Fixture(root, cc)
        let blocked = refused.client()
        refused.deny = true
        blocked.apply([.usage])
        blocked.waitForUpdate()
        for _ in 0..<100 where blocked.message.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        precondition(refused.writes == 0 && !blocked.message.isEmpty)
        refused.deny = false
        refused.reject = true
        blocked.apply([.usage])
        blocked.waitForUpdate()
        for _ in 0..<100 where !blocked.message.contains("未能确认") { try await Task.sleep(for: .milliseconds(2)) }
        precondition(refused.writes == 1 && blocked.message.contains("未能确认"))
        refused.bytes = try Fixture.encode(hidden)
        refused.reject = false
        blocked.restore()
        precondition(refused.writes == 1 && refused.flags == [false])
        print("PASS conflict, invalid schema, absent/duplicate app, permission failure and read-back failure")
    }
}
