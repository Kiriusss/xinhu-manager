import Foundation
import Darwin

// The shared panel style file also declares a process destination.
enum ResourceOrder: Equatable { case cpu }

// Compiled with CLEANER_TESTING. Both real roots and FileManager.trashItem
// are compiled out, including when an assertion fails.
@main struct CleanerSmoke {
    @MainActor static func main() async throws {
        let files = FileManager.default
        let tempPath = files.temporaryDirectory.path
        let absPath = tempPath.hasPrefix("/var/") ? "/private" + tempPath : tempPath
        let base = URL(fileURLWithPath: absPath, isDirectory: true)
            .appendingPathComponent("xinhu-clean-test-" + UUID().uuidString, isDirectory: true)
        func directory(_ d: URL) throws {
            try files.createDirectory(at: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try directory(base)
        defer { try? files.removeItem(at: base) }
        let cache = base.appendingPathComponent("Caches")
        let logs = base.appendingPathComponent("Logs")
        let temp = base.appendingPathComponent("T")
        let bin = base.appendingPathComponent("FakeTrash")
        for folder in [cache, logs, temp, bin] { try directory(folder) }

        let fixture: [CleanerKind: String] = [.cache: cache.path, .log: logs.path, .temporary: temp.path]
        let engine = CleanerEngine(fixtures: fixture) { url in
            precondition(url.path.hasPrefix(base.path + "/"))
            if url.lastPathComponent == "denied.cache" { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.moveItem(at: url, to: bin.appendingPathComponent(url.lastPathComponent))
        }

        @discardableResult
        func create(_ folder: URL, _ name: String, days: Int = 60, accessed: Int? = nil) throws -> URL {
            let target = folder.appendingPathComponent(name)
            try directory(target.deletingLastPathComponent())
            try Data(repeating: 0xa4, count: 8192).write(to: target)
            let now = Int(Date().timeIntervalSince1970)
            var times = [timeval(tv_sec: now - (accessed ?? days) * 86400, tv_usec: 0),
                         timeval(tv_sec: now - days * 86400, tv_usec: 0)]
            precondition(utimes(target.path, &times) == 0)
            return target
        }
        let outside = try create(base, "other.cache")
        let linked = try create(cache, "a.cache")
        try files.linkItem(at: linked, to: cache.appendingPathComponent("b.cache"))
        try files.createSymbolicLink(at: cache.appendingPathComponent("bad.cache"), withDestinationURL: outside)
        try files.createSymbolicLink(at: cache.appendingPathComponent("badlink"), withDestinationURL: base)
        for name in ["work/src.cache", "Model/w.cached", "Chrome/Profile/data.cache", "settings.cache",
                     "weights.gguf.tmp", "notes.docx", ".hidden.cache", "notes.sqlite", "client.app/xx.cache"] {
            try create(cache, name)
        }
        try create(cache, "work/.git/HEAD")
        try create(cache, "app/e206d67a88a3")
        try create(cache, "new.cache", days: 10)
        try create(cache, "recent.cache", accessed: 2)
        try create(temp, "recent.tmp", days: 10)
        try create(temp, "draft.tmp")
        try create(temp, "photo.png.tmp")
        try create(temp, "资料.docx.temp")
        try create(logs, "not-a-log.gz")
        let updated = try create(cache, "changed.cached")
        let replaced = try create(logs, "replaced.log")
        let same = try create(cache, "keep.cache")
        try create(cache, "denied.cache")
        try create(cache, "app/tile.cachedata")
        try create(logs, "app/日志.log.1.gz")
        try create(temp, "swap.tmp", days: 18)
        try create(cache, "under/path.cache")
        let report = try engine.scan()
        let names = Set(report.items.map(\.name))
        precondition(names == ["changed.cached", "replaced.log", "keep.cache", "denied.cache", "tile.cachedata",
                               "日志.log.1.gz", "swap.tmp", "path.cache"], "incorrect candidates \(names)")
        precondition(report.items.allSatisfy { engine.isCurrent($0) })
        precondition(files.fileExists(atPath: updated.path))
        precondition(report.usage.first(where: { $0.name == "app" })?.files == 2)
        precondition(report.usage.allSatisfy { engine.isCurrent($0) })
        print("PASS cache directory sizes include extensionless files, no additional candidates")
        print("PASS scan filters, links, dates, category restrictions, known files and project markers")

        try Data("new".utf8).write(to: updated)
        try files.removeItem(at: replaced)
        try create(logs, "replaced.log")
        let original = cache.appendingPathComponent("under")
        let moved = base.appendingPathComponent("elsewhere")
        try files.moveItem(at: original, to: moved)
        try files.createSymbolicLink(at: original, withDestinationURL: moved)
        let selected = report.items.filter { $0.name != same.lastPathComponent }
        let result = engine.move(selected)
        var updatedReport = report
        updatedReport.removeMoved(result.moved)
        precondition(updatedReport.usage.first(where: { $0.name == "app" })?.files == 1)
        precondition(result.moved.count == 3 && result.failed == 1 && result.skipped == 3)
        precondition(files.fileExists(atPath: same.path) && files.fileExists(atPath: outside.path))
        precondition(files.fileExists(atPath: updated.path) && files.fileExists(atPath: replaced.path))
        precondition(files.fileExists(atPath: moved.appendingPathComponent("path.cache").path))
        precondition(files.fileExists(atPath: cache.appendingPathComponent("denied.cache").path))
        let recycled = try files.contentsOfDirectory(atPath: bin.path)
        precondition(Set(recycled) == ["tile.cachedata", "日志.log.1.gz", "swap.tmp"])
        print("PASS selected only, substitution, edits, ancestor links, refusal without permanent deletion")

        try create(cache, "alice.cache")
        let model = CleanerModel(engine: engine)
        model.scan()
        while model.busy { try await Task.sleep(for: .milliseconds(5)) }
        precondition(model.selected.isEmpty && !model.groups.isEmpty)
        model.kind = .temporary
        precondition(model.rows.isEmpty)
        model.kind = .cache
        model.search = "alice"
        precondition(model.rows.count == 1)
        model.chooseVisible()
        let bytes = model.rows[0].bytes
        model.search = ""
        precondition(model.chosen.map(\.name) == ["alice.cache"] && model.selectedBytes == bytes)
        model.move()
        while model.busy { try await Task.sleep(for: .milliseconds(5)) }
        precondition(model.selected.isEmpty && model.selectedBytes == 0)
        precondition(files.fileExists(atPath: bin.appendingPathComponent("alice.cache").path))
        precondition(files.fileExists(atPath: same.path))
        print("PASS asynchronous scan, initially empty selection, filtering, manual selection and mock recycling")

        let oldRoot = base.appendingPathComponent("old")
        try files.moveItem(at: cache, to: oldRoot)
        try files.createSymbolicLink(at: cache, withDestinationURL: oldRoot)
        let stale = engine.move(report.items)
        precondition(stale.moved.isEmpty && stale.skipped == report.items.count)
        let after = try engine.scan()
        precondition(after.items.allSatisfy { $0.kind != .cache })
        let cancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            let scan = try? engine.scan()
            let move = engine.move(report.items)
            return scan == nil && move.cancelled && move.moved.isEmpty
        }
        let stopped = await cancelled.value
        precondition(stopped)
        print("PASS rejected swapped root and cancelled scan and recycle")
    }
}
