import Foundation

/// Only network verdicts leave the diagnostic. Never surface raw command output.
struct CodexDoctor: Sendable {
    let httpsOK, websocketOK, proxyEnabled, websocketDisabled: Bool
    let durationMS: Int?

    enum Failure: LocalizedError {
        case notInstalled, launch, timeout, invalidReport

        var errorDescription: String? {
            switch self {
            case .notInstalled: "未找到 ChatGPT 或 Codex 内置的诊断工具，请检查应用是否安装在「应用程序」中。"
            case .launch: "无法启动 Codex 网络诊断，请检查应用安装。"
            case .timeout: "网络检测超时，请检查系统代理后重试。"
            case .invalidReport: "无法读取网络检测结果，请检查 Codex 版本、配置和登录状态。"
            }
        }
    }

    static func executable() -> URL? {
        let paths = ["ChatGPT", "Codex"].flatMap { app in
            let base = "/Applications/\(app).app/Contents/Resources/"
            return [base + "codex-cli/CodexCLI.app/Contents/MacOS/codex", base + "codex"]
        }
        return paths.first(where: FileManager.default.isExecutableFile(atPath:))
            .map { URL(fileURLWithPath: $0) }
    }

    static func run(directory: URL, executable: URL) async throws -> Self {
        let process = Process()
        process.executableURL = executable
        process.arguments = ["doctor", "--network-only", "--json"]
        process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        var env = ProcessInfo.processInfo.environment
        env["CODEX_HOME"] = directory.path
        process.environment = env
        let data = try await capture(process)
        return try parse(data)
    }

    // Drain a bounded pipe without blocking a cooperative thread. A stalled child
    // must not prevent the user from cancelling or closing the window.
    static func capture(_ process: Process, timeout: Duration = .seconds(30)) async throws -> Data {
        try Task.checkCancellation()
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = pipe
        let input = pipe.fileHandleForReading
        defer { try? input.close() }
        let fd = input.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw Failure.launch }
        do { try process.run() } catch { throw Failure.launch }
        defer {
            if process.isRunning {
                // This PID belongs to the short-lived doctor we launched above.
                _ = Darwin.kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
        }
        let deadline = ContinuousClock.now + timeout
        var data = Data(), buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw Failure.timeout }
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                guard data.count + count <= 1_048_576 else { throw Failure.invalidReport }
                data.append(contentsOf: buffer.prefix(count))
            } else if count == 0 && !process.isRunning {
                return data
            } else if count == 0 || errno == EAGAIN || errno == EINTR {
                try await Task.sleep(for: .milliseconds(50))
            } else {
                throw Failure.invalidReport
            }
        }
    }

    static func parse(_ data: Data) throws -> Self {
        struct Report: Decodable {
            struct Check: Decodable {
                let status: String
                let details: [String: String]?
                let durationMs: Int?
            }
            let checks: [String: Check]
        }
        guard let checks = try? JSONDecoder().decode(Report.self, from: data).checks,
              let proxy = checks["network.env"]?.details?["respect system proxy"],
              let http = checks["network.provider_reachability"],
              let ws = checks["network.websocket_reachability"] else { throw Failure.invalidReport }
        // A provider with WebSockets disabled also receives an "ok" status.
        let disabled = ws.details?["supports websockets"] == "false"
        let handshake = ws.details?["handshake result"]?.split(separator: " ").prefix(2)
        let connected = !disabled && ws.status == "ok" && handshake == ["HTTP", "101"]
        return Self(httpsOK: http.status == "ok", websocketOK: connected, proxyEnabled: proxy == "enabled",
                    websocketDisabled: disabled, durationMS: disabled ? nil : ws.durationMs)
    }
}
