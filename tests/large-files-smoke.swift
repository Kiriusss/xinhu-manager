import Foundation
import Darwin

/// All scan roots and all link targets are children of a newly created fixture.
@main struct LargeFilesSmoke {
    static func check(_ condition: Bool, _ message: String = "", line: Int = #line) {
        guard condition else {
            print("FAIL large-files-smoke.swift line \(line) \(message)")
            exit(1)
        }
    }

    static func finish(_ scan: LargeFileScan, step: Int = 7) async -> LargeFileReport {
        for _ in 0..<10_000 {
            if await scan.advance(maxEntries: step) { return await scan.snapshot() }
        }
        fatalError("The scan did not terminate")
    }

    static func main() async throws {
        let fs = FileManager.default
        check(CommandLine.arguments.count == 2)
        let base = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            .appendingPathComponent("fixtures-" + UUID().uuidString, isDirectory: true)
        try fs.createDirectory(at: base, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        defer { try? fs.removeItem(at: base) }
        let threshold: Int64 = 64 * 1024
        func folder(_ relative: String) throws -> URL {
            let url = base.appendingPathComponent(relative, isDirectory: true)
            try fs.createDirectory(at: url, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            return url
        }
        func write(_ name: String, _ bytes: Int64, sparse: Bool = false) throws -> URL {
            let url = base.appendingPathComponent(name)
            if sparse {
                try Data([0x38]).write(to: url)
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.truncate(atOffset: UInt64(bytes))
            } else {
                try Data(repeating: 0x74, count: Int(bytes)).write(to: url)
            }
            return url
        }
        func allocated(_ url: URL) -> Int64 {
            var statInfo = stat()
            check(lstat(url.path, &statInfo) == 0)
            return statInfo.st_blocks * 512
        }

        let root = try folder("files")
        let deep = "files/" + Array(repeating: "sub", count: 20).joined(separator: "/")
        _ = try folder(deep)
        _ = try folder("files/.hidden")
        let exact = try write("files/资料,样本.dmg", threshold)
        _ = try write("files/small", threshold - 1)
        let extensionless = try write("files/extensionless", threshold + 1024)
        let nested = try write(deep + "/deep.bin", threshold * 2)
        let original = try write("files/first", threshold * 3)
        try fs.linkItem(at: original, to: root.appendingPathComponent("second"))
        let bigSize: Int64 = 128 * 1024 * 1024
        let big = try write("files/sparse.GGUF", bigSize, sparse: true)
        check(allocated(big) < bigSize)
        _ = try write("files/.invisible", threshold * 5)
        _ = try write("files/.hidden/child", threshold * 6)
        let outside = try folder("outside")
        let other = try write("outside/other", threshold * 31)
        try fs.createSymbolicLink(at: root.appendingPathComponent("dir-link"), withDestinationURL: outside)
        try fs.createSymbolicLink(at: root.appendingPathComponent("file-link"), withDestinationURL: other)
        try fs.createSymbolicLink(at: root.appendingPathComponent("cycle"), withDestinationURL: root)

        let scan = LargeFileScan(root: root, threshold: threshold, includeHidden: false)
        let initialDone = await scan.advance(maxEntries: 4)
        let first = await scan.snapshot()
        check(!initialDone && first.visited > 0)
        let result = await finish(scan, step: 2)
        check(!result.stopped && !result.partial && result.visited > first.visited)
        check(result.matches == 5 && result.duplicates == 1 && result.hidden >= 2)
        let expected = [bigSize, threshold * 3, threshold * 2, threshold + 1024, threshold]
        check(result.items.map(\.logicalBytes) == expected)
        check(result.items.last?.name == "资料,样本.dmg")
        check(result.items.first?.type == .model && result.items.last?.type == .archive)
        check(result.links == 3 && !result.truncated)
        check(result.logicalBytes == expected.reduce(0, +))
        let onDisk = [exact, extensionless, nested, original, big].map(allocated).reduce(0, +)
        check(result.allocatedBytes == onDisk)
        for item in result.items {
            check(item.path.hasPrefix(root.path + "/"), "\(item.path) is outside \(root.path)")
            check(item.isCurrent(), "New file incorrectly considered stale: \(item.name)")
            check(item.allocatedBytes == allocated(URL(fileURLWithPath: item.path)))
        }
        print("PASS threshold, sparse allocation, sort, Unicode path, deep resume, links and deduplication")

        let withHidden = await finish(LargeFileScan(root: root, threshold: threshold, includeHidden: true))
        check(withHidden.matches == 7 && withHidden.hidden == 0 && !withHidden.partial)
        let limited = await finish(LargeFileScan(root: root, threshold: threshold,
                                                includeHidden: false, capacity: 2))
        check(limited.truncated && !limited.partial)
        check(limited.items.map(\.logicalBytes) == Array(expected.prefix(2)))
        check(limited.visited == result.visited && limited.matches == result.matches)
        check(limited.logicalBytes == result.logicalBytes && limited.allocatedBytes == onDisk)
        print("PASS hidden toggle and bounded largest-file ranking without truncating totals")

        let interrupted = LargeFileScan(root: root, threshold: threshold, includeHidden: false)
        let didFinish = await interrupted.advance(maxEntries: 4)
        let paused = await interrupted.snapshot()
        let stopped = await interrupted.stop()
        check(!didFinish && stopped.stopped && stopped.partial && stopped.visited == paused.visited)
        check(stopped.matches == paused.matches && stopped.items.count == paused.items.count)
        let afterStop = await interrupted.advance(maxEntries: 4)
        let unchanged = await interrupted.snapshot()
        check(afterStop && unchanged.visited == stopped.visited)
        print("PASS explicit stop retains progress")

        let deepRoot = try folder("boundary")
        let beyond = "boundary/" + Array(repeating: "x", count: 128).joined(separator: "/")
        let deepSubtree = try folder(beyond)
        _ = try write(beyond + "/beyond", threshold)
        _ = try write("boundary/sibling", threshold)
        let boundary = await finish(LargeFileScan(root: deepRoot, threshold: threshold, includeHidden: false))
        check(boundary.partial && boundary.limited == 1 && !boundary.issues.isEmpty)
        check(boundary.matches == 1 && boundary.items.first?.name == "sibling")
        let scoped = await finish(LargeFileScan(root: deepSubtree, threshold: threshold, includeHidden: false))
        check(!scoped.partial && scoped.matches == 1 && scoped.items.first?.name == "beyond")
        print("PASS depth limit visibly partial, siblings scanned, deeper subtree can be scanned separately")

        let missing = await finish(LargeFileScan(root: base.appendingPathComponent("missing"),
                                                threshold: threshold, includeHidden: false))
        check(missing.partial && missing.matches == 0 && missing.vanished == 1 && !missing.issues.isEmpty)
        let linkedRoot = await finish(LargeFileScan(root: root.appendingPathComponent("dir-link"),
                                                   threshold: threshold, includeHidden: false))
        check(linkedRoot.matches == 0)
        print("PASS missing and symlink roots")
        if geteuid() != 0 {
            let partialRoot = try folder("restricted")
            _ = try write("restricted/readable", threshold)
            var denied = [URL]()
            defer { for folder in denied { _ = chmod(folder.path, 0o700) } }
            for n in 0..<55 {
                let dir = try folder("restricted/denied-\(n)")
                denied.append(dir)
                check(chmod(dir.path, 0) == 0)
            }
            let partial = await finish(LargeFileScan(root: partialRoot, threshold: threshold,
                                                    includeHidden: false))
            check(partial.partial && partial.inaccessible == 55 && partial.denied == 55)
            check(partial.issues.count + partial.unlistedIssues == 55)
            check(partial.matches == 1 && partial.items.first?.name == "readable")
            print("PASS 55 denied paths, explicit partial status, accessible siblings retained")
        } else {
            print("SKIP mode-bit access restrictions when running as root")
        }

        // Opt in to the full-size regression so daily smoke tests stay lightweight.
        if ProcessInfo.processInfo.environment["XINHU_LARGE_STRESS"] == "1" {
            let many = try folder("many")
            var count: Int64 = 0
            var total: Int64 = 0
            for group in 0..<101 {
                let directory = try folder("many/dir-\(group)")
                for n in 0..<1000 {
                    let fd = open(directory.path + "/\(n)", O_WRONLY | O_CREAT | O_EXCL, 0o600)
                    check(fd >= 0)
                    if n < 100 {
                        count += 1
                        let size = threshold + count
                        check(ftruncate(fd, size) == 0)
                        total += size
                    }
                    close(fd)
                }
            }
            let scanner = LargeFileScan(root: many, threshold: threshold, includeHidden: false)
            let before = ContinuousClock.now
            let full = await finish(scanner, step: 4096)
            let elapsed = ContinuousClock.now - before
            check(!full.partial && full.visited == 101_101 && full.files == 101_000)
            check(full.matches == 10_100 && full.truncated && full.items.count == 10_000)
            check(full.logicalBytes == total)
            check(full.items.map(\.logicalBytes) == (101...count).reversed().map { threshold + $0 })
            print("PASS \(full.visited) entries, \(full.matches) matches, exact largest 10000 and totals, elapsed \(elapsed)")
        }

        let stale = result.items.last!
        let replacement = try write("replacement", threshold)
        check(rename(replacement.path, exact.path) == 0)
        check(!stale.isCurrent() && fs.fileExists(atPath: exact.path))
        print("PASS replaced file rejected before reveal")
    }
}
