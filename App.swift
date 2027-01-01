import AppKit
import Combine
import SwiftUI
import ServiceManagement
import IOKit.pwr_mgt

let serviceBase = "http://127.0.0.1:8000/v1"
private let home = FileManager.default.homeDirectoryForCurrentUser
private let logURL = home.appendingPathComponent(".local/state/qwen4-splash/server.log")

struct Readings: Sendable {
    var timestamp = Date.distantPast
    var usage = MacUsage()
    var sensors = SensorValues()
    var cpuW, gpuW, systemW, cpuC, gpuC: Double?
    var cpuLine = [Double]()
    var gpuLine = [Double]()
}

private actor Meter {
    private let util = MacUsageMeter()
    private lazy var sensors = MacSensors()
    private var values = Readings()
    private var last = Date.distantPast

    func read(full: Bool) -> Readings {
        let now = Date()
        if now.timeIntervalSince(last) < 0.75 && (!full || values.cpuC != nil) { return values }
        if now.timeIntervalSince(last) > 30 {
            values.cpuLine = []
            values.gpuLine = []
        }
        last = now
        values.timestamp = now
        let s = sensors.sample(full: full)
        values.sensors = s
        values.usage = util.sample()
        values.cpuW = s.cpuWatts
        values.gpuW = s.gpuWatts
        values.systemW = s.systemWatts
        values.cpuC = s.cpuCelsius
        values.gpuC = s.gpuCelsius
        if let value = values.usage.cpuPercent { values.cpuLine = Array(values.cpuLine.suffix(35)) + [value] }
        if let value = values.usage.gpuPercent { values.gpuLine = Array(values.gpuLine.suffix(35)) + [value] }
        return values
    }
}

@MainActor
final class Monitor: ObservableObject {
    let verge = VergeControl()
    let tray = TrayVisibility()
    // These preferences are independent of tab placement. Both integrations
    // remain reachable from the gear menu even if their tabs are unpinned.
    @Published var hideVerge = UserDefaults.standard.object(forKey: "tray.hide.verge") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(hideVerge, forKey: "tray.hide.verge")
            applyTrayPreferences()
        }
    }
    @Published var hideUsage = UserDefaults.standard.object(forKey: "tray.hide.usage") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(hideUsage, forKey: "tray.hide.usage")
            applyTrayPreferences()
        }
    }
    func applyTrayPreferences(manual: Bool = false) {
        var desired = Set<TrayApp>()
        if hideVerge { desired.insert(.verge) }
        if hideUsage { desired.insert(.usage) }
        tray.apply(desired, manual: manual)
    }
    var layout: QuickLayout {
        QuickLayout(raw: UserDefaults.standard.string(forKey: QuickLayout.preference) ?? "")
    }
    func navigate(_ id: Int) {
        if layout.pages.contains(id) {
            destination = nil
            UserDefaults.standard.set(id, forKey: "panel.page")
        } else {
            // An explicit shortcut still works if its tab has been hidden.
            destination = .shortcut(id)
        }
    }
    func navigate(_ module: QuickModule) {
        let id = module.destination(in: layout)
        if id == QuickModule.morePage {
            UserDefaults.standard.set(module.rawValue, forKey: QuickModule.preference)
        }
        navigate(id)
    }
    @Published var destination: PanelDestination?
    @Published var panelOpen = false
    @Published var engine = EngineSnapshot()
    @Published var data = Readings()
    @Published var selection: Options
    @Published private(set) var switchingTo: ModelProfile?
    @Published var working: String?
    @Published var error: String?
    @Published var feedback = ""
    @Published var checked = false
    @Published var login = SMAppService.mainApp.status
    @Published var strip = Strip(rawValue: UserDefaults.standard.object(forKey: "status.variant") as? Int ?? 3) ?? .full {
        didSet {
            UserDefaults.standard.set(strip.rawValue, forKey: "status.variant")
            updated?()
            startPolling(expanded: expanded)
        }
    }
    var updated: (() -> Void)?
    var openCenter: (() -> Void)?
    private let extraMeter = ExtraSensors()
    private var centerFeed: ((Readings, [ExtraReading]) -> Void)?
    func setCenterFeed(_ handler: ((Readings, [ExtraReading]) -> Void)?) {
        centerFeed = handler
        if handler == nil { Task { await extraMeter.reset() } }
        startPolling(expanded: expanded)
    }
    private let meter = Meter()
    private var polling: Task<Void, Never>?
    private var toast: Task<Void, Never>?
    private var expanded = false
    private var epoch = 0
    private var actual: Options
    private var transition: Task<Void, Never>?
    init() {
        let choice = Options.saved(for: ModelProfile.selection(in: home) == .muse ? .muse : .qat)
        selection = choice
        actual = choice
    }
    var modelTitle: String { engine.identity?.title ?? "本地模型" }
    var serviceModel: String? {
        guard !busy else { return nil }
        return engine.modelID ?? engine.profile?.modelID
    }
    var dirty: Bool { actual != selection }
    var busy: Bool { !checked || working != nil || engine.busy || engine.conflict }
    var title: String {
        if let working { return engine.busy && working != "正在停止" ? engine.state : working }
        if !checked { return "连接中" }

        return engine.state
    }
    var statusColor: Color {
        if engine.conflict || engine.busy || working != nil { return .orange }
        if engine.released { return .blue }
        return engine.running ? .green : .secondary
    }

    func startPolling(expanded: Bool) {
        self.expanded = expanded
        if expanded { login = SMAppService.mainApp.status }
        polling?.cancel()
        epoch &+= 1
        let key = epoch
        polling = Task {
            var cycle = 0
            while !Task.isCancelled {
                let detail = centerFeed != nil
                let hardware = await meter.read(full: expanded || detail)
                if detail {
                    let extra = await extraMeter.sample()
                    guard !Task.isCancelled, key == epoch else { return }
                    centerFeed?(hardware, extra)
                }
                let poll = expanded || working != nil || !checked || engine.busy || engine.running || cycle % 3 == 0
                let snap = poll ? await EngineSnapshot.fetch() : engine
                cycle &+= 1
                guard !Task.isCancelled, key == epoch else { return }
                data = hardware
                if working == nil && !snap.busy, let profile = snap.identity {
                    // Follow an external switch without clobbering edits for
                    // the same model when the next status poll arrives.
                    if profile != actual.profile {
                        actual = Options.saved(for: profile)
                        selection = actual
                    }
                    if snap.running, let c = snap.context, let e = snap.effort,
                       Options.contexts.contains(c), profile.levels.contains(e) {
                        let next = Options(profile: profile, context: c, effort: e)
                        if !dirty { selection = next }
                        if actual != next { next.persist() }
                        actual = next
                    }
                }
                engine = snap
                checked = true
                updated?()
                let interval = detail || working != nil || snap.busy ? 1 : (expanded || strip != .compact ? 2 : 3)
                do { try await Task.sleep(for: .seconds(interval), tolerance: .milliseconds(150)) }
                catch { return }
            }
        }
    }

    func reset() { selection = actual; error = nil }

    func change(start: Bool, profile: ModelProfile? = nil) {
        guard !busy, transition == nil else { return }
        let target = profile ?? selection.profile
        guard start ? ModelProfile.targets.contains(target) : engine.running else { return }
        let choice = target == selection.profile ? selection : Options.saved(for: target)
        let isSwitch = start && target != engine.identity
        switchingTo = isSwitch ? target : nil
        error = nil
        feedback = ""
        working = !start ? "正在停止" : isSwitch ? "正在切换" : engine.running ? "正在重启" : "正在启动"
        updated?()
        startPolling(expanded: expanded)
        transition = Task {
            defer {
                working = nil
                switchingTo = nil
                transition = nil
                checked = false
                startPolling(expanded: expanded)
            }
            do {
                if start {
                    // One controller operation owns preflight, draining, the
                    // restart, client sync and rollback under its shared lock.
                    try await Self.script("start-qwen4-splash.sh", choice.arguments)
                    actual = choice
                    selection = choice
                    choice.persist()
                } else {
                    try await Self.script("stop-qwen4-splash.sh", [])
                }
            } catch { self.error = error.localizedDescription }
        }
    }

    private nonisolated static func script(_ name: String, _ args: [String]) async throws {
        try await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = home.appendingPathComponent("scripts/" + name)
            proc.arguments = args
            var env = ProcessInfo.processInfo.environment
            env["HOME"] = home.path
            env["PATH"] = "\(home.path)/.local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            env["LANG"] = "zh_CN.UTF-8"
            proc.environment = env
            let pipe = Pipe()
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = pipe
            proc.standardError = pipe
            try proc.run()
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else {
                let line = String(decoding: output.suffix(2048), as: UTF8.self)
                    .split(separator: "\n").last.map(String.init) ?? "请打开日志查看详情。"
                throw NSError(domain: "QwenLocal", code: Int(proc.terminationStatus),
                              userInfo: [NSLocalizedDescriptionKey: line])
            }
        }.value
    }

    func copy(_ text: String, _ result: String) {
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(text, forType: .string) else { return }
        toast?.cancel()
        feedback = result
        toast = Task {
            do { try await Task.sleep(for: .seconds(1.8)) } catch { return }
            feedback = ""
        }
    }
    func releaseMemory() {
        guard !busy && engine.running && !engine.released && engine.active == 0 && engine.waiting == 0 else { return }
        working = "释放中"
        error = nil
        Task {
            do { try await EngineSnapshot.releaseWeights() }
            catch { self.error = "暂时无法释放，请等当前请求结束后重试。" }
            working = nil
            startPolling(expanded: expanded)
        }
    }
    func connection(follow: Bool = false) {
        guard let serviceModel = follow ? "local-default" : serviceModel else { return }
        copy("OPENAI_BASE_URL=\(serviceBase)\nOPENAI_API_KEY=local\nOPENAI_MODEL=\(serviceModel)", "连接配置已复制")
    }
    func logs() {
        if !NSWorkspace.shared.open(logURL) { NSWorkspace.shared.activateFileViewerSelecting([logURL]) }
    }
    func models() { NSWorkspace.shared.open(home.appendingPathComponent(".local/share/qwen4-splash/models")) }
    @Published private var wakeAssertion: IOPMAssertionID?
    @Published private(set) var wakeError = ""
    var keepingAwake: Bool { wakeAssertion != nil }

    func toggleKeepAwake() {
        wakeError = ""
        defer { updated?() }
        if let id = wakeAssertion {
            if IOPMAssertionRelease(id) == kIOReturnSuccess {
                wakeAssertion = nil
            } else {
                wakeError = "未能关闭保持唤醒，请重试。"
            }
            return
        }
        var id = IOPMAssertionID(0)
        let status = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                                 IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                 "心狐管理 · 保持唤醒" as CFString, &id)
        if status == kIOReturnSuccess {
            wakeAssertion = id
        } else {
            wakeError = "系统未能开启保持唤醒，请重试。"
        }
    }

    func releaseWake() {
        if let id = wakeAssertion { IOPMAssertionRelease(id); wakeAssertion = nil }
    }

    func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled: try service.unregister()
            case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
            default: try service.register()
            }
            login = service.status
            UserDefaults.standard.set(login.rawValue, forKey: "launchRegistration")
            if login == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        } catch { self.error = "未更改登录项。\(error.localizedDescription)" }
    }
}

@main @MainActor
enum XinhuMain {
    static let delegate = MenuDelegate()
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        app.run()
    }
}

// Keep the meter a monochrome template so it follows the menu bar appearance.
// This tiny overlay uses the button's existing inset and never takes clicks.
@MainActor
private final class CrossingDot: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        let dot = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5))
        NSColor.systemBlue.setFill()
        dot.fill()
        NSColor.white.withAlphaComponent(0.75).setStroke()
        dot.lineWidth = 0.75
        dot.stroke()
    }
}

@MainActor
final class MenuDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let ctl = Monitor()
    private var trayRefresh: Task<Void, Never>?
    private let pop = NSPopover()
    private lazy var desktop = ManagerWindow(monitor: ctl)
    @objc private func showCenter() {
        pop.performClose(nil)
        desktop.present()
    }
    private var item: NSStatusItem!
    private var last: BarSnapshot?
    private let crossingDot = CrossingDot()
    private var crossingSubscription: AnyCancellable?
    func applicationDidFinishLaunching(_ note: Notification) {
        ctl.layout.restoreSelection(in: .standard)
        if UserDefaults.standard.string(forKey: "splash.context") == nil { Options.saved(for: .qat).persist() }
        if CommandLine.arguments.contains("--register-manager"), [.notRegistered, .notFound].contains(SMAppService.mainApp.status) {
            ctl.toggleLogin()
        }
        UserDefaults.standard.set(SMAppService.mainApp.status.rawValue, forKey: "launchRegistration")
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "XinhuStatus"
        guard let button = item.button else { return }
        button.target = self
        button.action = #selector(clicked(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.setAccessibilityLabel("心狐管理")
        button.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        button.imagePosition = .imageOnly
        crossingDot.isHidden = true
        crossingDot.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(crossingDot)
        NSLayoutConstraint.activate([
            crossingDot.widthAnchor.constraint(equalToConstant: 6),
            crossingDot.heightAnchor.constraint(equalToConstant: 6),
            crossingDot.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -1),
            crossingDot.topAnchor.constraint(equalTo: button.topAnchor, constant: 3)
        ])
        let link = ClipboardSync.shared.interconnect
        crossingSubscription = link.$active.combineLatest(link.sending.$controlling)
            .map { $0 || $1 }
            .removeDuplicates()
            .sink { [weak self] crossing in
                guard let self else { return }
                crossingDot.isHidden = !crossing
                drawStatus()
            }
        pop.behavior = .transient
        pop.delegate = self
        pop.animates = true
        ctl.updated = { [weak self] in self?.drawStatus() }
        ctl.openCenter = { [weak self] in self?.showCenter() }
        ModeRelay.shared.start()
        ClipboardSync.shared.observeSession()
        ClipboardSync.shared.restore()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(targetDidLaunch(_:)),
            name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        ctl.applyTrayPreferences()
        if CommandLine.arguments.contains("--resume-awake"), !ctl.keepingAwake { ctl.toggleKeepAwake() }
        drawStatus()
        ctl.startPolling(expanded: false)
        if CommandLine.arguments.contains("--center") { showCenter() }
        else if CommandLine.arguments.contains("--show") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.show() }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showCenter()
        return true
    }
    private func drawStatus() {
        guard let b = item.button else { return }
        let e = ctl.engine
        let modules = FoxModules.summary()
        let state = BarSnapshot(ctl)
        if state != last {
            b.image = state.image()
            last = state
        }
        let d = ctl.data
        func n(_ value: Double?) -> String { value.map { String(format: "%.1f", $0) } ?? "—" }
        var summary = """
        心狐管理  ·  CPU \(n(d.usage.cpuPercent))%   内存 \(n(d.usage.usedGiB)) GiB
        ↑ \(speedText(d.usage.networkTxBps))   ↓ \(speedText(d.usage.networkRxBps))
        CPU 功耗 \(BarSnapshot.watts(d.cpuW))   GPU 功耗 \(BarSnapshot.watts(d.gpuW))
        \(ctl.modelTitle)  ·  \(ctl.title)   \(n(e.tps)) tok/s   ·  \(modules)
        """
        if !crossingDot.isHidden { summary += "\n键鼠跨屏中" }
        if ctl.keepingAwake { summary += "\n保持唤醒已开启 · 点击面板左上角图标可关闭" }
        if b.toolTip != summary { b.toolTip = summary }
        b.setAccessibilityValue(summary)
    }

    @objc private func clicked(_ button: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            pop.performClose(nil)
            Task { [weak self] in
                guard let self else { return }
                if !ctl.layout.controls.isEmpty { await ctl.verge.refresh() }
                guard !pop.isShown else { return }
                presentMenu(button)
            }
        } else if pop.isShown { pop.performClose(nil) } else { show() }
    }
    private func presentMenu(_ button: NSStatusBarButton) {
        let menu = NSMenu()
        func row(_ title: String, _ selector: Selector, _ key: String = "") -> NSMenuItem {
            let m = menu.addItem(withTitle: title, action: selector, keyEquivalent: key)
            m.target = self
            return m
        }
        let switches = ctl.layout.controls.compactMap(VergeSwitch.init(rawValue:))
        for key in switches {
            let value = ctl.verge.flags[key]
            let title = value == nil ? key.title + "（不可用）" : key.title
            let action = row(title, #selector(toggleVerge(_:)))
            action.state = value == true ? .on : .off
            if let value, ctl.verge.pending == nil {
                action.representedObject = VergeChange(key: key, target: !value)
            } else {
                action.action = nil
            }
            action.toolTip = ctl.verge.flags.hint(key)
        }
        if !switches.isEmpty { menu.addItem(.separator()) }
        _ = row("打开主窗口", #selector(showCenter))
        _ = row("显示快捷面板", #selector(show))
        _ = row("自定义布局…", #selector(customize))
        let wake = row("保持唤醒", #selector(toggleWake))
        wake.state = ctl.keepingAwake ? .on : .off
        menu.addItem(.separator())
        for model in ModelProfile.targets {
            let current = ctl.engine.identity == model
            let label = ctl.engine.running ? (current ? model.title : "切换至 " + model.title) : "启动 " + model.title
            let entry = row(label, #selector(activateModel(_:)))
            entry.state = current ? .on : .off
            entry.representedObject = model.rawValue
            if ctl.busy || (current && ctl.engine.running) { entry.action = nil }
        }
        if ctl.engine.running && !ctl.busy && ctl.engine.active == 0 && ctl.engine.waiting == 0 {
            _ = row("停止服务", #selector(toggle))
        }
        if ctl.engine.running && !ctl.engine.released && !ctl.busy && ctl.engine.active == 0 && ctl.engine.waiting == 0 {
            _ = row("释放模型内存", #selector(releaseModel))
        }
        menu.addItem(.separator())
        let processes = NSMenu()
        for option in ResourceOrder.allCases {
            let action = processes.addItem(withTitle: option.menuLabel, action: #selector(processPage(_:)), keyEquivalent: "")
            action.target = self
            action.tag = option.rawValue
        }
        let processItem = NSMenuItem(title: "进程管理", action: nil, keyEquivalent: "")
        processItem.submenu = processes
        menu.addItem(processItem)
        menu.addItem(.separator())
        let clipboard = ClipboardSync.shared
        if clipboard.interconnect.duplexEnabled {
            _ = row("关闭双向跨屏", #selector(takeBackControl))
        }
        if !clipboard.interconnect.taskEvent.isEmpty {
            menu.addItem(withTitle: clipboard.interconnect.taskEvent, action: nil, keyEquivalent: "")
        }
        if !clipboard.imageStatus.isEmpty {
            menu.addItem(withTitle: clipboard.imageStatus, action: nil, keyEquivalent: "")
        }
        if clipboard.canPause {
            _ = row("暂停心狐互联", #selector(toggleClipboard))
        } else if clipboard.canResume {
            _ = row("恢复心狐互联", #selector(toggleClipboard))
        }
        _ = row("同步快捷面板", #selector(syncPanel))
        _ = row("心狐输入法设置", #selector(inputSettings))
        for module in QuickModule.allCases where module != .sync && module != .input {
            row(module.menuTitle, #selector(modulePage(_:))).representedObject = module.rawValue
        }
        menu.addItem(.separator())
        let copy = row("复制连接配置", #selector(copyConfig))
        if ctl.serviceModel == nil { copy.action = nil }
        _ = row("查看服务日志", #selector(logs))
        let list = NSMenu()
        for variant in Strip.allCases {
            let m = list.addItem(withTitle: variant.title, action: #selector(style(_:)), keyEquivalent: "")
            m.tag = variant.rawValue
            m.target = self
            m.state = ctl.strip == variant ? .on : .off
        }
        let group = NSMenuItem(title: "菜单栏显示", action: nil, keyEquivalent: "")
        group.submenu = list
        menu.addItem(group)
        menu.addItem(.separator())
        _ = row("退出管理器", #selector(quit), "q")
        item.menu = menu
        button.performClick(nil)
        item.menu = nil
    }
    @objc private func customize() {
        ctl.destination = .layout
        show()
    }
    @objc private func toggleVerge(_ sender: NSMenuItem) {
        guard let change = sender.representedObject as? VergeChange else { return }
        ctl.verge.request(change)
    }
    @objc private func activateModel(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String, let profile = ModelProfile(rawValue: name),
              !ctl.engine.running || ctl.engine.identity != profile else { return }
        ctl.change(start: true, profile: profile)
    }
    @objc private func toggle() {
        guard ctl.engine.active == 0 && ctl.engine.waiting == 0 && !ctl.dirty else { show(); return }
        ctl.change(start: false)
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if ctl.verge.pending != nil { NSSound.beep(); return .terminateCancel }
        return desktop.prepareToQuit()
    }
    @objc private func targetDidLaunch(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let id = app.bundleIdentifier,
              (ctl.hideVerge && id == QuickModule.verge.bundleID) ||
              (ctl.hideUsage && id == QuickModule.usage.bundleID) else { return }
        // A launch notification may precede the target's status item. Re-read
        // the current selection after the delay so an opt-out always wins.
        trayRefresh?.cancel()
        trayRefresh = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            self?.ctl.applyTrayPreferences()
        }
    }
    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self, name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        trayRefresh?.cancel()
        ClipboardSync.shared.shutdown()
        ctl.tray.restore()
        ctl.releaseWake()
    }
    @objc private func takeBackControl() { ClipboardSync.shared.interconnect.returnControl() }

    @objc private func toggleClipboard() {
        let clipboard = ClipboardSync.shared
        if clipboard.canPause { clipboard.pause() }
        else if clipboard.canResume { clipboard.resume() }
    }
    @objc private func toggleWake() {
        ctl.toggleKeepAwake()
        if !ctl.wakeError.isEmpty { show() }
    }
    @objc private func processPage(_ sender: NSMenuItem) {
        ctl.destination = .processes(ResourceOrder(rawValue: sender.tag) ?? .cpu)
        show()
    }
    @objc private func modulePage(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let module = QuickModule(rawValue: raw) else { return }
        openModule(module)
    }
    private func openModule(_ module: QuickModule) {
        ctl.navigate(module)
        show()
    }
    @objc private func syncPanel() { FoxModules.open(.quick) { [weak self] in self?.openModule(.sync) } }
    @objc private func inputSettings() { FoxModules.open(.inputSettings) { [weak self] in self?.openModule(.input) } }
    @objc private func releaseModel() { ctl.releaseMemory() }
    @objc private func logs() { ctl.logs() }
    @objc private func style(_ sender: NSMenuItem) { ctl.strip = Strip(rawValue: sender.tag) ?? .compact }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func copyConfig() { ctl.connection() }
    @objc private func show() {
        guard !pop.isShown, let b = item?.button else { return }
        if pop.contentViewController == nil {
            let host = NSHostingController(rootView: Panel(ctl: ctl))
            host.sizingOptions = [.preferredContentSize]
            pop.contentViewController = host
        }
        NSApp.activate()
        pop.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
        pop.contentViewController?.view.window?.makeKey()
    }
    func popoverWillShow(_ notification: Notification) { ctl.panelOpen = true; ctl.startPolling(expanded: true) }
    func popoverDidClose(_ notification: Notification) {
        ctl.panelOpen = false
        ctl.destination = nil
        ctl.startPolling(expanded: false)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard let self, !self.pop.isShown else { return }
            self.pop.contentViewController = nil
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
