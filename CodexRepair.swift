import Foundation
import Combine
import SystemConfiguration

/// Only these fields cross the Rust boundary. No provider credentials or TOML text.
struct CodexProxyConfig: Decodable, Sendable {
    let enabled: Bool
    let revision: String
    let backup: String?

    @concurrent static func access(in directory: URL, revision: String = "") async throws -> Self {
        try Task.checkCancellation()
        guard directory.isFileURL, !directory.path.utf8.contains(0), !revision.utf8.contains(0)
        else { throw ConfigFailure(code: -2) }
        var buffer = [UInt8](repeating: 0, count: 2048)
        let size = buffer.withUnsafeMutableBufferPointer {
            HXCodexProxy(directory.path, revision, $0.baseAddress, $0.count)
        }
        guard size > 0, size <= buffer.count else { throw ConfigFailure(code: size) }
        guard let config = try? JSONDecoder().decode(Self.self, from: Data(buffer.prefix(Int(size)))),
              !config.revision.isEmpty else { throw ConfigFailure(code: -7) }
        return config
    }

    private struct ConfigFailure: LocalizedError {
        let code: Int32
        var errorDescription: String? {
            switch code {
            case -1: "未找到 ~/.codex/config.toml。请先在桌面端使用 Codex，再读取配置。"
            case -2: "请检查配置目录和文件的权限。为保护原文件，无法处理链接或不安全的路径。"
            case -3, -4: "配置文件格式异常。请检查 TOML 格式和代理选项的布尔值。"
            case -5: "配置正在写入或已发生变化。请刷新后再试。"
            case -6: "无法安全修改当前配置写法。请在 [features] 中手动设置 respect_system_proxy = true。"
            default: "无法读取、备份或保存 Codex 配置。请检查文件权限和可用空间。"
            }
        }
    }
}

@MainActor
final class CodexRepairModel: ObservableObject {
    enum Action { case refresh, repair, test }
    let directory: URL
    private let findTool: @Sendable () -> URL?
    private let diagnose: @Sendable (URL, URL) async throws -> CodexDoctor
    @Published private(set) var config: CodexProxyConfig?
    @Published private(set) var proxy = ""
    @Published private(set) var backup: URL?
    @Published private(set) var report: CodexDoctor?
    @Published private(set) var error: String?
    @Published private(set) var action: Action?
    private var job: Task<Void, Never>?
    private var discardResult = false

    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex"),
         findTool: @escaping @Sendable () -> URL? = CodexDoctor.executable,
         diagnose: @escaping @Sendable (URL, URL) async throws -> CodexDoctor = CodexDoctor.run(directory:executable:)) {
        self.directory = directory
        self.findTool = findTool
        self.diagnose = diagnose
    }

    func cancel() { job?.cancel() }

    // Hiding an opt-in feature also drops all displayed data. Keep action set
    // until a pending local transaction has finished, including on app exit.
    func deactivate() {
        discardResult = true
        cancel()
        config = nil
        proxy = ""
        backup = nil
        report = nil
        error = nil
    }

    func start(_ request: Action) {
        guard action == nil else { return }
        guard request == .refresh || config != nil else { return }
        if request == .repair && config?.enabled != false { return }
        guard let tool = findTool() else {
            config = nil
            report = nil
            proxy = ""
            error = CodexDoctor.Failure.notInstalled.localizedDescription
            return
        }
        discardResult = false
        let expected = request == .repair ? config?.revision : nil
        action = request
        error = nil
        report = nil
        proxy = Self.systemProxy()
        job = Task {
            defer { action = nil; job = nil }
            do {
                let saved = try await CodexProxyConfig.access(in: directory, revision: expected ?? "")
                guard !discardResult else { return }
                config = saved
                if let name = saved.backup { backup = directory.appendingPathComponent(name) }
            } catch {
                config = nil
                if !Task.isCancelled { self.error = error.localizedDescription }
                return
            }
            // Refresh and repair are strictly local. Diagnosis is a separate opt-in.
            guard request == .test, !Task.isCancelled else { return }
            do {
                let result = try await diagnose(directory, tool)
                try Task.checkCancellation()
                report = result
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private static func systemProxy() -> String {
        guard let settings = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { return "无法读取" }
        func on(_ key: String) -> Bool { (settings[key] as? NSNumber)?.boolValue == true }
        if on("ProxyAutoConfigEnable") || on("ProxyAutoDiscoveryEnable") { return "自动配置" }
        for kind in ["HTTPS", "SOCKS", "HTTP"] where on(kind + "Enable") {
            if let host = settings[kind + "Proxy"] as? String, ["127.0.0.1","localhost","::1"].contains(host),
               let port = settings[kind + "Port"] as? Int {
                return "\(kind)  ·  \(host == "::1" ? "[::1]" : host):\(port)"
            }
            return "\(kind) 已开启"
        }
        return "未开启"
    }
}
