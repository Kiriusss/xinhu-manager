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
        do {
            let bounded = base.appendingPathComponent("Bounded")
            for n in 0..<6 { try create(bounded, "file\(n).cache") }
            try create(bounded, "payload")
            var roots = fixture
            roots[.cache] = bounded.path
            let capped = CleanerEngine(fixtures: roots, standard: (100, 2), expanded: (100, 5)) { _ in
                fatalError("analysis must not recycle anything")
            }
            for expanded in [false, true] {
                let partial = try capped.scan(expanded: expanded)
                precondition(partial.limited && partial.canExpand == !expanded)
                precondition(partial.items.count == (expanded ? 5 : 2))
                precondition(partial.visited == 7 && partial.usage.first?.files == 7)
                precondition(partial.diagnostics.count == 1 && partial.diagnostics[0].contains("候选文件上限"))
            }
            let counted = CleanerEngine(fixtures: roots, standard: (2, 6), expanded: (7, 6)) { _ in
                fatalError("analysis must not recycle anything")
            }
            let partial = try counted.scan()
            precondition(partial.visited == 2 && partial.limited && partial.canExpand)
            precondition(partial.diagnostics.first?.contains("检查上限") == true)
            let complete = try counted.scan(expanded: true)
            precondition(complete.visited == 7 && complete.items.count == 6 && complete.usage.first?.files == 7)
            precondition(!complete.limited && !complete.canExpand && complete.diagnostics.isEmpty)
            print("PASS separate entry and candidate limits, continued measurement, exact limits and expanded scan")
        }
        do {
            let secured = base.appendingPathComponent("Access")
            let missing = base.appendingPathComponent("Missing")
            let locked = (0..<55).map { secured.appendingPathComponent("locked\($0)") }
            defer { for folder in locked { _ = chmod(folder.path, 0o700) } }
            for folder in locked {
                try directory(folder)
                precondition(chmod(folder.path, 0) == 0)
            }
            try create(secured, "work/.git/HEAD")
            let restricted = CleanerEngine(fixtures: [.cache: secured.path, .log: missing.path, .temporary: temp.path]) { _ in
                fatalError("analysis must not recycle anything")
            }
            let report = try restricted.scan()
            let expectedDenied = geteuid() == 0 ? 0 : locked.count
            precondition(report.denied == expectedDenied && report.unavailable == 1 && report.policySkipped == 1)
            precondition(report.inaccessible == expectedDenied + 1 && report.suppressedDiagnostics == 0)
            precondition(report.diagnostics.filter { $0.contains("权限不足") && $0.contains("/locked") }.count == expectedDenied)
            precondition(report.diagnostics.contains { $0.contains("历史日志") && $0.contains(missing.path) })
            precondition(report.diagnostics.contains { $0.contains("版本库目录") && $0.hasSuffix("/work") })
            precondition(!report.limited && !report.canExpand)
            for n in 0..<130 { try directory(secured.appendingPathComponent("test\(n).app")) }
            let deep = Array(repeating: "folder", count: 16).joined(separator: "/")
            try create(secured, deep + "/old.cache")
            let truncated = try restricted.scan()
            precondition(truncated.policySkipped == 131 && truncated.suppressedDiagnostics == 3)
            precondition(truncated.diagnostics.count == 128 + expectedDenied + 1 + 1)
            precondition(truncated.limited && !truncated.canExpand && truncated.items.isEmpty)
            precondition(truncated.diagnostics.first?.contains("15 层") == true)
            print("PASS denied \(expectedDenied), missing, excluded and depth-limited paths, bounded diagnostics")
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

        // The large-file page owns a separate, read-only set of results.
        do {
            let root = base.appendingPathComponent("Large")
            try directory(root)
            for n in 0..<4100 {
                let path = root.appendingPathComponent("tiny-\(n)").path
                let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
                precondition(fd >= 0)
                close(fd)
            }
            for (name, mb) in [("样片.mov", 120), ("资料.zip", 256), (".hidden.gguf", 512)] {
                let target = root.appendingPathComponent(name)
                try Data([0x33]).write(to: target)
                let handle = try FileHandle(forWritingTo: target)
                try handle.truncate(atOffset: UInt64(mb) * 1_048_576)
                try handle.close()
            }
            func waitFor(_ ready: () -> Bool) async throws {
                for _ in 0..<1000 {
                    if ready() { return }
                    try await Task.sleep(for: .milliseconds(5))
                }
                fatalError("large-file model timed out")
            }
            let page = model.large
            model.largeMode = true
            let initialCount = model.report?.items.count
            precondition(!model.busy && page.report == nil && page.thresholdMB == 100 && !page.includeHidden)
            page.configure(folder: root)
            page.start()
            page.pause()
            try await waitFor { page.state == .paused }
            precondition(model.busy && (page.report?.visited ?? 0) > 0)
            page.configure(thresholdMB: 1024)
            precondition(page.thresholdMB == 100)
            page.resume()
            try await waitFor { !model.busy }
            precondition(page.report?.visited == 4103 && page.report?.matches == 2)
            precondition(page.rows.map(\.name) == ["资料.zip", "样片.mov"])
            precondition(model.report?.items.count == initialCount && model.selected.isEmpty)
            page.type = .movie
            try await waitFor { page.rows.map(\.name) == ["样片.mov"] }
            page.type = nil
            page.search = "样"
            page.search = "ZIP"
            try await waitFor { page.rows.map(\.name) == ["资料.zip"] }
            page.search = ""
            page.sort = [KeyPathComparator(\LargeFileItem.logicalBytes, order: .forward)]
            try await waitFor { page.rows.map(\.name) == ["样片.mov", "资料.zip"] }
            page.configure(thresholdMB: 500, includeHidden: true)
            precondition(page.rows.isEmpty && page.report == nil)
            page.start()
            try await waitFor { !model.busy && page.rows.count == 1 }
            precondition(page.rows.first?.name == ".hidden.gguf")
            print("PASS page pause, resume, size, hidden, filters, sort and isolation from cleanup")
            for pause in [true, false] {
                page.start()
                if pause {
                    page.pause()
                    try await waitFor { page.state == .paused }
                }
                model.cancel()
                try await waitFor { !model.busy }
                precondition(page.report?.stopped == true && page.state == .idle)
            }
            let remaining = try files.contentsOfDirectory(atPath: root.path)
            precondition(remaining.count == 4103)
            model.largeMode = false
            print("PASS cancel active or paused analysis, fixture files unchanged")
        }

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
