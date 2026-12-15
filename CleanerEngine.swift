import Darwin
import Foundation

enum CleanerKind: Int, CaseIterable, Sendable {
    case cache, log, temporary

    var title: String { ["应用缓存", "历史日志", "临时文件"][rawValue] }
    var days: Int { self == .temporary ? 14 : 30 }
    var symbol: String { ["archivebox", "doc.text", "clock.arrow.circlepath"][rawValue] }
    var location: String { ["~/Library/Caches", "~/Library/Logs", "当前用户的系统临时目录"][rawValue] }
    var formats: String { ["cache、cached、cachedata", "log、log.gz、轮转日志", "tmp、temp"][rawValue] }

    fileprivate func accepts(_ name: String) -> Bool {
        let n = name.lowercased()
        // Only known-suffix, replaceable files. A .gz, .old, .bak or partial
        // download on its own does not indicate a disposable file.
        switch self {
        case .cache:
            return n.hasSuffix(".cache") || n.hasSuffix(".cached") || n.hasSuffix(".cachedata")
        case .log:
            if n.hasSuffix(".log") || n.hasSuffix(".log.gz") { return true }
            let plain = n.hasSuffix(".gz") ? String(n.dropLast(3)) : n
            guard let range = plain.range(of: ".log.", options: .backwards) else { return false }
            let tail = plain[range.upperBound...]
            return (1...5).contains(tail.utf8.count) && tail.utf8.allSatisfy { (48...57).contains($0) }
        case .temporary:
            guard n.hasSuffix(".tmp") || n.hasSuffix(".temp") else { return false }
            // A second extension often denotes an editor's unsaved document,
            // an interrupted download or an incomplete application database.
            let base = (n as NSString).deletingPathExtension
            return !base.hasPrefix("~") && (base as NSString).pathExtension.isEmpty
        }
    }
}

private struct CleanerIdentity: Sendable, Equatable {
    let device: dev_t
    let inode: ino_t
    let birthSecond, birthNanos: Int
    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        birthSecond = info.st_birthtimespec.tv_sec
        birthNanos = info.st_birthtimespec.tv_nsec
    }
}

private struct CleanerStamp: Sendable, Equatable {
    let identity: CleanerIdentity
    let bytes, allocated: Int64
    let modified, modifiedNanos, changed, changedNanos: Int
    let flags: UInt32
    init(_ info: stat) {
        identity = CleanerIdentity(info)
        bytes = info.st_size
        allocated = info.st_blocks * 512
        modified = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
        changed = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
        flags = info.st_flags
    }
}

struct CleanerItem: Sendable, Identifiable {
    let id: Int
    let kind: CleanerKind
    let path: String
    let name: String
    var bytes: Int64 { stamp.allocated }
    var logicalBytes: Int64 { stamp.bytes }
    var date: Date { Date(timeIntervalSince1970: TimeInterval(stamp.modified)) }
    var url: URL { URL(fileURLWithPath: path, isDirectory: false) }
    fileprivate let root: CleanerIdentity
    fileprivate let stamp: CleanerStamp
    fileprivate let groupID: String?
}

// The entire folder is for analysis only. No directory can be passed to move().
struct CleanerUsage: Sendable, Identifiable {
    let id: String
    let name: String
    var bytes: Int64 = 0
    var files: Int = 0
    var url: URL { URL(fileURLWithPath: id, isDirectory: true) }
    fileprivate let root, folder: CleanerIdentity
}

struct CleanerReport: Sendable {
    var usage: [CleanerUsage] = []
    var items: [CleanerItem] = []
    var visited = 0
    var inaccessible = 0
    var limited = false

    mutating func removeMoved(_ ids: Set<Int>) {
        let index = Dictionary(usage.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        for item in items where ids.contains(item.id) {
            if let groupID = item.groupID, let i = index[groupID] {
                usage[i].files -= 1
                usage[i].bytes -= item.bytes
            }
        }
        items.removeAll { ids.contains($0.id) }
        usage.removeAll { $0.files == 0 }
        usage.sort { $0.bytes > $1.bytes }
    }
}

struct CleanerResult: Sendable {
    var moved: Set<Int> = []
    var bytes: Int64 = 0
    var skipped = 0
    var failed = 0
    var cancelled = false
}

/// No shell, privileges, file contents, background scans or persisted file names.
/// The test build replaces both the roots and the Trash operation.
struct CleanerEngine: Sendable {
    private let roots: [CleanerKind: String]
    private let recycle: @Sendable (URL) throws -> Void
    private static let openFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY

    #if CLEANER_TESTING
    init(fixtures: [CleanerKind: String], recycle: @escaping @Sendable (URL) throws -> Void) {
        roots = fixtures
        self.recycle = recycle
    }
    #else
    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var roots: [CleanerKind: String] = [.cache: home + "/Library/Caches", .log: home + "/Library/Logs"]
        // Use the per-user Darwin directory. Never trust an inherited TMPDIR.
        let key = Int32(_CS_DARWIN_USER_TEMP_DIR)
        let size = confstr(key, nil, 0)
        if size > 1, size <= Int(PATH_MAX) {
            var storage = [CChar](repeating: 0, count: size)
            if confstr(key, &storage, size) == size, var folder = String(validating: storage.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self) {
                // /var is a symlink on macOS. All subsequent opens reject links
                // at every path component, including at the chosen root itself.
                if folder.hasPrefix("/var/folders/") { folder = "/private" + folder }
                if folder.hasPrefix("/private/var/folders/"), folder.hasSuffix("/T/") {
                    roots[.temporary] = String(folder.dropLast())
                }
            }
        }
        self.roots = roots
        recycle = { url in try FileManager.default.trashItem(at: url, resultingItemURL: nil) }
    }
    #endif

    private static func safeName(_ name: String) -> Bool {
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains(":"),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return false }
        return true
    }

    private static func validComponent(_ name: String) -> Bool {
        guard safeName(name) else { return false }
        let lower = name.lowercased()
        let protected = ["profile", "cookie", "keychain", "credential", "password", "session", "history",
                         "safari", "chrome", "firefox", "browser", "brave", "webkit", "mozilla", "msedge",
                         "backup", "autosave", "recovery", "restore", "unsaved", "documents", "downloads",
                         "draft", "conflict", "photoslibrary", "office", "icloud", "personal",
                         "文稿", "草稿", "备份", "未保存", "恢复", "个人资料", "下载",
                         "model", "weights", "huggingface", "ollama", "safetensors", "gguf", "qwen", "splash",
                         "sqlite", "database", "keyring", "wallet", "settings", "config", "preference"]
        return !protected.contains(where: { lower.contains($0) })
    }

    private static func eligible(_ s: stat, on device: dev_t, before cutoff: Int) -> Bool {
        let denied = UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND | SF_DATALESS)
        return s.st_mode & S_IFMT == S_IFREG && s.st_uid == getuid() && s.st_nlink == 1 &&
               s.st_dev == device && s.st_flags & denied == 0 && s.st_mode & 0o111 == 0 &&
               s.st_size > 0 && s.st_blocks > 0 && s.st_mtimespec.tv_sec > 0 && s.st_mtimespec.tv_sec < cutoff &&
               s.st_atimespec.tv_sec > 0 && s.st_atimespec.tv_sec < cutoff
    }

    private static func directory(_ fd: Int32) -> CleanerIdentity? {
        var s = stat()
        guard fd >= 0, fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFDIR,
              s.st_uid == getuid(), s.st_mode & 0o022 == 0,
              s.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        let identity = CleanerIdentity(s)
        for marker in [".git", ".svn", ".hg"] {
            if fstatat(fd, marker, &s, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT { return nil }
        }
        return identity
    }

    private static func localRoot(_ fd: Int32) -> CleanerIdentity? {
        var fs = statfs()
        guard fd >= 0, fstatfs(fd, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        return directory(fd)
    }

    private static func cutoff(_ kind: CleanerKind) -> Int {
        Int(Date().timeIntervalSince1970) - kind.days * 86_400
    }

    typealias Progress = @Sendable (CleanerKind, Int, Int) -> Void

    func scan(progress: Progress = { _, _, _ in }) throws -> CleanerReport {
        var output = CleanerReport()
        var lastUpdate = ContinuousClock.now
        for kind in CleanerKind.allCases {
            try Task.checkCancellation()
            guard let path = roots[kind] else { output.inaccessible += 1; continue }
            let rootFD = open(path, Self.openFlags)
            guard let root = Self.localRoot(rootFD) else {
                if rootFD >= 0 { close(rootFD) }
                output.inaccessible += 1
                continue
            }
            let cutoff = Self.cutoff(kind)
            let startingCount = output.items.count
            let startingVisited = output.visited
            var stop = false
            progress(kind, output.visited, output.items.count)

            // fdopendir owns the descriptor on success. A bounded DFS keeps
            // only one open handle per nesting level, even on huge caches.
            var rootIndex: Int?
            if kind == .cache {
                rootIndex = output.usage.count
                output.usage.append(CleanerUsage(id: path, name: "缓存根目录中的文件", root: root, folder: root))
            }
            func walk(_ fd: Int32, _ current: String, _ depth: Int, _ bucket: Int?, _ eligiblePath: Bool) throws {
                guard let dir = fdopendir(fd) else { close(fd); output.inaccessible += 1; return }
                defer { closedir(dir) }
                while !stop {
                    try Task.checkCancellation()
                    errno = 0
                    guard let entry = readdir(dir) else {
                        if errno != 0 { output.inaccessible += 1 }
                        break
                    }
                    let count = Int(entry.pointee.d_namlen)
                    guard count > 0, entry.pointee.d_name.0 != 46 else { continue }
                    if output.visited - startingVisited >= 100_000 || output.items.count - startingCount >= 6_000 {
                        stop = true
                        output.limited = true
                        break
                    }
                    output.visited += 1
                    if output.visited % 256 == 0, ContinuousClock.now - lastUpdate > .milliseconds(150) {
                        progress(kind, output.visited, output.items.count)
                        lastUpdate = .now
                    }
                    let type = Int32(entry.pointee.d_type)
                    guard type == DT_DIR || type == DT_REG || type == DT_UNKNOWN,
                          let name = withUnsafeBytes(of: entry.pointee.d_name, {
                              String(bytes: $0.prefix(count), encoding: .utf8)
                          }) else { continue }
                    if kind != .cache && type == DT_REG && !kind.accepts(name) { continue }
                    guard Self.safeName(name) else { continue }
                    var s = stat()
                    guard fstatat(fd, name, &s, AT_SYMLINK_NOFOLLOW) == 0 else {
                        output.inaccessible += 1
                        continue
                    }
                    guard s.st_dev == root.device, s.st_uid == getuid() else { continue }
                    let path = current + "/" + name
                    guard path.utf8.count < PATH_MAX else { output.limited = true; continue }
                    if s.st_mode & S_IFMT == S_IFDIR {
                        if depth >= 15 { output.limited = true; continue }
                        guard !["app", "bundle", "framework", "photoslibrary", "xcodeproj", "xcworkspace",
                                "project", "sparsebundle", "rtfd", "pages", "numbers", "key"].contains((name as NSString).pathExtension.lowercased()) else { continue }
                        let canClean = eligiblePath && Self.validComponent(name)
                        if !canClean && kind != .cache { continue }
                        let child = openat(fd, name, Self.openFlags)
                        if child < 0 { output.inaccessible += 1; continue }
                        guard Self.directory(child) == CleanerIdentity(s) else { close(child); continue }
                        var next = bucket
                        if kind == .cache && depth == 0 {
                            next = output.usage.count
                            output.usage.append(CleanerUsage(id: path, name: name, root: root, folder: CleanerIdentity(s)))
                        }
                        try walk(child, path, depth + 1, next, canClean)
                    } else if s.st_mode & S_IFMT == S_IFREG, s.st_nlink == 1,
                              s.st_flags & UInt32(SF_DATALESS) == 0, s.st_blocks > 0 {
                        if let bucket {
                            output.usage[bucket].bytes += s.st_blocks * 512
                            output.usage[bucket].files += 1
                        }
                        guard eligiblePath, kind.accepts(name), Self.validComponent(name),
                              Self.eligible(s, on: root.device, before: cutoff) else { continue }
                        output.items.append(CleanerItem(id: output.items.count, kind: kind, path: path, name: name,
                                                        root: root, stamp: CleanerStamp(s),
                                                        groupID: bucket.map { output.usage[$0].id }))
                    }
                }
            }
            try walk(rootFD, path, 0, rootIndex, true)
        }
        try Task.checkCancellation()
        output.usage.removeAll { $0.files == 0 }
        output.usage.sort { $0.bytes > $1.bytes }
        output.items.sort { $0.bytes > $1.bytes }
        return output
    }

    func isCurrent(_ area: CleanerUsage) -> Bool {
        guard let root = roots[.cache], area.id == root || area.url.deletingLastPathComponent().path == root else { return false }
        let fd = open(root, Self.openFlags)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard Self.localRoot(fd) == area.root else { return false }
        if area.id == root { return true }
        let child = open(area.id, Self.openFlags)
        guard child >= 0 else { return false }
        defer { close(child) }
        return Self.directory(child) == area.folder
    }

    // Re-open from the configured root rather than accepting UI paths. Recheck
    // every ancestor, the kernel identity, age, permissions, size and timestamps.
    func isCurrent(_ item: CleanerItem) -> Bool {
        guard let root = roots[item.kind], item.path.hasPrefix(root + "/"),
              item.url.path == item.path, item.kind.accepts(item.name) else { return false }
        let suffix = item.path.dropFirst(root.count + 1)
        let names = suffix.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard names.last == item.name, (1...16).contains(names.count),
              names.allSatisfy(Self.validComponent) else { return false }
        var fd = open(root, Self.openFlags)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard Self.localRoot(fd) == item.root else { return false }
        for part in names.dropLast() {
            let child = openat(fd, part, Self.openFlags)
            if child < 0 { return false }
            close(fd)
            fd = child
            guard Self.directory(fd)?.device == item.root.device else { return false }
        }
        var s = stat()
        let cutoff = Self.cutoff(item.kind)
        guard fstatat(fd, item.name, &s, AT_SYMLINK_NOFOLLOW) == 0,
              Self.eligible(s, on: item.root.device, before: cutoff), CleanerStamp(s) == item.stamp else { return false }
        // FileManager.trashItem takes a URL. Also pin the final absolute path
        // without following any link, immediately before handing it to macOS.
        let file = open(item.path, O_EVTONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard file >= 0 else { return false }
        defer { close(file) }
        return fstat(file, &s) == 0 && Self.eligible(s, on: item.root.device, before: cutoff) && CleanerStamp(s) == item.stamp
    }

    func move(_ items: [CleanerItem], progress: Progress = { _, _, _ in }) -> CleanerResult {
        var result = CleanerResult()
        var lastUpdate = ContinuousClock.now
        for (index, item) in items.enumerated() {
            if Task.isCancelled { result.cancelled = true; break }
            if ContinuousClock.now - lastUpdate > .milliseconds(150) {
                progress(item.kind, index, items.count)
                lastUpdate = .now
            }
            guard isCurrent(item) else { result.skipped += 1; continue }
            if Task.isCancelled { result.cancelled = true; break }
            do {
                try recycle(item.url)
                result.moved.insert(item.id)
                result.bytes += item.bytes
            } catch {
                // No fallback to unlink/remove, even when the volume has no Trash.
                result.failed += 1
            }
        }
        return result
    }
}
