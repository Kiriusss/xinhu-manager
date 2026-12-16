import Darwin
import Foundation

/// Counts cover the sockets currently attributed to this PID, including loopback.
/// A disappearing socket can reduce either counter. Such an interval has no rate.
struct ProcessTraffic: Sendable, Equatable {
    let startMicros: UInt64
    let downBps, upBps: Double?
    let received, sent: UInt64
}

struct TrafficFlow: Identifiable, Sendable, Equatable {
    let id: String
    let transport, local, remote, state, interface: String
    let received, sent: UInt64?
    let rttMS: Double?
}

/// No resident timer or child. Call sample() only while viewing processes, and
/// request endpoints only for the process whose details the user has opened.
actor NetworkMeter {
    private(set) var issue: String?
    private(set) var connectionIssue: String?
    private var last: [Int32: TrafficCounter] = [:]
    private var lastTime: TimeInterval = 0
    private var sequence = 0
    private var detailSequence = 0

    func reset() {
        sequence &+= 1
        detailSequence &+= 1
        last.removeAll()
        lastTime = 0
        issue = nil
        connectionIssue = nil
    }

    func sample() async -> [Int32: ProcessTraffic] {
        guard !Task.isCancelled else { return [:] }
        sequence &+= 1
        let ticket = sequence
        let snapshot = await NetTop.read()
        guard !Task.isCancelled, ticket == sequence else { return [:] }
        guard let snapshot, !snapshot.counters.isEmpty else {
            last.removeAll()
            issue = "暂时无法读取进程流量"
            return [:]
        }
        issue = nil
        let dt = snapshot.time - lastTime
        var rows: [Int32: ProcessTraffic] = [:]
        rows.reserveCapacity(snapshot.counters.count)
        for (pid, current) in snapshot.counters {
            let prior = last[pid]
            let matched = prior?.identity == current.identity && (0.1...15).contains(dt)
            func rate(_ now: UInt64, _ old: UInt64?) -> Double? {
                guard matched, let old, now >= old else { return nil }
                return Double(now - old) / dt
            }
            rows[pid] = ProcessTraffic(startMicros: current.identity,
                                       downBps: rate(current.rx, prior?.rx), upBps: rate(current.tx, prior?.tx),
                                       received: current.rx, sent: current.tx)
        }
        last = snapshot.counters
        lastTime = snapshot.time
        return rows
    }

    func connections(_ pid: Int32, startMicros: UInt64) async -> [TrafficFlow] {
        guard !Task.isCancelled else { return [] }
        detailSequence &+= 1
        let ticket = detailSequence
        guard pid > 0, startMicros > 0 else {
            connectionIssue = "这个进程没有可用的连接信息"
            return []
        }
        let snapshot = await NetTop.read(pid: pid, startMicros: startMicros)
        guard !Task.isCancelled, ticket == detailSequence else { return [] }
        guard let snapshot else {
            connectionIssue = "无法读取连接，进程可能已退出"
            return []
        }
        connectionIssue = nil
        return snapshot.flows
    }
}

private struct TrafficCounter: Sendable {
    let identity: UInt64
    let rx, tx: UInt64
}

private struct NetTop: Sendable {
    let time = ProcessInfo.processInfo.systemUptime
    var counters: [Int32: TrafficCounter] = [:]
    var flows: [TrafficFlow] = []

    // A PID can be reused while the list is paused. Match the selected row
    // both before starting nettop and after it returns.
    static func read(pid: Int32? = nil, startMicros: UInt64? = nil) async -> NetTop? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                guard pid.map(HXProcessStartMicros) == startMicros,
                      let bytes = capture(pid: pid),
                      pid.map(HXProcessStartMicros) == startMicros else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: parse(bytes, pid: pid))
            }
        }
    }

    // One local CSV snapshot. -n suppresses DNS lookups, -x requests byte
    // counters, -P keeps endpoints out of the global process sample entirely.
    private static func capture(pid: Int32?) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        var args = ["-n", "-x", "-L", "1"]
        if let pid {
            args += ["-p", String(pid), "-J", "interface,state,bytes_in,bytes_out,rtt_avg"]
        } else {
            args += ["-P", "-J", "bytes_in,bytes_out"]
        }
        process.arguments = args
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = pipe
        do { try process.run() } catch { return nil }

        let input = pipe.fileHandleForReading
        defer { try? input.close() }
        // Keep the read off the Swift cooperative pool. Bound both residence
        // time and memory if a system utility behaves unexpectedly.
        let timeout = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2, execute: timeout)
        defer { timeout.cancel() }
        var data = Data()
        do {
            while let part = try input.read(upToCount: 65_536), !part.isEmpty {
                guard data.count + part.count <= 4 * 1024 * 1024 else {
                    if process.isRunning { process.terminate() }
                    return nil
                }
                data.append(part)
            }
        } catch {
            if process.isRunning { process.terminate() }
            return nil
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return data
    }

    static func parse(_ bytes: Data, pid: Int32?) -> NetTop? {
        let lines = String(decoding: bytes, as: UTF8.self).split(whereSeparator: \.isNewline)
        guard let header = lines.first else { return nil }
        let columns = header.split(separator: ",", omittingEmptySubsequences: false)
        guard let rx = columns.firstIndex(of: "bytes_in"), let tx = columns.firstIndex(of: "bytes_out") else { return nil }
        let iface = columns.firstIndex(of: "interface")
        let state = columns.firstIndex(of: "state")
        let rtt = columns.firstIndex(of: "rtt_avg")
        if pid != nil && (iface == nil || state == nil) { return nil }

        var snapshot = NetTop()
        var reading = false
        var instances: [String: Int] = [:]
        for line in lines.dropFirst() {
            let fields = line.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count >= columns.count else { reading = false; continue }
            // Some process names contain a comma. Only the first column is
            // free-form; find the counter columns relative to the right edge.
            let extra = fields.count - columns.count
            let name = extra == 0 ? fields[0] : fields[0...extra].joined(separator: ",")[...]
            let incoming = UInt64(fields[extra + rx])
            let outgoing = UInt64(fields[extra + tx])
            if let dot = name.lastIndex(of: "."), let owner = Int32(name[name.index(after: dot)...]),
               !name.contains("<->") {
                reading = pid == owner
                if pid == nil, owner > 0, let incoming, let outgoing {
                    let identity = HXProcessStartMicros(owner)
                    guard identity != 0 else { continue }
                    snapshot.counters[owner] = TrafficCounter(identity: identity, rx: incoming, tx: outgoing)
                }
                continue
            }

            guard reading, let pid, let iface, let state,
                  let separator = name.firstIndex(of: " ") else { continue }
            let proto = name[..<separator].uppercased()
            guard ["TCP4", "TCP6", "UDP4", "UDP6"].contains(proto) else { continue }
            let endpoints = name[name.index(after: separator)...].components(separatedBy: "<->")
            guard endpoints.count == 2 else { continue }
            let device = String(fields[extra + iface])
            let key = "\(pid)|\(name)|\(device)"
            let index = instances[key, default: 0]
            instances[key] = index + 1
            let delay = rtt.flatMap { fields[extra + $0].split(separator: " ").first }.flatMap { Double($0) }
            let flow = TrafficFlow(id: "\(key)|\(index)", transport: proto,
                                   local: endpoint(endpoints[0]), remote: endpoint(endpoints[1]),
                                   state: label(fields[extra + state], udp: proto.hasPrefix("UDP")),
                                   interface: device.isEmpty ? "—" : device,
                                   received: incoming, sent: outgoing, rttMS: delay)
            snapshot.flows.append(flow)
        }

        // Keep live flows above listeners, then show busy sockets first.
        snapshot.flows.sort { a, b in
            let x = (a.state == "已建立" ? 1 : 0, Double(a.received ?? 0) + Double(a.sent ?? 0))
            let y = (b.state == "已建立" ? 1 : 0, Double(b.received ?? 0) + Double(b.sent ?? 0))
            return x == y ? a.id < b.id : x > y
        }
        return snapshot
    }

    // nettop prints IPv4:port and IPv6.port. Keep a scope like %en0 intact.
    private static func endpoint(_ raw: String) -> String {
        let value = raw.trimmingCharacters(in: .whitespaces)
        guard let dot = value.lastIndex(of: ".") else { return value }
        let host = value[..<dot]
        let port = value[value.index(after: dot)...]
        if host == "*" { return "*:\(port)" }
        guard host.contains(":"), !host.hasPrefix("["), port == "*" || UInt16(port) != nil else { return value }
        return "[\(host)]:\(port)"
    }

    private static func label(_ raw: Substring, udp: Bool) -> String {
        switch raw {
        case "Established": "已建立"
        case "Listen": "监听"
        case "SynSent", "SynRecv", "SynReceived": "连接中"
        case "CloseWait": "等待关闭"
        case "LastAck": "等待确认"
        case "Closing", "FinWait1", "FinWait2": "关闭中"
        case "TimeWait": "等待释放"
        case "Closed": "已关闭"
        case "": udp ? "无连接" : "—"
        default: String(raw)
        }
    }
}
