import AppKit
import SwiftUI
import ServiceManagement
import IOKit.pwr_mgt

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
    let features: Features
    let verge: VergeControl
    let tray = TrayVisibility()
    var layout: QuickLayout { features.layout }
    init(features: Features = Features()) {
        self.features = features
        self.verge = VergeControl(features: features)
    }
    func navigate(_ id: Int) {
        guard layout.allows(id) else { destination = nil; return }
        if layout.pages.contains(id) {
            destination = nil
            UserDefaults.standard.set(id, forKey: "panel.page")
        } else {
            destination = .shortcut(id)
        }
    }
    func syncIcons(manual: Bool = false) {
        var targets: Set<TrayApp> = []
        if features.shouldHide(.verge) { targets.insert(.verge) }
        if features.shouldHide(.usage) { targets.insert(.usage) }
        tray.apply(targets, manual: manual)
    }
    @Published var destination: PanelDestination?
    @Published var panelOpen = false
    @Published var data = Readings()
    @Published var error: String?
    var openFeatures: (() -> Void)?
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
    func startPolling(expanded: Bool) {
        self.expanded = expanded
        if expanded { login = SMAppService.mainApp.status }
        polling?.cancel()
        epoch &+= 1
        let key = epoch
        polling = Task {
            while !Task.isCancelled {
                let detail = centerFeed != nil
                let hardware = await meter.read(full: expanded || detail)
                if detail {
                    let extra = await extraMeter.sample()
                    guard !Task.isCancelled, key == epoch else { return }
                    centerFeed?(hardware, extra)
                }
                guard !Task.isCancelled, key == epoch else { return }
                data = hardware
                updated?()
                let interval = detail ? 1 : (expanded || strip != .compact ? 2 : 3)
                do { try await Task.sleep(for: .seconds(interval), tolerance: .milliseconds(150)) }
                catch { return }
            }
        }
    }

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
                                                 "心狐管理公开版 · 保持唤醒" as CFString, &id)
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
            error = nil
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

@MainActor
final class MenuDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let ctl = Monitor()
    private let pop = NSPopover()
    private lazy var desktop = ManagerWindow(monitor: ctl)
    @objc private func showCenter() {
        pop.performClose(nil)
        desktop.present()
    }
    @objc private func showFeatures() {
        pop.performClose(nil)
        desktop.present(page: .features)
    }
    @objc private func appLaunched(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              ctl.layout.modules.contains(where: { $0.bundleID == app.bundleIdentifier }) else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.ctl.syncIcons()
        }
    }
    private var item: NSStatusItem!
    private var last: BarSnapshot?
    func applicationDidFinishLaunching(_ note: Notification) {
        ctl.layout.restoreSelection(in: .standard)
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "XinhuPublicStatus"
        guard let button = item.button else { return }
        button.target = self
        button.action = #selector(clicked(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.setAccessibilityLabel("心狐管理公开版")
        button.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        button.imagePosition = .imageOnly
        pop.behavior = .transient
        pop.delegate = self
        pop.animates = true
        ctl.updated = { [weak self] in self?.drawStatus() }
        ctl.openCenter = { [weak self] in self?.showCenter() }
        ctl.openFeatures = { [weak self] in self?.showFeatures() }
        ctl.syncIcons()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(appLaunched(_:)),
            name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        drawStatus()
        ctl.startPolling(expanded: false)
        let firstLaunch = !UserDefaults.standard.bool(forKey: "started")
        UserDefaults.standard.set(true, forKey: "started")
        if CommandLine.arguments.contains("--center") || (firstLaunch && !CommandLine.arguments.contains("--show")) {
            showCenter()
        }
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
        let state = BarSnapshot(ctl)
        if state != last {
            b.image = state.image()
            last = state
        }
        let d = ctl.data
        func n(_ value: Double?) -> String { value.map { String(format: "%.1f", $0) } ?? "—" }
        var summary = """
        心狐管理公开版  ·  CPU \(n(d.usage.cpuPercent))%   内存 \(n(d.usage.usedGiB)) GiB
        ↑ \(speedText(d.usage.networkTxBps))   ↓ \(speedText(d.usage.networkRxBps))
        P  PSVR \(n(d.sensors.psvrWatts)) W   G  GPU \(n(d.gpuW)) W
        """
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
        _ = row("功能设置…", #selector(showFeatures))
        _ = row("自定义布局…", #selector(customize))
        let wake = row("保持唤醒", #selector(toggleWake))
        wake.state = ctl.keepingAwake ? .on : .off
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
        for module in ctl.layout.modules {
            row(module.menuTitle, #selector(modulePage(_:))).representedObject = module.rawValue
        }
        if !ctl.layout.modules.isEmpty { menu.addItem(.separator()) }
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
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if ctl.verge.pending != nil { NSSound.beep(); return .terminateCancel }
        return desktop.prepareToQuit()
    }
    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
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
        guard ctl.layout.allows(module.page) else { return }
        ctl.navigate(module.page)
        show()
    }
    @objc private func style(_ sender: NSMenuItem) { ctl.strip = Strip(rawValue: sender.tag) ?? .compact }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func show() {
        guard !pop.isShown, let b = item?.button else { return }
        if pop.contentViewController == nil {
            let host = NSHostingController(rootView: Panel(ctl: ctl, features: ctl.features))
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
