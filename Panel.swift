import SwiftUI
import AppKit
import ServiceManagement

private func fmt(_ value: Double?, _ pattern: String, suffix: String = "") -> String {
    guard let value, value.isFinite else { return "—" }
    return String(format: pattern, value) + suffix
}

/// Straight segments connect measured loads. Never interpolate across a sleep.
struct Trace: View {
    let samples: [Double]
    let color: Color
    var body: some View {
        Canvas { ctx, size in
            let width = size.width - 6, height = size.height - 7
            let base = height + 3.5
            var line = Path()
            let span = Double(max(12, samples.count - 1))
            let start = width - Double(max(0,samples.count - 1)) * width / span + 3
            var baseline = Path()
            baseline.move(to: CGPoint(x: 0, y: base))
            baseline.addLine(to: CGPoint(x: size.width, y: base))
            ctx.stroke(baseline, with: .color(.secondary.opacity(0.25)), style: StrokeStyle(lineWidth: 0.7, dash: [2, 2]))
            for (i, sample) in samples.enumerated() {
                let point = CGPoint(x: start + Double(i) * width / span, y: base - height * min(1, max(0, sample / 100)))
                if i == 0 { line.move(to: point) } else { line.addLine(to: point) }
            }
            guard let end = line.currentPoint else { return }
            var fill = line
            fill.addLine(to: CGPoint(x: end.x, y: base))
            fill.addLine(to: CGPoint(x: start, y: base))
            fill.closeSubpath()
            ctx.fill(fill, with: .linearGradient(.init(colors: [color.opacity(0.21),color.opacity(0.01)]),
                                                 startPoint: .zero, endPoint: CGPoint(x: 0,y: base)))
            ctx.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
            ctx.fill(Path(ellipseIn: CGRect(x: end.x-2.2,y: end.y-2.2,width: 4.4,height: 4.4)), with: .color(color))
        }.frame(height: 32).accessibilityHidden(true)
    }
}

private struct LoadLine: View {
    let name: String
    let series: [Double]
    let value, watts, temp: Double?
    var body: some View {
        HStack(spacing: 7) {
            Text(name).font(.system(size: 12, weight: .semibold)).frame(width: 30, alignment: .leading)
            Text(fmt(value, "%.0f", suffix: "%")).font(.system(size: 19, weight: .semibold, design: .rounded))
                .frame(width: 53, alignment: .trailing)
            Trace(samples: series, color: name == "CPU" ? FoxStyle.accent : FoxStyle.gold).padding(.horizontal, 3)
            if !OPDSample.detected { Text(fmt(watts, "%.1f", suffix: " W")).frame(width: 62, alignment: .trailing) }
            Text(fmt(temp, "%.0f", suffix: " °C")).frame(width: 47, alignment: .trailing)
        }.font(.system(size: 13, weight: .medium)).monospacedDigit()
         .accessibilityElement(children: .combine).help(OPDSample.detected ? "占用率、最近的负载曲线与平均温度" : "占用率、最近的负载曲线、区间功耗与平均温度")
    }
}

@MainActor
struct Panel: View {
    // Keep the panel mark independent of the system's rounded app icon plate.
    private static let fox = Bundle.main.url(forResource: "PanelFox", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) }
    @ObservedObject var ctl: Monitor
    @ObservedObject private var tray: TrayVisibility
    init(ctl: Monitor) {
        self.ctl = ctl
        self.tray = ctl.tray
    }
    @AppStorage("panel.page") private var page = 0
    #if XINHU_TABLET
    @AppStorage(QuickModule.preference) private var module = QuickModule.usage
    #else
    @AppStorage(QuickModule.preference) private var module = QuickModule.sync
    #endif
    @AppStorage(QuickLayout.preference) private var layoutRaw = ""
    private var layout: QuickLayout { QuickLayout(raw: layoutRaw) }
    #if XINHU_TABLET
    private var r: Readings { ctl.data }
    private var alertPressure: Bool { (r.usage.memoryPressureLevel ?? 1) >= 2 }
    #else
    @State private var confirm = false
    @State private var restart = false
    private var e: EngineSnapshot { ctl.engine }
    private var r: Readings { ctl.data }
    private var alertPressure: Bool { e.pressure == "warning" || e.pressure == "critical" || (r.usage.memoryPressureLevel ?? 1) >= 2 }
    private var info: String {
        if let error = ctl.error { return error }
        if !ctl.feedback.isEmpty { return ctl.feedback }
        if e.conflict { return "端口 8000 已被其他进程占用" }
        if e.running && ctl.dirty { return "重启后应用新的上下文和默认思考强度" }
        if e.released { return "收到新请求时自动载入模型" }
        if e.active > 0 { return "上下文 \(e.contextUsed?.formatted() ?? "—")  ·  已生成 \(e.outputTokens ?? 0) tokens" }
        return "应用内指定的思考强度优先"
    }
    #endif
    private func navigate(_ index: Int) {
        ctl.navigate(index)
    }
    private var visiblePage: Int {
        if case let .shortcut(index) = ctl.destination { return index }
        return layout.pages.contains(page) ? page : layout.pages.first ?? 0
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if !ctl.wakeError.isEmpty {
                Label(ctl.wakeError, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            #if XINHU_TABLET
            if let error = ctl.error {
                HStack {
                    Text(error).font(.caption).foregroundStyle(.orange)
                    Button("关闭") { ctl.error = nil }.controlSize(.small)
                }
            }
            #endif
            if ctl.destination == .layout {
                QuickLayoutEditor(raw: $layoutRaw, hideVerge: $ctl.hideVerge, hideUsage: $ctl.hideUsage,
                                  trayMessage: tray.message, needsAccess: tray.needsAccess,
                                  retryTray: { ctl.applyTrayPreferences(manual: true) }) { ctl.destination = nil }
                    .padding(.top, 10)
            } else if case let .processes(initial) = ctl.destination {
                ProcessPanel(initial: initial, active: ctl.panelOpen) { ctl.destination = nil }
                    .id(initial).padding(.top, 12)
            } else {
                let pages = layout.pages
                let shortcuts = layout.controls.compactMap(VergeSwitch.init(rawValue:))
                if !shortcuts.isEmpty {
                    VergeSwitchRow(control: ctl.verge, switches: shortcuts, active: ctl.panelOpen)
                        .padding(.top, 8)
                }
                PageRail(items: pages.map(QuickLayout.title), active: pages.firstIndex(of: visiblePage) ?? -1,
                         compact: pages.count > 6) { navigate(pages[$0]) }
                    .padding(.top, 5).padding(.bottom, 12)
                switch visiblePage {
                case 1: hardwarePage
                #if XINHU_TABLET
                case 6, 7:
                    QuickModulesView(selection: $module, active: ctl.panelOpen, control: ctl.verge,
                                     pinned: QuickModule.pinned(visiblePage), moreItems: [], shortcuts: shortcuts)
                #else
                case 2: modelPage
                case 3, 4, QuickModule.morePage, 6, 7:
                    QuickModulesView(selection: $module, active: ctl.panelOpen, control: ctl.verge,
                                     pinned: QuickModule.pinned(visiblePage), moreItems: layout.moreItems, shortcuts: shortcuts)
                #endif
                default: overview
                }
                FoxRule().padding(.top, 12)
                Button { ctl.openCenter?() } label: {
                    HStack(spacing: 7) {
                        Label("打开主窗口", systemImage: "macwindow")
                        Spacer()
                        Text("详情").foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    }.font(.system(size: 12, weight: .medium)).padding(.top, 10)
                }.buttonStyle(FoxControl())
            }
        }
        .frame(width: 352)
        .padding(.horizontal, 19).padding(.top, 14).padding(.bottom, 17)
        .fixedSize(horizontal: true, vertical: true)
        .onChange(of: layoutRaw) { _, _ in layout.restoreSelection(in: .standard) }
        #if !XINHU_TABLET
        .alert(restart ? "重启推理服务？" : "停止推理服务？", isPresented: $confirm) {
            Button("取消", role: .cancel) { }
            Button(restart ? "确认重启" : "确认停止", role: .destructive) { ctl.change(start: restart) }
        } message: { Text("当前有请求正在生成，停止服务会中断回复。") }
        #endif
    }

    private var deviceTitle: String {
        if OPDSample.detected { return HardwareProfile.padName + " · " + HardwareProfile.padMemory }
        return String(format: "%.1f GiB", Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button(action: ctl.toggleKeepAwake) {
                Group {
                    if let fox = Self.fox {
                        Image(nsImage: fox).resizable().interpolation(.high).scaledToFit()
                            .frame(width: 42, height: 42)
                    } else {
                        Image(systemName: "moon.stars.fill").font(.title)
                    }
                }
                .frame(width: 46, height: 46)
                .overlay(alignment: .bottomTrailing) {
                    if ctl.keepingAwake {
                        Image(systemName: "sun.max.fill").font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white).frame(width: 17, height: 17)
                            .background(.orange, in: Circle())
                            .overlay(Circle().stroke(.background, lineWidth: 1.4))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(FoxControl())
            .focusEffectDisabled()
            .padding(.leading, -4)
            .accessibilityIdentifier("keepAwakeLogo").accessibilityLabel("保持唤醒")
            .accessibilityValue(ctl.keepingAwake ? "已开启" : "已关闭")
            .help(ctl.keepingAwake ? "关闭保持唤醒" : "保持设备唤醒，显示器仍可熄屏")
            VStack(alignment: .leading, spacing: 2) {
                Text("心狐管理").font(.system(size: 17, weight: .semibold))
                Text(ctl.keepingAwake ? deviceTitle + " · 保持唤醒" : deviceTitle)
                    .font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            #if !XINHU_TABLET
            Button { navigate(2) } label: {
                HStack(spacing: 6) {
                    if ctl.working != nil || e.busy { ProgressView().controlSize(.mini) }
                    else { Circle().fill(ctl.statusColor).frame(width: 6, height: 6) }
                    Text(ctl.title == "已停止" ? "模型已停" : (ctl.title == "运行中" ? "模型在线" : ctl.title))
                        .font(.system(size: 12, weight: .medium)).lineLimit(1).minimumScaleFactor(0.78)
                }.foregroundStyle(.secondary).frame(height:28)
            }.buttonStyle(FoxControl()).help("进入模型页面")
            #endif
            HStack(spacing: 0) {
                Button { ctl.destination = .processes(.cpu) } label: {
                    Image(systemName: "waveform.path.ecg").foregroundStyle(.primary).frame(width: 30, height: 28)
                }.buttonStyle(FoxControl()).accessibilityLabel("进程管理").help("进程管理与网络连接")
                settingsMenu
            }.padding(.horizontal, 3).background { Color.clear.glassEffect(.regular, in: .capsule) }
        }
    }
    private func metric(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(name).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
            Text(value).font(.system(size: 15.5, weight: .semibold, design: .rounded))
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.77)
        }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }
    private func row(_ l: String, _ a: String, _ m: String, _ b: String, _ r: String, _ c: String) -> some View {
        HStack(spacing: 9) { metric(l, a); metric(m, b); metric(r, c) }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 7) {
                SectionLine(title: "系统负载", note: OPDSample.detected ? "芯片热点  " + fmt(r.sensors.pad?.hot,"%.1f",suffix:" °C") : "整机功耗  " + fmt(r.systemW, "%.1f", suffix: " W"))
                LoadLine(name: "CPU", series: r.cpuLine, value: r.usage.cpuPercent, watts: r.cpuW, temp: r.cpuC)
                LoadLine(name: "GPU", series: r.gpuLine, value: r.usage.gpuPercent, watts: r.gpuW, temp: r.gpuC)
                HStack(spacing: 11) {
                    Text(OPDSample.detected ? "内存" : "统一内存").fontWeight(.medium)
                    GeometryReader { g in
                        let used = r.usage.usedGiB ?? 0, total = max(1, r.usage.totalGiB ?? 1)
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.secondary.opacity(0.15))
                            Capsule().fill(alertPressure ? Color.orange : Color.primary.opacity(0.68))
                                .frame(width: g.size.width * min(1, max(used, 0) / total))
                        }
                    }.frame(height: 5)
                    Text(fmt(r.usage.usedGiB, "%.1f") + " / " + fmt(r.usage.totalGiB, "%.1f", suffix: " GiB"))
                        .monospacedDigit().foregroundStyle(.secondary)
                }.font(.system(size: 12)).padding(.top, 4)
                    .help("按 Stats 口径计算，排除可回收内存和外部文件缓存。橙色表示内存压力偏高。")
            }
            FoxRule()
            VStack(spacing: 10) {
                HStack {
                    Text("网络与功耗").font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Button { ctl.destination = .processes(.receive) } label: {
                        HStack(spacing: 4) {
                            Text("进程流量")
                            Image(systemName:"chevron.right").font(.system(size: 10, weight: .medium))
                        }.foregroundStyle(.secondary).font(.system(size: 12, weight: .medium))
                    }.buttonStyle(FoxControl())
                }
                row("↓ 下载",speedText(r.usage.networkRxBps),"↑ 上传",speedText(r.usage.networkTxBps),
                    OPDSample.detected ? (r.sensors.pad?.powerLabel ?? "电池功率") : "PSVR",fmt(OPDSample.detected ? r.sensors.pad?.batteryPower : r.sensors.psvrWatts,"%.1f",suffix:" W"))
                    .help(OPDSample.detected ? "放电取自内核，充电按电池电压和电流估算" : "网速汇总 en 系列物理网卡。PSVR 是独立的 SMC 读数。")
            }
            #if XINHU_TABLET
            FoxRule()
            row("电池",fmt(r.usage.batteryPercent,"%.0f",suffix:"%"),"屏幕刷新率",fmt(r.sensors.pad?.refresh,"%.0f",suffix:" Hz"),
                "热压力",r.sensors.pad?.pressureName ?? "—")
            #else
            FoxRule()
            VStack(spacing: 11) {
                Button { navigate(2) } label: {
                    HStack(spacing: 5) {
                        SectionLine(title: "Qwen4 35B-A3B", note: "\(e.context ?? ctl.selection.context)  ·  DFlash2")
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                    }
                }.buttonStyle(FoxControl()).accessibilityLabel("模型控制")
                if e.running || e.busy {
                    row("平均解码", fmt(e.tps,"%.1f",suffix:" tok/s"),"草稿接受率", fmt(e.acceptancePercent,"%.1f",suffix:"%"),
                        "引擎内存", fmt(e.engineGiB,"%.1f",suffix:" GiB"))
                }
                if ctl.error != nil || !ctl.feedback.isEmpty || e.active > 0 || e.released || e.conflict { note }
                actions
            }
            #endif
        }
    }

    private var hardwarePage: some View {
        let v = r.sensors
        let u = r.usage
        let mode = u.isCharging == true ? "充电中" : u.onACPower == true ? "外接供电" : u.onACPower == false ? "电池供电" : "供电未知"
        let pressure = [1:"内存压力正常",2:"内存压力偏高",4:"内存压力严重"][u.memoryPressureLevel ?? 0] ?? "内存压力未知"
        return VStack(spacing: 14) {
            if OPDSample.detected {
                VStack(spacing: 11) {
                    SectionLine(title:"OPPO Pad Mini", note: "热压力 · " + (v.pad?.pressureName ?? "未知"))
                    row("Perf", fmt(v.pad?.perf,"%.0f",suffix:" MHz"),"Prime",fmt(v.pad?.prime,"%.0f",suffix:" MHz"),"Adreno",fmt(v.pad?.gpuMHz,"%.0f",suffix:" MHz"))
                }
            } else {
            VStack(spacing: 11) {
                SectionLine(title: "GPU 功耗", note: v.gpuPowerSource ?? "等待有效采样")
                row("GPU Energy", fmt(v.gpuReportWatts,"%.2f",suffix:" W"), "AppleCLPC", fmt(v.gpuCLPCWatts,"%.2f",suffix:" W"),
                    "整机 PSTR",fmt(v.systemWatts,"%.1f",suffix:" W"))
            }.help("当两路功耗差值同时超过 1 W 和较大读数的 25% 时，概览隐藏 GPU 主读数。整机功耗由 SMC 独立采集。")
            }
            FoxRule()
            VStack(spacing: 11) {
                SectionLine(title: "散热与电池", note: mode + "  ·  " + fmt(u.batteryPercent,"%.0f",suffix:"%"))
                row("CPU 最高",fmt(v.cpuMaxCelsius,"%.1f",suffix:" °C"), "GPU 最高",fmt(v.gpuMaxCelsius,"%.1f",suffix:" °C"),"电池温度",fmt(v.batteryCelsius,"%.1f",suffix:" °C"))
                if OPDSample.detected {
                    row("芯片热点",fmt(v.pad?.hot,"%.1f",suffix:" °C"),"刷新率",fmt(v.pad?.refresh,"%.0f",suffix:" Hz"),v.pad?.powerLabel ?? "电池功率",fmt(v.pad?.batteryPower,"%.1f",suffix:" W"))
                } else {
                row("风扇 1",fmt(v.fan0RPM,"%.0f",suffix:" rpm"), "风扇 2",fmt(v.fan1RPM,"%.0f",suffix:" rpm"),"CPU 功耗",fmt(r.cpuW,"%.2f",suffix:" W"))
                }
            }.help("温度为本次采样中各 CPU、GPU 温区的最高值。")
            FoxRule()
            VStack(spacing: 11) {
                SectionLine(title: "内存与磁盘", note: pressure)
                row("有线内存",fmt(u.wiredGiB,"%.1f",suffix:" GiB"), "压缩内存",fmt(u.compressedGiB,"%.1f",suffix:" GiB"), "交换空间",fmt(u.swapUsedGiB,"%.1f",suffix:" GiB"))
                row("磁盘读取", speedText(u.diskReadBps), "磁盘写入",speedText(u.diskWriteBps), "可用空间",fmt(u.diskAvailableGiB,"%.1f",suffix:" GiB"))
            }
            Button { ctl.destination = .processes(.cpu) } label: {
                HStack { Label("进程管理", systemImage: "waveform.path.ecg"); Spacer(); Image(systemName: "chevron.right") }
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            }.buttonStyle(FoxControl())
        }
    }

    #if !XINHU_TABLET
    private var modelPage: some View {
        VStack(spacing: 13) {
            SectionLine(title: "Qwen4 35B-A3B", note: e.modelNote)
            if e.running || e.busy {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(fmt(e.tps, "%.1f")).font(.system(size: 27, weight: .semibold, design: .rounded)).monospacedDigit()
                    Text("tok/s").foregroundStyle(.secondary).font(.system(size: 12))
                    Spacer()
                    Text("活跃 \(e.active)  ·  排队 \(e.waiting)").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                }
                row("首词 P50", (e.ttftMS ?? 0) > 1000 ? fmt(e.ttftMS.map { $0 / 1000 }, "%.2f", suffix:" s") : fmt(e.ttftMS,"%.0f",suffix:" ms"),
                    "草稿接受率",fmt(e.acceptancePercent,"%.1f",suffix:"%"),"引擎内存",fmt(e.engineGiB,"%.1f",suffix:" GiB"))
                row("预填速度",fmt(e.prefillTPS,"%.0f",suffix:" tok/s"),"缓存命中率",fmt(e.cacheHit,"%.1f",suffix:"%"),"首词 P95",fmt(e.ttftP95,"%.0f",suffix:" ms"))
                row("输入 token",e.totalPromptTokens?.formatted() ?? "—", "输出 token",e.totalOutputTokens?.formatted() ?? "—","词间延迟 P50",fmt(e.itlMS,"%.1f",suffix:" ms"))
            }
            HStack {
                Text("INT8 KV  ·  单并发")
                Spacer()
                Text("127.0.0.1:8000").monospacedDigit()
            }.font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
            FoxRule()
            VStack(spacing: 12) {
                option("上下文", choices: Options.contexts, value: $ctl.selection.context)
                    .help("启动后同步本机 DSH 和 Claude Code。输入、思考和回答共享窗口。长对话会增加内存占用。")
                option("默认思考", choices: Options.names, value: $ctl.selection.effort, keys: Options.levels)
            }.disabled(ctl.working != nil || e.busy)
            note
            actions
        }
    }

    private func option(_ title: String, choices: [String], value: Binding<String>, keys: [String]? = nil) -> some View {
        HStack(spacing: 10) {
            Text(title).frame(width: 65, alignment: .leading).font(.system(size: 13, weight: .medium))
            Picker(title, selection: value) {
                ForEach(choices.indices, id: \.self) { i in Text(choices[i]).tag((keys ?? choices)[i]) }
            }.pickerStyle(.segmented).labelsHidden().controlSize(.regular).frame(maxWidth: .infinity)
        }
    }

    private var note: some View {
        HStack(spacing: 6) {
            Text(info).font(.system(size: 11.5)).foregroundStyle(ctl.error != nil || e.conflict ? Color.red : .secondary)
                .lineLimit(2).help(info)
            Spacer(minLength: 0)
            if ctl.error != nil { Button("关闭") { ctl.error = nil }.buttonStyle(.plain).font(.caption) }
            else if ctl.dirty { Button("还原") { ctl.reset() }.buttonStyle(.plain).font(.caption) }
        }
    }
    private func perform(start: Bool) {
        if e.active > 0 { restart = start; confirm = true } else { ctl.change(start: start) }
    }
    private var actions: some View {
        HStack(spacing: 9) {
            if !e.running || ctl.dirty {
                Button { perform(start: true) } label: {
                    Label(e.running ? "应用并重启" : "启动服务", systemImage: e.running ? "arrow.clockwise" : "play.fill")
                        .frame(maxWidth: .infinity)
                }.buttonStyle(GlassAction()).disabled(ctl.busy)
            }
            if e.running {
                Button { perform(start: false) } label: {
                    if ctl.dirty { Image(systemName: "stop.fill").foregroundStyle(.red) }
                    else { Label("停止服务", systemImage: "stop.fill").frame(maxWidth: .infinity) }
                }.buttonStyle(GlassAction()).disabled(ctl.busy).help("停止服务").accessibilityLabel("停止服务")
            }
            Button { ctl.connection() } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(GlassAction()).help("复制连接配置").accessibilityLabel("复制连接配置")
            Button { ctl.logs() } label: { Image(systemName: "doc.text.magnifyingglass") }
                .buttonStyle(GlassAction()).help("查看服务日志").accessibilityLabel("查看服务日志")
        }.controlSize(.large).font(.system(size: 13, weight: .medium))
    }
    #endif
    private var settingsMenu: some View {
        Menu {
            Button("打开主窗口") { ctl.openCenter?() }
            Button("自定义布局…") { ctl.destination = .layout }
            Menu("进程管理") {
                ForEach(ResourceOrder.allCases, id: \.self) { order in
                    Button(order.menuLabel) { ctl.destination = .processes(order) }
                }
            }
            Picker("菜单栏显示",selection: $ctl.strip) {
                ForEach(Strip.allCases,id: \.self) { mode in Text(mode.title).tag(mode) }
            }.pickerStyle(.menu)
            ForEach(QuickModule.allCases, id: \.self) { item in
                Button(item.menuTitle) { ctl.navigate(item) }
            }
            Divider()
            #if !XINHU_TABLET
            Text("本地接口 · Splash 1.8.1")
            Button("释放模型内存") { ctl.releaseMemory() }
                .disabled(!e.running || e.released || ctl.busy || e.active > 0)
            Button("复制地址   \(serviceBase)") { ctl.copy(serviceBase,"API 地址已复制") }
            Button("复制模型   \(serviceModel)") { ctl.copy(serviceModel,"模型 ID 已复制") }
            Button("打开模型文件夹") { ctl.models() }
            Divider()
            #endif
            if ctl.login == .requiresApproval {
                Button("在系统设置中允许登录时启动") { ctl.toggleLogin() }
            } else {
                Toggle("登录时启动管理器", isOn: Binding(get: { ctl.login == .enabled }, set: { _ in ctl.toggleLogin() }))
            }
            Divider()
            Button("退出管理器") { NSApp.terminate(nil) }.keyboardShortcut("q")
        } label: { Image(systemName: "gearshape").frame(width: 28, height: 28) }
        .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
        .help("更多选项").accessibilityLabel("更多选项")
    }
}
