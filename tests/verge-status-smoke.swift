import Foundation

@main struct VergeStatusSmoke {
    static func main() throws {
        let offline = VergeStatus.snapshot(systemProxy: false)
        precondition(offline.systemProxy == false && offline.tun == nil && offline.mode == nil && offline.up == nil)

        let good = VergeStatus.snapshot(systemProxy: true,
            config: Data(#"{"mode":"Rule","mixed-port":7897,"tun":{"enable":false},"ignored":"fixture"}"#.utf8),
            build: Data(#"{"version":"v1.19.35"}"#.utf8),
            traffic: Data(#"{"up":0,"down":4096,"upTotal":1099511627776,"downTotal":2100000000000}"#.utf8))
        precondition(good.systemProxy == true && good.mode == "rule" && good.port == 7897 && good.tun == false)
        precondition(good.version == "v1.19.35" && good.up == 0 && good.down == 4096)
        precondition(good.upTotal == 1099511627776 && good.downTotal == 2100000000000)

        let invalid = VergeStatus.snapshot(systemProxy: nil,
            config: Data(#"{"mode":"unknown","mixed-port":65536,"tun":{"enable":true}}"#.utf8),
            build: Data(#"{"version":"unexpected\nvalue"}"#.utf8), traffic: Data(#"{"up":-1,"down":100}"#.utf8))
        precondition(invalid.mode == nil && invalid.port == nil && invalid.tun == true)
        precondition(invalid.version == nil && invalid.up == nil && invalid.down == 100 && invalid.upTotal == nil)
        let partial = VergeStatus.snapshot(systemProxy: nil, config: Data("{}".utf8), traffic: Data("{".utf8))
        precondition(partial.mode == nil && partial.tun == nil && partial.down == nil)
        print("PASS Verge offline, normal, missing, malformed and large counters")
        let config = Data(#"{"mixed-port":7897,"tun":{"enable":false}}"#.utf8)
        var settings: [String: Any] = ["HTTPEnable":1, "HTTPProxy":"127.0.0.1", "HTTPPort":7897]
        let live = VergeFlags.read(config: config, settings: settings)
        precondition(live.proxy == true && live.tun == false)
        precondition(VergeFlags.read(config: nil, settings: settings).proxy == nil)
        precondition(VergeFlags.read(config: config, settings: [:]).proxy == false)
        for (key, value) in [("HTTPPort", 1234 as Any), ("HTTPProxy", "other" as Any), ("ProxyAutoConfigEnable", 1 as Any)] {
            var other = settings
            other[key] = value
            let flags = VergeFlags.read(config: config, settings: other)
            precondition(flags.foreign && flags.proxy == nil)
        }
        settings["HTTPEnable"] = 0
        precondition(VergeFlags.read(config: config, settings: settings).proxy == false)
        for value in [true, false] {
            let patch = VergeCore.Request.tun(value).http
            let pieces = patch.components(separatedBy: "\r\n\r\n")
            precondition(pieces.count == 2 && pieces[0].hasPrefix("PATCH /configs HTTP/1.0\r\n"))
            precondition(pieces[0].contains("Content-Length: \(pieces[1].utf8.count)"))
            precondition(pieces[1] == "{\"tun\":{\"enable\":\(value)}}")
            precondition(VergeFlags.proxyGuard(in: Data("enable_proxy_guard: \(value) # test\n".utf8)) == value)
        }
        precondition(VergeFlags.proxyGuard(in: Data("enable_proxy_guard: true\nenable_proxy_guard: false".utf8)) == nil)
        precondition(VergeFlags.proxyGuard(in: Data("  enable_proxy_guard: true".utf8)) == nil)
        let missingInterface = VergeFlags(tun: true, device: "utun99999999")
        precondition(!missingInterface.confirms(VergeChange(key: .tun, target: true)))
        precondition(live.confirms(VergeChange(key: .tun, target: false)))
        print("PASS proxy ownership, proxy guard, minimal TUN change and device verification")

        if CommandLine.arguments.contains("--live") {
            let flags = VergeFlags.load()
            let start = ContinuousClock.now
            let sample = VergeStatus.load()
            let elapsed = start.duration(to: .now)
            print("Live proxy", sample.systemProxy as Any, "TUN", sample.tun as Any, "mode", sample.mode as Any,
                  "port", sample.port as Any, "version", sample.version as Any, "elapsed", elapsed)
            precondition(sample.systemProxy != nil && sample.version != nil && sample.tun != nil)
            precondition(flags.tun == sample.tun && (flags.foreign || flags.proxy == sample.systemProxy))
            precondition(sample.mode != nil && sample.port != nil && sample.up != nil && sample.down != nil)
            precondition(sample.upTotal != nil && sample.downTotal != nil && elapsed < .seconds(2))
            print("PASS live read-only status and traffic")
        }
    }
}
