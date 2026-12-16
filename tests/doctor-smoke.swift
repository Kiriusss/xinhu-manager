import Foundation

@main
struct DoctorSmoke {
    static func main() async throws {
        func check(proxy: String = "enabled", http: String = "ok", status: String = "ok",
                   handshake: String = "HTTP 101 Switching Protocols", supports: String = "true") throws -> CodexDoctor {
            let checks: [String: Any] = [
                "network.env": ["status": "ok", "details": ["respect system proxy": proxy]],
                "network.provider_reachability": ["status": http],
                "network.websocket_reachability": [
                    "status": status, "durationMs": 574,
                    "details": ["handshake result": handshake, "supports websockets": supports]
                ]
            ]
            return try CodexDoctor.parse(JSONSerialization.data(withJSONObject:["checks":checks]))
        }
        let ok = try check()
        precondition(ok.proxyEnabled && ok.httpsOK && ok.websocketOK && ok.durationMS == 574)
        let disabled = try check(handshake: "", supports: "false")
        precondition(disabled.websocketDisabled && !disabled.websocketOK && disabled.durationMS == nil)
        let failure = try check(proxy: "disabled", http: "warn", status: "warn")
        precondition(!failure.proxyEnabled && !failure.httpsOK && !failure.websocketOK)
        for invalid in ["", "HTTP 1012", "HTTP 403", "timed out"] {
            let bad = try check(handshake: invalid)
            precondition(!bad.websocketOK && !bad.websocketDisabled)
        }
        do {
            _ = try CodexDoctor.parse(Data("{}".utf8))
            fatalError("Unexpected valid report")
        } catch CodexDoctor.Failure.invalidReport {}
        print("PASS Codex proxy, HTTP, handshake, disabled provider, malformed report")

        for cancel in [false, true] {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/bin/sleep")
            child.arguments = ["5"]
            let task = Task { try await CodexDoctor.capture(child, timeout: cancel ? .seconds(5) : .milliseconds(150)) }
            if cancel {
                for _ in 0..<100 where !child.isRunning { try await Task.sleep(for: .milliseconds(10)) }
                precondition(child.isRunning)
                task.cancel()
            }
            do {
                _ = try await task.value
                fatalError("Child should have been stopped")
            } catch is CancellationError where cancel {
            } catch CodexDoctor.Failure.timeout where !cancel {}
            precondition(!child.isRunning)
        }
        print("PASS timed out and cancelled doctor subprocesses stopped")
        if CommandLine.arguments.contains("--live") {
            let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
            let result = try await CodexDoctor.run(directory: home)
            precondition(result.proxyEnabled && result.httpsOK && result.websocketOK)
            print("PASS live doctor, HTTP 101, websocket ms", result.durationMS ?? -1)
        }
    }
}
