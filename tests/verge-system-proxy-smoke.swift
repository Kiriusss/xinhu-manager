import Foundation

@main enum SystemProxySmoke {
    typealias Proxy = VergeSystemProxy
    typealias Kind = Proxy.Kind
    typealias State = Proxy.State

    static func main() throws {
        // No setEnabled calls in these tests. Only the optional final preflight touches macOS.
        func expect(_ failure: Proxy.Failure, _ action: () throws -> Void) {
            do {
                try action()
                fatalError("Expected \(failure)")
            } catch let actual as Proxy.Failure { precondition(actual == failure) }
            catch { fatalError("Unexpected error \(error)") }
        }
        let all = Set(Kind.allCases)
        var config: [String: Any] = ["ExceptionsList": ["localhost"], "ProxyAutoConfigEnable": 0]
        for kind in all {
            config[kind.rawValue + "Proxy"] = "127.0.0.1"
            config[kind.rawValue + "Port"] = 7897
            config[kind.rawValue + "Enable"] = 1
        }
        let flags = try Proxy.flags(config, port: 7897, saved: true)
        let off = try Proxy.flags([:], port: 7897, saved: false)
        precondition(flags == all && off.isEmpty)
        let conflicts: [[String: Any]] = [
            ["HTTPPort": 1080], ["HTTPSEnable": 0, "HTTPSProxy": "elsewhere.invalid"],
            ["ProxyAutoConfigEnable": 1], ["ProxyAutoDiscoveryEnable": 1], ["SOCKSEnable": "1"]
        ]
        for change in conflicts {
            expect(.conflict) {
                _ = try Proxy.flags(config.merging(change) { _, v in v }, port: 7897, saved: true)
            }
        }
        config["SOCKSUser"] = "test"
        expect(.authentication) { _ = try Proxy.flags(config, port: 7897, saved: true) }
        print("PASS local endpoints, stored ports, PAC, WPAD and authentication checks")

        func sample(_ bits: Set<Kind>) -> State { State(id: "test", name: "Wi-Fi", saved: bits, active: bits) }
        var state = sample(all)
        var calls = [String]()
        func update(_ item: Kind, _ value: Bool) {
            calls.append(item.rawValue + (value ? "+" : "-"))
            if value { state.saved.insert(item) } else { state.saved.remove(item) }
            state.active = state.saved
        }
        try Proxy.apply(true, original: state, read: { state }, write: update)
        precondition(calls.isEmpty)
        try Proxy.apply(false, original: state, read: { state }, write: update)
        precondition(state == sample([]) && calls == ["HTTP-", "HTTPS-", "SOCKS-"])
        try Proxy.apply(true, original: state, read: { state }, write: update)
        precondition(state == sample(all))
        calls = []
        state = sample([.https])
        try Proxy.apply(true, original: state, read: { state }, write: update)
        precondition(calls == ["HTTP+", "SOCKS+"])
        for afterWrite in [false, true] {
            calls = []
            expect(.denied) {
                try Proxy.apply(false, original: state, read: { state }) { item, value in
                    if item == .https && !value {
                        if afterWrite { update(item, value) }
                        throw Proxy.Failure.denied
                    }
                    update(item, value)
                }
            }
            precondition(state == sample(all))
            precondition(calls == (afterWrite ? ["HTTP-", "HTTPS-", "HTTPS+", "HTTP+"] : ["HTTP-", "HTTP+"]))
        }
        calls = []
        expect(.changed) { try Proxy.apply(false, original: state, read: { sample([]) }, write: update) }
        precondition(calls.isEmpty)
        expect(.rollback) {
            try Proxy.apply(false, original: state, read: { state }) { item, value in
                update(item, value)
                state = State(id: "other", name: "other", saved: [], active: [])
                throw Proxy.Failure.timeout
            }
        }
        precondition(calls == ["HTTP-"])
        print("PASS simulated switch, no-op, partial state, rollback and service change")
        if CommandLine.arguments.contains("--live") {
            guard let port = VergeFlags.load().port else { fatalError("请先启动本机 Clash Verge 内核") }
            try Proxy.validate(port: port)
            print("PASS live read-only proxy validation")
        }
    }
}
