import AppKit

/// Run this binary again as a deterministic stdio peer. No network, credentials,
/// user defaults or system pasteboard from a real deployment are needed.
@main struct ClipboardSyncTests {
    static func peer(_ config: URL) throws {
        func emit(_ event: [String: Any]) throws {
            var line = try JSONSerialization.data(withJSONObject: event, options: .withoutEscapingSlashes)
            line.append(10)
            try FileHandle.standardOutput.write(contentsOf: line)
        }
        struct Command: Decodable {
            let op: String
            let code, session, kind: String?
            let data: Data?
            let disableFiles: Bool?
            let imageID: UInt64?
            let ok: Bool?
        }
        let session = UUID().uuidString
        var disabled = false
        var lastImage: Data?
        var didAcknowledge = false
        var pendingImage: UInt64?
        var sent = 0
        while let s = readLine() {
            let cmd = try JSONDecoder().decode(Command.self, from: Data(s.utf8))
            if cmd.op == "pair" || cmd.op == "start" || cmd.op == "options" {
                disabled = cmd.disableFiles!
            }
            switch cmd.op {
            case "options": continue
            case "history":
                // A separate command on the same pipe is our test barrier:
                // hold the Windows receipt until the parent checks canPaste.
                precondition(cmd.kind == "clear" && cmd.session == session)
                let id = pendingImage!
                pendingImage = nil
                try emit(["event":"image","session":session,"status":"ready","imageID":id])
                try emit(["event":"image","session":session,"status":"failed","imageID":id-1])
                try emit(["event":"transfer","session":session,"status":"sending","message":"receipt-\(sent)"])
            case "pair":
                precondition(!disabled)
                try emit(["event":"state","status":"confirm","code":"012345","address":"192.168.1.2"])
            case "confirm", "start":
                if cmd.op == "confirm" {
                    precondition(cmd.code == "012345")
                    try Data("fixture".utf8).write(to:config)
                }
                precondition(FileManager.default.fileExists(atPath:config.path))
                try emit(["event":"state","status":"connected","imageReceipts":true,"bridge":true,
                          "pairID":String(repeating:"a", count:64),"session":session,"address":"192.168.1.2"])
                try emit(["event":"route","session":session,"kind":"wired","address":"192.168.1.17"])
                try emit(["event":"route","session":"stale","kind":"lan","address":"192.168.1.18"])
                let caps = Data(#"{"input":false,"monitor":false,"audio":false,"shot":true,"action":false}"#.utf8)
                try emit(["event":"bridge","session":session,"kind":"caps","data":caps.base64EncodedString()])
                try emit(["event":"clip","session":"old","kind":"text","data":"YQ=="])
            case "send":
                precondition(cmd.session == session)
                if cmd.kind == "png" {
                    sent += 1
                    pendingImage = cmd.imageID!
                    lastImage = cmd.data
                    if sent == 1 {
                        // All three writes must fail, including the files with
                        // no preceding transfer. The PNG still needs a reply.
                        for kind in ["text", "files", "png"] {
                            try emit(["event":"clip","session":session,"kind":kind,"imageID":81,"data":"/w=="])
                        }
                    } else if sent == 2 {
                        try emit(["event":"clip","session":session,"kind":"text","data":"YQ=="])
                    }
                    continue
                }
                if cmd.kind == "files" {
                    precondition(didAcknowledge)
                    precondition(!disabled)
                    try emit(["event":"transfer","session":session,"kind":"receive","status":"receiving","message":"接收中"])
                    try emit(["event":"clip","session":session,"kind":"files","data":cmd.data!.base64EncodedString()])
                    try emit(["event":"transfer","session":session,"kind":"receive","status":"received","message":"网络传输完成"])
                    continue
                }
                precondition(cmd.kind == "text")
                if cmd.data == Data("request-image".utf8) {
                    try emit(["event":"clip","session":session,"kind":"png","imageID":7,
                              "data":lastImage!.base64EncodedString()])
                    continue
                }
                var b = Data("reply ".utf8)
                b.append(cmd.data!)
                try emit(["event":"clip","session":session,"kind":"text","data":b.base64EncodedString()])
            case "imageResult":
                if cmd.imageID == 81 {
                    precondition(cmd.session == session && cmd.ok == false)
                    try emit(["event":"transfer","session":session,"status":"sending","message":"rejected"])
                    continue
                }
                precondition(cmd.session == session && cmd.imageID == 7 && cmd.ok == true)
                didAcknowledge = true
            case "forget":
                try FileManager.default.removeItem(at:config)
                try emit(["event":"state","status":"unpaired"])
            default: preconditionFailure("unexpected test command")
            }
        }
    }

    @MainActor static func controlBacklog() async {
        func event(_ kind: String, _ text: String, _ session: String = "live") -> ClipEvent {
            ClipEvent(event: "bridge", status: nil, code: nil, session: session, address: nil, message: nil,
                      kind: kind, data: Data(text.utf8), imageID: nil, imageReceipts: nil, bridge: nil,
                      pairID: nil, historyID: nil)
        }
        func move(_ x: Int, _ y: Int, id: Int = 1, session: String = "live") -> ClipEvent {
            event("move", #"{"id":\#(id),"x":\#(x),"y":\#(y)}"#, session)
        }
        // Simulate a busy main thread. A stalled reader must time out
        // instead of deadlocking a regression test on the bounded queue.
        func burst(_ input: [ClipEvent], expect: [ClipEvent]) async {
            var events: [ClipEvent] = []
            let deliver: @MainActor @Sendable (ClipEvent?) -> Void = { events.append($0!) }
            let enqueued = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                var control = ControlDelivery()
                for event in input { control.submit(event, deliver: deliver) }
                enqueued.signal()
            }
            precondition(enqueued.wait(timeout: .now() + 2) == .success)
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            precondition(events.count == expect.count)
            for (got, wanted) in zip(events, expect) {
                precondition(got.kind == wanted.kind && got.session == wanted.session && got.data == wanted.data)
            }
        }
        let step = move(2, -3)
        await burst(Array(repeating: step, count: 1000), expect: [move(2000, -3000)])
        for kind in ["key", "button", "scroll", "hold", "leave", "enter", "pcm", "rmove", "stats"] {
            let fence = event(kind, "{}")
            await burst([step, step, fence, step, move(-3, 4)], expect: [move(4, -6), fence, step, move(-3, 4)])
        }
        let turns = [move(-30, 0), move(30, 0), move(0, -20), move(0, 20)]
        await burst(turns, expect: [move(-30, 0), move(30, -20), move(0, 20)])
        let separate = [step, move(1, 1, id: 2), move(1, 1, id: 2, session: "other"), step]
        await burst(separate, expect: separate)
        let limits = [move(65535, 0), step, event("move", "{}"), step, move(-65536, 0), step,
                      event("move", #"{"id":1,"x":2,"y":3,"edge":1}"#), step]
        await burst(limits, expect: limits)
        var control = ControlDelivery()
        var received = 0
        for _ in 0..<2 {
            control.submit(step) { packet in
                precondition(packet?.data == step.data)
                received += 1
            }
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        precondition(received == 2)
        print("PASS 1,000 queued moves coalesced, input barriers, session and visit changes, malformed and overflow isolation, no idle holdback")
    }

    @MainActor static func main() async throws {
        let binary = URL(fileURLWithPath:CommandLine.arguments[0])
        let config = binary.deletingLastPathComponent().appending(path:"fixture-pair")
        if CommandLine.arguments.count == 1 {
            try peer(config)
            return
        }
        await controlBacklog()
        let board = NSPasteboard.withUniqueName()
        let suite = "XinhuClipboardTests-" + UUID().uuidString
        let store = UserDefaults(suiteName:suite)!
        let root = config.deletingLastPathComponent().appending(path:UUID().uuidString)
        let batch = root.appending(path:"xh-0123456789abcdef0123456789abcdef")
        try FileManager.default.createDirectory(at:batch, withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let fixture = batch.appending(path:"剪贴板文件.txt")
        try Data("contents".utf8).write(to:fixture)
        let clipboard = ClipboardBoard(board:board, cacheRoot:root, activeApp:{"com.apple.finder"})
        let sync = ClipboardSync(defaults:store, board:clipboard, config:config, helper:binary)
        defer {
            sync.shutdown()
            board.releaseGlobally()
            store.removePersistentDomain(forName:suite)
        }
        func wait(_ ready: () -> Bool) async throws {
            for _ in 0..<150 {
                if ready() { return }
                try await Task.sleep(for:.milliseconds(20))
            }
            preconditionFailure("timed out at \(sync.status), \(sync.message)")
        }
        func copy(_ s: String) {
            board.clearContents()
            precondition(board.setString(s,forType:.string))
        }
        sync.restore()
        precondition(sync.status == .unpaired)
        sync.pair()
        try await wait { sync.status == .confirm }
        sync.confirm("123456")
        precondition(sync.status == .confirm)
        sync.pause()
        precondition(sync.status == .unpaired)
        copy("pre-existing")
        sync.pair()
        try await wait { sync.status == .confirm }
        sync.confirm(sync.code)
        try await wait { sync.status == .connected }
        try await Task.sleep(for:.milliseconds(500))
        precondition(sync.localRoute == "有线  ·  Mac 192.168.1.17  →  Windows 192.168.1.2")
        print("PASS authenticated session route display and stale path rejection")
        precondition(board.string(forType:.string) == "pre-existing")
        let text = String(repeating:"🦊/连接\n",count:50_000)
        copy(text)
        try await wait { board.string(forType:.string) == "reply " + text }
        precondition(sync.receivedAt != nil && sync.canPause)
        precondition(sync.imageReceipts)
        let rep = NSBitmapImageRep(bitmapDataPlanes:nil, pixelsWide:16, pixelsHigh:20, bitsPerSample:8,
                                   samplesPerPixel:4, hasAlpha:true, isPlanar:false, colorSpaceName:.deviceRGB,
                                   bytesPerRow:0, bitsPerPixel:0)!
        let png = rep.representation(using:.png, properties:[:])!
        func copyImage() {
            board.clearContents()
            precondition(board.setData(png,forType:.png))
            clipboard.poll()
            precondition(!sync.interconnect.sending.canPaste())
        }
        func releaseReceipt(_ n: Int) async throws {
            sync.historyCommand("clear")
            try await wait { sync.fileStatus == "receipt-\(n)" }
        }
        let oldReceipt = sync.receivedAt
        copyImage()
        try await wait { sync.fileStatus == "rejected" }
        precondition(sync.receivedAt == oldReceipt && board.data(forType:.png) == png)
        precondition(sync.imageStatus.contains("等待 Windows") && !sync.interconnect.sending.canPaste())
        try await releaseReceipt(1)
        precondition(sync.imageStatus.contains("Ctrl+V") && !sync.imageWarning && sync.interconnect.sending.canPaste())

        // A committed remote text write, unlike the rejected copies above,
        // supersedes the pending image receipt.
        copyImage()
        try await wait { board.string(forType:.string) == "a" }
        try await releaseReceipt(2)
        precondition(sync.imageStatus.isEmpty && sync.interconnect.sending.canPaste())

        let link = sync.interconnect
        precondition(link.caps.shot)
        link.captureScreen()
        link.receive(kind:"screenshot", data:png)
        copyImage() // Cancels the older asynchronous screenshot write.
        try await wait { !link.capturing && sync.imageStatus.contains("等待 Windows") }
        precondition(link.status.contains("未写入") && !link.sending.canPaste())
        link.captureScreen()
        link.receive(kind:"screenshot", data:png.prefix(8)) // Signature only, fails clipboard validation.
        precondition(!link.capturing && link.status.contains("未写入") && !link.sending.canPaste())
        precondition(sync.imageStatus.contains("等待 Windows"))
        link.captureScreen()
        link.receive(kind:"screenshot", data:png)
        try await wait { !link.capturing }
        precondition(link.status.contains("已复制") && link.sending.canPaste())
        try await releaseReceipt(3)
        precondition(sync.imageStatus.contains("⌘V") && !sync.imageWarning)
        print("PASS competing remote writes, negative receipts, paste gating and screenshot generations")
        copy("request-image")
        clipboard.poll()
        try await wait { sync.imageStatus.contains("⌘V") }
        precondition(!sync.imageWarning && board.data(forType:.png) != nil)
        precondition(sync.filesEnabled)
        sync.filesEnabled = false
        precondition(store.bool(forKey:"clipboard.disableFiles"))
        sync.filesEnabled = true
        precondition(!store.bool(forKey:"clipboard.disableFiles"))
        board.clearContents()
        precondition(board.writeObjects([fixture as NSURL]))
        try await wait { sync.fileStatus.contains("已就绪") }
        precondition(sync.imageStatus.isEmpty)
        precondition(!sync.fileWarning && board.pasteboardItems?.first?.types.contains(.fileURL) == true)
        // Isolated defaults, fake peer does not consent, no events posted.
        precondition(sync.interconnect.remembersPair && !sync.interconnect.duplexEnabled)
        sync.interconnect.enableInput(true)
        precondition(sync.interconnect.duplexEnabled && !sync.interconnect.allowed)
        sync.pause()
        sync.restore()
        precondition(sync.status == .paused && sync.canResume && !sync.imageReceipts)
        sync.resume()
        try await wait { sync.status == .connected }
        precondition(sync.interconnect.duplexEnabled && !sync.interconnect.allowed)
        sync.setInterruption(.screenLock, active:true)
        sync.setInterruption(.sleep, active:true)
        copy("locked")
        sync.setInterruption(.sleep, active:false)
        precondition(sync.status == .paused && !sync.canResume)
        sync.setInterruption(.screenLock, active:false)
        try await wait { sync.status == .connected }
        try await Task.sleep(for:.milliseconds(500))
        precondition(board.string(forType:.string) == "locked")
        precondition(sync.interconnect.duplexEnabled && !sync.interconnect.allowed)
        let pairPreferenceKeys = store.dictionaryRepresentation().keys.filter { $0.hasPrefix("interconnect.duplex.") }
        precondition(pairPreferenceKeys.count == 1)
        sync.forget()
        try await wait { sync.status == .unpaired }
        precondition(!sync.paired && !FileManager.default.fileExists(atPath:config.path))
        precondition(pairPreferenceKeys.allSatisfy { store.object(forKey:$0) == nil })
        print("PASS saved duplex switch survives pause and lock for the same identity, forget deletes consent")
        print("PASS isolated Swift IPC, image write receipts, confirmation, large frames, stale session, pause, lock and forget")
    }
}
