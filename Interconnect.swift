import AppKit

struct DeskCapabilities: Decodable, Equatable {
    var input = false, monitor = false, audio = false, shot = false, action = false
    var edge: DeskEdge?
    var receive: Bool?
    var duplex: Bool?
    var securePause: Bool?
    var escapeKey, edgeSwitch: Bool?
    var ready: Bool { input && receive == true && duplex == true && edge != nil }
}

struct DeskTelemetry: Decodable {
    let cpu, memoryUsedMiB, memoryTotalMiB, gpu, vramUsedMiB, vramTotalMiB: Double?
    let powerW, temperatureC: Double?
    let gpuName, taskEvent: String?
    var isValid: Bool {
        let percentages = [cpu, gpu].compactMap { $0 }
        let capacities = [memoryUsedMiB, memoryTotalMiB, vramUsedMiB, vramTotalMiB, powerW].compactMap { $0 }
        return percentages.allSatisfy { (0...100).contains($0) }
            && capacities.allSatisfy { (0...1_000_000_000).contains($0) }
            && (-100...300).contains(temperatureC ?? 0)
            && [gpuName, taskEvent].compactMap { $0 }.allSatisfy { $0.utf8.count <= 512 }
    }
}

enum DeskAction: String, CaseIterable, Identifiable {
    case inbox, blender, ue, mmd, lock
    var id: String { rawValue }
    var title: String {
        switch self {
        case .inbox: "打开接收目录"
        case .blender: "Blender"
        case .ue: "Unreal Engine"
        case .mmd: "MMD"
        case .lock: "锁定 Windows"
        }
    }
}

private struct DeskPacket: Decodable {
    let id: Int
    let x, y, button, key, gate: Int?
    let down: Bool?
    let edge: DeskEdge?
    let center, edgeReturn: Bool?
    let pos: Double?
}

private struct DeskReply: Encodable {
    let id: Int
    var pos: Double?
    var gate: Int?
}

/// Saved against the authenticated pair, never an IP address, name or
/// temporary session ID. Missing pair IDs are deliberately session-only.
private struct DeskPreference: Codable {
    var enabled = false
    var confirmed = false
    var manualSecureInput: Bool? // Missing on pre-5.2.13 pairs. Never infer from duplex.
    // One normalized landing per display, local to this authenticated pair.
    // Optional so older grants decode without prompting for consent again.
    var cursorPositions: [String: CGPoint]?
    var display: CGDirectDisplayID = 0
    var dwellMS = 90
}

@MainActor final class Interconnect: NSObject, ObservableObject {
    @Published private(set) var connected = false
    @Published private(set) var caps = DeskCapabilities()
    @Published private(set) var allowed = false
    @Published private var preference = DeskPreference()
    var duplexEnabled: Bool { preference.enabled }
    var confirmed: Bool { preference.confirmed }
    var dwellMS: Int { caps.edgeSwitch == false ? 0 : preference.dwellMS }
    var remembersPair: Bool { pairKey != nil }
    var manualSecureInput: Bool {
        remembersPair && confirmed && duplexEnabled && preference.manualSecureInput == true
    }
    private var manualAvailable: Bool { manualSecureInput && caps.ready && caps.securePause == true }
    var canChooseManualInput: Bool {
        connected && remembersPair && confirmed && duplexEnabled && trusted && caps.ready && caps.securePause == true
            && !active && !sending.controlling && !input.secure && input.consoleActive
    }

    func setManualSecureInput(_ value: Bool) {
        guard connected, remembersPair, !value || canChooseManualInput else { return }
        if !value { endVisits() }
        preference.manualSecureInput = value
        savePreference()
        refresh()
    }
    private let defaults: UserDefaults
    private var pairKey: String?
    private static let lastPair = "interconnect.lastDuplexPair"
    private static let prefix = "interconnect.duplex."
    private var announced: Bool?
    @Published private(set) var active = false
    @Published private(set) var authPaused = false
    @Published private(set) var trusted = false
    @Published private(set) var screens: [DeskDisplay] = []
    @Published private(set) var screenID: CGDirectDisplayID = 0
    @Published private(set) var inputStatus = ""
    @Published private(set) var status = ""
    @Published private(set) var monitoring = false
    @Published private(set) var listening = false
    @Published private(set) var capturing = false
    @Published private(set) var stats: DeskTelemetry?
    @Published private(set) var taskEvent = ""
    @Published var speed = 1.0
    @Published var volume: Float = 0.6 {
        didSet { speaker.volume = max(0, min(1, volume)) }
    }

    let sending: DeskSender
    private var sender: ((String, Data) -> Bool)?
    private var storeScreenshot: ((Data, @escaping (Bool) -> Void) -> Void)?
    private let input: DeskInputDevice
    private let speaker: DeskAudioDevice
    private let clock: () -> TimeInterval
    private let pasteboardChange: () -> Int
    private var timer: Task<Void, Never>?
    private var crossing: DeskCrossing?
    private var lastID = 0
    private var nextPermissionCheck: TimeInterval = 0
    private var lastStats: TimeInterval = 0
    private var lastSound: TimeInterval?
    private var capture: (start: TimeInterval, change: Int)?
    private var captureGeneration: UInt64 = 0
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    init(input: DeskInputDevice = DeskQuartz(), speaker: DeskAudioDevice = DeskAudio(), pad: DeskPad = DeskLocalPad(),
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         pasteboardChange: @escaping () -> Int = { NSPasteboard.general.changeCount },
         defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.sending = DeskSender(pad: pad, clock: clock, change: pasteboardChange)
        self.input = input
        self.speaker = speaker
        self.clock = clock
        self.pasteboardChange = pasteboardChange
        super.init()
        sending.canBegin = { [weak self] in
            guard let self else { return false }
            return self.allowed && self.crossing == nil && !self.input.secure
        }
    }

    func connect(pairID: String? = nil, send: @escaping (String, Data) -> Bool,
                 screenshot: @escaping (Data, @escaping (Bool) -> Void) -> Void) {
        disconnect()
        DeskTrace.state("link-up")
        pairKey = pairID.flatMap { id in
            guard id.utf8.count == 64, id.allSatisfy({ $0.isHexDigit }) else { return nil }
            return Self.prefix + id.lowercased()
        }
        preference = pairKey.flatMap { defaults.data(forKey: $0) }
            .flatMap { try? decoder.decode(DeskPreference.self, from: $0) } ?? DeskPreference()
        if !preference.confirmed { preference.enabled = false }
        sending.dwellMS = preference.dwellMS
        screenID = preference.display
        sender = send
        storeScreenshot = screenshot
        connected = true
        refresh()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        center.addObserver(self, selector: #selector(refresh), name: NSApplication.didBecomeActiveNotification, object: nil)
        timer = Task { [weak self] in
            while !Task.isCancelled {
                let delay = self?.active == true || self?.sending.controlling == true ? 40 : 225
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let self, self.connected else { break }
                self.checkDeadlines()
            }
        }
    }

    func disconnect() {
        if connected { DeskTrace.state("link-down") }
        timer?.cancel()
        timer = nil
        NotificationCenter.default.removeObserver(self)
        sending.configure(false, edge: .left, send: nil)
        finishInput()
        sender = nil
        storeScreenshot = nil
        announced = nil
        cancelCapture()
        if listening { speaker.stop() }
        lastSound = nil
        lastID = 0
        connected = false
        allowed = false
        preference = DeskPreference()
        monitoring = false
        listening = false
        caps = DeskCapabilities()
        stats = nil
        inputStatus = ""
        status = ""
        taskEvent = ""
    }

    private func savePreference() {
        guard connected, let pairKey, let data = try? encoder.encode(preference) else { return }
        defaults.set(data, forKey: pairKey)
        defaults.set(pairKey, forKey: Self.lastPair)
    }

    func forgetPair() {
        // Forget also works if the app launched with syncing paused.
        let key = pairKey ?? (connected ? nil : defaults.string(forKey: Self.lastPair))
        if connected { returnControl() }
        if let key, key.hasPrefix(Self.prefix) {
            defaults.removeObject(forKey: key)
            if defaults.string(forKey: Self.lastPair) == key { defaults.removeObject(forKey: Self.lastPair) }
        }
        pairKey = nil
        preference = DeskPreference()
    }

    @objc func refresh() {
        trusted = input.trusted
        nextPermissionCheck = clock() + 1
        let next = input.displays
        if next != screens || !next.contains(where: { $0.id == screenID }) {
            endVisits()
            screens = next
            screenID = next.first(where: { $0.id == preference.display })?.id ?? next.first?.id ?? 0
        }
        reconcile()
    }

    @objc private func screensChanged() {
        endVisits()
        refresh()
    }

    func selectScreen(_ id: CGDirectDisplayID) {
        guard id != screenID, screens.contains(where: { $0.id == id }) else { return }
        endVisits()
        screenID = id
        preference.display = id
        savePreference()
        reconcile()
    }

    func setDwell(_ value: Int) {
        guard [0, 50, 90, 180, 300].contains(value) else { return }
        preference.dwellMS = value
        sending.dwellMS = dwellMS
        savePreference()
    }

    func requestPermission() {
        guard connected else { return }
        input.requestPermission()
        refresh()
    }

    private func send<T: Encodable>(_ kind: String, _ payload: T) -> Bool {
        guard let bytes = try? encoder.encode(payload) else { return false }
        return sender?(kind, bytes) == true
    }

    /// Only the switch and explicit emergency stop change the saved grant.
    /// A switch, a lock or a lost connection never revoke it.
    func enableInput(_ value: Bool) {
        guard connected else { return }
        if value { preference.confirmed = true }
        else { preference.manualSecureInput = nil }
        preference.enabled = value
        savePreference()
        inputStatus = ""
        refresh()
    }

    func returnControl() { enableInput(false) }

    private func endVisits() {
        sending.configure(false, edge: .left, send: sender)
        finishInput()
    }

    private func updateGate(_ visit: DeskCrossing, protected: Bool, now: TimeInterval) -> Bool {
        guard visit.updateGate(protected: protected, at: now) else { return true }
        if !authPaused {
            authPaused = true
            inputStatus = protected && !visit.manual
                ? "请在 Mac 本机完成验证，或用切屏键返回 Windows。"
                : "请松开键鼠，稍停后继续操作。"
            DeskTrace.state("auth-paused")
        }
        guard send("alive", DeskReply(id: visit.id, gate: visit.gate)) else {
            finishInput(message: "暂停确认失败，已返回。")
            return false
        }
        return true
    }

    private func reconcile(resend: Bool = false) {
        guard connected else { return }
        let display = screens.first(where: { $0.id == screenID })
        let protected = input.secure
        let retain = caps.securePause == true && crossing != nil
        let canJoin = duplexEnabled && caps.ready && trusted && display != nil && input.consoleActive
            && (retain || (!authPaused && (!protected || manualAvailable)))
        if canJoin, retain, let visit = crossing, protected || visit.protected || authPaused {
            guard updateGate(visit, protected: protected, now: clock()) else { return }
        }
        if !canJoin {
            allowed = false
            endVisits()
            if duplexEnabled && trusted && protected {
                inputStatus = "安全输入期间暂时停用跨屏。"
            } else { inputStatus = "" }
        }
        // Re-acknowledge even identical capabilities after the peer wakes or
        // changes displays. A failed announcement is retried by the watchdog.
        if caps.duplex == true || announced == true {
            if resend || announced != canJoin {
                guard send("allow", ["input": canJoin, "duplex": true, "escapeKey": true]) else {
                    announced = nil
                    allowed = false
                    endVisits()
                    inputStatus = "连接繁忙，正在重试双向跨屏。"
                    return
                }
                announced = canJoin
            }
        }
        guard canJoin, let display, let edge = caps.edge else { return }
        if !allowed { inputStatus = "" }
        allowed = true
        // A manual grant is strictly Windows → Mac. Also shut down an
        // already pending or live outgoing visit when secure input begins.
        if protected {
            if sending.enabled { sending.configure(false, edge: .left, send: sender) }
            return
        }
        sending.configure(true, edge: edge.opposite, send: sender)
        sending.enable(on: display, screens: screens)
    }

    private func finishInput(reply: Bool = true, message: String = "") {
        guard let visit = crossing else { return }
        crossing = nil
        if active {
            // A leave can arrive before the next timer or pointer packet.
            visit.syncLocalPointer()
            if visit.shortcut && !authPaused {
                let screen = visit.screen
                let saved = screen.relativePoint(visit.point)
                if preference.cursorPositions?[screen.cursorKey] != saved {
                    var positions = preference.cursorPositions ?? [:]
                    positions[screen.cursorKey] = saved
                    preference.cursorPositions = positions
                    savePreference()
                }
            }
        }
        if authPaused {
            authPaused = false
            nextPermissionCheck = 0
            DeskTrace.state("auth-ended")
        }
        active = false
        visit.finish()
        sending.resetEdge()
        if reply { _ = send("return", DeskReply(id: visit.id, pos: visit.position)) }
        inputStatus = message
    }

    private func mayContinue(_ visit: DeskCrossing, now: TimeInterval) -> Bool {
        if now - visit.heartbeat >= 0.5 || visit.pauseExpired(at: now) {
            DeskTrace.state("receive-watchdog")
            finishInput(message: "连接超时，已释放全部按键。")
            return false
        }
        // Both physical keyboards can be used throughout a visit. A native
        // pointer move changes the origin of the next Windows delta or click.
        if !authPaused { visit.syncLocalPointer() }
        return true
    }

    func checkDeadlines() {
        let now = clock()
        // Settings changes need not reactivate a menu bar app. Silently
        // re-check the event posting grant and never trigger a system prompt.
        if connected && (now >= nextPermissionCheck || active || sending.controlling) {
            nextPermissionCheck = now + 1
            let permitted = input.trusted
            if trusted != permitted { trusted = permitted }
            if !allowed || !trusted || authPaused || !sending.enabled || input.secure || !input.consoleActive {
                reconcile()
            }
        }
        if let visit = crossing { _ = mayContinue(visit, now: now) }
        if let capture, now - capture.start >= 35 {
            cancelCapture()
            status = "截图请求已超时，请检查 Windows 端权限。"
        }
        if monitoring && stats != nil && now - lastStats > 7 { stats = nil }
        // WASAPI may send no packets while the output is silent. Drop only
        // the idle playback graph. The next packet will recreate it.
        if listening, let lastSound, now - lastSound > 8 {
            speaker.stop()
            self.lastSound = nil
        }
    }

    private func receiveInput(_ kind: String, _ data: Data) {
        guard data.count <= 256, let packet = try? decoder.decode(DeskPacket.self, from: data), packet.id > 0 else {
            finishInput(message: "跨屏消息无效，已返回。")
            return
        }
        let now = clock()
        if kind == "enter" {
            guard packet.id > lastID else { return }
            lastID = packet.id
            // An edge offer must never acquire a manual secure-input grant.
            // The wire name "center" denotes a shortcut, not a coordinate.
            let shortcut = packet.center == true
            let manual = manualAvailable && shortcut
            guard crossing == nil, !sending.controlling, caps.ready, allowed, input.trusted, input.consoleActive,
                  shortcut || caps.edgeSwitch != false, !input.secure || manual,
                  let edge = packet.edge, edge == caps.edge,
                  let position = packet.pos, (0...1).contains(position),
                  let screen = input.displays.first(where: { $0.id == screenID }) else {
                _ = send("return", DeskReply(id: packet.id, pos: 0.5))
                return
            }
            // Windows wins simultaneous offers. An already live visit in
            // either direction is never preempted by a competing offer.
            sending.yieldOffer()
            guard input.activate(screen: screen, manual: manual) else {
                _ = send("return", DeskReply(id: packet.id, pos: position))
                return
            }
            // Older senders always expected to be able to return at the seam.
            let visit = DeskCrossing(id: packet.id, screen: screen, edge: edge, position: position,
                                     shortcut: shortcut, savedPoint: preference.cursorPositions?[screen.cursorKey],
                                     edgeReturn: caps.edgeSwitch != false && (packet.edgeReturn ?? true),
                                     manual: manual, at: now, device: input)
            crossing = visit
            guard visit.enter(), send("accept", DeskReply(id: packet.id)) else {
                finishInput(message: "跨屏连接失败，已返回。")
                return
            }
            active = true
            if manual { DeskTrace.state("mac-accepted-manual") }
            else if shortcut { DeskTrace.state("mac-accepted-shortcut") }
            else { DeskTrace.state("mac-accepted") }
            inputStatus = ""
            return
        }
        guard let visit = crossing, visit.id == packet.id else { return }
        if kind == "leave" { DeskTrace.state("windows-ended"); finishInput(reply: false); return }
        guard input.trusted else { refresh(); return }
        let expectedGate = visit.gate
        if authPaused || visit.protected != input.secure { reconcile() }
        guard crossing === visit, mayContinue(visit, now: now) else { return }
        if authPaused && kind != "hold" { return }
        let ok: Bool
        switch kind {
        case "hold":
            visit.heartbeat = now
            if authPaused, let ack = packet.gate, ack == expectedGate {
                guard visit.acknowledge(ack, at: now) else {
                    finishInput(message: "未能恢复键鼠，已返回。")
                    return
                }
                if visit.gate == nil {
                    authPaused = false
                    inputStatus = ""
                    DeskTrace.state("auth-resumed")
                }
            }
            ok = send("alive", DeskReply(id: visit.id, gate: visit.gate))
        case "move", "scroll":
            guard let dx = packet.x, let dy = packet.y,
                  (-65535...65535).contains(dx), (-65535...65535).contains(dy) else {
                finishInput(message: "位移数据无效，已返回。")
                return
            }
            if kind == "move" {
                switch visit.move(dx, dy, speed: min(2, max(0.5, speed)), at: now) {
                case .moved: break
                case .returnAtEdge:
                    DeskTrace.state("mac-return-edge")
                    finishInput()
                case .failed:
                    DeskTrace.state("mac-move-failed")
                    finishInput(message: "无法移动指针，已返回。")
                }
                return
            }
            ok = visit.scroll(dx, dy)
        case "button":
            guard let b = packet.button, (0...4).contains(b), let down = packet.down else {
                finishInput(message: "鼠标消息无效，已返回。")
                return
            }
            ok = visit.button(b, down: down, now: now)
        case "key":
            guard let key = packet.key, (1...255).contains(key), let down = packet.down else {
                finishInput(message: "按键无效，已返回。")
                return
            }
            if key == 0x1B && caps.escapeKey != true { return }
            ok = visit.key(key, down: down)
        default: return
        }
        if !ok { finishInput(message: "跨屏连接中断，已返回。") }
    }

    func setMedia(monitor: Bool, audio: Bool) {
        let m = connected && caps.monitor && monitor
        let a = connected && caps.audio && audio
        let ok = send("subscribe", ["monitor": m, "audio": a])
        if listening && (!a || !ok) { speaker.stop() }
        listening = a && ok
        if !listening { lastSound = nil }
        monitoring = m && ok
        if !monitoring { stats = nil; taskEvent = "" }
        if !ok && connected { status = "请求未送达，请检查连接。" }
        else { status = "" }
    }

    func captureScreen() {
        guard connected, caps.shot, !capturing else { return }
        let change = pasteboardChange()
        guard sender?("capture", Data("primary".utf8)) == true else {
            status = "截图请求未送达，请重试。"
            return
        }
        status = "等待 Windows 主屏幕截图…"
        capture = (clock(), change)
        capturing = true
    }

    private func cancelCapture() {
        capture = nil
        capturing = false
        captureGeneration &+= 1
    }

    func perform(_ action: DeskAction, confirmed: Bool = false) {
        guard connected, caps.action, action != .lock || confirmed else { return }
        status = sender?("action", Data(action.rawValue.utf8)) == true
            ? "请求已发送，请在 Windows 上确认。" : "操作请求未送达，请重试。"
    }

    func receive(kind: String, data: Data) {
        guard connected else { return }
        switch kind {
        case "motionReady": DeskTrace.state("motion-udp-confirmed")
        case "caps":
            guard data.count <= 1024, let next = try? decoder.decode(DeskCapabilities.self, from: data) else { return }
            if next.edge != caps.edge || next.securePause != caps.securePause { endVisits() }
            if !next.shot { cancelCapture() }
            caps = next
            sending.escapeKey = next.escapeKey == true
            sending.dwellMS = dwellMS
            reconcile(resend: true)
            if (!next.monitor && monitoring) || (!next.audio && listening) {
                setMedia(monitor: monitoring, audio: listening)
            }
        case "enter", "move", "button", "scroll", "key", "hold", "leave": receiveInput(kind, data)
        case "raccept", "ralive", "rreturn": sending.receive(kind, data: data)
        case "stats":
            guard monitoring, data.count <= 8192, let info = try? decoder.decode(DeskTelemetry.self, from: data),
                  info.isValid else { return }
            stats = info
            lastStats = clock()
            if let event = info.taskEvent, !event.isEmpty { taskEvent = event }
        case "pcm":
            guard listening else { return }
            guard data.count <= 16384, !data.isEmpty, data.count % 4 == 0, speaker.push(data) else {
                setMedia(monitor: monitoring, audio: false)
                status = "无法播放 Windows 音频，请检查本机输出设备。"
                return
            }
            lastSound = clock()
        case "screenshot":
            guard let capture, caps.shot, let storeScreenshot else { return }
            self.capture = nil
            guard clock() - capture.start < 35, capture.change == pasteboardChange() else {
                cancelCapture()
                status = "请求超时或剪贴板已更改，未写入截图。"
                return
            }
            guard data.count <= 48 << 20, data.starts(with: [137,80,78,71,13,10,26,10]) else {
                cancelCapture()
                status = "截图格式无效或超过大小限制。"
                return
            }
            // ClipboardBoard validates, decodes, and tags the item to prevent a return trip.
            storeScreenshot(data) { [weak self, captureGeneration] ok in
                guard let self, self.captureGeneration == captureGeneration else { return }
                self.cancelCapture()
                self.status = ok ? "Windows 截图已复制，可按 ⌘V 粘贴。" : "未写入截图，请检查图片开关后重试。"
            }
        case "response":
            guard data.count <= 512, let message = String(data: data, encoding: .utf8) else { return }
            if message.hasPrefix("shot:") {
                cancelCapture()
                status = String(message.dropFirst(5))
            } else if message.hasPrefix("audio:") {
                setMedia(monitor: monitoring, audio: false)
                status = String(message.dropFirst(6))
            } else if message.hasPrefix("monitor:") {
                setMedia(monitor: false, audio: listening)
                status = String(message.dropFirst(8))
            } else {
                status = message
            }
        default: break
        }
    }
}
