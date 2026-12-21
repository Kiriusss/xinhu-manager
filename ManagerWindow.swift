import SwiftUI
import AppKit

@MainActor
final class ManagerWindow: NSObject, NSWindowDelegate {
    private let monitor: Monitor
    private var window: NSWindow?
    private var session: CenterSession?
    init(monitor: Monitor) { self.monitor = monitor }

    func present() {
        if let window {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            window.deminiaturize(nil)
            return
        }
        let model = CenterSession()
        session = model
        let root = CenterView(session:model, live:model.live, lab:model.lab, cleaner:model.cleaner)
        let host = NSHostingController(rootView: root)
        host.sizingOptions = []
        let w = NSWindow(contentRect: NSRect(x:0,y:0,width:1100,height:740),
                         styleMask:[.titled,.closable,.miniaturizable,.resizable,.fullSizeContentView],
                         backing:.buffered,defer:false)
        w.title = "心狐管理"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        // Use AppKit's unified insets to keep the window controls inside the rounded sidebar.
        w.toolbarStyle = .unified
        w.titlebarSeparatorStyle = .none
        let toolbar = NSToolbar(identifier: "XinhuManagerCenter")
        toolbar.displayMode = .iconOnly
        toolbar.allowsDisplayModeCustomization = false
        w.toolbar = toolbar
        w.isReleasedWhenClosed = false
        w.contentViewController = host
        w.contentMinSize = NSSize(width:OPDSample.detected ? 680 : 930,height:OPDSample.detected ? 490 : 605)
        w.center()
        w.setFrameAutosaveName("XinhuManagerCenter")
        if OPDSample.detected, let screen = w.screen ?? NSScreen.main {
            let area = screen.visibleFrame.insetBy(dx: 6, dy: 6)
            w.setFrame(NSRect(x: area.midX - min(550,area.width/2), y: area.midY - min(370,area.height/2),
                              width:min(1100,area.width),height:min(740,area.height)), display:false)
        }
        w.delegate = self
        self.window = w
        model.live.refreshProfile()
        monitor.setCenterFeed { [weak model] data, extra in
            guard let model else { return }
            model.live.ingest(data, extra)
            if let point = model.live.latest { model.lab.sample(point) }
        }
        installMenus()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        w.makeKeyAndOrderFront(nil)
    }

    private func installMenus() {
        let main = NSMenu()
        func menu(_ title: String) -> NSMenu {
            let m = NSMenu(title:title)
            main.addItem(withTitle:title, action:nil, keyEquivalent:"").submenu = m
            return m
        }
        let app = menu("心狐管理")
        app.addItem(withTitle:"关于心狐管理",action:#selector(NSApplication.orderFrontStandardAboutPanel(_:)),keyEquivalent:"")
        app.addItem(.separator())
        app.addItem(withTitle:"隐藏心狐管理",action:#selector(NSApplication.hide(_:)),keyEquivalent:"h")
        app.addItem(withTitle:"退出心狐管理",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
        let edit = menu("编辑")
        for (name,selector,key) in [("撤销","undo:","z"),("剪切","cut:","x"),("复制","copy:","c"),("粘贴","paste:","v"),("全选","selectAll:","a")] {
            edit.addItem(withTitle:name,action:NSSelectorFromString(selector),keyEquivalent:key)
        }
        let windowMenu = menu("窗口")
        windowMenu.addItem(withTitle:"最小化",action:#selector(NSWindow.performMiniaturize(_:)),keyEquivalent:"m")
        windowMenu.addItem(withTitle:"关闭窗口",action:#selector(NSWindow.performClose(_:)),keyEquivalent:"w")
        NSApp.mainMenu = main
    }
    func windowWillClose(_ notification: Notification) {
        guard let model = session else { return }
        model.stop()
        monitor.setCenterFeed(nil)
        window?.contentViewController = nil
        window = nil
        session = nil
        NSApp.setActivationPolicy(.accessory)
    }
    func prepareToQuit() -> NSApplication.TerminateReply {
        guard let session else { return .terminateNow }
        session.stop()
        guard session.lab.busy || session.cleaner.busy || session.codex.action != nil else { return .terminateNow }
        Task {
            await session.lab.shutdown()
            while session.cleaner.busy || session.codex.action != nil { try? await Task.sleep(for:.milliseconds(100)) }
            NSApp.reply(toApplicationShouldTerminate:true)
        }
        return .terminateLater
    }
}

enum CenterPage: String, CaseIterable, Identifiable {
    case home = "系统概览", sensors = "传感器", hardware = "硬件档案", processes = "进程管理"
    case score = "性能跑分", burn = "稳定性烤机", records = "测试记录", clean = "空间清理"
    case pad = "平板控制", utilities = "小功能"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .home: "macwindow"
        case .sensors: "waveform.path.ecg"
        case .hardware: "cpu"
        case .processes: "list.bullet.rectangle"
        case .score: "gauge.with.dots.needle.67percent"
        case .burn: "flame"
        case .records: "clock.arrow.circlepath"
        case .clean: "externaldrive"
        case .pad: "slider.horizontal.3"
        case .utilities: "wrench.and.screwdriver"
        }
    }
}

@MainActor final class CenterSession: ObservableObject {
    let live = Telemetry()
    let lab = TestLab()
    let cleaner = CleanerModel()
    let codex = CodexRepairModel()
    @Published var page: CenterPage = .home
    func stop() {
        lab.stop("窗口关闭")
        cleaner.cancel()
        codex.cancel()
        live.stop()
    }
}

struct CenterTitle<Controls: View>: View {
    let title, detail: String
    let controls: Controls
    init(_ title: String, _ detail: String, @ViewBuilder controls: () -> Controls) {
        self.title = title
        self.detail = detail
        self.controls = controls()
    }
    var body: some View {
        HStack(alignment:.center,spacing:12) {
            VStack(alignment:.leading,spacing:6) {
                Text(title).font(.system(size:25,weight:.semibold))
                Text(detail).lineLimit(1).minimumScaleFactor(0.86).font(.system(size:12.5)).foregroundStyle(.secondary)
            }
            Spacer(minLength:0)
            controls
        }
    }
}

extension Telemetry {
    func fact(_ id:String) -> String? { profile.first { $0.id == id }?.value }
    var machine: String {
        if OPDSample.detected {
            return [HardwareProfile.padName, HardwareProfile.padChip, HardwareProfile.padMemory].joined(separator: " · ")
        }
        let ram = fact("memory.total") ?? "\(ProcessInfo.processInfo.physicalMemory >> 30) GiB"
        return (fact("cpu.brand") ?? "Apple Silicon") + "  ·  " + ram
    }
}

struct CenterView: View {
    @ObservedObject var session: CenterSession
    @ObservedObject var live: Telemetry
    @ObservedObject var lab: TestLab
    @ObservedObject var cleaner: CleanerModel
    private static let fox = Bundle.main.url(forResource:"PanelFox",withExtension:"png").flatMap(NSImage.init(contentsOf:))
    @State private var hover: CenterPage?
    var body: some View {
        GeometryReader { geo in
        let narrow = OPDSample.detected && (geo.size.width < 970 || geo.size.height < 680)
        HStack(spacing:0) {
            if narrow {
                VStack(spacing:4) {
                    ForEach(CenterPage.allCases) { page in
                        Button { session.page = page } label: {
                            Image(systemName:page.symbol).frame(width:44,height:min(44,max(34,(geo.size.height - 98) / 10)))
                                .background(session.page == page ? FoxStyle.accent.opacity(0.16) : Color.clear,in:.rect(cornerRadius:10))
                        }.buttonStyle(.plain).help(page.rawValue).accessibilityLabel(page.rawValue)
                    }
                }.padding(.top,46).padding(.horizontal,10).frame(maxHeight:.infinity,alignment:.top)
            } else {
            sidebar
                .frame(width:202)
                .background {
                    Color.primary.opacity(0.028).glassEffect(.regular, in:.rect(cornerRadius:21))
                        .clipShape(.rect(cornerRadius:21))
                }
                .padding(9)
            }
            Group {
                switch session.page {
                case .home: OverviewPage(live:live) { session.page = $0 }
                case .sensors: SensorsPage(live:live)
                case .hardware: HardwarePage(live:live)
                case .processes: DesktopProcesses()
                case .score: ScorePage(lab:lab, live:live, blocked:cleaner.busy) { session.page = .records }
                case .burn: BurnPage(lab:lab, live:live, blocked:cleaner.busy)
                case .records: RecordsPage(lab:lab)
                case .clean: CleanerPage(model:cleaner, blocked:lab.busy)
                case .pad: PadControls()
                case .utilities: UtilitiesPage(model:session.codex)
                }
            }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
                .padding(.top,10).padding(.trailing,4)
        }
        }
        .background(Color(nsColor:.windowBackgroundColor))
        .tint(FoxStyle.accent)
        .ignoresSafeArea()
    }
    private var sidebar: some View {
        VStack(alignment:.leading,spacing:3) {
            HStack(spacing:9) {
                if let fox = Self.fox { Image(nsImage:fox).resizable().interpolation(.high).frame(width:37,height:37) }
                VStack(alignment:.leading,spacing:3) {
                    Text("心狐管理").font(.system(size:17,weight:.semibold))
                    Text(OPDSample.detected ? HardwareProfile.padName : (live.fact("cpu.brand") ?? "Apple Silicon"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.padding(.leading,9).padding(.bottom,9)
            category("监控", OPDSample.detected ? [.home,.pad,.sensors,.hardware,.processes] : [.home,.sensors,.hardware,.processes])
            category("性能测试", [.score,.burn,.records])
            category("维护", [.clean,.utilities])
            Spacer(minLength:5)
            if let run = lab.run {
                Button { session.page = run.isStress ? .burn : .score } label: {
                    HStack { ProgressView().controlSize(.small); Text(run.label).font(.caption).lineLimit(1) }
                }.buttonStyle(.plain)
                Button(lab.stopping ? "正在停止…" : "停止测试") { lab.stop() }.disabled(lab.stopping)
            } else if cleaner.busy {
                Button("查看空间清理进度") { session.page = .clean }
            }
            Divider().padding(.vertical,7)
            HStack(spacing:7) {
                Circle().fill(live.thermal == .nominal ? Color.green : .orange).frame(width:7,height:7)
                Text("热压力" + heatStatus(live.thermal))
                Spacer()
                Text(live.display(OPDSample.detected ? "batT" : "totalW")).monospacedDigit()
            }.font(.system(size:11.5,weight:.medium)).foregroundStyle(.secondary).padding(.horizontal,6)
        }.padding(.horizontal,12).padding(.top,37).padding(.bottom,18)
    }
    private func category(_ title: String, _ items:[CenterPage]) -> some View {
        Group {
            Text(title).font(.system(size:11.5,weight:.medium)).foregroundStyle(.secondary)
                .padding(.top,9).padding(.bottom,2).padding(.leading,11)
            ForEach(items) { page in
                let chosen = session.page == page
                Button { session.page = page } label: {
                    HStack(spacing:10) {
                        Image(systemName:page.symbol).font(.system(size:14,weight:.medium)).frame(width:19)
                        Text(page.rawValue).font(.system(size:13.5,weight:chosen ? .semibold : .regular))
                        Spacer()
                    }
                    .foregroundStyle(chosen ? FoxStyle.accent : Color.primary)
                    .padding(.horizontal,11).frame(height:OPDSample.detected ? 39 : (lab.run == nil ? 33 : 30))
                    .background(chosen ? FoxStyle.accent.opacity(0.115) : Color.primary.opacity(hover == page ? 0.05 : 0),in:.rect(cornerRadius:9))
                }.buttonStyle(FoxControl()).onHover { yes in hover = yes ? page : nil }
                    .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
    }
}
