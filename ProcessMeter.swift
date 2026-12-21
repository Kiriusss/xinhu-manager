import AppKit
import Darwin

struct ProcessRow: Identifiable, Sendable, Equatable {
    let id: String
    let pid: Int32
    let name, user: String
    /// Interval CPU usage. A single saturated CPU is 100%; parallel apps can exceed it.
    let cpu: Double?
    let memory, resident: UInt64
    let memoryIsFootprint: Bool
    let readBps, writeBps: Double?
    let canQuit: Bool
    let startMicros: UInt64
    fileprivate let bundleID: String?
}

private func regularApplication(_ app: NSRunningApplication) -> String? {
    guard app.activationPolicy == .regular, !app.isTerminated, app.isFinishedLaunching,
          app.processIdentifier > 1, app.processIdentifier != getpid(),
          let identifier = app.bundleIdentifier, !identifier.isEmpty,
          identifier != Bundle.main.bundleIdentifier,
          !["com.apple.finder", "com.apple.dock", "com.apple.systemuiserver",
            "com.apple.loginwindow", "com.apple.controlcenter", "local.kirius.xinhu-manager",
            "app.qingjian.inputmethod"].contains(identifier.lowercased()),
          let url = app.bundleURL, url.pathExtension == "app",
          !url.path.hasPrefix("/System/Library/") else { return nil }
    return identifier
}

@MainActor
func requestProcessQuit(_ row: ProcessRow) throws {
    guard row.canQuit, let original = row.bundleID,
          let app = NSRunningApplication(processIdentifier: row.pid),
          app.processIdentifier == row.pid, regularApplication(app) == original,
          HXProcessCheckOwner(row.pid, row.startMicros) != 0, !app.isTerminated else {
        throw NSError(domain: "XinhuManager.Process", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "应用已变更、退出或不允许操作，请刷新进程列表。"])
    }
    guard app.terminate() else {
        throw NSError(domain: "XinhuManager.Process", code: 2,
                      userInfo: [NSLocalizedDescriptionKey: "应用未接受退出请求，请在应用内检查。"])
    }
}

actor ProcessMeter {
    private struct Counter {
        let startMicros: UInt64
        let cpu: Double
        let read, write: UInt64?
    }
    private struct Fallback {
        let cpu: Double
        let resident: UInt64
    }
    private var previous: [Int32: Counter] = [:]
    private var previousTime: TimeInterval = 0
    private var users: [uid_t: String] = [:]

    private func username(_ uid: uid_t) -> String {
        if let cached = users[uid] { return cached }
        var entry = passwd()
        var found: UnsafeMutablePointer<passwd>?
        let name = withUnsafeTemporaryAllocation(of: CChar.self, capacity: 4096) { bytes -> String in
            if getpwuid_r(uid, &entry, bytes.baseAddress!, bytes.count, &found) == 0,
               found != nil, let raw = entry.pw_name, let text = String(validatingCString: raw) {
                return text
            }
            return String(uid)
        }
        users[uid] = name
        return name
    }

    // macOS restricts rusage for some daemons such as WindowServer. Ask the
    // bundled ps only for their numeric counters. Never collect argv or env.
    private static func systemCounters(_ ids: [String]) -> [Int32: Fallback] {
        guard !ids.isEmpty else { return [:] }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-p", ids.joined(separator: ","), "-o", "pid=,time=,rss="]
        task.environment = ["LC_ALL": "C"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardInput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return [:] }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        var result: [Int32: Fallback] = [:]
        for line in String(decoding: output, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 3, let pid = Int32(fields[0]), let kib = UInt64(fields[2]),
                  kib <= UInt64.max / 1024 else { continue }
            let time = fields[1].split(separator: ":")
            guard time.count == 2, let minutes = Double(time[0]), let seconds = Double(time[1]) else { continue }
            result[pid] = Fallback(cpu: 60 * minutes + seconds, resident: kib * 1024)
        }
        return result
    }

    func sample() -> [ProcessRow] {
        let timestamp = ProcessInfo.processInfo.systemUptime
        var count = 0
        guard !Task.isCancelled, let buffer = HXProcessSnapshot(&count) else { return [] }
        defer { HXProcessFree(buffer) }
        let rows = UnsafeBufferPointer(start: buffer, count: count)
        let missing = rows.compactMap { $0.cpuSeconds < 0 ? String($0.pid) : nil }
        let extra = Self.systemCounters(missing)
        guard !Task.isCancelled else { return [] }

        var apps: [Int32: (name: String?, identifier: String)] = [:]
        for app in NSWorkspace.shared.runningApplications {
            if let identifier = regularApplication(app) {
                apps[app.processIdentifier] = (app.localizedName, identifier)
            }
        }
        let elapsed = timestamp - previousTime
        let comparable = elapsed >= 0.10 && elapsed <= 30
        var next = [Int32: Counter]()
        var output: [ProcessRow] = []
        next.reserveCapacity(count)
        output.reserveCapacity(count)
        for row in rows {
            let native = row.cpuSeconds >= 0
            let fallback = native ? nil : extra[row.pid]
            if !native && fallback == nil { continue }
            let counter = Counter(startMicros: row.startMicros, cpu: fallback?.cpu ?? row.cpuSeconds,
                                  read: native ? row.diskRead : nil, write: native ? row.diskWrite : nil)
            next[row.pid] = counter
            var cpu, read, write: Double?
            if comparable, let last = previous[row.pid], last.startMicros == counter.startMicros,
               native == (last.read != nil) {
                if counter.cpu >= last.cpu { cpu = (counter.cpu - last.cpu) * 100 / elapsed }
                if let old = last.read, row.diskRead >= old { read = Double(row.diskRead - old) / elapsed }
                if let old = last.write, row.diskWrite >= old { write = Double(row.diskWrite - old) / elapsed }
            }
            let app = apps[row.pid]
            let fallbackName: String = withUnsafeBytes(of: row.name) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            let name: String = app.flatMap { $0.name } ?? fallbackName
            let resident = fallback?.resident ?? row.resident
            let canQuit = app != nil && row.uid == getuid() && HXProcessCheckOwner(row.pid, row.startMicros) != 0
            output.append(ProcessRow(id: "\(row.pid)-\(row.startMicros)", pid: row.pid,
                                     name: name.isEmpty ? "PID \(row.pid)" : name, user: username(row.uid),
                                     cpu: cpu, memory: row.footprint > 0 ? row.footprint : resident,
                                     resident: resident, memoryIsFootprint: row.footprint > 0,
                                     readBps: read, writeBps: write, canQuit: canQuit,
                                     startMicros: row.startMicros, bundleID: app?.identifier))
        }
        previousTime = timestamp
        previous = next
        return output
    }
}
