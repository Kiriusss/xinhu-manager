import Darwin
import Foundation
import SystemConfiguration

/// A one-shot snapshot. No controller credentials, nodes or connection lists.
struct VergeStatus: Sendable {
    let systemProxy: Bool?
    let tun: Bool?
    let tunDevice: String?
    let port: Int?
    let mode: String?
    let version: String?
    let up, down, upTotal, downTotal: Int64?

    static func load() -> Self {
        let proxy = SCDynamicStoreCopyProxies(nil) as? [String: Any]
        let enabled = proxy.map { settings in
            ["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"]
                .contains { (settings[$0] as? NSNumber)?.boolValue == true }
        }
        guard let core = VergeCore() else { return snapshot(systemProxy: enabled) }
        return snapshot(systemProxy: enabled, config: core.get(.configs),
                        build: core.get(.version), traffic: core.get(.traffic))
    }

    static func snapshot(systemProxy: Bool?, config: Data? = nil, build: Data? = nil,
                         traffic: Data? = nil) -> Self {
        // Decode only the general settings used in this panel.
        struct General: Decodable {
            struct Tun: Decodable { let enable: Bool?; let device: String? }
            let tun: Tun?
            let mode: String?
            let port: Int?
            enum CodingKeys: String, CodingKey { case tun, mode, port = "mixed-port" }
        }
        struct Build: Decodable { let version: String? }
        struct Traffic: Decodable { let up, down, upTotal, downTotal: Int64? }
        let decoder = JSONDecoder()
        let g = config.flatMap { try? decoder.decode(General.self, from: $0) }
        let v = build.flatMap { try? decoder.decode(Build.self, from: $0) }?.version
        let t = traffic.flatMap { try? decoder.decode(Traffic.self, from: $0) }
        let mode = g?.mode?.lowercased()
        func valid(_ n: Int64?) -> Int64? { n.flatMap { $0 >= 0 ? $0 : nil } }
        return Self(systemProxy: systemProxy, tun: g?.tun?.enable,
                    tunDevice: g?.tun?.device.flatMap { $0.isEmpty ? nil : $0 },
                    port: g?.port.flatMap { (1...65535).contains($0) ? $0 : nil },
                    mode: mode.flatMap { ["rule", "global", "direct"].contains($0) ? $0 : nil },
                    version: v.flatMap { $0.range(of: #"^[a-zA-Z0-9._+\-]{1,48}\z"#, options: .regularExpression) != nil ? $0 : nil },
                    up: valid(t?.up), down: valid(t?.down), upTotal: valid(t?.upTotal), downTotal: valid(t?.downTotal))
    }
}

struct VergeCore {
    enum Endpoint: String { case version, configs, traffic }
    enum Request {
        case read(Endpoint)
        case tun(Bool)

        var http: String {
            let common = "HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n"
            switch self {
            case .read(let endpoint):
                return "GET /\(endpoint.rawValue) " + common + "\r\n"
            case .tun(let enabled):
                // Leave stack, routes, DNS and all other listener settings intact.
                let body = "{\"tun\":{\"enable\":\(enabled)}}"
                return "PATCH /configs " + common + "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n" + body
            }
        }
    }
    private let path: String
    // /traffic streams one JSON line per second. Share one deadline across all three GETs.
    private let deadline: ContinuousClock.Instant

    init?(timeout: Duration = .milliseconds(1350)) {
        deadline = .now + timeout
        let uid = geteuid()
        let base = "/private/var/run/clash-verge-service"
        let user = "\(base)/users/\(uid)"
        let socket = "\(user)/verge-mihomo.sock"
        func safe(_ path: String, _ type: mode_t, _ owner: uid_t, _ mask: mode_t) -> Bool {
            var info = stat()
            return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == type
                && info.st_uid == owner && info.st_mode & mask == 0
        }
        guard safe(base, S_IFDIR, 0, 0o022), safe(base + "/users", S_IFDIR, 0, 0o022),
              safe(user, S_IFDIR, uid, 0o077), safe(socket, S_IFSOCK, uid, 0o077) else { return nil }
        path = socket
    }

    func get(_ endpoint: Endpoint) -> Data? { exchange(.read(endpoint)) }

    /// A 204 only acknowledges the request. Verify the running device separately.
    func setTun(_ enabled: Bool) -> Bool { exchange(.tun(enabled)) != nil }

    private func exchange(_ operation: Request) -> Data? {
        guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var one: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0
        else { return nil }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 || (errno == EINPROGRESS && ready(fd, Int16(POLLOUT))) else { return nil }
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == 0 || uid == geteuid() else { return nil }

        // A close-delimited HTTP/1.0 response avoids chunk framing on the local stream.
        let request = operation.http
        guard request.withCString({ send(fd, $0, request.utf8.count, 0) }) == request.utf8.count else { return nil }
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        let separator = Data("\r\n\r\n".utf8)
        var body: Int?
        while bytes.count < 65536 && ready(fd, Int16(POLLIN)) {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n < 0 && [EINTR, EAGAIN].contains(errno) { continue }
            if n == 0 { return body.map { bytes.subdata(in: $0..<bytes.count) } }
            guard n > 0 else { return nil }
            bytes.append(contentsOf: buffer.prefix(n))
            if body == nil, let split = bytes.range(of: separator) {
                if case .tun = operation {
                    guard bytes.starts(with: "HTTP/1.0 204 ".utf8) || bytes.starts(with: "HTTP/1.1 204 ".utf8)
                    else { return nil }
                    return Data()
                }
                guard bytes.starts(with: "HTTP/1.0 200 ".utf8) || bytes.starts(with: "HTTP/1.1 200 ".utf8)
                else { return nil }
                body = split.upperBound
            }
            if case .read(.traffic) = operation, let body, let end = bytes[body...].firstIndex(of: 10) {
                return bytes.subdata(in: body..<end)
            }
        }
        return nil
    }

    private func ready(_ fd: Int32, _ event: Int16) -> Bool {
        var item = pollfd(fd: fd, events: event, revents: 0)
        while !Task.isCancelled {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return false }
            let c = remaining.components
            let ms = c.seconds * 1000 + c.attoseconds / 1_000_000_000_000_000
            let n = poll(&item, 1, Int32(min(ms + 1, 100)))
            if n > 0 { return item.revents & (event | Int16(POLLHUP)) != 0 }
            if n < 0 && errno != EINTR { return false }
        }
        return false
    }
}

enum VergeSwitch: String, CaseIterable, Sendable {
    case proxy, tun
    var title: String { self == .proxy ? "系统代理" : "TUN 模式" }
}

struct VergeChange: Equatable, Sendable {
    let key: VergeSwitch
    let target: Bool
}

/// A quick /configs read. Do not wait for a traffic sample to present the menu.
struct VergeFlags: Equatable, Sendable {
    var proxy: Bool?
    var tun: Bool?
    var port: Int?
    var device: String?
    var foreign = false

    subscript(key: VergeSwitch) -> Bool? { key == .proxy ? proxy : tun }

    func hint(_ key: VergeSwitch) -> String {
        if key == .proxy && foreign { return "检测到其他系统代理，请在原应用中确认。" }
        guard let value = self[key] else { return "请检查 Clash Verge 和内核是否正在运行。" }
        let scope = key == .tun ? "直接切换 Mihomo，重载配置后可能复原。" : "仅切换当前网络的本机代理，可能中断现有连接。"
        return (value ? "关闭" : "开启") + key.title + "。" + scope
    }

    static func load() -> Self {
        let core = VergeCore(timeout: .milliseconds(220))
        return read(config: core?.get(.configs), settings: SCDynamicStoreCopyProxies(nil) as? [String: Any])
    }

    static func read(config: Data?, settings: [String: Any]?) -> Self {
        let status = VergeStatus.snapshot(systemProxy: nil, config: config)
        var result = Self(tun: status.tun, port: status.port, device: status.tunDevice)
        guard let settings, let port = status.port else { return result }
        func enabled(_ name: String) -> Bool { (settings[name] as? NSNumber)?.boolValue == true }
        let active = ["HTTP", "HTTPS", "SOCKS"].filter { enabled($0 + "Enable") }
        guard !enabled("ProxyAutoConfigEnable"), !enabled("ProxyAutoDiscoveryEnable"),
              active.allSatisfy({ service in
                  guard let host = settings[service + "Proxy"] as? String,
                        let proxyPort = settings[service + "Port"] as? NSNumber else { return false }
                  return ["127.0.0.1", "localhost", "::1"].contains(host.lowercased()) && proxyPort.intValue == port
              }) else {
            result.foreign = true
            return result
        }
        result.proxy = !active.isEmpty
        return result
    }

    func confirms(_ change: VergeChange) -> Bool {
        guard self[change.key] == change.target else { return false }
        guard change.key == .tun, change.target else { return true }
        guard let device, device.hasPrefix("utun"), !device.utf8.contains(0) else { return false }
        return if_nametoindex(device) > 0
    }
}

extension VergeFlags {
    static func proxyGuard(in data: Data) -> Bool? {
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        let key = "enable_proxy_guard:"
        let values = lines.filter { $0.hasPrefix(key) }
        guard values.count == 1, let line = values.first else { return nil }
        let token = line.dropFirst(key.count).prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces)
        return Bool(token)
    }
}
