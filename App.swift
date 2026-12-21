import AppKit
import SwiftUI
import ServiceManagement
import IOKit.pwr_mgt

#if !XINHU_TABLET
let serviceBase = "http://127.0.0.1:8000/v1"
let serviceModel = "qwen4-35b-a3b"
private let home = FileManager.default.homeDirectoryForCurrentUser
private let logURL = home.appendingPathComponent(".local/state/qwen4-splash/server.log")

struct Options: Equatable {
    static let contexts = ["128K", "256K", "384K", "512K"]
    static let levels = ["off", "low", "high", "xhigh"]
    static let names = ["关闭", "低", "高", "极高"]
    var context: String
    var effort: String
    static var saved: Self {
        let prefs = UserDefaults.standard
        let old = UserDefaults(suiteName: "local.kirius.qwen-server")
        let c = prefs.string(forKey: "splash.context") ?? old?.string(forKey: "splash.context") ?? ""
        let e = prefs.string(forKey: "splash.effort") ?? old?.string(forKey: "splash.effort") ?? ""
        return Self(context: contexts.contains(c) ? c : "128K",
                    effort: levels.contains(e) ? e : "off")
    }
    func persist() {
        UserDefaults.standard.set(context, forKey: "splash.context")
        UserDefaults.standard.set(effort, forKey: "splash.effort")
    }
}
#endif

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
        if let pad = s.pad {
            values.usage.gpuPercent = pad.gpuBusy
            values.usage.batteryPercent = pad.percent ?? values.usage.batteryPercent
            values.usage.onACPower = pad.plugged ?? values.usage.onACPower
        }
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
    @Published var hideVerge = UserDefaults.standard.object(forKey: "tray.hide.verge") as? Bool ?? !OPDSample.detected {
        didSet {
            UserDefaults.standard.set(hideVerge, forKey: "tray.hide.verge")
            applyTrayPreferences()
        }
    }
    @Published var hideUsage = UserDefaults.standard.object(forKey: "tray.hide.usage") as? Bool ?? !OPDSample.detected {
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
    @Published var data = Readings()
    @Published var error: String?
    #if !XINHU_TABLET
    @Published var engine = EngineSnapshot()
    @Published var selection = Options.saved
    @Published var working: String?
    @Published var feedback = ""
    @Published var checked = false
    #endif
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
    private var expanded = false
    private var epoch = 0
    #if !XINHU_TABLET
    private var toast: Task<Void, Never>?
    private var actual = Options.saved
    private var transition: Task<Void, Never>?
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
    #endif

    func startPolling(expanded: Bool) {
        self.expanded = expanded
        if expanded { login = SMAppService.mainApp.status }
        polling?.cancel()
        epoch &+= 1
        let key = epoch
        polling = Task {
            #if !XINHU_TABLET
            var cycle = 0
            #endif
            while !Task.isCancelled {
                let detail = centerFeed != nil
                let hardware = await meter.read(full: expanded || detail)
                if detail {
                    let extra = await extraMeter.sample()
                    guard !Task.isCancelled, key == epoch else { return }
                    centerFeed?(hardware, extra)
                }
                #if XINHU_TABLET
                guard !Task.isCancelled, key == epoch else { return }
                data = hardware
                updated?()
                let interval = detail ? 1 : (expanded || strip != .compact ? 2 : 3)
                #else
                let poll = expanded || working != nil || !checked || engine.busy || engine.running || cycle % 3 == 0
                let snap = poll ? await EngineSnapshot.fetch() : engine
                cycle &+= 1
                guard !Task.isCancelled, key == epoch else { return }
                data = hardware
                if working == nil && snap.running && !snap.busy,
                   let c = snap.context, let e = snap.effort,
                   Options.contexts.contains(c), Options.levels.contains(e) {
                    let next = Options(context: c, effort: e)
                    if !dirty { selection = next }
                    actual = next
                }
                engine = snap
                checked = true
                updated?()
                let interval = detail || working != nil || snap.busy ? 1 : (expanded || strip != .compact ? 2 : 3)
                #endif
                do { try await Task.sleep(for: .seconds(interval), tolerance: .milliseconds(150)) }
                catch { return }
            }
        }
    }

    #if !XINHU_TABLET
    func reset() { selection = actual; error = nil }

    func change(start: Bool) {
        guard !busy, transition == nil else { return }
        let stopFirst = engine.running
        let choice = selection
        guard stopFirst || start else { return }
        error = nil
        working = stopFirst ? "正在停止" : "正在启动"
        updated?()
        startPolling(expanded: expanded)
        transition = Task {
            defer {
                working = nil
                transition = nil
                checked = false
                startPolling(expanded: expanded)
            }
            do {
                if stopFirst { try await Self.script("stop-qwen4-splash.sh", []) }
                if start {
                    working = "正在启动"
                    try await Self.script("start-qwen4-splash.sh", [choice.context, choice.effort])
                    actual = choice
                    choice.persist()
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
        guard !busy && engine.running && !engine.released && engine.active == 0 else { return }
        working = "释放中"
        error = nil
        Task {
            do { try await EngineSnapshot.releaseWeights() }
            catch { self.error = "暂时无法释放，请等当前请求结束后重试。" }
            working = nil
            startPolling(expanded: expanded)
        }
    }
    func connection() {
        copy("OPENAI_BASE_URL=\(serviceBase)\nOPENAI_API_KEY=local\nOPENAI_MODEL=\(serviceModel)", "连接配置已复制")
    }
    func logs() {
        if !NSWorkspace.shared.open(logURL) { NSWorkspace.shared.activateFileViewerSelecting([logURL]) }
    }
    func models() { NSWorkspace.shared.open(home.appendingPathComponent(".local/share/qwen4-splash/models")) }
    #endif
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
        if CommandLine.arguments.contains("--opd-check") {
            let sensors = MacSensors().sample(full:true)
            guard let p = sensors.pad else {
                print("OPD2515 telemetry unavailable")
                exit(2)
            }
            print("Perf",quantity(p.perf,"MHz"),"Prime",quantity(p.prime,"MHz"),"GPU",quantity(p.gpuBusy,"%"))
            print("CPU",quantity(sensors.cpuMaxCelsius,"°C"),"GPU",quantity(sensors.gpuMaxCelsius,"°C"),"hot",quantity(p.hot,"°C"),p.pressureName)
            print("Battery",quantity(p.percent,"%"),p.powerLabel,quantity(p.batteryPower,"W"),quantity(p.battery,"°C"),"Panel",quantity(p.refresh,"Hz"))
            print("OPDTouchControl",PadCenter.running ? "running":"offline",PadState.read() == nil ? "no snapshot":"snapshot available")
            return
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        app.run()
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
    func applicationDidFinishLaunching(_ note: Notification) {
        ctl.layout.restoreSelection(in: .standard)
        #if !XINHU_TABLET
        if UserDefaults.standard.string(forKey: "splash.context") != ctl.selection.context { ctl.selection.persist() }
        #endif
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
        pop.behavior = .transient
        pop.delegate = self
        pop.animates = true
        ctl.updated = { [weak self] in self?.drawStatus() }
        ctl.openCenter = { [weak self] in self?.showCenter() }
        #if !XINHU_TABLET
        ModeRelay.shared.start()
        #endif
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(targetDidLaunch(_:)),
            name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        ctl.applyTrayPreferences()
        if CommandLine.arguments.contains("--resume-awake"), !ctl.keepingAwake { ctl.toggleKeepAwake() }
        drawStatus()
        ctl.startPolling(expanded: false)
        if CommandLine.arguments.contains("--center") || (OPDSample.detected && !CommandLine.arguments.contains("--show")) { showCenter() }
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
        #if !XINHU_TABLET
        let e = ctl.engine
        let modules = FoxModules.summary()
        #endif
        let state = BarSnapshot(ctl)
        if state != last {
            b.image = state.image()
            last = state
        }
        let d = ctl.data
        func n(_ value: Double?) -> String { value.map { String(format: "%.1f", $0) } ?? "—" }
        #if XINHU_TABLET
        var summary = """
        心狐管理 · \(HardwareProfile.padName)  ·  \(HardwareProfile.padMemory)
        CPU \(n(d.usage.cpuPercent))%   GPU \(n(d.usage.gpuPercent))%   内存 \(n(d.usage.usedGiB)) GiB
        ↑ \(speedText(d.usage.networkTxBps))   ↓ \(speedText(d.usage.networkRxBps))
        芯片热点 \(n(d.sensors.pad?.hot)) °C   \(d.sensors.pad?.powerLabel ?? "电池功率") \(n(d.sensors.pad?.batteryPower)) W
        """
        #else
        var summary = """
        心狐管理  ·  CPU \(n(d.usage.cpuPercent))%   内存 \(n(d.usage.usedGiB)) GiB
        ↑ \(speedText(d.usage.networkTxBps))   ↓ \(speedText(d.usage.networkRxBps))
        P  PSVR \(n(d.sensors.psvrWatts)) W   G  GPU \(n(d.gpuW)) W
        Qwen4  ·  \(ctl.title)   \(n(e.tps)) tok/s   ·  \(modules)
        """
        #endif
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
        #if XINHU_TABLET
        menu.addItem(.separator())
        #else
        if !ctl.busy && ctl.engine.active == 0 {
            _ = row(ctl.engine.running ? "停止服务" : "启动服务", #selector(toggle))
        }
        menu.addItem(.separator())
        if ctl.engine.running && !ctl.engine.released && !ctl.busy && ctl.engine.active == 0 {
            _ = row("释放模型内存", #selector(releaseModel))
        }
        #endif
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
        #if XINHU_TABLET
        for module in QuickModule.allCases {
            row(module.menuTitle, #selector(modulePage(_:))).representedObject = module.rawValue
        }
        #else
        _ = row("同步快捷面板", #selector(syncPanel))
        _ = row("心狐输入法设置", #selector(inputSettings))
        for module in QuickModule.allCases where module != .sync && module != .input {
            row(module.menuTitle, #selector(modulePage(_:))).representedObject = module.rawValue
        }
        #endif
        menu.addItem(.separator())
        #if !XINHU_TABLET
        _ = row("复制连接配置", #selector(copyConfig))
        _ = row("查看服务日志", #selector(logs))
        #endif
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
    #if !XINHU_TABLET
    @objc private func toggle() {
        guard ctl.engine.active == 0 else { show(); return }
        if ctl.engine.running && ctl.dirty { show(); return }
        ctl.change(start: !ctl.engine.running)
    }
    #endif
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
        ctl.tray.restore()
        ctl.releaseWake()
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
    #if !XINHU_TABLET
    @objc private func syncPanel() { FoxModules.open(.quick) { [weak self] in self?.openModule(.sync) } }
    @objc private func inputSettings() { FoxModules.open(.inputSettings) { [weak self] in self?.openModule(.input) } }
    @objc private func releaseModel() { ctl.releaseMemory() }
    @objc private func logs() { ctl.logs() }
    #endif
    @objc private func style(_ sender: NSMenuItem) { ctl.strip = Strip(rawValue: sender.tag) ?? .compact }
    @objc private func quit() { NSApp.terminate(nil) }
    #if !XINHU_TABLET
    @objc private func copyConfig() { ctl.connection() }
    #endif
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
