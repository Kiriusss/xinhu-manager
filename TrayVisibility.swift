import Foundation
import Combine
import Darwin

enum TrayApp: String, CaseIterable, Hashable, Sendable {
    case verge, usage

    var bundleID: String {
        switch self {
        case .verge: "io.github.clash-verge-rev.clash-verge-rev"
        case .usage: "com.ccswitch.desktop"
        }
    }

    var title: String { self == .verge ? "Clash Verge" : "CC Switch" }
}

private enum TrayError: Error {
    case access, format, concurrent, ownership, unverified, refresh

    var message: String {
        switch self {
        case .refresh: "图标设置已保存，但未能确认菜单栏刷新。请解锁屏幕后重试。"
        case .access: "无法访问菜单栏偏好。可手动设置图标，或为本应用开启完全磁盘访问权限后重新启动。"
        case .format: "未识别系统菜单栏配置，已停止自动调整。"
        case .concurrent: "菜单栏设置刚刚发生变化，请稍后重试。"
        case .ownership: "无法确认图标的接管记录，请在「系统设置 → 菜单栏」核对。"
        case .unverified: "未能确认图标设置，请在「系统设置 → 菜单栏」核对。"
        }
    }
}

// Merge a single key over stdin so the preference service can notify MenuBarAgent.
// No other domain keys enter the payload or the process command line.
private struct TrayPreferences {
    let domain: String
    private let key = "trackedApplications"

    private func extract(_ data: Data) throws -> Data {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let value = plist[key] as? Data else { throw TrayError.access }
        return value
    }

    func read() throws -> Data {
        try extract(invoke(["export", domain, "-"]))
    }

    // Refuse to write on systems where the defaults CLI replaces the whole
    // domain instead of merging the supplied key. Probe only synthetic data.
    private static let mergesSingleKey: Bool = {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: root) }
            let file = root.appendingPathComponent("check.plist")
            let probe = Self(domain: file.deletingPathExtension().path)
            let test: [String: Any] = ["unrelated": true, probe.key: Data([1])]
            try PropertyListSerialization.data(fromPropertyList: test, format: .binary, options: 0)
                .write(to: file, options: .withoutOverwriting)
            try probe.merge(Data([2]))
            let stored = try probe.invoke(["export", probe.domain, "-"])
            let result = try PropertyListSerialization.propertyList(from: stored, format: nil) as? [String: Any]
            return result?["unrelated"] as? Bool == true && result?[probe.key] as? Data == Data([2])
        } catch { return false }
    }()

    func write(_ value: Data) throws {
        guard value.count <= 96 * 1024, Self.mergesSingleKey else { throw TrayError.format }
        try merge(value)
    }

    private func merge(_ value: Data) throws {
        let input = try PropertyListSerialization.data(fromPropertyList: [key: value], format: .binary, options: 0)
        // An anonymous stream gives the child a bounded, fully populated stdin.
        guard let stream = tmpfile() else { throw TrayError.access }
        defer { fclose(stream) }
        let handle = FileHandle(fileDescriptor: fileno(stream), closeOnDealloc: false)
        try handle.write(contentsOf: input)
        try handle.seek(toOffset: 0)
        _ = try invoke(["import", domain, "-"], input: handle)
    }

    private func invoke(_ arguments: [String], input: FileHandle = .nullDevice) throws -> Data {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        process.arguments = arguments
        process.standardInput = input
        process.standardError = FileHandle.nullDevice
        process.standardOutput = pipe
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw TrayError.access }
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
        }
        var output = Data(), buffer = [UInt8](repeating: 0, count: 16_384)
        let end = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < end {
            let size = Darwin.read(fd, &buffer, buffer.count)
            if size > 0 {
                guard output.count + size <= 8 * 1024 * 1024 else { throw TrayError.format }
                output.append(contentsOf: buffer.prefix(size))
            } else if size == 0 && !process.isRunning {
                guard process.terminationStatus == 0 else { throw TrayError.access }
                return output
            } else if size == 0 || errno == EINTR || errno == EAGAIN {
                usleep(5_000)
            } else { throw TrayError.access }
        }
        throw TrayError.access
    }
}

// Every entry consists of a location and a status. Never synthesize missing rows,
// coerce integer flags to booleans, or modify locations or unrelated fields.
private struct TrayList {
    var rows: [[String: Any]]
    var indexes: [TrayApp: Int] = [:]

    init(_ bytes: Data) throws {
        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let entries = try? PropertyListSerialization.propertyList(from: bytes, format: &format)
            as? [[String: Any]], format == .binary, entries.count.isMultiple(of: 2)
        else { throw TrayError.format }
        rows = entries
        for index in stride(from: 0, to: rows.count, by: 2) {
            let key = rows[index]
            guard key.count == 1, let label = key["bundle"] as? [String: Any], label.count == 1,
                  let id = label["_0"] as? String, !id.isEmpty,
                  let flag = rows[index + 1]["isAllowed"] as? NSNumber,
                  CFGetTypeID(flag) == CFBooleanGetTypeID() else { throw TrayError.format }
            guard let app = TrayApp.allCases.first(where: { $0.bundleID == id }) else { continue }
            guard indexes[app] == nil else { throw TrayError.format }
            indexes[app] = index + 1
        }
    }

    func data() throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: rows, format: .binary, options: 0)
    }
}

// Serial queue only. A directory lock protects read-modify-write across editions.
// A shared lock per app lasts until the last interested instance retires. One
// marker byte means we observed an allowed icon and owe a restore, even after a
// crash. The journal contains no preference data or process identifiers.
private final class TrayCoordinator: @unchecked Sendable {
    let root: URL
    let read: () throws -> Data
    let write: (Data) throws -> Void
    private var held: [TrayApp: FileHandle] = [:]
    private let refresh: TrayRefresh?
    private(set) var revision = 0
    private var expected: [TrayApp: Bool] = [:]
    private var changed = Set<TrayApp>()
    private var original: TrayAgent?
    private var manual = false
    private(set) var needsCheck = false

    init(root: URL, read: @escaping () throws -> Data, write: @escaping (Data) throws -> Void,
         refresh: TrayRefresh?) {
        self.root = root
        self.read = read
        self.write = write
        self.refresh = refresh
    }

    func reconcile(_ desired: Set<TrayApp>, manual: Bool = false) -> String {
        revision &+= 1
        needsCheck = false
        for app in TrayApp.allCases where !desired.contains(app) {
            try? held.removeValue(forKey: app)?.close()
        }
        // Keep a pending restore across rapid edits, but never replay an
        // earlier request after ownership or the desired state changes.
        expected = expected.filter { $0.value == !desired.contains($0.key) }
        changed.formIntersection(expected.keys)
        self.manual = manual
        original = refresh?.agent()
        do {
            let status = try locked(create: !desired.isEmpty) { try update(desired, dir: $0) }
            needsCheck = refresh != nil && !expected.isEmpty
            return status
        } catch {
            expected.removeAll()
            changed.removeAll()
            return (error as? TrayError ?? .access).message
        }
    }

    private func locked(create: Bool, body: (Int32) throws -> String) throws -> String {
        let path = root.path
        if create && mkdir(path, 0o700) != 0 && errno != EEXIST { throw TrayError.ownership }
        let dir = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard dir >= 0 else {
            if !create && errno == ENOENT { return "" }
            throw TrayError.ownership
        }
        defer { close(dir) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            throw TrayError.ownership
        }
        let until = ContinuousClock.now + .seconds(2)
        while flock(dir, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, ContinuousClock.now < until else { throw TrayError.concurrent }
            usleep(10_000)
        }
        return try body(dir)
    }

    private func update(_ desired: Set<TrayApp>, dir: Int32) throws -> String {
        var leases = [TrayApp: FileHandle]()
        var marked = Set<TrayApp>(), recovered = Set<TrayApp>()
        // Re-open even our shared leases to recheck the marker and preferences.
        for app in TrayApp.allCases {
            let hide = desired.contains(app)
            let options = O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (hide ? O_CREAT : 0)
            let fd = openat(dir, app.rawValue + ".lease", options, 0o600)
            guard fd >= 0 else {
                if !hide && errno == ENOENT { continue }
                throw TrayError.ownership
            }
            let lease = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1, info.st_mode & 0o077 == 0, info.st_size <= 1 else { throw TrayError.ownership }
            // A one-byte journal without a live owner means a previous
            // process may have exited between writing and refreshing.
            if hide && info.st_size == 1 && held[app] == nil && flock(fd, LOCK_EX | LOCK_NB) == 0 {
                recovered.insert(app)
            }
            if flock(fd, (hide ? LOCK_SH : LOCK_EX) | LOCK_NB) != 0 {
                if !hide && errno == EWOULDBLOCK { continue }
                throw TrayError.ownership
            }
            if info.st_size == 1 {
                var byte: UInt8 = 0
                guard pread(fd, &byte, 1, 0) == 1, byte == 1 else { throw TrayError.ownership }
                marked.insert(app)
            }
            if hide || marked.contains(app) { leases[app] = lease }
        }
        guard !leases.isEmpty else { return "" }
        let original = try read()
        var list = try TrayList(original)
        var missing = [String]()
        var changes = Set<TrayApp>()
        for (app, lease) in leases {
            guard let index = list.indexes[app] else {
                missing.append(app.title)
                continue
            }
            let hide = desired.contains(app)
            if (list.rows[index]["isAllowed"] as? Bool) == hide {
                list.rows[index]["isAllowed"] = !hide
                changes.insert(app)
            } else if hide {
                // Already hidden by the user or by another instance.
                held[app] = lease
            } else {
                try clear(lease)
            }
        }
        if !changes.isEmpty {
            let updated = try list.data()
            guard try read() == original else { throw TrayError.concurrent }
            // Persist recovery intent before invoking defaults. A failed read-back
            // leaves the marker intact so the next launch can retry safely.
            for app in changes.intersection(desired).subtracting(marked) {
                guard let lease = leases[app] else { throw TrayError.ownership }
                var byte: UInt8 = 1
                guard pwrite(lease.fileDescriptor, &byte, 1, 0) == 1 else { throw TrayError.ownership }
                try lease.synchronize()
            }
            // A rejected write must not leave an obligation to show an icon
            // that the user might subsequently hide on their own.
            let written = (try? write(updated)) != nil
            let observed = try read()
            if observed != updated {
                let latest = try TrayList(observed)
                for app in changes.intersection(desired).subtracting(marked) {
                    if let index = latest.indexes[app], latest.rows[index]["isAllowed"] as? Bool == true,
                       let lease = leases[app] { try clear(lease) }
                }
                throw written ? TrayError.unverified : TrayError.access
            }
            for app in changes {
                guard let lease = leases[app] else { throw TrayError.ownership }
                if desired.contains(app) { held[app] = lease }
                else { try clear(lease) }
            }
        }
        changed.formUnion(changes)
        changed.formUnion(recovered.intersection(list.indexes.keys))
        for app in leases.keys where list.indexes[app] != nil {
            if changes.contains(app) || (desired.contains(app) && (manual || marked.contains(app))) {
                expected[app] = !desired.contains(app)
            }
        }
        if !missing.isEmpty { return "未找到 \(missing.sorted().joined(separator: "、")) 的菜单栏记录，请先打开原应用。" }
        return ""
    }

    // Give macOS a chance to consume its notification. A newer reconcile
    // supersedes this pass. No timer or polling loop survives a completed pass.
    func check(exiting: Bool = false) -> String {
        guard needsCheck, let refresh else { return "" }
        needsCheck = false
        let fallback = manual || !changed.isEmpty
        func done() -> String {
            expected.removeAll()
            changed.removeAll()
            return ""
        }
        guard let agent = refresh.agent() else { return fallback ? TrayError.refresh.message : done() }
        let state = exiting ? TrayDisplay.unknown : refresh.inspect(agent, expected)
        switch state {
        case .matched: return done()
        case .inactive:
            // Retry the verified change on the next launch notification.
            // Do not schedule a timer while both apps are closed.
            return ""
        case .unknown where !fallback: return done()
        default: break
        }
        // Another edition or macOS may already have reloaded the renderer.
        guard agent == original else { return state == .mismatch ? TrayError.refresh.message : done() }
        do {
            var sent = false
            _ = try locked(create: false) { _ in
                let latest = try TrayList(read())
                for (app, visible) in expected {
                    guard let index = latest.indexes[app],
                          latest.rows[index]["isAllowed"] as? Bool == visible else { throw TrayError.concurrent }
                }
                if refresh.agent() == agent {
                    guard refresh.reload(agent) else { throw TrayError.refresh }
                    sent = true
                }
                return ""
            }
            if sent && !exiting {
                // No directory lock during relaunch. Verify the new instance
                // and (when readable) its icons without sending a second signal.
                let deadline = ContinuousClock.now + .seconds(2)
                repeat {
                    if let replacement = refresh.agent(), replacement != agent {
                        refresh.waitForLayout()
                        if refresh.inspect(replacement, expected) == .mismatch { throw TrayError.refresh }
                        return done()
                    }
                    usleep(80_000)
                } while ContinuousClock.now < deadline
                throw TrayError.refresh
            }
            return done()
        } catch {
            return (error as? TrayError ?? .access).message
        }
    }

    private func clear(_ lease: FileHandle) throws {
        try lease.truncate(atOffset: 0)
        try lease.synchronize()
    }
}

@MainActor
final class TrayVisibility: ObservableObject {
    @Published private(set) var message = ""
    var needsAccess: Bool { message == TrayError.access.message }
    private let queue = DispatchQueue(label: "xinhu.tray.visibility")
    private let coordinator: TrayCoordinator
    private var serial = 0

    init() {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/XinhuManager-Tray", isDirectory: true)
        let store = TrayPreferences(domain: NSHomeDirectory() +
            "/Library/Group Containers/group.com.apple.controlcenter/Library/Preferences/group.com.apple.controlcenter")
        coordinator = TrayCoordinator(root: root, read: store.read, write: store.write, refresh: .system)
    }

    #if TRAY_TESTING
    init(root: URL, read: @escaping () throws -> Data, write: @escaping (Data) throws -> Void,
         refresh: TrayRefresh? = nil) {
        coordinator = TrayCoordinator(root: root, read: read, write: write, refresh: refresh)
    }
    static func fixture(in root: URL) -> TrayVisibility {
        let store = TrayPreferences(domain: root.appendingPathComponent("fixture").path)
        return TrayVisibility(root: root.appendingPathComponent("locks"), read: store.read, write: store.write)
    }
    func waitForUpdate() { queue.sync {} }
    func checkNow() -> String { queue.sync { coordinator.check() } }
    #endif

    func apply(_ desired: Set<TrayApp>, manual: Bool = false) {
        serial &+= 1
        let token = serial
        queue.async { [weak self, queue, coordinator] in
            let status = coordinator.reconcile(desired, manual: manual)
            Task { @MainActor in
                if self?.serial == token { self?.message = status }
            }
            guard coordinator.needsCheck else { return }
            let revision = coordinator.revision
            queue.asyncAfter(deadline: .now() + .seconds(2)) { [weak self, coordinator] in
                guard revision == coordinator.revision else { return }
                let issue = coordinator.check()
                guard !issue.isEmpty else { return }
                Task { @MainActor in
                    if self?.serial == token { self?.message = issue }
                }
            }
        }
    }

    // NSApplication will not wait for an asynchronous restore on termination.
    func restore() {
        serial &+= 1
        message = queue.sync {
            let status = coordinator.reconcile([])
            let issue = coordinator.check(exiting: true)
            return issue.isEmpty ? status : issue
        }
    }
}
