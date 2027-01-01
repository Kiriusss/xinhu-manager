import AppKit
import Carbon

/// Coordinates are in Quartz logical display units, from the upper left.
/// The edge names describe the Mac's position relative to Windows.
enum DeskEdge: String, Codable, CaseIterable {
    case left, right, top, bottom

    var horizontal: Bool { self == .left || self == .right }
    var title: String {
        switch self {
        case .left: "左侧"
        case .right: "右侧"
        case .top: "上方"
        case .bottom: "下方"
        }
    }
    var symbol: String {
        switch self {
        case .left: "arrow.left"
        case .right: "arrow.right"
        case .top: "arrow.up"
        case .bottom: "arrow.down"
        }
    }

    func entry(_ position: Double, in bounds: CGRect, inset: CGFloat = 11) -> CGPoint {
        let x = bounds.minX + (bounds.width - 1) * position
        let y = bounds.minY + (bounds.height - 1) * position
        let d = min(inset, ((horizontal ? bounds.width : bounds.height) - 1) / 2)
        switch self {
        case .left: return CGPoint(x: bounds.maxX - 1 - d, y: y)
        case .right: return CGPoint(x: bounds.minX + d, y: y)
        case .top: return CGPoint(x: x, y: bounds.maxY - 1 - d)
        case .bottom: return CGPoint(x: x, y: bounds.minY + d)
        }
    }

    // Keep a visible margin on the entering axis only, including on
    // displays with negative origins. Do not discard tangential motion.
    func settling(_ p: CGPoint, in b: CGRect) -> CGPoint {
        var q = p
        let margin = min(18, ((horizontal ? b.width : b.height) - 1) / 2)
        switch self {
        case .left: q.x = min(p.x, b.maxX - 1 - margin)
        case .right: q.x = max(p.x, b.minX + margin)
        case .top: q.y = min(p.y, b.maxY - 1 - margin)
        case .bottom: q.y = max(p.y, b.minY + margin)
        }
        return q
    }

    func leaving(_ p: CGPoint, bounds: CGRect) -> Bool {
        switch self {
        case .left: p.x >= bounds.maxX
        case .right: p.x < bounds.minX
        case .top: p.y >= bounds.maxY
        case .bottom: p.y < bounds.minY
        }
    }
}

struct DeskDisplay: Identifiable, Equatable {
    let id: CGDirectDisplayID
    let name: String
    let bounds: CGRect
    var uuid: String?
    var cursorKey: String { uuid ?? "display-\(id)" }

    // Use the inclusive range of addressable points, independent of the
    // screen's origin, arrangement or Retina backing scale.
    func relativePoint(_ p: CGPoint) -> CGPoint {
        CGPoint(x: (p.x - bounds.minX) / (bounds.width - 1),
                y: (p.y - bounds.minY) / (bounds.height - 1))
    }
    func landing(saved: CGPoint?, current: CGPoint?) -> CGPoint {
        if let saved, (0...1).contains(saved.x), (0...1).contains(saved.y) {
            return CGPoint(x: bounds.minX + saved.x * (bounds.width - 1),
                           y: bounds.minY + saved.y * (bounds.height - 1))
        }
        return localPoint(current) ?? CGPoint(x: bounds.midX, y: bounds.midY)
    }
    func localPoint(_ p: CGPoint?) -> CGPoint? {
        guard let p, p.x.isFinite, p.y.isFinite, bounds.contains(p) else { return nil }
        return CGPoint(x: min(p.x, bounds.maxX - 1), y: min(p.y, bounds.maxY - 1))
    }
}

enum DeskKeyMap {
    // Windows VK to hardware key position. Text composition stays with the Mac input method.
    private static let letters: [CGKeyCode] = [
        0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6
    ]
    private static let digits: [CGKeyCode] = [29, 18, 19, 20, 21, 23, 22, 26, 28, 25]
    private static let numpad: [CGKeyCode] = [82, 83, 84, 85, 86, 87, 88, 89, 91, 92]
    private static let functions: [CGKeyCode] = [122,120,99,118,96,97,98,100,101,109,103,111,105,107,113,106,64,79,80,90]
    private static let other: [Int: CGKeyCode] = [
        0x08:51, 0x09:48, 0x0D:36, 0x10:56, 0x11:59, 0x12:55, 0x1B:53, 0x20:49,
        0x21:116, 0x22:121, 0x23:119, 0x24:115, 0x25:123, 0x26:126, 0x27:124, 0x28:125,
        0x2D:114, 0x2E:117, 0x5B:58, 0x5C:61, 0x5D:110,
        0x6A:67, 0x6B:69, 0x6D:78, 0x6E:65, 0x6F:75,
        0xA0:56, 0xA1:60, 0xA2:59, 0xA3:62, 0xA4:55, 0xA5:54,
        0xBA:41, 0xBB:24, 0xBC:43, 0xBD:27, 0xBE:47, 0xBF:44, 0xC0:50,
        0xDB:33, 0xDC:42, 0xDD:30, 0xDE:39, 0xE2:10
    ]

    static func code(_ vk: Int) -> CGKeyCode? {
        switch vk {
        case 0x41...0x5A: letters[vk - 0x41]
        case 0x30...0x39: digits[vk - 0x30]
        case 0x60...0x69: numpad[vk - 0x60]
        case 0x70...0x83: functions[vk - 0x70]
        default: other[vk]
        }
    }

    static func flag(_ key: CGKeyCode) -> CGEventFlags {
        switch key {
        case 54, 55: .maskCommand
        case 56, 60: .maskShift
        case 58, 61: .maskAlternate
        case 59, 62: .maskControl
        default: []
        }
    }
}

enum DeskEvent {
    case move(CGPoint, Int, Int, drag: Int?)
    case button(CGPoint, Int, down: Bool, count: Int)
    case scroll(CGPoint, Int32, Int32)
    case key(CGKeyCode, down: Bool, repeating: Bool)

    func make(source: CGEventSource, flags: CGEventFlags) -> CGEvent? {
        let event: CGEvent?
        switch self {
        case let .move(point, dx, dy, drag):
            let type: CGEventType = switch drag {
            case 0: .leftMouseDragged
            case 1: .rightMouseDragged
            case .some: .otherMouseDragged
            case nil: .mouseMoved
            }
            let button: CGMouseButton = drag == 1 ? .right : (drag ?? 0) > 1 ? .center : .left
            event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button)
            if let drag { event?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(drag)) }
            event?.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx))
            event?.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy))
        case let .button(point, number, down, count):
            let type: CGEventType = switch number {
            case 0: down ? .leftMouseDown : .leftMouseUp
            case 1: down ? .rightMouseDown : .rightMouseUp
            default: down ? .otherMouseDown : .otherMouseUp
            }
            let button: CGMouseButton = number == 0 ? .left : number == 1 ? .right : .center
            event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button)
            event?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(number))
            event?.setIntegerValueField(.mouseEventClickState, value: Int64(count))
        case let .scroll(point, x, y):
            event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                            wheel1: y, wheel2: -x, wheel3: 0)
            event?.location = point
        case let .key(code, down, repeating):
            event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            if !DeskKeyMap.flag(code).isEmpty { event?.type = .flagsChanged }
            if repeating { event?.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        }
        event?.flags = flags
        return event
    }
}

enum DeskSelectionShortcut {
    case standard, commandShiftS

    // Symbolic hotkey 31 selects a region to the clipboard. Never synthesize
    // arbitrary keystrokes from preferences, including the file shortcut.
    static func configured(in hotkeys: [String: Any]?) -> Self? {
        guard let hotkeys else { return nil }
        guard let raw = hotkeys["31"] else { return .standard }
        guard let entry = raw as? [String: Any], entry["enabled"] as? Bool == true,
              let value = entry["value"] as? [String: Any], value["type"] as? String == "standard",
              let p = value["parameters"] as? [Int], p.count == 3 else { return nil }
        let commandShift: CGEventFlags = [.maskCommand, .maskShift]
        if p[1] == kVK_ANSI_4, p[2] == Int(commandShift.union(.maskControl).rawValue) {
            return .standard
        }
        if p[1] == kVK_ANSI_S, p[2] == Int(commandShift.rawValue) {
            return .commandShiftS
        }
        return nil
    }
}

/// A separate state table keeps injected modifiers and releases scoped to this connection.
/// Physical pointer updates never require reading physical keyboard activity.
@MainActor protocol DeskInputDevice: AnyObject {
    var trusted: Bool { get }
    var secure: Bool { get }
    var consoleActive: Bool { get }
    var cursorLocation: CGPoint? { get }
    var pointerActivity: UInt64 { get }
    func setPaused(_ paused: Bool) -> Bool
    var displays: [DeskDisplay] { get }
    var selectionShortcut: DeskSelectionShortcut? { get }
    func requestPermission()
    func activate(screen: DeskDisplay, manual: Bool) -> Bool
    func emit(_ event: DeskEvent, flags: CGEventFlags) -> Bool
    func deactivate()
}

@MainActor final class DeskQuartz: NSObject, DeskInputDevice {
    private var source: CGEventSource?
    private var manual = false

    // No accessibility object inspection or control is performed here.
    // Ask the OS specifically about posting CGEvents, which is what emit() uses.
    var trusted: Bool { CGPreflightPostEventAccess() }
    static func interactiveSession(_ info: [String: Any]?) -> Bool {
        guard let info, info[kCGSessionOnConsoleKey] as? Bool == true,
              info[kCGSessionLoginDoneKey] as? Bool == true,
              info[kCGSessionUserIDKey] as? UInt32 == getuid() else { return false }
        return info["CGSSessionScreenIsLocked"] as? Bool != true
    }
    var consoleActive: Bool {
        Self.interactiveSession(CGSessionCopyCurrentDictionary() as? [String: Any])
    }
    // Touch ID may be offered before there is any secure text field.
    // Only consult the system mode and the foreground app identifier.
    static func isAuthenticationAgent(_ id: String?) -> Bool {
        switch id {
        case "com.apple.LocalAuthentication.UIAgent", "com.apple.LocalAuthenticationRemoteService",
             "com.apple.SecurityAgent", "com.apple.tcc.AuthorizationPromptService": true
        default: false
        }
    }
    var secure: Bool {
        IsSecureEventInputEnabled() || Self.isAuthenticationAgent(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    }
    var selectionShortcut: DeskSelectionShortcut? {
        let value = CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString,
                                              "com.apple.symbolichotkeys" as CFString)
        return .configured(in: value as? [String: Any])
    }
    var pointerActivity: UInt64 {
        let kinds: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                    .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]
        return kinds.reduce(0) { $0 + UInt64(CGEventSource.counterForEventType(.hidSystemState, eventType: $1)) }
    }
    var cursorLocation: CGPoint? {
        let p = NSEvent.mouseLocation
        return CGPoint(x: p.x, y: CGDisplayBounds(CGMainDisplayID()).height - p.y)
    }
    var displays: [DeskDisplay] {
        NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let id = number.uint32Value
            let bounds = CGDisplayBounds(id)
            guard bounds.width >= 32 && bounds.height >= 32 else { return nil }
            let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue()
            return DeskDisplay(id: id, name: screen.localizedName, bounds: bounds,
                               uuid: uuid.map { CFUUIDCreateString(nil, $0) as String })
        }
    }

    func requestPermission() {
        guard !trusted else { return }
        _ = CGRequestPostEventAccess()
        if !trusted, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func activate(screen: DeskDisplay, manual: Bool) -> Bool {
        guard trusted, consoleActive, !secure || manual, let source = CGEventSource(stateID: .privateState),
              NSScreen.screens.contains(where: {
                  ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == screen.id
              }) else { return false }
        self.source = source
        self.manual = manual
        NSCursor.setHiddenUntilMouseMoves(false)
        return true
    }

    func setPaused(_ paused: Bool) -> Bool {
        // Drop the private modifier state without injecting releases into a
        // protected dialog. Resume with a fresh event source, at the same point.
        source = paused ? nil : CGEventSource(stateID: .privateState)
        return paused || source != nil
    }

    func emit(_ event: DeskEvent, flags: CGEventFlags) -> Bool {
        // Ordinary session events only, never address or inspect a dialog.
        // The OS can ignore an event. There is no alternate injection path.
        guard let source, !secure || (manual && trusted && consoleActive),
              let cg = event.make(source: source, flags: flags) else { return false }
        cg.post(tap: .cgSessionEventTap)
        return true
    }
    func deactivate() {
        source = nil
        manual = false
        // Leave the shared cursor where the user put it. Never warp it
        // back across a native movement when the Windows side returns.
    }
}

/// Active state exists only between an accepted crossing and a return. Only keys
/// currently held are kept, so key-up uses the mapping chosen on key-down.
@MainActor final class DeskCrossing {
    let id: Int
    let screen: DeskDisplay
    let edge: DeskEdge
    var heartbeat: TimeInterval
    private var localPointer: UInt64
    private var outsideScreen = false
    let manual: Bool
    let shortcut: Bool
    private(set) var protected: Bool

    // Positive odd gates stop input. An even gate asks the sender to drain
    // its queue and wait for idle. Only its matching ordered ACK can reopen.
    private var generation = 0
    private(set) var gate: Int?
    private var pauseAcknowledged = false
    private var clearSince: TimeInterval?
    private var pauseStarted: TimeInterval = 0
    private let device: DeskInputDevice
    private(set) var point: CGPoint
    private let edgeReturn: Bool
    private var protectEntryUntil: TimeInterval
    private var reportedReturnGuard = false
    private var keys: [(vk: Int, code: CGKeyCode)] = []
    private var screenshotKeys = Set<Int>()
    private var buttons: [Int] = []
    private var clicks: (button: Int, count: Int, point: CGPoint, time: TimeInterval)?
    private var wheelX = 0, wheelY = 0

    init(id: Int, screen: DeskDisplay, edge: DeskEdge, position: Double, shortcut: Bool,
         savedPoint: CGPoint?, edgeReturn: Bool, manual: Bool, at now: TimeInterval, device: DeskInputDevice) {
        self.id = id
        self.device = device
        self.manual = manual
        self.protected = device.secure
        self.shortcut = shortcut
        self.screen = screen
        self.edge = edge
        self.heartbeat = now
        self.localPointer = device.pointerActivity
        self.point = shortcut ? screen.landing(saved: savedPoint, current: device.cursorLocation)
                              : edge.entry(position, in: screen.bounds, inset: 48)
        self.edgeReturn = edgeReturn
        self.protectEntryUntil = now + 0.24
    }
    private var flags: CGEventFlags {
        keys.reduce(into: CGEventFlags()) { $0.formUnion(DeskKeyMap.flag($1.code)) }
    }
    var position: Double {
        let b = screen.bounds
        return edge.horizontal ? (point.y - b.minY) / (b.height - 1) : (point.x - b.minX) / (b.width - 1)
    }
    func enter() -> Bool { device.emit(.move(point, 0, 0, drag: nil), flags: []) }

    // Only resample after physical pointer activity. Sampling every incoming
    // packet would read back older queued events at high mouse polling rates.
    func syncLocalPointer() {
        let activity = device.pointerActivity
        guard localPointer != activity else { return }
        localPointer = activity
        clicks = nil
        guard let current = screen.localPoint(device.cursorLocation) else {
            // Do not send a new click to an old location on the selected display.
            outsideScreen = true
            return
        }
        outsideScreen = false
        point = current
    }

    enum MoveResult { case moved, returnAtEdge, failed }

    func move(_ dx: Int, _ dy: Int, speed: Double, at now: TimeInterval) -> MoveResult {
        let b = screen.bounds
        var target = CGPoint(x: point.x + CGFloat(dx) * speed, y: point.y + CGFloat(dy) * speed)
        if edgeReturn && buttons.isEmpty && now < protectEntryUntil {
            if !reportedReturnGuard && edge.leaving(target, bounds: b) {
                DeskTrace.state("mac-entry-guard")
                reportedReturnGuard = true
            }
            target = edge.settling(target, in: b)
        }
        let next = CGPoint(x: min(b.maxX - 1, max(b.minX, target.x)),
                           y: min(b.maxY - 1, max(b.minY, target.y)))
        if edgeReturn && buttons.isEmpty && edge.leaving(target, bounds: b) {
            point = next
            return .returnAtEdge
        }
        let x = Int(next.x.rounded() - point.x.rounded())
        let y = Int(next.y.rounded() - point.y.rounded())
        guard device.emit(.move(next, x, y, drag: buttons.first), flags: flags) else { return .failed }
        point = next
        outsideScreen = false
        return .moved
    }

    func button(_ index: Int, down: Bool, now: TimeInterval) -> Bool {
        if (outsideScreen && down) || buttons.contains(index) == down { return true }
        // A deliberate click or drag ends the short handoff guard.
        if down { protectEntryUntil = 0 }
        var count = 1
        if down {
            if let last = clicks, last.button == index, now - last.time <= NSEvent.doubleClickInterval,
               hypot(last.point.x - point.x, last.point.y - point.y) <= 4 {
                count = min(last.count + 1, 3)
            }
            clicks = (index, count, point, now)
            buttons.append(index)
        } else {
            if let last = clicks, last.button == index { count = last.count }
            buttons.removeAll { $0 == index }
        }
        return device.emit(.button(point, index, down: down, count: count), flags: flags)
    }

    func scroll(_ dx: Int, _ dy: Int) -> Bool {
        guard !outsideScreen else { return true }
        // WHEEL_DELTA (120) corresponds to 40 logical pixels. Carry exact
        // integer remainders across high-resolution ticks on each axis.
        wheelX += dx
        wheelY += dy
        let x = Int32(wheelX / 3), y = Int32(wheelY / 3)
        wheelX %= 3
        wheelY %= 3
        if x == 0 && y == 0 { return true }
        return device.emit(.scroll(point, x, y), flags: flags)
    }

    func key(_ vk: Int, down: Bool) -> Bool {
        if screenshotKeys.contains(vk) {
            if !down { screenshotKeys.remove(vk) }
            return true
        }
        // Only the first S down in an exact Ctrl+Shift+S chord. Never
        // turn a repeated ordinary S or an existing drag into a capture.
        if vk == 0x53, down, buttons.isEmpty, flags == [.maskControl, .maskShift],
           keys.allSatisfy({ !DeskKeyMap.flag($0.code).isEmpty }) {
            screenshotKeys.insert(vk)
            guard !device.secure, let shortcut = device.selectionShortcut else { return true }
            let modifiers = keys
            screenshotKeys.formUnion(modifiers.map(\.vk))
            // Ctrl and Shift are already down. For a custom Command-Shift-S
            // binding remove both possible Ctrl keys before posting S.
            if shortcut == .commandShiftS {
                for item in modifiers.reversed() where DeskKeyMap.flag(item.code) == .maskControl {
                    guard mappedKey(item.vk, down: false) else { return false }
                }
            }
            let target = shortcut == .standard ? 0x34 : 0x53
            guard mappedKey(0xA4, down: true), mappedKey(target, down: true),
                  mappedKey(target, down: false), mappedKey(0xA4, down: false) else { return false }
            // A user may start dragging before letting go of the keys.
            // Avoid a Ctrl-click or a shift-constrained selection.
            for modifier in modifiers.reversed() {
                guard mappedKey(modifier.vk, down: false) else { return false }
            }
            return true
        }
        return mappedKey(vk, down: down)
    }

    private func mappedKey(_ vk: Int, down: Bool) -> Bool {
        if let i = keys.firstIndex(where: { $0.vk == vk }) {
            let code = keys[i].code
            if !down {
                let removed = keys.remove(at: i)
                guard !keys.contains(where: { $0.code == code }) else { return true }
                guard device.emit(.key(code, down: false, repeating: false), flags: flags) else {
                    keys.insert(removed, at: i) // Keep a failed release for finish().
                    return false
                }
                return true
            }
            if !DeskKeyMap.flag(code).isEmpty { return true }
            return device.emit(.key(code, down: true, repeating: true), flags: flags)
        }
        guard down else { return true }
        guard let code = DeskKeyMap.code(vk) else { return true }
        let duplicate = keys.contains { $0.code == code }
        keys.append((vk, code))
        if duplicate { return true }
        return device.emit(.key(code, down: true, repeating: false), flags: flags)
    }

    func pauseExpired(at now: TimeInterval) -> Bool {
        gate != nil && !pauseAcknowledged && now - pauseStarted >= 1
    }

    /// Repeated heartbeats must not extend the settle interval or resurrect
    /// an old gate. A second prompt can supersede a resume in flight.
    func updateGate(protected: Bool, at now: TimeInterval) -> Bool {
        let changed = protected != self.protected
        self.protected = protected
        // With explicit opt-in, cleanly separated physical inputs keep
        // flowing. A held button, shortcut or drag must not carry over to
        // a new security context. Drain it using the existing idle barrier.
        let drain = manual && changed && (!keys.isEmpty || !buttons.isEmpty)
        if (protected && !manual) || drain {
            clearSince = nil
            guard generation.isMultiple(of: 2) else { return false }
            if gate == nil {
                _ = device.setPaused(true)
                buttons.removeAll()
                keys.removeAll()
                screenshotKeys.removeAll()
                clicks = nil
                wheelX = 0
                wheelY = 0
            }
            pauseStarted = now
            pauseAcknowledged = false
        } else {
            guard let gate, !gate.isMultiple(of: 2) else { return false }
            if clearSince == nil { clearSince = now }
            guard pauseAcknowledged, let clearSince, now - clearSince >= 0.24 else { return false }
        }
        generation += 1
        gate = generation
        return true
    }

    func acknowledge(_ ack: Int, at now: TimeInterval) -> Bool {
        guard ack == gate else { return true }
        if !ack.isMultiple(of: 2) {
            pauseAcknowledged = true
        } else {
            guard !device.secure || manual, device.trusted, device.consoleActive, device.setPaused(false) else { return false }
            gate = nil
            protectEntryUntil = now + 0.24
        }
        return true
    }

    func finish() {
        defer { device.deactivate() }
        guard gate == nil, device.trusted, !device.secure, device.consoleActive else { return }
        screenshotKeys.removeAll()
        for i in buttons.reversed() { _ = device.emit(.button(point, i, down: false, count: 1), flags: flags) }
        buttons.removeAll()
        while let item = keys.popLast() {
            if !keys.contains(where: { $0.code == item.code }) {
                _ = device.emit(.key(item.code, down: false, repeating: false), flags: flags)
            }
        }
    }
}
