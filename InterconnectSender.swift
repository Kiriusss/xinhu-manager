import AppKit
import Carbon
import OSLog

// State changes only. Never log a key, clipboard content, window title,
// pointer position, peer address or pairing identifier.
enum DeskTrace {
    private static let log = Logger(subsystem:"local.kirius.xinhu-manager", category:"Crossing")
    static func state(_ event: StaticString) {
        let label = String(describing:event)
        log.notice("Crossing \(label, privacy: .public)")
    }
    static func reason(_ reason: String?) -> String? {
        switch reason {
        case "heartbeat": return "Windows 等待心跳超时，已返回 Mac。"
        case "local": return "已由 Windows 的本机键鼠接回。"
        case "desktop": return "Windows 指针或前台窗口发生变化，已返回 Mac。"
        case "destination": return "Windows 目标窗口拒绝输入，请切到普通应用。"
        case "busy": return "Windows 正在切换或有按键未释放。"
        case "permission": return "Windows 暂时无法接收。请检查桌面权限及修饰键。"
        case "initialization": return "Windows 接收组件暂时不可用。"
        default: return nil
        }
    }
    static func returned(_ reason: String?) {
        if let label = self.reason(reason) { log.notice("Crossing \(label, privacy: .public)") }
        else { state("windows-return") }
    }
}

extension DeskEdge {
    var opposite: DeskEdge {
        switch self {
        case .left: .right
        case .right: .left
        case .top: .bottom
        case .bottom: .top
        }
    }

    func seam(at point: CGPoint, on display: DeskDisplay, screens: [DeskDisplay]) -> Double? {
        let rect = display.bounds
        guard rect.contains(point) else { return nil }
        var outside = point
        switch self {
        case .left:
            guard point.x < rect.minX + 2 else { return nil }
            outside.x = rect.minX - 1
        case .right:
            guard point.x >= rect.maxX - 2 else { return nil }
            outside.x = rect.maxX
        case .top:
            guard point.y < rect.minY + 2 else { return nil }
            outside.y = rect.minY - 1
        case .bottom:
            guard point.y >= rect.maxY - 2 else { return nil }
            outside.y = rect.maxY
        }
        guard !screens.contains(where: { $0.id != display.id && $0.bounds.contains(outside) }) else { return nil }
        let fraction = horizontal ? (point.y - rect.minY) / (rect.height - 1) : (point.x - rect.minX) / (rect.width - 1)
        guard (0.015...0.985).contains(fraction) else { return nil } // leave hot corners alone
        return fraction
    }
}

enum DeskPadEvent {
    case motion(Double, Double)
    case wheel(Double, Double)
    case button(Int, Bool)
    case key(CGKeyCode, Bool)
    case lostFocus

    // macOS reports positive horizontal deltas to the left, Windows to
    // the right. Trackpads use points, traditional wheels use line steps.
    static func scroll(_ event: NSEvent) -> DeskPadEvent {
        let scale = event.hasPreciseScrollingDeltas ? 3.0 : 120.0
        return .wheel(-event.scrollingDeltaX * scale, event.scrollingDeltaY * scale)
    }
}

@MainActor protocol DeskPad: AnyObject {
    var focused: Bool { get }
    var point: CGPoint { get }
    var idle: Bool { get }
    func show(_ screen: DeskDisplay, handler: @escaping (DeskPadEvent) -> Void)
    func start() -> Bool
    func close(at: CGPoint?)
}

@MainActor private final class DeskPadWindow: NSPanel {
    var onEvent: ((DeskPadEvent) -> Void)?
    var forwarding = false
    private var modifiers: Set<CGKeyCode> = []
    override var canBecomeKey: Bool { true }

    // Only events delivered to this foreground control window are eligible.
    // No tap, global keyboard hook, or background keyboard listener.
    override func sendEvent(_ event: NSEvent) {
        guard isKeyWindow && NSApp.isActive else { super.sendEvent(event); return }
        switch event.type {
        case .keyDown, .keyUp:
            if forwarding { onEvent?(.key(event.keyCode, event.type == .keyDown)) }
        case .flagsChanged:
            guard forwarding, !DeskKeyMap.flag(event.keyCode).isEmpty else { return }
            let down = modifiers.insert(event.keyCode).inserted
            if !down { modifiers.remove(event.keyCode) }
            onEvent?(.key(event.keyCode, down))
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            guard forwarding else { return }
            let down = event.type == .leftMouseDown || event.type == .rightMouseDown || event.type == .otherMouseDown
            onEvent?(.button(event.buttonNumber, down))
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            guard forwarding else { return }
            onEvent?(.motion(event.deltaX, event.deltaY))
        case .scrollWheel:
            guard forwarding else { return }
            onEvent?(.scroll(event))
        default: super.sendEvent(event)
        }
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isKeyWindow, NSApp.isActive, forwarding, event.type == .keyDown else { return false }
        onEvent?(.key(event.keyCode, true))
        return true
    }
    override func resignKey() {
        super.resignKey()
        onEvent?(.lostFocus)
    }
}

@MainActor final class DeskLocalPad: DeskPad {
    private var window: DeskPadWindow?
    private var previous: NSRunningApplication?
    private var anchor = CGPoint.zero
    private var original = CGPoint.zero
    private var hidden = false

    var focused: Bool {
        guard let window else { return false }
        guard NSApp.isActive, window.isVisible, window.isKeyWindow, NSApp.keyWindow === window else { return false }
        // The key-window change precedes the first WindowServer hit test
        // by a frame on some displays. Don't park over another application's
        // scroll view while the new panel is still appearing.
        let center = CGPoint(x: window.frame.midX, y: window.frame.midY)
        return NSWindow.windowNumber(at: center, belowWindowWithWindowNumber: 0) == window.windowNumber
    }
    var point: CGPoint {
        let p = NSEvent.mouseLocation
        return CGPoint(x: p.x, y: CGDisplayBounds(CGMainDisplayID()).height - p.y)
    }
    var idle: Bool {
        !IsSecureEventInputEnabled() && NSEvent.pressedMouseButtons == 0 && NSEvent.modifierFlags.intersection([.shift, .command, .control, .option]).isEmpty
    }

    func show(_ screen: DeskDisplay, handler: @escaping (DeskPadEvent) -> Void) {
        previous = NSWorkspace.shared.frontmostApplication
        original = point
        // Keep the foreground input surface visible but out of the way.
        // The mouse stays inside it only for the lifetime of an accepted visit.
        let height = CGDisplayBounds(CGMainDisplayID()).height
        let area = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == screen.id
        }?.visibleFrame ?? CGRect(x: screen.bounds.minX, y: height - screen.bounds.maxY,
                                  width: screen.bounds.width, height: screen.bounds.height)
        // The sending side still needs a foreground target under its
        // parked pointer. Keep it compact and separate from the menu icon.
        let frame = CGRect(x: floor(area.midX) - 4, y: area.maxY - 8, width: 8, height: 8)
        anchor = CGPoint(x: frame.midX, y: height - frame.midY)
        // A borderless NSWindow shown by a background menu bar app can
        // remain visible without receiving focus. A key NSPanel is the
        // AppKit surface for temporary, local interaction in this case.
        let w = DeskPadWindow(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        w.isFloatingPanel = true
        w.becomesKeyOnlyIfNeeded = false
        w.hidesOnDeactivate = false
        w.isReleasedWhenClosed = false
        w.level = .floating
        w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        w.backgroundColor = .windowBackgroundColor
        w.hasShadow = false
        w.acceptsMouseMovedEvents = true
        w.title = "心狐互联 · 双向跨屏"
        window = w
        w.onEvent = handler
        w.makeKeyAndOrderFront(nil)
    }

    func start() -> Bool {
        guard focused, let window, CGWarpMouseCursorPosition(anchor) == .success else { return false }
        // Relative motion in a focused window, including large movements
        // and drags. Never intercept events delivered to another app.
        guard CGAssociateMouseAndMouseCursorPosition(0) == .success else {
            CGWarpMouseCursorPosition(original)
            return false
        }
        window.forwarding = true
        NSCursor.hide()
        hidden = true
        return true
    }

    func close(at p: CGPoint?) {
        let restore = focused
        window?.onEvent = nil
        window?.forwarding = false
        if hidden {
            CGAssociateMouseAndMouseCursorPosition(1)
            CGWarpMouseCursorPosition(p ?? original)
            NSCursor.unhide()
            hidden = false
        }
        window?.orderOut(nil)
        window = nil
        if restore, let previous, previous.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previous.activate()
        }
        previous = nil
    }
}

private struct SenderMessage: Encodable {
    let id: Int
    var edgeReturn: Bool?
    var edge: DeskEdge?
    var pos: Double?
    var x, y, button, key: Int?
    var down: Bool?
}
private struct SenderReply: Decodable { let id: Int; let pos: Double?; let reason: String? }

// A single system-registered chord, available only for an enabled, live pair.
// No background keyboard monitor, no association with printable text.
@MainActor private enum DeskSwitchKey {
    private static weak var owner: DeskSender?
    private static var registration: EventHotKeyRef?
    private static var handler: EventHandlerRef?
    private static let id = EventHotKeyID(signature: 0x58485357, id: 1) // XHSW

    static func register(_ sender: DeskSender) -> Bool {
        guard registration == nil else { return owner === sender }
        let app = GetApplicationEventTarget()
        if handler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
            let err = InstallEventHandler(app, { _, event, _ in
                var key = EventHotKeyID()
                guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                        nil, MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr,
                      key.signature == 0x58485357, key.id == 1 else { return OSStatus(eventNotHandledErr) }
                MainActor.assumeIsolated { DeskSwitchKey.owner?.shortcut() }
                return noErr
            }, 1, &spec, nil, &handler)
            guard err == noErr else { return false }
        }
        guard RegisterEventHotKey(UInt32(kVK_ANSI_Grave), UInt32(controlKey), id, app, 0, &registration) == noErr else {
            registration = nil
            return false
        }
        owner = sender
        return true
    }

    static func unregister(_ sender: DeskSender) {
        guard owner === sender else { return }
        owner = nil
        if let registration { UnregisterEventHotKey(registration) }
        registration = nil
    }
}

@MainActor final class DeskSender: ObservableObject {
    @Published private(set) var available = false
    @Published private(set) var enabled = false
    @Published private(set) var controlling = false
    @Published private(set) var shortcutReady = false
    private var switchUntil: TimeInterval?
    @Published private(set) var status = ""
    var dwellMS = 90 {
        didSet { atEdge = nil }
    }
    var escapeKey = false
    var canPaste: () -> Bool = { true }
    var canBegin: () -> Bool = { false }

    private enum Stage { case off, idle, focusing, pending, live }
    private var stage: Stage = .off
    private let pad: DeskPad
    private let clock: () -> TimeInterval
    private let change: () -> Int
    private var screen: DeskDisplay?
    private var screens: [DeskDisplay] = []
    private var side = DeskEdge.left
    private var nextID = 0
    private var timestamp: TimeInterval = 0
    private var hold: TimeInterval = 0
    private var position = 0.5
    private var atEdge: TimeInterval?
    private var timer: Task<Void, Never>?
    private var send: ((String, Data) -> Bool)?
    private var delta = CGPoint.zero
    private var wheel = CGPoint.zero
    private var held: [CGKeyCode: Int] = [:]
    private var pasteUntil: TimeInterval?
    private var pasteGeneration = 0
    private var ignorePaste = false
    private var requireReentry = false
    private var hasMoved = false
    private var reportedEdge = false
    private static let virtual: [CGKeyCode:Int] = {
        var mapping = [CGKeyCode:Int]()
        for vk in 1...255 {
            if let key = DeskKeyMap.code(vk) { mapping[key] = vk }
        }
        // macOS-origin shortcuts use Windows conventions independently
        // of the physical Windows keyboard mapping in the other direction.
        mapping[58] = 0xA4
        mapping[61] = 0xA5
        mapping[55] = 0xA2
        mapping[54] = 0xA3
        mapping[76] = 0x0D
        return mapping
    }()

    init(pad: DeskPad, clock: @escaping () -> TimeInterval, change: @escaping () -> Int) {
        self.pad = pad
        self.change = change
        self.clock = clock
    }

    func configure(_ on: Bool, edge: DeskEdge, send: ((String, Data) -> Bool)?) {
        if !on || side != edge { disable() }
        available = on
        self.send = send
        side = edge
        if send == nil { nextID = 0 }
    }

    func enable(on screen: DeskDisplay, screens: [DeskDisplay]) {
        guard available, !enabled, send != nil else { return }
        self.screen = screen
        self.screens = screens
        stage = .idle
        status = ""
        enabled = true
        if pad is DeskLocalPad { shortcutReady = DeskSwitchKey.register(self); DeskTrace.state("ready") }
        resetEdge()
        requireReentry = side.seam(at: pad.point, on: screen, screens: screens) != nil
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                guard let self else { break }
                self.tick()
            }
        }
    }

    func disable() {
        guard stage != .off else { return }
        finish()
        timer?.cancel()
        timer = nil
        enabled = false
        DeskSwitchKey.unregister(self)
        shortcutReady = false
        stage = .off
        screen = nil
        screens = []
        status = ""
    }

    func shortcut() {
        guard enabled && available else { return }
        if stage != .idle { finish(); return }
        // The user may release the grave key just before releasing Control.
        // Wait briefly without synthesizing a modifier on either system.
        if canBegin() { switchUntil = clock() + 0.65 }
    }

    func resetEdge() {
        switchUntil = nil
        timestamp = clock()
        atEdge = nil
        requireReentry = true
    }

    func yieldOffer() {
        if stage == .pending || stage == .focusing { finish() }
        if stage == .idle { resetEdge() }
    }

    func begin(position: Double = 0.5) {
        guard stage == .idle, let screen, available, pad.idle, canBegin() else { return }
        stage = .focusing
        DeskTrace.state("mac-focus-request")
        switchUntil = nil
        self.position = position
        timestamp = clock()
        status = "正在跨屏…"
        pad.show(screen) { [weak self] event in self?.event(event) }
    }

    private func finish(position: Double? = nil) {
        let original = stage
        stage = .idle
        controlling = false
        if original == .pending || original == .live { _ = emit("rleave", SenderMessage(id: nextID)) }
        if original != .idle, let screen {
            let restore = position.map { side.opposite.entry($0, in: screen.bounds) }
            pad.close(at: restore)
        }
        held.removeAll()
        pasteUntil = nil
        ignorePaste = false
        delta = .zero
        wheel = .zero
        resetEdge()
        status = ""
    }
    private func fail(_ message: String) {
        finish()
        status = message
    }

    func tick() {
        let now = clock()
        switch stage {
        case .off: return
        case .idle:
            if let deadline = switchUntil {
                if now >= deadline || !canBegin() { switchUntil = nil }
                else if pad.idle { begin(); return }
                else { return }
            }
            guard dwellMS > 0, let screen, canBegin() else { atEdge = nil; return }
            guard let p = side.seam(at: pad.point, on: screen, screens: screens) else {
                atEdge = nil
                requireReentry = false
                reportedEdge = false
                return
            }
            if !reportedEdge {
                reportedEdge = true
                if requireReentry { DeskTrace.state("mac-edge-wait-reentry") }
                else if !pad.idle { DeskTrace.state("mac-edge-not-idle") }
                else { DeskTrace.state("mac-edge") }
            }
            guard !requireReentry, now - timestamp >= 0.5, pad.idle else { atEdge = nil; return }
            if let atEdge, now - atEdge >= Double(dwellMS) / 1000 { begin(position: p) }
            else if atEdge == nil { atEdge = now }
        case .focusing:
            guard now - timestamp < 2 else {
                DeskTrace.state("focus-deadline")
                fail(pad.focused ? "请先松开鼠标和修饰键，并退出安全输入框。" : "未能取得焦点，请先关闭弹窗再试。")
                return
            }
            guard pad.focused, pad.idle else { return }
            stage = .pending
            DeskTrace.state("mac-offer")
            nextID += 1
            timestamp = now
            if !emit("renter", SenderMessage(id: nextID, edgeReturn: dwellMS > 0, edge: side, pos: position)) { fail("未能跨屏，请重试。") }
        case .pending, .live:
            guard pad.focused else { DeskTrace.state("focus-lost"); fail("跨屏焦点变化，已返回 Mac。"); return }
            guard now - timestamp < 0.5 else { DeskTrace.state("mac-watchdog"); fail("Windows 心跳超时，已返回 Mac。"); return }
            guard stage == .live else { return }
            if now - hold >= 0.1 {
                hold = now
                if !emit("rhold", SenderMessage(id: nextID)) { fail("无法保持连接。"); return }
            }
            flush()
            if let until = pasteUntil {
                if now >= until || pasteGeneration != change() { cancelPaste() }
                else if canPaste() {
                    pasteUntil = nil
                    event(.key(9, true))
                }
            }
        }
    }

    func receive(_ kind: String, data: Data) {
        guard stage == .live || stage == .pending, data.count <= 256,
              let reply = try? JSONDecoder().decode(SenderReply.self, from: data), reply.id == nextID else { return }
        let now = clock()
        guard pad.focused else { DeskTrace.state("focus-lost-reply"); fail("跨屏焦点变化，已返回 Mac。"); return }
        guard now - timestamp < 0.5 else { DeskTrace.state("late-reply"); fail("Windows 心跳超时，已返回 Mac。"); return }
        if kind == "rreturn" {
            let refused = stage == .pending
            let p = reply.pos ?? 0.5
            finish(position: min(1, max(0, p)))
            DeskTrace.returned(reply.reason)
            if let message = DeskTrace.reason(reply.reason) { status = message }
            else if refused { status = "Windows 暂未接入。请切到桌面或普通应用，松开本机按键后重试。" }
        } else if kind == "raccept", stage == .pending {
            guard pad.start() else { DeskTrace.state("mac-park-failed"); fail("无法定位指针。"); return }
            stage = .live
            DeskTrace.state("windows-accepted")
            hasMoved = false
            controlling = true
            status = "指针在 Windows，按 ⌃ + 反引号返回。"
            timestamp = now
            hold = now
        } else if kind == "ralive", stage == .live { timestamp = now }
    }

    private func emit(_ kind: String, _ packet: SenderMessage) -> Bool {
        // A queued reverse event can run before the next permissions tick.
        // Even a manual grant on the receiver never allows sending from a
        // protected Mac field. Always permit the release message.
        guard kind == "rleave" || canBegin(),
              let data = try? JSONEncoder().encode(packet) else { return false }
        return send?(kind, data) == true
    }
    private func flush() {
        guard stage == .live else { return }
        let dx = Int(delta.x), dy = Int(delta.y)
        let x = Int(wheel.x), y = Int(wheel.y)
        guard (dx == 0 && dy == 0 || emit("rmove", SenderMessage(id: nextID, x: dx, y: dy))),
              (x == 0 && y == 0 || emit("rscroll", SenderMessage(id: nextID, x: x, y: y))) else {
            fail("无法发送指针事件。")
            return
        }
        if !hasMoved && (dx != 0 || dy != 0) { hasMoved = true; DeskTrace.state("mac-motion-delivered") }
        delta.x -= CGFloat(dx); delta.y -= CGFloat(dy)
        wheel.x -= CGFloat(x); wheel.y -= CGFloat(y)
    }

    private func cancelPaste() {
        if pasteUntil != nil {
            pasteUntil = nil
            ignorePaste = true
        }
    }

    func event(_ e: DeskPadEvent) {
        switch e {
        case .lostFocus:
            DeskTrace.state("mac-resign")
            if stage != .off && stage != .idle { finish() }
            return
        default: break
        }
        let now = clock()
        guard stage == .live, pad.focused, now - timestamp < 0.5 else { return }
        switch e {
        case let .motion(x,y):
            guard x.isFinite && y.isFinite else { return }
            delta.x = min(8192,max(-8192,delta.x+x))
            delta.y = min(8192,max(-8192,delta.y+y))
        case let .wheel(x,y):
            guard x.isFinite && y.isFinite else { return }
            cancelPaste()
            wheel.x = min(8192,max(-8192,wheel.x+x))
            wheel.y = min(8192,max(-8192,wheel.y+y))
        case let .button(index,down):
            cancelPaste()
            flush()
            guard (0...4).contains(index), stage == .live else { return }
            if !emit("rbutton", SenderMessage(id: nextID, button: index, down: down)) { fail("无法发送鼠标操作。") }
        case let .key(code,down):
            if code == 53 && !escapeKey { return }
            flush()
            guard stage == .live, let vk = Self.virtual[code] else { return }
            if code != 9 { cancelPaste() }
            else if !down { pasteUntil = nil; ignorePaste = false }
            else if ignorePaste || pasteUntil != nil { return }
            if down {
                if vk == 0x56 && held.values.contains(where: { $0 == 0xA2 || $0 == 0xA3 }) {
                    if held[code] != nil { return }
                    if !canPaste() {
                        pasteGeneration = change()
                        pasteUntil = now + 3
                        return
                    }
                }
                if held[code] == nil && held.values.contains(vk) {
                    held[code] = vk
                    return
                }
                held[code] = vk
            } else {
                guard held.removeValue(forKey: code) != nil, !held.values.contains(vk) else { return }
            }
            if !emit("rkey", SenderMessage(id: nextID, key: vk, down: down)) { fail("无法发送键盘操作。") }
        default: break
        }
    }
}
