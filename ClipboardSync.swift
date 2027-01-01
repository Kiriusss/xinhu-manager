import AppKit
import Foundation
import Synchronization

private struct ClipCommand: Encodable, Sendable {
    let op: String
    var code: String?
    var session: String?
    var kind: String?
    var data: Data?
    var disableFiles: Bool?
    var imageID: UInt64?
    var ok: Bool?
    var historyID: UInt64?
}

struct ClipEvent: Decodable, Sendable {
    let event: String
    let status, code, session, address, message, kind: String?
    var data: Data?
    let imageID: UInt64?
    let imageReceipts: Bool?
    let bridge: Bool?
    let pairID: String?
    let historyID: UInt64?
}

// A single control socket reader submits events in wire order. Only an
// undelivered tail move can change. An idle main queue receives the first
// event immediately, with no timer, extra JSON pass or frame delay.
struct ControlDelivery {
    private final class PendingMove: Sendable {
        let session: String
        private let pending: Mutex<Data?>

        init(session: String, data: Data) {
            self.session = session
            self.pending = Mutex(data)
        }

        // Only the original, exact movement format is eligible. Leave
        // malformed, extended and over-limit packets to receiveInput.
        private static func motion(_ data: Data) -> (id: Int, x: Int, y: Int)? {
            guard data.count <= 256,
                  let fields = try? JSONDecoder().decode([String: Int].self, from: data),
                  fields.count == 3, let id = fields["id"], id > 0,
                  let x = fields["x"], let y = fields["y"],
                  (-65535...65535).contains(x), (-65535...65535).contains(y) else { return nil }
            return (id, x, y)
        }

        func merge(_ data: Data) -> Bool {
            pending.withLock { current in
                guard let bytes = current, let a = Self.motion(bytes), let b = Self.motion(data),
                      a.id == b.id else { return false }
                // Clamping at a display edge is not linear. Never merge
                // across a reversal, even when its net movement is zero.
                guard a.x * b.x >= 0, a.y * b.y >= 0 else { return false }
                let x = a.x + b.x, y = a.y + b.y
                guard (-65535...65535).contains(x), (-65535...65535).contains(y) else { return false }
                current = Data(#"{"id":\#(a.id),"x":\#(x),"y":\#(y)}"#.utf8)
                return true
            }
        }

        func take() -> Data? {
            pending.withLock { current in
                defer { current = nil }
                return current
            }
        }
    }

    private var tail: PendingMove?
    private let slots = DispatchSemaphore(value: 8)

    mutating func submit(_ event: ClipEvent, deliver: @escaping @MainActor @Sendable (ClipEvent?) -> Void) {
        if event.event == "bridge", event.kind == "move", let session = event.session,
           !session.isEmpty, let data = event.data {
            if let tail, tail.session == session, tail.merge(data) { return }
            tail = PendingMove(session: session, data: data)
        } else {
            // Every other message is an ordering barrier, including hold,
            // keys, button transitions, scroll, audio and reverse input.
            tail = nil
        }
        slots.wait()
        DispatchQueue.main.async { [tail, slots] in
            defer { slots.signal() }
            var next = event
            if let tail { next.data = tail.take() }
            deliver(next)
        }
    }
}

// The helper owns the sockets and credentials, never the system pasteboard.
// All IPC is inherited at launch. Input and audio use a separate socket.
@MainActor
private final class ClipboardChannel {
    let process = Process()
    private let input = Pipe()
    private let writer = DispatchQueue(label: "local.kirius.xinhu.clip.write", qos: .userInitiated)
    private var inFlight = 0
    private var fastFlight = 0
    private let control: FileHandle
    private let controlWriter = DispatchQueue(label: "local.kirius.xinhu.control", qos: .userInteractive)

    init(url: URL, deliver: @escaping @MainActor @Sendable (ClipEvent?) -> Void) throws {
        let output = Pipe()
        process.executableURL = url
        process.standardInput = input
        process.standardOutput = output
        var pair = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw CocoaError(.fileWriteUnknown) }
        for fd in pair {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        }
        control = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
        let child = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
        process.standardError = child
        process.environment = ProcessInfo.processInfo.environment.merging(["XINHU_CONTROL_SOCKET":"2"]) { _, new in new }
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        try? child.close()
        read(output.fileHandleForReading, fast: false, deliver: deliver)
        read(control, fast: true, deliver: deliver)
    }

    private func read(_ reader: FileHandle, fast: Bool, deliver: @escaping @MainActor @Sendable (ClipEvent?) -> Void) {
        DispatchQueue.global(qos: fast ? .userInteractive : .userInitiated).async {
            defer { if !fast { DispatchQueue.main.async { deliver(nil) } } }
            // Keep the number of queued images bounded even while the main thread is busy.
            let slots = DispatchSemaphore(value: 1)
            var control = ControlDelivery()
            let decoder = JSONDecoder()
            var buffer = [UInt8](repeating: 0, count: 65536)
            var line = Data()
            let lineLimit = fast ? 32768 : (64 << 20) + 4096 // 48 MiB PNG in base64, plus JSON
            while true {
                let n = Darwin.read(reader.fileDescriptor, &buffer, buffer.count)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return }
                var chunk = buffer[..<n]
                while let end = chunk.firstIndex(of: 10) {
                    line.append(contentsOf: chunk[..<end])
                    guard line.count <= lineLimit, let event = try? decoder.decode(ClipEvent.self, from: line) else { return }
                    if fast {
                        control.submit(event, deliver: deliver)
                    } else {
                        slots.wait()
                        DispatchQueue.main.async { deliver(event); slots.signal() }
                    }
                    line.removeAll(keepingCapacity: false)
                    chunk = chunk[(end + 1)...]
                }
                line.append(contentsOf: chunk)
                guard line.count <= lineLimit else { return }
            }
        }
    }

    @discardableResult
    func post(_ cmd: ClipCommand) -> Bool {
        guard cmd.op != "send" || inFlight < 3 else { return false }
        let fast = cmd.op == "bridge"
        if fast {
            guard fastFlight < 32 else { return false }
            fastFlight += 1
        } else { inFlight += 1 }
        let handle = fast ? control : input.fileHandleForWriting
        let queue = fast ? controlWriter : writer
        queue.async { [weak self] in
            defer { DispatchQueue.main.async { [weak self] in
                if fast { self?.fastFlight -= 1 } else { self?.inFlight -= 1 }
            } }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            do {
                var line = try encoder.encode(cmd)
                line.append(10)
                try handle.write(contentsOf: line)
            } catch {
                DispatchQueue.main.async { [weak self] in self?.close() }
            }
        }
        return true
    }

    func close() {
        _ = Darwin.shutdown(control.fileDescriptor, SHUT_RDWR)
        if process.isRunning { process.terminate() }
        writer.async { [handle = input.fileHandleForWriting] in try? handle.close() }
    }
}

@MainActor
final class ClipboardSync: NSObject, ObservableObject {
    static let shared = ClipboardSync()
    struct Recent: Decodable, Identifiable { let id: UInt64; let label: String }
    let interconnect: Interconnect
    @Published private(set) var hasBridge = false
    @Published private(set) var historyEnabled = false
    @Published private(set) var history: [Recent] = []
    private var earlyCaps: ClipEvent?
    enum Status: String {
        case unpaired, starting, pairing, confirm, waiting, connected, paused, forgetting, error
    }
    @Published private(set) var status: Status = .unpaired
    @Published private(set) var paired: Bool
    @Published private(set) var address = ""
    @Published private(set) var localRoute = ""
    @Published private(set) var code = ""
    @Published private(set) var message = ""
    @Published private(set) var receivedAt: Date?
    @Published private(set) var imageStatus = ""
    @Published private(set) var imageWarning = false
    @Published private(set) var imageReceipts = false
    private var imageGeneration: UInt64 = 0
    private var receiptTimeout: Task<Void, Never>?
    @Published private(set) var fileStatus = ""
    @Published private(set) var fileWarning = false
    @Published var filesEnabled: Bool {
        didSet {
            defaults.set(!filesEnabled, forKey: "clipboard.disableFiles")
            board.filesEnabled = filesEnabled
            reportFiles("")
            channel?.post(ClipCommand(op: "options", disableFiles: !filesEnabled))
        }
    }
    @Published var textEnabled: Bool {
        didSet {
            defaults.set(!textEnabled, forKey: "clipboard.disableText")
            board.textEnabled = textEnabled
            if !textEnabled { historyCommand("off") }
        }
    }
    @Published var imagesEnabled: Bool {
        didSet {
            defaults.set(!imagesEnabled, forKey: "clipboard.textOnly")
            board.imagesEnabled = imagesEnabled
            if !imagesEnabled { historyCommand("off") }
            clearImageStatus()
        }
    }

    private let defaults: UserDefaults
    private let config: URL
    private let helper: URL
    private let board: ClipboardBoard
    private var channel: ClipboardChannel?
    private var run = UUID()
    private var session: String?
    enum Interruption { case screenLock, userSwitch, sleep }
    private var interruptions = Set<Interruption>()
    private var resumeWhenActive = false

    init(defaults: UserDefaults = .standard, board: ClipboardBoard = ClipboardBoard(),
         config: URL = URL.applicationSupportDirectory.appending(path: "XinhuManager/clipboard.json"),
         helper: URL = Bundle.main.bundleURL.appending(path: "Contents/Helpers/XinhuClipboard")) {
        self.defaults = defaults
        self.config = config
        self.helper = helper
        self.board = board
        self.interconnect = Interconnect(pasteboardChange: { board.changeCount }, defaults: defaults)
        self.textEnabled = !defaults.bool(forKey: "clipboard.disableText")
        self.imagesEnabled = !defaults.bool(forKey: "clipboard.textOnly")
        self.filesEnabled = !defaults.bool(forKey: "clipboard.disableFiles")
        self.paired = FileManager.default.fileExists(atPath: config.path)
        super.init()
        interconnect.sending.canPaste = { [weak self] in
            guard let self else { return false }
            return self.board.readyForRemotePaste && self.receiptTimeout == nil && !self.imageWarning
        }
        if !textEnabled && !imagesEnabled && !filesEnabled { self.textEnabled = true }
        if paired { status = .paused }
        board.imagesEnabled = imagesEnabled
        board.textEnabled = textEnabled
        board.filesEnabled = filesEnabled
        board.onLocalChange = { [weak self] in self?.clearImageStatus() }
        board.onImageError = { [weak self] message in
            self?.clearImageStatus()
            self?.reportImage(message, warning: true)
        }
        board.onFileError = { [weak self] message in self?.reportFiles(message, warning: true) }
    }

    func observeSession() {
        let desktop = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.sessionDidResignActiveNotification,
                     NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification] {
            desktop.addObserver(self, selector: #selector(sessionChanged(_:)), name: name, object: nil)
        }
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            DistributedNotificationCenter.default().addObserver(self, selector: #selector(sessionChanged(_:)),
                name: Notification.Name(name), object: nil, suspensionBehavior: .deliverImmediately)
        }
    }

    @objc private func sessionChanged(_ note: Notification) {
        switch note.name {
        case NSWorkspace.sessionDidResignActiveNotification: setInterruption(.userSwitch, active: true)
        case NSWorkspace.sessionDidBecomeActiveNotification: setInterruption(.userSwitch, active: false)
        case NSWorkspace.willSleepNotification: setInterruption(.sleep, active: true)
        case NSWorkspace.didWakeNotification: setInterruption(.sleep, active: false)
        case Notification.Name("com.apple.screenIsLocked"): setInterruption(.screenLock, active: true)
        case Notification.Name("com.apple.screenIsUnlocked"): setInterruption(.screenLock, active: false)
        default: break
        }
    }

    // Multiple suspension reasons can overlap. Never resume a manual pause or
    // a pending invitation when a screen wakes before the user unlocks it.
    func setInterruption(_ reason: Interruption, active: Bool) {
        if active {
            guard interruptions.insert(reason).inserted, interruptions.count == 1 else { return }
            resumeWhenActive = canPause
            if channel != nil && status != .forgetting {
                shutdown()
                refreshPairing()
            }
        } else if interruptions.remove(reason) != nil && interruptions.isEmpty {
            if resumeWhenActive { restore() }
            resumeWhenActive = false
        }
    }

    func restore() {
        if paired && !defaults.bool(forKey: "clipboard.paused") { resume() }
    }

    var canPause: Bool { paired && [.connected, .waiting, .starting].contains(status) }
    var canResume: Bool { interruptions.isEmpty && paired && [.paused, .error].contains(status) }

    func pause() {
        defaults.set(true, forKey: "clipboard.paused")
        shutdown()
        refreshPairing()
    }

    func resume() {
        guard canResume else { return }
        defaults.set(false, forKey: "clipboard.paused")
        launch("start")
    }

    func pair() {
        guard interruptions.isEmpty, !paired, status == .unpaired || status == .error else { return }
        launch("pair")
    }

    func confirm(_ displayed: String) {
        guard status == .confirm, !code.isEmpty, code == displayed else { return }
        status = .pairing
        message = "等待 Windows 确认"
        channel?.post(ClipCommand(op: "confirm", code: code))
    }

    func forget() {
        guard paired, status != .forgetting else { return }
        defaults.set(true, forKey: "clipboard.paused")
        interconnect.forgetPair()
        launch("forget")
    }

    func historyCommand(_ kind: String, id: UInt64? = nil) {
        guard let session, status == .connected else { return }
        if kind == "on" && (!textEnabled || !imagesEnabled) { return }
        if kind == "off" || kind == "clear" { history = [] }
        channel?.post(ClipCommand(op: "history", session: session, kind: kind, historyID: id))
    }

    func sendDrop(_ urls: [URL]) -> Bool {
        guard let session, status == .connected, filesEnabled else { return false }
        guard (1...128).contains(urls.count), urls.allSatisfy(\.isFileURL),
              let paths = try? JSONEncoder().encode(urls.map(\.path)), paths.count <= 1 << 20 else {
            reportFiles("请选择 1 至 128 个本机文件或文件夹。", warning: true)
            return false
        }
        guard channel?.post(ClipCommand(op: "send", session: session, kind: "drop", data: paths)) == true else {
            reportFiles("同步繁忙，请稍后重试。", warning: true)
            return false
        }
        return true
    }

    func cancelTransfer() {
        guard let session, status == .connected else { return }
        channel?.post(ClipCommand(op: "cancelFiles", session: session))
    }

    func openInbox() {
        let dir = URL.cachesDirectory.appending(path: "XinhuClipboard/Transfers", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            NSWorkspace.shared.open(dir)
        } catch { reportFiles("无法打开文件接收目录。", warning: true) }
    }

    private func stopSharing() {
        interconnect.disconnect()
        hasBridge = false
        historyEnabled = false
        history = []
        earlyCaps = nil
    }

    func shutdown() {
        stopSharing()
        run = UUID()
        session = nil
        board.stop()
        channel?.close()
        channel = nil
        code = ""
        message = ""
        address = ""
        receivedAt = nil
        imageReceipts = false
        clearImageStatus()
        reportFiles("")
    }

    private func clearImageStatus() {
        imageGeneration &+= 1
        reportImage("")
    }

    private func reportImage(_ text: String, warning: Bool = false) {
        receiptTimeout?.cancel()
        receiptTimeout = nil
        imageStatus = text
        imageWarning = warning
    }

    private func sendCopy(kind: String, data: Data, session: String) {
        clearImageStatus()
        var cmd = ClipCommand(op: "send", session: session, kind: kind, data: data)
        if kind == "png" {
            if !imageReceipts && data.count > 8 << 20 {
                reportImage("图片超过 8 MiB，请将 Windows 端升级至 5.2.3 或在访达复制原文件。", warning: true)
                return
            }
            cmd.imageID = imageGeneration
        }
        guard channel?.post(cmd) == true else {
            if kind == "png" { reportImage("同步繁忙，请稍后重新复制图片。", warning: true) }
            return
        }
        guard kind == "png" else { return }
        guard imageReceipts else {
            reportImage("旧版 Windows 端无法确认图片是否写入。")
            return
        }
        reportImage("正在发送图片，等待 Windows 写入剪贴板…")
        receiptTimeout = Task { [weak self, imageGeneration] in
            do { try await Task.sleep(for: .seconds(35)) } catch { return }
            guard let self, self.imageGeneration == imageGeneration, self.session == session else { return }
            self.reportImage("尚未收到 Windows 的写入确认，请检查连接后重新复制。", warning: true)
        }
    }

    /// A rejected remote write leaves the current clipboard and its pending
    /// Windows receipt intact. Only a committed replacement supersedes that copy.
    private func receiveCopy(kind: String, data: Data, session: String, imageID: UInt64? = nil,
                             screenshot: ((Bool) -> Void)? = nil) {
        let generation = imageGeneration
        board.receive(kind: kind, data: data) { [weak self] ok in
            guard let self, self.session == session else { screenshot?(false); return }
            // A cancelled decoder still owes the peer a negative receipt,
            // even when a newer copy now owns the UI and paste state.
            if kind == "png", let id = imageID, id != 0 {
                self.channel?.post(ClipCommand(op: "imageResult", session: session, imageID: id, ok: ok))
            }
            defer { screenshot?(ok) }
            guard self.imageGeneration == generation else { return }
            if ok {
                self.receivedAt = Date()
                self.clearImageStatus()
                if kind == "png" { self.reportImage("图片已就绪，可按 ⌘V 粘贴。") }
            } else if kind == "png", screenshot == nil, self.imagesEnabled,
                      self.receiptTimeout == nil, self.imageStatus.isEmpty, self.board.readyForRemotePaste {
                self.reportImage("未更新本机剪贴板，请重新复制图片。", warning: true)
            }
            if kind == "files" && self.filesEnabled {
                self.reportFiles(ok ? "文件已就绪，可在访达中粘贴。" : "未更新剪贴板，请重新复制文件。", warning: !ok)
            }
        }
    }

    private func reportFiles(_ text: String, warning: Bool = false) {
        fileStatus = text
        fileWarning = warning
    }

    private func refreshPairing() {
        paired = FileManager.default.fileExists(atPath: config.path)
        status = paired ? .paused : .unpaired
    }

    private func fail(_ detail: String) {
        shutdown()
        refreshPairing()
        status = .error
        message = detail.isEmpty ? "连接中断，请重试。" : detail
    }

    private func launch(_ op: String) {
        shutdown()
        status = op == "forget" ? .forgetting : .starting
        do {
            channel = try ClipboardChannel(url: helper) { [weak self, run] event in
                guard let self, self.run == run else { return }
                guard let event else { self.fail("剪贴板服务已退出，请重试。"); return }
                self.handle(event)
            }
            channel?.post(ClipCommand(op: op, disableFiles: op == "forget" ? nil : !filesEnabled))
        } catch {
            fail("无法启动剪贴板服务，请检查应用是否完整。")
        }
    }

    private func handle(_ event: ClipEvent) {
        if event.event == "route" {
            guard status == .connected, let session, event.session == session else { return }
            switch event.kind {
            case "switch":
                DeskTrace.state("wired-handover")
                localRoute = "正在切换到有线网络"
            case "wired", "lan":
                guard let ip = event.address, !ip.isEmpty else { return }
                let wired = event.kind == "wired"
                DeskTrace.state(wired ? "route-wired" : "route-lan")
                localRoute = "\(wired ? "有线" : "局域网")  ·  Mac \(ip)  →  Windows \(address)"
            default: break
            }
            return
        }
        if event.event == "bridge" {
            guard let kind = event.kind, let data = event.data else { return }
            // Socket and clipboard pipes are independent: initial capabilities
            // can beat the connected notification. Never queue actual input.
            if kind == "caps" && (session == nil || session != event.session) { earlyCaps = event; return }
            guard hasBridge, let session, session == event.session, status == .connected else { return }
            interconnect.receive(kind: kind, data: data)
            return
        }
        if event.event == "history" {
            guard let session, session == event.session, status == .connected else { return }
            historyEnabled = event.status == "on" && imagesEnabled && textEnabled
            history = historyEnabled ? ((try? JSONDecoder().decode([Recent].self, from: event.data ?? Data())) ?? []) : []
            return
        }
        if event.event == "image" {
            guard imagesEnabled, status == .connected, let session, session == event.session,
                  event.imageID == imageGeneration else { return }
            if event.status == "ready" {
                reportImage("图片已写入 Windows 剪贴板，可按 Ctrl+V 粘贴。")
            } else if event.status == "failed" {
                reportImage(event.message ?? "Windows 未写入图片，请重新复制。", warning: true)
            }
            return
        }
        if event.event == "transfer" {
            guard filesEnabled, status == .connected, let session, session == event.session else { return }
            // Only a successful pasteboard write means the files can be pasted.
            // A transport-level receipt may precede completion of that write.
            if event.status == "received" { return }
            if event.status == "receiving" { board.beginReceivingFiles() }
            let warning = event.status == "failed" || event.status == "cancelled"
            if warning && event.kind == "receive" { board.cancelReceivingFiles() }
            reportFiles(event.message ?? "", warning: warning)
            return
        }
        if event.event == "clip" {
            guard status == .connected, let session, session == event.session,
                  let kind = event.kind, let data = event.data else { return }
            receiveCopy(kind: kind, data: data, session: session, imageID: event.imageID)
            return
        }
        guard event.event == "state", let next = Status(rawValue: event.status ?? "") else { return }
        if next == .error { fail(event.message ?? ""); return }
        if next == .unpaired || next == .paused {
            shutdown()
            refreshPairing()
            return
        }
        status = next
        message = event.message ?? ""
        address = event.address ?? ""
        localRoute = ""
        code = event.code ?? ""
        if next == .connected || next == .waiting {
            paired = true
            defaults.set(false, forKey: "clipboard.paused")
        }
        guard next == .connected, let key = event.session, !key.isEmpty else {
            let initial = earlyCaps
            stopSharing()
            earlyCaps = initial
            session = nil
            board.stop()
            imageReceipts = false
            clearImageStatus()
            reportFiles("")
            return
        }
        guard key != session else { return }
        let initial = earlyCaps
        stopSharing()
        session = key
        hasBridge = event.bridge == true
        if hasBridge {
            interconnect.connect(pairID: event.pairID, send: { [weak self] kind, data in
                guard let self, self.session == key, self.hasBridge else { return false }
                return self.channel?.post(ClipCommand(op: "bridge", session: key, kind: kind, data: data)) == true
            }, screenshot: { [weak self] data, done in
                guard let self, self.session == key, self.hasBridge, self.imagesEnabled else { done(false); return }
                self.receiveCopy(kind: "png", data: data, session: key, screenshot: done)
            })
            if let initial, initial.session == key { handle(initial) }
        }
        imageReceipts = event.imageReceipts == true
        clearImageStatus()
        board.start { [weak self] kind, data in
            guard let self, self.status == .connected, self.session == key else { return }
            self.sendCopy(kind: kind, data: data, session: key)
        }
    }
}
