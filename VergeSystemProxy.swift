import Foundation
import SystemConfiguration

/// Change only the three enable bits on the current service. Keep the user's
/// endpoints, exclusions, PAC URL and all other network services untouched.
enum VergeSystemProxy {
    enum Failure: LocalizedError {
        case service, conflict, authentication, changed, denied, timeout, rollback
        var errorDescription: String? {
            switch self {
            case .service: "无法确定当前主网络服务，请检查网络连接。"
            case .conflict: "网络配置与 Clash Verge 不匹配，或已开启自动代理。请先在 Clash Verge 中配置系统代理。"
            case .authentication: "无法确认代理免认证，请检查系统代理配置。"
            case .changed: "网络状态发生变化，请刷新后重试。"
            case .denied: "系统未允许更改代理，请检查网络设置和管理员权限。"
            case .timeout: "系统代理操作超时，请检查网络设置。"
            case .rollback: "无法确认系统代理已恢复，请在系统设置中检查 HTTP、HTTPS 和 SOCKS。"
            }
        }
    }

    enum Kind: String, CaseIterable {
        case http = "HTTP", https = "HTTPS", socks = "SOCKS"
        var option: String {
            switch self {
            case .http: "webproxy"
            case .https: "securewebproxy"
            case .socks: "socksfirewallproxy"
            }
        }
    }

    struct State: Equatable {
        let id, name: String
        var saved, active: Set<Kind>
    }

    static func validate(port: Int) throws {
        _ = try checked(port)
    }

    static func setEnabled(_ target: Bool, port: Int) throws {
        let original = try checked(port)
        try apply(target, original: original, read: { try current(port) }) { kind, enabled in
            _ = try run(["-set" + kind.option + "state", original.name, enabled ? "on" : "off"])
        }
    }

    private static func checked(_ port: Int) throws -> State {
        let state = try current(port)
        guard state.saved == state.active else { throw Failure.changed }
        for kind in Kind.allCases {
            let info = try run(["-get" + kind.option, state.name])
            guard info.split(whereSeparator: \.isNewline).contains("Authenticated Proxy Enabled: 0")
            else { throw Failure.authentication }
        }
        guard try current(port) == state else { throw Failure.changed }
        return state
    }

    static func flags(_ dict: [String: Any], port: Int, saved: Bool) throws -> Set<Kind> {
        func enabled(_ key: String) throws -> Bool {
            guard let value = dict[key] else { return false }
            guard let n = value as? Int, n == 0 || n == 1 else { throw Failure.conflict }
            return n == 1
        }
        guard (1...65535).contains(port), try !enabled("ProxyAutoConfigEnable"),
              try !enabled("ProxyAutoDiscoveryEnable") else { throw Failure.conflict }
        var result = Set<Kind>()
        for kind in Kind.allCases {
            let key = kind.rawValue
            if try enabled(key + "Enable") { result.insert(kind) }
            // Disabled endpoints can be omitted from the effective proxy dictionary.
            guard saved || result.contains(kind) else { continue }
            guard let host = dict[key + "Proxy"] as? String,
                  ["127.0.0.1", "::1", "localhost"].contains(host.lowercased()),
                  dict[key + "Port"] as? Int == port else { throw Failure.conflict }
            guard dict[key + "User"] == nil, dict[key + "Password"] == nil else { throw Failure.authentication }
        }
        return result
    }

    private static func current(_ port: Int) throws -> State {
        let ids = Set(["IPv4", "IPv6"].compactMap { family -> String? in
            let key = "State:/Network/Global/" + family
            let info = SCDynamicStoreCopyValue(nil, key as CFString) as? [String: Any]
            return info?["PrimaryService"] as? String
        })
        guard ids.count == 1, let id = ids.first,
              let prefs = SCPreferencesCreate(nil, "XinhuManager" as CFString, nil),
              let service = SCNetworkServiceCopy(prefs, id as CFString), SCNetworkServiceGetEnabled(service),
              let name = SCNetworkServiceGetName(service) as String?, !name.isEmpty, !name.hasPrefix("-"),
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              let proxy = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies),
              SCNetworkProtocolGetEnabled(proxy),
              let saved = SCNetworkProtocolGetConfiguration(proxy) as? [String: Any],
              let active = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { throw Failure.service }
        return try State(id: id, name: name, saved: flags(saved, port: port, saved: true),
                         active: flags(active, port: port, saved: false))
    }

    /// Allow configd a short propagation delay. Roll back attempted bits in
    /// reverse order, including a command that failed after applying a change.
    static func apply(_ target: Bool, original: State, read: () throws -> State,
                      write: (Kind, Bool) throws -> Void) throws {
        guard original.saved == original.active else { throw Failure.changed }
        func confirm(_ expected: State) throws {
            let deadline = ContinuousClock.now + .milliseconds(700)
            while try read() != expected {
                guard ContinuousClock.now < deadline else { throw Failure.changed }
                Thread.sleep(forTimeInterval: 0.04)
            }
        }
        var expected = original
        var attempted = [Kind]()
        do {
            for kind in Kind.allCases where original.saved.contains(kind) != target {
                guard try read() == expected else { throw Failure.changed }
                attempted.append(kind)
                try write(kind, target)
                if target { expected.saved.insert(kind) } else { expected.saved.remove(kind) }
                expected.active = expected.saved
                try confirm(expected)
            }
        } catch {
            guard !attempted.isEmpty else { throw error }
            for kind in attempted.reversed() {
                guard let now = try? read(), now.id == original.id, now.name == original.name
                else { throw Failure.rollback }
                if now.saved.contains(kind) == target { try? write(kind, !target) }
            }
            do { try confirm(original) } catch { throw Failure.rollback }
            throw error
        }
    }

    private static func run(_ arguments: [String]) throws -> String {
        let process = Process(), output = Pipe(), done = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/usr/sbin:/bin:/sbin", "LANG": "C", "LC_ALL": "C"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = output
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { throw Failure.denied }
        if done.wait(timeout: .now() + 2) == .timedOut {
            if process.isRunning { process.terminate() }
            if done.wait(timeout: .now() + 0.25) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                _ = done.wait(timeout: .now() + 0.25)
            }
            throw Failure.timeout
        }
        guard process.terminationStatus == 0 else { throw Failure.denied }
        return String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
    }
}
