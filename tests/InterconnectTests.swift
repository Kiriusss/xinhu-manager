import AppKit

/// Isolated scheduler and devices. Never post events, use the system pasteboard,
/// play audio, ask for permissions or contact a network endpoint.
@MainActor private final class TestDesk: DeskInputDevice {
    var trusted = true
    var secure = false
    var consoleActive = true
    var manual = false
    var paused = false
    var pointerActivity: UInt64 = 0
    func setPaused(_ paused: Bool) -> Bool {
        self.paused = paused
        return true
    }
    var selectionShortcut: DeskSelectionShortcut? = .standard
    var cursorLocation: CGPoint?
    func moveLocally(_ point: CGPoint) {
        cursorLocation = point
        pointerActivity += 1
    }
    var displays = [
        DeskDisplay(id: 1, name: "5K", bounds: CGRect(x: 0, y: 0, width: 2560, height: 1440)),
        DeskDisplay(id: 2, name: "Left", bounds: CGRect(x: -1920, y: -400, width: 1920, height: 1080))
    ]
    var requested = 0
    var activated = false
    var events: [(DeskEvent, CGEventFlags)] = []
    var failNextFour = false, failNextMove = false
    var activations = 0, deactivations = 0
    var canActivate = true
    func requestPermission() { requested += 1 }
    func activate(screen: DeskDisplay, manual: Bool) -> Bool {
        self.manual = manual
        guard canActivate else { return false }
        activations += 1
        activated = true
        return true
    }
    func emit(_ event: DeskEvent, flags: CGEventFlags) -> Bool {
        precondition(activated && !paused && consoleActive && (!secure || manual))
        if failNextMove, case .move = event {
            failNextMove = false
            return false
        }
        if failNextFour, case .key(21, true, _) = event {
            failNextFour = false
            return false
        }
        events.append((event, flags))
        return true
    }
    func deactivate() { activated = false; paused = false; deactivations += 1 }
}

@MainActor private final class TestOutput: DeskAudioDevice {
    var volume: Float = 0.6
    var count = 0, stops = 0
    func push(_ pcm: Data) -> Bool { count += 1; return true }
    func stop() { stops += 1 }
}

@MainActor private final class TestPad: DeskPad {
    var focused = true
    var point = CGPoint.zero
    var idle = true
    var started = false
    var returned: CGPoint?
    var handler: ((DeskPadEvent) -> Void)?
    func show(_ screen: DeskDisplay, handler: @escaping (DeskPadEvent) -> Void) { self.handler = handler }
    func start() -> Bool { started = true; return true }
    func close(at: CGPoint?) { started = false; returned = at; handler = nil }
}

@MainActor private final class DeskTest {
    var now: TimeInterval = 1
    var change = 42
    let desk = TestDesk()
    let pad = TestPad()
    let out = TestOutput()
    var sent: [(String, Data)] = []
    var screenshots = 0
    var canSend = true
    let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    lazy var service = Interconnect(input: desk, speaker: out, pad: pad, clock: { [unowned self] in self.now },
                                   pasteboardChange: { [unowned self] in self.change }, defaults: defaults)
    func connect(_ pairID: String? = nil) {
        service.connect(pairID: pairID, send: { [unowned self] kind, data in
            self.sent.append((kind, data))
            return self.canSend
        }, screenshot: { [unowned self] _, done in
            self.screenshots += 1
            done(true)
        })
    }
    func receive(_ kind: String, _ params: [String: Any]) {
        service.receive(kind: kind, data: try! JSONSerialization.data(withJSONObject: params))
    }
    var reply: [String: Any] { try! JSONSerialization.jsonObject(with: sent.last!.1) as! [String: Any] }
    func caps(_ enabled: Bool = true, _ edge: String = "right") {
        receive("caps", ["input":enabled, "receive":enabled, "duplex":true, "shot":enabled, "audio":enabled, "monitor":enabled, "action":enabled, "edge":edge])
    }
    func enter(_ id: Int, _ edge: String = "right", pos: Double = 0.5) {
        receive("enter", ["id":id, "edge":edge, "pos":pos])
    }
    func key(_ id: Int, _ vk: Int, _ down: Bool) {
        receive("key", ["id":id, "key":vk, "down":down])
    }
    func move(_ id: Int, _ x: Int, _ y: Int) {
        receive("move", ["id":id, "x":x, "y":y])
    }
    func securePrompt() {
        for id in ["com.apple.SecurityAgent", "com.apple.LocalAuthentication.UIAgent",
                   "com.apple.LocalAuthenticationRemoteService", "com.apple.tcc.AuthorizationPromptService"] {
            precondition(DeskQuartz.isAuthenticationAgent(id))
        }
        precondition(!DeskQuartz.isAuthenticationAgent("com.apple.systempreferences"))
        precondition(!DeskQuartz.isAuthenticationAgent(nil))
        func capable() {
            receive("caps", ["input":true, "receive":true, "duplex":true, "securePause":true,
                             "shot":true, "audio":true, "monitor":true, "action":true, "edge":"right"])
        }
        func hold(_ id: Int, _ gate: Int? = nil, after duration: Double = 0.1) {
            now += duration
            var body = ["id":id]
            body["gate"] = gate
            receive("hold", body)
        }
        connect()
        capable()
        service.enableInput(true)
        enter(1)
        key(1, 0xA4, true)
        receive("button", ["id":1, "button":0, "down":true])
        receive("scroll", ["id":1, "x":0, "y":2])
        let before = desk.events.count
        desk.secure = true
        key(1, 0x56, true)
        precondition(desk.paused && service.authPaused && service.active && service.allowed)
        precondition(sent.last!.0 == "alive" && reply["gate"] as? Int == 1 && reply["id"] as? Int == 1)
        hold(1, 1)
        for _ in 0..<20 {
            desk.moveLocally(CGPoint(x: 345, y: 245))
            move(1, 500, 4)
            key(1, 0x41, true)
            receive("button", ["id":1, "button":0, "down":false])
            receive("scroll", ["id":1, "x":0, "y":1])
            hold(1)
            precondition(service.active && service.authPaused && desk.events.count == before)
        }
        service.refresh()
        desk.secure = false
        service.checkDeadlines()
        hold(1, 2) // premature even ACK
        precondition(service.authPaused && reply["gate"] as? Int == 1)
        hold(1, 2, after: 0.16) // cannot acknowledge a gate first sent on this tick
        precondition(service.authPaused && reply["gate"] as? Int == 2)
        move(1, 2, 4)
        desk.secure = true // another dialog beats the resume ACK
        hold(1, 2)
        precondition(service.authPaused && reply["gate"] as? Int == 3)
        hold(1, 3)
        desk.secure = false
        service.checkDeadlines()
        hold(1, 2, after: 0.25)
        precondition(service.authPaused && reply["gate"] as? Int == 4)
        hold(2, 4) // foreign visit
        key(1, 0x41, true)
        precondition(desk.events.count == before && service.authPaused)
        hold(1, 4)
        precondition(!service.authPaused && !desk.paused && service.active && reply["gate"] == nil)
        precondition(desk.events.count == before && desk.activations == 1)
        receive("scroll", ["id":1, "x":0, "y":1])
        precondition(desk.events.count == before)
        move(1, 10, 0)
        guard case .move(_, 10, 0, drag: nil) = desk.events.last!.0, desk.events.last!.1.isEmpty else { fatalError() }
        desk.moveLocally(CGPoint(x: 345, y: 245))
        service.checkDeadlines()
        precondition(service.active && !service.authPaused)
        receive("leave", ["id":1])
        for id in 2...11 {
            desk.trusted = true
            desk.secure = false
            capable()
            service.enableInput(true)
            enter(id)
            desk.secure = true
            service.checkDeadlines()
            precondition(service.authPaused && reply["gate"] as? Int == 1)
            switch id {
            case 2: receive("leave", ["id":id])
            case 3: now += 0.51; service.checkDeadlines()
            case 4: desk.trusted = false; service.checkDeadlines()
            case 5: service.enableInput(false)
            case 6:
                desk.pointerActivity += 1
                service.checkDeadlines()
                precondition(service.active && service.authPaused)
                receive("leave", ["id":id])
            case 7: caps()
            case 8: for _ in 0..<6 { hold(id, after: 0.2) }
            case 9: canSend = false; hold(id); canSend = true
            case 10:
                hold(id, 1)
                desk.secure = false
                service.checkDeadlines()
                hold(id, after: 0.25)
                desk.moveLocally(CGPoint(x: 345, y: 245))
                hold(id, 2)
                precondition(service.active && !service.authPaused)
                receive("leave", ["id":id])
            default: service.disconnect()
            }
            precondition(!service.active && !service.authPaused && !desk.activated)
        }
        precondition(desk.activations == desk.deactivations)
        print("PASS protected input, repeated prompts, stale ACKs, idle barrier, shared pointer, exit and watchdog")
    }

    func manualInput() {
        let first = String(repeating: "d", count: 64)
        let other = String(repeating: "e", count: 64)
        let s = service.sending
        func advertise(_ edgeSwitch: Bool = false) {
            receive("caps", ["input":true, "receive":true, "duplex":true, "securePause":true, "escapeKey":true,
                             "edgeSwitch":edgeSwitch, "shot":true, "audio":true, "monitor":true, "action":true, "edge":"right"])
        }
        func manual(_ id: Int) {
            receive("enter", ["id":id, "center":true, "edge":"right", "pos":0.5, "edgeReturn":true])
        }
        func hold(_ id: Int, _ gate: Int, after delta: Double = 0.1) {
            now += delta
            receive("hold", ["id":id, "gate":gate])
        }
        let foreground: [String:Any] = [kCGSessionOnConsoleKey:true, kCGSessionLoginDoneKey:true, kCGSessionUserIDKey:getuid()]
        precondition(DeskQuartz.interactiveSession(foreground) && !DeskQuartz.interactiveSession(nil))
        for change: [String:Any] in [["CGSSessionScreenIsLocked":true], [kCGSessionOnConsoleKey:false],
                                     [kCGSessionLoginDoneKey:false], [kCGSessionUserIDKey:getuid()+1]] {
            precondition(!DeskQuartz.interactiveSession(foreground.merging(change) { $1 }))
        }
        connect()
        advertise()
        service.enableInput(true)
        service.setManualSecureInput(true)
        precondition(!service.manualSecureInput)
        // Existing confirmed preferences without the new grant still load.
        defaults.set(Data(#"{"confirmed":true,"enabled":true,"display":1,"dwellMS":180}"#.utf8),
                     forKey: "interconnect.duplex." + first)
        connect(first)
        advertise()
        precondition(service.allowed && !service.manualSecureInput && service.dwellMS == 0 && s.dwellMS == 0)
        precondition(reply["escapeKey"] as? Bool == true)
        manual(1)
        service.setManualSecureInput(true)
        precondition(service.active && !service.manualSecureInput)
        receive("leave", ["id":1])
        service.setManualSecureInput(true)
        connect(other)
        advertise()
        precondition(!service.manualSecureInput && !service.allowed)
        connect(first)
        advertise()
        precondition(service.manualSecureInput && service.allowed)
        desk.secure = true
        service.refresh()
        precondition(service.allowed && !s.enabled)
        enter(1)
        precondition(!service.active)
        manual(2)
        precondition(service.active && desk.manual && !service.authPaused)
        let n = desk.events.count
        move(2, -4000, 0)
        receive("button", ["id":2,"button":0,"down":true])
        receive("button", ["id":2,"button":0,"down":false])
        receive("scroll", ["id":2,"x":0,"y":120])
        for vk in [0x41,0x1B,0x73] { key(2,vk,true); key(2,vk,false) }
        precondition(service.active && desk.events.count == n+10)
        guard case .key(53, true, false) = desk.events[n+6].0, case .key(53, false, false) = desk.events[n+7].0
        else { fatalError("missing escape") }
        desk.secure = false
        service.checkDeadlines()
        precondition(service.active && s.enabled && !service.authPaused)
        key(2,0xA4,true)
        desk.secure = true
        service.checkDeadlines()
        precondition(service.authPaused && reply["gate"] as? Int == 1)
        hold(2,1)
        hold(2,1,after:0.25)
        hold(2,2)
        precondition(service.active && !service.authPaused && desk.manual)
        // Native activity alone must never stop a live visit or start a gate.
        desk.moveLocally(CGPoint(x: 345, y: 245))
        let count = desk.events.count
        move(2, 45, 50)
        precondition(!service.authPaused && service.active && desk.events.count == count+1)
        guard case .move(CGPoint(x: 390, y: 295), 45, 50, nil) = desk.events.last!.0 else { fatalError() }
        key(2,0x1B,true)
        key(2,0x1B,false)
        precondition(desk.events.count == count+3 && desk.events.last!.1.isEmpty)
        desk.consoleActive = false
        service.checkDeadlines()
        precondition(!service.allowed && !service.active && !s.enabled)
        desk.consoleActive = true
        desk.secure = false
        service.refresh()
        s.begin()
        s.tick()
        precondition(reply["edgeReturn"] as? Bool == false)
        receive("raccept", ["id":reply["id"] as! Int])
        for down in [true,false] {
            pad.handler?(.key(53, down))
            precondition(s.controlling && sent.last!.0 == "rkey" && reply["key"] as? Int == 27 && reply["down"] as? Bool == down)
        }
        desk.secure = true
        let mark = sent.count
        pad.handler?(.key(0,true))
        precondition(!s.controlling && sent.count == mark+1 && sent.last!.0 == "rleave")
        desk.secure = false
        advertise(true)
        precondition(service.dwellMS == 180 && s.dwellMS == 180)
        enter(3)
        desk.secure = true
        service.checkDeadlines()
        precondition(service.authPaused && !desk.manual)
        receive("leave", ["id":3])
        manual(4)
        service.setManualSecureInput(false)
        precondition(!service.manualSecureInput && !service.active && !service.allowed)
        service.setManualSecureInput(true)
        precondition(!service.manualSecureInput)
        desk.secure = false
        service.refresh()
        service.setManualSecureInput(true)
        service.enableInput(false)
        service.enableInput(true)
        precondition(!service.manualSecureInput)
        service.forgetPair()
        service.disconnect()
        print("PASS manual input only for opted-in pair, closed-lid entry, Esc both ways, no seam, held-key drain, session lock and revocation")
    }

    func controls() {
        connect()
        precondition(!service.allowed && !service.active && !service.caps.input)
        caps()
        precondition(!service.allowed && !service.duplexEnabled && reply["input"] as! Bool == false)
        enter(1)
        precondition(!service.active && sent.last!.0 == "return" && desk.events.isEmpty)
        desk.trusted = false
        service.requestPermission()
        service.enableInput(true)
        precondition(!service.allowed && desk.requested == 1)
        desk.trusted = true
        now += 1.1
        service.checkDeadlines()
        precondition(service.trusted && service.allowed && service.sending.enabled)
        precondition(sent.last!.0 == "allow" && reply["input"] as! Bool && reply["duplex"] as! Bool)
        enter(2)
        precondition(service.active && sent.last!.0 == "accept")
        guard case let .move(point, _, _, _) = desk.events.first!.0 else { fatalError() }
        precondition(point == CGPoint(x: 48, y: 719.5))
        now += 0.4
        receive("hold", ["id":2])
        precondition(sent.last!.0 == "alive" && reply["id"] as! Int == 2)
        now += 0.2
        service.checkDeadlines()
        precondition(service.active)
        key(1, 65, true)
        move(99, 10, 10)
        precondition(desk.events.count == 1)
        key(2, 0xA4, true)
        key(2, 0x43, true)
        precondition(desk.events.last!.1 == .maskCommand)
        guard case .key(8, down: true, repeating: false) = desk.events.last!.0 else { fatalError() }
        key(2, 0x43, true)
        guard case .key(8, down: true, repeating: true) = desk.events.last!.0 else { fatalError() }
        key(2, 0x43, false)
        key(2, 0xA4, false)
        guard case .key(55, down: false, repeating: false) = desk.events.last!.0 else { fatalError() }
        precondition(desk.events.last!.1.isEmpty)
        for (vk, code, flag): (Int, CGKeyCode, CGEventFlags) in [
            (0xA2, 59, .maskControl), (0xA3, 62, .maskControl),
            (0xA4, 55, .maskCommand), (0xA5, 54, .maskCommand),
            (0x5B, 58, .maskAlternate), (0x5C, 61, .maskAlternate),
            (0x11, 59, .maskControl), (0x12, 55, .maskCommand)
        ] {
            key(2, vk, true)
            guard case .key(code, true, false) = desk.events.last!.0 else { fatalError() }
            precondition(desk.events.last!.1 == flag)
            key(2, vk, false)
            guard case .key(code, false, false) = desk.events.last!.0 else { fatalError() }
            precondition(desk.events.last!.1.isEmpty)
        }
        // Releasing one side must not clear a still-held counterpart.
        key(2, 0x5B, true)
        key(2, 0x5C, true)
        key(2, 0x5B, false)
        key(2, 0xA4, true)
        key(2, 0x43, true)
        precondition(desk.events.last!.1 == [.maskCommand, .maskAlternate])
        key(2, 0x43, false)
        key(2, 0xA4, false)
        precondition(desk.events.last!.1 == .maskAlternate)
        key(2, 0x5C, false)
        precondition(desk.events.last!.1.isEmpty)
        receive("button", ["id":2, "button":0, "down":true])
        move(2, -400, 100)
        guard case .move(_, _, _, drag: 0) = desk.events.last!.0 else { fatalError() }
        precondition(service.active)
        receive("button", ["id":2, "button":0, "down":false])
        receive("scroll", ["id":2, "x":120, "y":-120])
        guard case .scroll(_, 40, -40) = desk.events.last!.0 else { fatalError() }
        let wheelStart = desk.events.count
        for _ in 0..<120 { receive("scroll", ["id":2, "x":-1, "y":1]) }
        precondition(desk.events.count == wheelStart + 40)
        for event in desk.events.suffix(40) {
            guard case .scroll(_, -1, 1) = event.0 else { fatalError() }
        }
        receive("scroll", ["id":2, "x":0, "y":120])
        guard case .scroll(_, 0, 40) = desk.events.last!.0 else { fatalError() }
        receive("scroll", ["id":2, "x":-120, "y":0])
        guard case .scroll(_, -40, 0) = desk.events.last!.0 else { fatalError() }
        move(2, -1, 0)
        precondition(!service.active && service.allowed && sent.last!.0 == "return")
        enter(2)
        precondition(!service.active)
        enter(3)
        key(3, 0xA4, true)
        key(3, 0x56, true)
        receive("button", ["id":3, "button":1, "down":true])
        now += 0.51
        service.checkDeadlines()
        guard case .button(_, 1, false, _) = desk.events[desk.events.count-3].0,
              case .key(9, false, _) = desk.events[desk.events.count-2].0,
              case .key(55, false, _) = desk.events.last!.0 else { fatalError() }
        precondition(!service.active && service.allowed && desk.events.last!.1.isEmpty)
        enter(4)
        desk.moveLocally(CGPoint(x: 345, y: 245))
        let count = desk.events.count
        key(4, 0x42, true)
        precondition(service.active && service.allowed && desk.events.count == count + 1)
        receive("leave", ["id":4])
        enter(5)
        desk.secure = true
        key(5, 0x42, true)
        precondition(!service.active && !service.allowed && service.duplexEnabled)
        desk.secure = false
        now += 1.1
        service.checkDeadlines()
        enter(6)
        receive("leave", ["id":6])
        precondition(!service.active && service.allowed)
        enter(7)
        move(7, Int.max, 1)
        precondition(!service.active && service.allowed)
        enter(8)
        caps(false)
        precondition(!service.active && !service.allowed && service.duplexEnabled)
        caps()
        enter(9)
        desk.trusted = false
        service.checkDeadlines()
        precondition(!service.active && !service.allowed && service.duplexEnabled)
        desk.trusted = true
        now += 1.1
        service.checkDeadlines()
        precondition(service.allowed && desk.requested == 1)
        enter(10)
        key(10, 0xA0, true)
        service.disconnect()
        precondition(!service.active && !service.allowed && desk.events.last!.1.isEmpty)
        enter(11)
        precondition(!service.active && desk.activations == desk.deactivations)
        connect()
        caps()
        service.enableInput(true)
        canSend = false
        enter(1)
        precondition(service.allowed && !service.active && desk.activations == desk.deactivations)
        caps()
        precondition(!service.allowed && service.duplexEnabled)
        canSend = true
        now += 1.1
        service.checkDeadlines()
        precondition(service.allowed)
        service.disconnect()
        print("PASS two-sided opt-in, key remaps and repeats, drag, scroll, release, stale packets, heartbeat, shared pointer")
    }
    func windowsShortcuts() {
        connect()
        caps()
        service.enableInput(true)
        enter(1)
        precondition(service.active)
        for (modifier, code, flag): (Int, CGKeyCode, CGEventFlags) in [
            (0xA4, 55, .maskCommand), (0xA5, 54, .maskCommand),
            (0x5B, 58, .maskAlternate), (0x5C, 61, .maskAlternate)
        ] {
            for (vk, target): (Int, CGKeyCode) in [(0x20, 49), (0x09, 48)] {
                if vk == 0x09 && flag != .maskCommand { continue }
                // Releasing the modifier first must also clear the flag
                // on the subsequent Space or Tab release.
                for modifierFirst in [false, true] {
                    let start = desk.events.count
                    key(1, modifier, true)
                    key(1, vk, true)
                    key(1, modifierFirst ? modifier : vk, false)
                    key(1, modifierFirst ? vk : modifier, false)
                    let expected: [(CGKeyCode, Bool, CGEventFlags)] = [
                        (code, true, flag), (target, true, flag),
                        (modifierFirst ? code : target, false, modifierFirst ? [] : flag),
                        (modifierFirst ? target : code, false, [])
                    ]
                    precondition(service.active && desk.events.count == start + expected.count)
                    for ((event, flags), (keyCode, down, mask)) in zip(desk.events.dropFirst(start), expected) {
                        guard case .key(keyCode, down, false) = event else { fatalError() }
                        precondition(flags == mask)
                    }
                }
            }
        }
        let before = desk.events.count
        service.disconnect()
        precondition(!service.active && desk.events.count == before)
        print("PASS Windows left/right Alt+Space, Win+Space and Alt+Tab map to Command/Option with both release orders")
    }
    func clipboardShortcut() {
        func configured(_ params: [Int], enabled: Bool = true) -> DeskSelectionShortcut? {
            .configured(in: ["31": ["enabled": enabled, "value": ["type": "standard", "parameters": params]]])
        }
        precondition(DeskSelectionShortcut.configured(in: nil) == nil)
        precondition(DeskSelectionShortcut.configured(in: [:]) == .standard)
        precondition(configured([52,21,1441792]) == .standard)
        precondition(configured([115,1,1179648]) == .commandShiftS)
        precondition(configured([115,1,1179648], enabled: false) == nil)
        precondition(configured([52,21,1179648]) == nil) // file shortcut
        precondition(configured([115,1]) == nil && configured([113,12,1048576]) == nil)
        connect()
        caps()
        service.enableInput(true)
        for keyID in [0xA2, 0xA0, 0x53] { key(1, keyID, true) }
        precondition(desk.events.isEmpty)
        enter(1)
        let chord: CGEventFlags = [.maskControl, .maskShift]
        let all = chord.union(.maskCommand)
        for (ctrl, shift, c, s): (Int, Int, CGKeyCode, CGKeyCode) in [
            (0xA2, 0xA0, 59, 56), (0xA3, 0xA1, 62, 60)
        ] {
            let start = desk.events.count
            for vk in [ctrl, shift, 0x53, 0x53, ctrl, shift] { key(1, vk, true) }
            let expected: [(CGKeyCode, Bool, CGEventFlags)] = [
                (c,true,.maskControl), (s,true,chord), (55,true,all), (21,true,all),
                (21,false,all), (55,false,chord), (s,false,.maskControl), (c,false,[])
            ]
            precondition(desk.events.count == start + expected.count)
            for ((event, flags), (code, down, mask)) in zip(desk.events.dropFirst(start), expected) {
                guard case .key(code, down, false) = event else { fatalError() }
                precondition(flags == mask)
            }
            receive("button", ["id":1,"button":0,"down":true])
            precondition(desk.events.last!.1.isEmpty)
            receive("button", ["id":1,"button":0,"down":false])
            key(1, shift, false)
            key(1, ctrl, false)
            key(1, 0x53, true)
            key(1, 0x53, false)
            precondition(desk.events.count == start + expected.count + 2)
        }
        desk.selectionShortcut = .commandShiftS
        let start = desk.events.count
        for vk in [0xA2, 0xA0, 0x53, 0x53] { key(1, vk, true) }
        for vk in [0xA2, 0x53, 0xA0] { key(1, vk, false) }
        let custom: CGEventFlags = [.maskCommand, .maskShift]
        let expected: [(CGKeyCode, Bool, CGEventFlags)] = [
            (59,true,.maskControl), (56,true,chord), (59,false,.maskShift), (55,true,custom),
            (1,true,custom), (1,false,custom), (55,false,.maskShift), (56,false,[])
        ]
        precondition(desk.events.count == start + expected.count)
        for ((event, flags), (code, down, mask)) in zip(desk.events.dropFirst(start), expected) {
            guard case .key(code, down, false) = event else { fatalError() }
            precondition(flags == mask)
        }
        desk.selectionShortcut = nil
        let beforeDisabled = desk.events.count
        for vk in [0xA2, 0xA0, 0x53, 0x53] { key(1, vk, true) }
        for vk in [0xA0, 0xA2, 0x53] { key(1, vk, false) }
        precondition(desk.events.count == beforeDisabled + 4 && desk.events.last!.1.isEmpty)
        desk.selectionShortcut = .standard
        // Ordinary S repeats and native Alt+Shift+4 must be unchanged.
        for vk in [0x53, 0xA0, 0xA2, 0x53] { key(1, vk, true) }
        guard case .key(1, true, true) = desk.events.last!.0 else { fatalError() }
        for vk in [0x53, 0xA0, 0xA2] { key(1, vk, false) }
        for vk in [0xA4, 0xA0, 0x34] { key(1, vk, true) }
        guard case .key(21, true, false) = desk.events.last!.0 else { fatalError() }
        precondition(desk.events.last!.1 == [.maskCommand,.maskShift])
        for vk in [0x34, 0xA0, 0xA4] { key(1, vk, false) }
        desk.failNextFour = true
        for vk in [0xA1, 0xA3, 0x53] { key(1, vk, true) }
        precondition(!service.active && desk.events.last!.1.isEmpty)
        enter(2)
        key(2, 0x53, true)
        guard case .key(1, true, false) = desk.events.last!.0 else { fatalError() }
        service.disconnect()
        print("PASS Ctrl+Shift+S selection chord, repeat and drag handling, ordinary shortcuts and failed-post cleanup")
    }
    func switchEntry() {
        connect()
        service.selectScreen(2)
        let b = desk.displays[1].bounds
        for (index, side) in DeskEdge.allCases.enumerated() {
            let id = index + 1
            caps(true, side.rawValue)
            if !service.allowed { service.enableInput(true) }
            receive("enter", ["id":id, "edge":side.rawValue, "pos":0.5, "center":true])
            guard case let .move(p, _, _, _) = desk.events.last!.0 else { fatalError() }
            let expected = CGPoint(x: b.midX - CGFloat(12 * index), y: b.midY - CGFloat(14 * index))
            precondition(service.active && abs(p.x - expected.x) < 0.001 && abs(p.y - expected.y) < 0.001)
            move(id, -12, -14)
            guard case let .move(q, _, _, _) = desk.events.last!.0 else { fatalError() }
            precondition(abs(q.x - expected.x + 12) < 0.001 && abs(q.y - expected.y + 14) < 0.001)
            receive("leave", ["id":id])
            precondition(!service.active)
        }
        caps(true, "right")
        receive("enter", ["id":5, "edge":"right", "pos":0.5, "center":false])
        move(5, -300, 22)
        guard case let .move(guarded, _, _, _) = desk.events.last!.0 else { fatalError() }
        precondition(service.active && guarded == CGPoint(x:b.minX+18, y:b.minY+(b.height-1)/2+22))
        receive("button", ["id":5, "button":0, "down":true])
        move(5, -50, 0)
        precondition(service.active)
        receive("button", ["id":5, "button":0, "down":false])
        move(5, -1, 0)
        precondition(!service.active)
        service.disconnect()
        print("PASS remembered shortcut on each side, tangential motion, drag and immediate local return")
    }
    func rememberedCursor() {
        let a = String(repeating: "1", count: 64), b = String(repeating: "2", count: 64)
        func start(_ id: Int, _ test: DeskTest) {
            test.receive("enter", ["id":id, "edge":"right", "center":true, "edgeReturn":false, "pos":0.5])
        }
        func at(_ x: CGFloat, _ y: CGFloat, _ test: DeskTest) {
            guard case let .move(p, _, _, _) = test.desk.events.last!.0 else { fatalError() }
            precondition(test.service.active && !test.service.authPaused && abs(x - p.x) < 0.001 && abs(y - p.y) < 0.001)
        }
        desk.displays[0] = DeskDisplay(id:1, name:"First", bounds:CGRect(x:0, y:0, width:1001, height:801), uuid:"main")
        connect(a)
        caps()
        service.enableInput(true)
        desk.cursorLocation = CGPoint(x:100,y:200)
        start(1,self)
        at(100,200,self)
        key(1,0xA4,true)
        let sentBefore = sent.count
        for tick in 1...1000 {
            desk.moveLocally(CGPoint(x:tick % 800, y:100))
            move(1,1,-1)
            at(CGFloat(tick % 800 + 1),99,self)
        }
        precondition(sent.count == sentBefore && desk.events.last!.1.contains(.maskCommand))
        key(1,0xA4,false)
        desk.moveLocally(CGPoint(x:450,y:300))
        receive("button", ["id":1, "button":0, "down":true])
        guard case .button(CGPoint(x:450,y:300), 0, true, 1) = desk.events.last!.0 else { fatalError() }
        desk.moveLocally(CGPoint(x:600,y:320))
        move(1,5,4)
        guard case .move(CGPoint(x:605,y:324),5,4,0) = desk.events.last!.0 else { fatalError() }
        receive("button", ["id":1, "button":0, "down":false])
        desk.moveLocally(CGPoint(x:620,y:360))
        receive("scroll", ["id":1,"x":0,"y":120])
        guard case .scroll(CGPoint(x:620,y:360),0,40) = desk.events.last!.0 else { fatalError() }
        desk.moveLocally(CGPoint(x:-20,y:100))
        let count = desk.events.count
        receive("button", ["id":1, "button":0, "down":true])
        receive("button", ["id":1, "button":0, "down":false])
        receive("scroll", ["id":1,"x":0,"y":120])
        precondition(service.active && desk.events.count == count)
        move(1,1,0)
        at(621,360,self)
        // Leave arrives without a final move/hold. The newest local point wins.
        desk.moveLocally(CGPoint(x:750,y:200))
        receive("leave", ["id":1])
        desk.cursorLocation = CGPoint(x:42,y:11)
        start(2,self)
        at(750,200,self)
        desk.failNextMove = true
        move(2,150,50)
        precondition(!service.active)
        start(3,self)
        at(750,200,self)
        service.selectScreen(2)
        start(4,self)
        at(-960,140,self)
        move(4,100,80)
        service.disconnect()

        let next = DeskTest(defaults:defaults)
        next.desk.displays[0] = DeskDisplay(id:55, name:"New name", bounds:CGRect(x:120,y:-900,width:2001,height:1601), uuid:"main")
        next.connect(a)
        next.caps()
        start(1,next)
        at(-860,220,next)
        next.service.selectScreen(55)
        start(2,next)
        at(1620,-500,next)
        next.service.disconnect()
        next.connect(b)
        next.caps()
        next.service.enableInput(true)
        start(1,next)
        at(1120.5,-99.5,next)
        next.service.disconnect()
        next.connect(a)
        next.caps()
        next.service.forgetPair()
        next.connect(a)
        next.caps()
        next.service.enableInput(true)
        start(1,next)
        at(1120.5,-99.5,next)
        next.service.disconnect()
        print("PASS paired per-display position, first entry, local motion/click/wheel/drag, outside display, failed move, resize, reconnect and forget")
    }

    func optionalEdgeReturn() {
        connect()
        service.selectScreen(2)
        let b = desk.displays[1].bounds
        for (index, edge) in DeskEdge.allCases.enumerated() {
            let id = index + 1
            caps(true, edge.rawValue)
            if !service.allowed { service.enableInput(true) }
            receive("enter", ["id":id, "edge":edge.rawValue, "pos":0.5, "center":true, "edgeReturn":false])
            let (dx, dy, expected): (Int, Int, CGPoint) = switch edge {
            case .left: (4000, 0, CGPoint(x:b.maxX - 1, y:b.midY))
            case .right: (-4000, 0, CGPoint(x:b.minX, y:b.midY))
            case .top: (0, 4000, CGPoint(x:b.midX, y:b.maxY - 1))
            case .bottom: (0, -4000, CGPoint(x:b.midX, y:b.minY))
            }
            // Pin each case to an independent initial landing for the edge check.
            desk.moveLocally(CGPoint(x: b.midX, y: b.midY))
            // The full display is immediately available, even during the usual guard.
            move(id, dx, dy)
            guard case let .move(p, _, _, nil) = desk.events.last!.0 else { fatalError() }
            precondition(service.active && p == expected)
            now += 0.3
            receive("button", ["id":id, "button":0, "down":true])
            move(id, dx, dy)
            guard case let .move(q, _, _, 0) = desk.events.last!.0 else { fatalError() }
            precondition(q == expected)
            receive("button", ["id":id, "button":0, "down":false])
            move(id, dx, dy)
            precondition(service.active && sent.last!.0 == "accept")
            switch index {
            case 0:
                key(id, 0x1B, true)
                precondition(service.active)
                receive("leave", ["id":id])
            case 1: receive("leave", ["id":id])
            case 2:
                desk.moveLocally(CGPoint(x: -100, y: 245))
                service.checkDeadlines()
                precondition(service.active && !service.authPaused)
                receive("leave", ["id":id])
            default: now += 0.51; service.checkDeadlines()
            }
            precondition(!service.active && service.allowed && !desk.activated)
        }
        caps()
        receive("enter", ["id":5, "edge":"right", "pos":0.5, "edgeReturn":false])
        desk.failNextMove = true
        move(5, -100, 0)
        precondition(!service.active && !service.inputStatus.isEmpty && sent.last!.0 == "return")
        // The previous visit's opt-out must not affect new or legacy senders.
        receive("enter", ["id":6, "edge":"right", "pos":0.5, "edgeReturn":true])
        now += 0.3
        move(6, -100, 0)
        precondition(!service.active && service.inputStatus.isEmpty && sent.last!.0 == "return")
        enter(7)
        now += 0.3
        move(7, -100, 0)
        precondition(!service.active && sent.last!.0 == "return" && reply["id"] as! Int == 7)
        service.disconnect()
        print("PASS per-visit edge opt-out, clamped dragging, Esc, leave, native movement, timeout, failed movement and legacy return")
    }
    func geometry() {
        connect()
        service.selectScreen(2)
        for i in 1...1000 {
            let edge = DeskEdge.allCases[(i-1)/250]
            let p = Double(i % 101)/100
            caps(true, edge.rawValue)
            if !service.allowed { service.enableInput(true) }
            enter(i, edge.rawValue, pos: p)
            precondition(service.active)
            guard case let .move(location, _, _, _) = desk.events.last!.0 else { fatalError() }
            precondition(desk.displays[1].bounds.contains(location))
            let delta: (Int, Int) = switch edge {
            case .left: (200, 0)
            case .right: (-200, 0)
            case .top: (0, 200)
            case .bottom: (0, -200)
            }
            // Reproduce both short visits observed in the field. The
            // distance is synthetic. No physical motion is recorded.
            let started = now
            now = started + (i % 2 == 0 ? 0.103 : 0.110)
            move(i, delta.0, delta.1)
            precondition(service.active)
            guard case let .move(guarded, _, _, _) = desk.events.last!.0 else { fatalError() }
            precondition(guarded == edge.entry(p, in: desk.displays[1].bounds, inset: 18))
            now = started + 0.239
            move(i, delta.0, delta.1)
            precondition(service.active)
            now = started + 0.241
            move(i, delta.0, delta.1)
            precondition(!service.active && sent.last!.0 == "return" && abs((reply["pos"] as! Double) - p) < 0.0001)
        }
        precondition(desk.activations == desk.deactivations)
        service.disconnect()
        print("PASS 1,000 four-edge crossings, 103/110 ms rebound guard, negative display origins and normalized return coordinates")
    }
    func media() {
        connect()
        let sound = Data([0,128,255,127,0,0,0,64])
        let image = Data([137,80,78,71,13,10,26,10])
        let pcm = DeskAudio.decode(sound)!
        precondition(pcm.frameLength == 2 && pcm.floatChannelData![0][0] == -1 && pcm.floatChannelData![1][1] == 0.5)
        precondition(DeskAudio.decode(Data(count: 5)) == nil && DeskAudio.decode(Data(count: 16388)) == nil)
        service.receive(kind: "pcm", data: sound)
        service.receive(kind: "screenshot", data: image)
        service.perform(.blender)
        precondition(out.count == 0 && screenshots == 0)
        caps()
        service.setMedia(monitor: true, audio: true)
        precondition(service.listening && service.monitoring && sent.last!.0 == "subscribe")
        service.receive(kind: "pcm", data: sound)
        precondition(out.count == 1)
        receive("stats", ["cpu":52.3,"gpu":99.7,"taskEvent":"任务结束"])
        precondition(service.stats?.gpu == 99.7 && service.taskEvent == "任务结束")
        receive("stats", ["cpu":-42])
        precondition(service.stats?.cpu == 52.3)
        service.captureScreen()
        change += 1
        service.receive(kind: "screenshot", data: image)
        precondition(!service.capturing && screenshots == 0)
        service.captureScreen()
        service.receive(kind: "screenshot", data: image)
        service.receive(kind: "screenshot", data: image)
        precondition(!service.capturing && screenshots == 1)
        let before = sent.count
        service.perform(.lock)
        precondition(sent.count == before)
        for action in DeskAction.allCases {
            service.perform(action, confirmed: true)
            precondition(sent.last!.0 == "action" && String(decoding: sent.last!.1, as: UTF8.self) == action.rawValue)
        }
        service.captureScreen()
        now += 36
        service.checkDeadlines()
        precondition(!service.capturing && service.stats == nil && service.listening && out.stops == 1)
        service.receive(kind: "pcm", data: sound)
        precondition(service.listening && out.count == 2)
        service.captureScreen()
        service.receive(kind: "response", data: Data("shot:请重试".utf8))
        precondition(!service.capturing && service.status == "请重试")
        service.receive(kind: "response", data: Data("audio:输出设备已断开".utf8))
        precondition(!service.listening && service.monitoring && service.status == "输出设备已断开")
        service.setMedia(monitor: true, audio: true)
        caps(false)
        precondition(!service.listening && !service.monitoring && out.stops == 3)
        caps()
        service.setMedia(monitor: true, audio: true)
        service.disconnect()
        service.receive(kind: "pcm", data: sound)
        precondition(!service.listening && !service.monitoring && out.stops == 4 && out.count == 2)
        print("PASS PCM decoding, subscription guards, telemetry limits, stale screenshots, lock confirmation and teardown")
    }
    func reverse() {
        connect()
        service.selectScreen(1)
        service.enableInput(true)
        let s = service.sending
        precondition(!s.enabled)
        func advertise(_ edge: String, _ allowed: Bool = true) {
            receive("caps", ["input":allowed, "receive":allowed, "duplex":true, "shot":false, "audio":false,
                             "monitor":false, "action":false, "edge":edge])
        }
        advertise("left")
        s.begin()
        precondition(!pad.started)
        s.tick()
        precondition(sent.last!.0 == "renter" && reply["id"] as! Int == 1 && reply["edge"] as! String == "right")
        receive("raccept", ["id":999])
        precondition(!pad.started)
        receive("raccept", ["id":1])
        precondition(s.controlling && pad.started)
        pad.handler?(.motion(3.75, -8))
        pad.handler?(.motion(1.5, 2))
        s.tick()
        precondition(sent.last!.0 == "rmove" && reply["x"] as! Int == 5 && reply["y"] as! Int == -6)
        pad.handler?(.button(0, true))
        pad.handler?(.button(0, false))
        precondition(sent.last!.0 == "rbutton" && reply["button"] as! Int == 0 && reply["down"] as! Bool == false)
        pad.handler?(.wheel(0, 120))
        s.tick()
        precondition(sent.last!.0 == "rscroll" && reply["x"] as! Int == 0 && reply["y"] as! Int == 120)
        let wheelStart = sent.count
        pad.handler?(.wheel(-0.5, 0.5))
        s.tick()
        precondition(sent.count == wheelStart)
        pad.handler?(.wheel(-0.5, 0.5))
        s.tick()
        precondition(sent.last!.0 == "rscroll" && reply["x"] as! Int == -1 && reply["y"] as! Int == 1)
        for (key, vk): (CGKeyCode, Int) in [(58,0xA4), (61,0xA5), (59,0xA2), (62,0xA3), (54,0xA3)] {
            pad.handler?(.key(key, true))
            precondition(sent.last!.0 == "rkey" && reply["key"] as! Int == vk)
            pad.handler?(.key(key, false))
        }
        pad.handler?(.key(55, true))
        precondition(sent.last!.0 == "rkey" && reply["key"] as! Int == 0xA2)
        s.canPaste = { false }
        let count = sent.count
        pad.handler?(.key(9, true))
        s.tick()
        precondition(sent.count == count)
        s.canPaste = { true }
        s.tick()
        precondition(sent.last!.0 == "rkey" && reply["key"] as! Int == 0x56)
        pad.handler?(.key(9, false))
        pad.handler?(.key(55, false))
        now += 0.12
        s.tick()
        precondition(sent.last!.0 == "rhold")
        receive("ralive", ["id":1])
        now += 0.40
        s.tick()
        precondition(s.controlling)
        receive("rreturn", ["id":1, "pos":0.3])
        precondition(!s.controlling && !pad.started && pad.returned!.x == 2548)
        s.begin()
        s.tick()
        receive("raccept", ["id":2])
        precondition(s.controlling)
        pad.handler?(.key(55, true))
        s.canPaste = { false }
        pad.handler?(.key(9, true))
        let ignored = sent.count
        pad.handler?(.key(9, false))
        s.canPaste = { true }
        s.tick()
        precondition(sent.count == ignored)
        s.canPaste = { false }
        pad.handler?(.key(9, true))
        change += 1
        s.canPaste = { true }
        s.tick()
        pad.handler?(.key(9, true))
        precondition(sent.count == ignored)
        pad.handler?(.key(9, false))
        pad.handler?(.lostFocus)
        precondition(sent.last!.0 == "rleave" && !s.controlling)
        s.begin()
        s.tick()
        receive("raccept", ["id":3])
        let escCount = sent.count
        pad.handler?(.key(53, true))
        pad.handler?(.key(53, false))
        precondition(sent.count == escCount && s.controlling) // older Windows
        s.shortcut()
        precondition(sent.last!.0 == "rleave" && !s.controlling)
        s.begin()
        s.tick()
        receive("raccept", ["id":4])
        now += 0.51
        s.tick()
        precondition(!s.controlling && s.enabled && !pad.started)
        s.tick() // Leave the edge before returning.
        pad.point = CGPoint(x: 2559, y: 500)
        now += 0.6
        s.tick()
        now += 0.2
        s.tick()
        s.tick()
        precondition(sent.last!.0 == "renter" && reply["id"] as! Int == 5)
        receive("raccept", ["id":5])
        precondition(s.controlling)
        advertise("left", false)
        precondition(!s.controlling && !s.enabled && !pad.started)
        let screens = desk.displays
        precondition(DeskEdge.left.seam(at: CGPoint(x:0,y:90), on:screens[0], screens:screens) == nil)
        precondition(DeskEdge.left.seam(at: CGPoint(x:0,y:930), on:screens[0], screens:screens) != nil)
        precondition(DeskEdge.right.seam(at: CGPoint(x:2559,y:0), on:screens[0], screens:screens) == nil)
        advertise("left")
        s.dwellMS = 0
        pad.idle = false
        s.shortcut()
        s.tick()
        precondition(!pad.started && !s.controlling)
        pad.idle = true
        s.tick()
        s.tick()
        precondition(sent.last?.0 == "renter")
        receive("raccept", ["id":6])
        precondition(s.controlling)
        s.shortcut()
        precondition(!s.controlling && sent.last?.0 == "rleave")
        s.shortcut()
        now += 0.7
        s.tick()
        s.tick()
        precondition(!s.controlling && sent.last?.0 == "rleave")
        service.disconnect()
        precondition(!s.enabled && !s.available && !s.controlling)
        print("PASS reverse focus handshake, mixed DPI seam exclusions, VK mapping, wheel/buttons, clipboard wait, Esc and watchdog")
    }
    func duplex() {
        let a = String(repeating: "a", count: 64)
        let b = String(repeating: "b", count: 64)
        let s = service.sending
        connect(a)
        let old = ["input":true, "receive":true, "shot":true, "audio":false, "monitor":false, "action":false] as [String:Any]
        receive("caps", old.merging(["edge":"left"]) { $1 })
        service.enableInput(true)
        precondition(!service.allowed && !s.enabled && service.confirmed)
        caps(true, "left")
        precondition(service.allowed && s.enabled && service.screenID == 1 && service.dwellMS == 90)
        service.disconnect()
        connect(a)
        precondition(service.screenID == 1 && !service.allowed && service.duplexEnabled)
        caps(true, "left")
        precondition(service.allowed && s.enabled && reply["input"] as! Bool)
        let before = sent.count
        caps(true, "left")
        precondition(sent.count == before + 1 && sent.last!.0 == "allow" && reply["duplex"] as! Bool)
        caps(false, "left")
        precondition(!service.allowed && !s.enabled && service.duplexEnabled)
        caps(true, "left")
        precondition(service.allowed && s.enabled && reply["input"] as! Bool)

        // Windows wins while both offers are pending. Stale accepts cannot
        // create a second visit. Simulated movement on Mac cannot bounce back.
        s.begin()
        s.tick()
        precondition(sent.last!.0 == "renter")
        let offer = reply["id"] as! Int
        enter(1, "left")
        precondition(service.active && !s.controlling && pad.handler == nil)
        precondition(sent.suffix(2).map { $0.0 } == ["rleave", "accept"])
        receive("raccept", ["id":offer])
        precondition(!s.controlling && service.active)
        s.begin()
        pad.point = CGPoint(x: 2559, y: 500)
        now += 0.3
        receive("hold", ["id":1])
        now += 0.3
        s.tick()
        now += 0.12
        s.tick()
        precondition(pad.handler == nil && service.active)
        key(1, 0x41, true)
        desk.moveLocally(CGPoint(x: 345, y: 245))
        service.checkDeadlines()
        guard case .key(0, true, _) = desk.events.last!.0 else { fatalError() }
        precondition(service.active && !service.authPaused)
        receive("leave", ["id":1])
        guard case .key(0, false, _) = desk.events.last!.0 else { fatalError() }
        precondition(!service.active && service.allowed && s.enabled)
        now += 0.7
        s.tick()
        now += 0.2
        s.tick()
        precondition(pad.handler == nil)
        pad.point.x -= 15
        s.tick()
        pad.point.x += 15
        s.tick()
        now += 0.08
        s.tick()
        precondition(pad.handler == nil)
        now += 0.02
        s.tick()
        s.tick()
        precondition(sent.last!.0 == "renter")
        let live = reply["id"] as! Int
        receive("raccept", ["id":live])
        precondition(s.controlling && pad.started)
        enter(2, "left")
        precondition(s.controlling && !service.active && sent.last!.0 == "return")
        caps(true, "left")
        precondition(s.controlling && service.allowed)
        let escCount = sent.count
        pad.handler?(.key(53, true))
        pad.handler?(.key(53, false))
        precondition(sent.count == escCount && s.controlling) // older Windows
        s.shortcut()
        precondition(service.allowed && s.enabled && !s.controlling && !pad.started)

        // A changed layout, unlike a replayed caps frame, stops active input.
        enter(3, "left")
        key(3, 0xA2, true)
        caps(true, "right")
        precondition(!service.active && service.allowed && desk.events.last!.1.isEmpty)
        enter(4)
        key(4, 0x1B, true)
        precondition(service.active && service.allowed)
        receive("leave", ["id":4])
        service.setDwell(0)
        s.tick()
        pad.point = CGPoint(x: 0, y: 930)
        now += 1
        s.tick()
        now += 1
        s.tick()
        precondition(pad.handler == nil)
        s.begin()
        s.tick()
        let manual = reply["id"] as! Int
        receive("raccept", ["id":manual])
        precondition(pad.started)
        pad.handler?(.key(55, true))
        service.disconnect()
        precondition(!s.controlling && !s.enabled && !pad.started && sent.last!.0 == "rleave")

        // New app instance, same authenticated pair. The default display can
        // disappear during sleep and must fall back even on a stale ID.
        let other = DeskTest(defaults: defaults)
        other.connect(a)
        other.caps()
        precondition(other.service.allowed && other.service.confirmed && other.service.dwellMS == 0)
        other.service.selectScreen(2)
        other.service.setDwell(180)
        other.service.disconnect()
        let removed = other.desk.displays.removeLast()
        other.connect(a)
        other.caps()
        precondition(other.service.screenID == 1 && other.service.allowed)
        other.desk.displays.append(removed)
        other.service.refresh()
        precondition(other.service.screenID == 2 && other.service.allowed)
        other.service.disconnect()
        connect(a)
        caps()
        precondition(service.screenID == 2 && service.dwellMS == 180 && service.allowed)
        connect(b)
        caps()
        precondition(!service.allowed && !service.confirmed && service.dwellMS == 90 && service.screenID == 1)
        service.enableInput(true)
        service.returnControl()
        connect(b)
        caps()
        precondition(!service.allowed && !service.duplexEnabled && service.confirmed)
        connect(a)
        caps()
        precondition(service.allowed)
        service.forgetPair()
        connect(a)
        caps()
        precondition(!service.allowed && !service.confirmed)
        connect(b)
        caps()
        service.enableInput(true)
        service.disconnect()
        let paused = DeskTest(defaults: defaults)
        paused.service.forgetPair()
        connect(b)
        caps()
        precondition(!service.allowed && !service.confirmed)
        connect()
        caps()
        service.enableInput(true)
        precondition(service.allowed && !service.remembersPair)
        connect()
        caps()
        precondition(!service.allowed && !service.confirmed)
        service.disconnect()
        print("PASS duplex arbitration, automatic dwell, edge reentry, persistent pair isolation, display changes and forget")
    }
    func quartz() {
        let source = CGEventSource(stateID: .privateState)!
        let p = CGPoint(x: -110, y: 17)
        let click = DeskEvent.button(p, 4, down: true, count: 2).make(source: source, flags: .maskCommand)!
        precondition(click.type == .otherMouseDown && click.location == p &&
                     click.getIntegerValueField(.mouseEventButtonNumber) == 4 && click.flags.contains(.maskCommand))
        let modifier = DeskEvent.key(55, down: true, repeating: false).make(source: source, flags: .maskCommand)!
        precondition(modifier.type == .flagsChanged)
        let scroll = DeskEvent.scroll(p, 40, -40).make(source: source, flags: [])!
        precondition(scroll.type == .scrollWheel && scroll.location == p)
        for (x, y): (Int32, Int32) in [(0, 40), (40, 0), (-1, 1), (1, -1), (-40, -40)] {
            let cg = DeskEvent.scroll(p, x, y).make(source: source, flags: .maskShift)!
            let event = NSEvent(cgEvent: cg)!
            precondition(event.hasPreciseScrollingDeltas && event.modifierFlags.contains(.shift))
            precondition(event.scrollingDeltaX == -CGFloat(x) && event.scrollingDeltaY == CGFloat(y))
            guard case let .wheel(dx, dy) = DeskPadEvent.scroll(event) else { fatalError() }
            precondition(dx == Double(x) * 3 && dy == Double(y) * 3)
        }
        let detent = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2,
                             wheel1: 1, wheel2: -1, wheel3: 0)!
        guard case .wheel(120, 120) = DeskPadEvent.scroll(NSEvent(cgEvent: detent)!) else { fatalError() }
        let drag = DeskEvent.move(p, 5, -4, drag: 1).make(source: source, flags: [])!
        precondition(drag.type == .rightMouseDragged && drag.location == p)
        print("PASS isolated Quartz event construction, no events posted")
    }
}

@main enum InterconnectTests {
    @MainActor static func main() {
        let tests = DeskTest()
        tests.controls()
        DeskTest().securePrompt()
        DeskTest().windowsShortcuts()
        DeskTest().clipboardShortcut()
        DeskTest().switchEntry()
        DeskTest().optionalEdgeReturn()
        tests.geometry()
        tests.media()
        tests.reverse()
        let suite = "XinhuDuplexTests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        DeskTest(defaults: defaults).duplex()
        DeskTest(defaults: defaults).manualInput()
        DeskTest(defaults: defaults).rememberedCursor()
        tests.quartz()
    }
}
