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
            Text(fmt(watts, "%.1f", suffix: " W")).frame(width: 62, alignment: .trailing)
            Text(fmt(temp, "%.0f", suffix: " °C")).frame(width: 47, alignment: .trailing)
        }.font(.system(size: 13, weight: .medium)).monospacedDigit()
         .accessibilityElement(children: .combine).help("占用率、最近的负载曲线、区间功耗与平均温度")
    }
}

@MainActor
struct Panel: View {
    // Keep the panel mark independent of the system's rounded app icon plate.
    private static let fox = Bundle.main.url(forResource: "PanelFox", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) }
    @ObservedObject var ctl: Monitor
    @AppStorage("panel.page") private var page = 0
    @ObservedObject var features: Features
    @AppStorage(QuickLayout.preference) private var layoutRaw = ""
    private var layout: QuickLayout { QuickLayout(raw: layoutRaw, enabled: features.enabled) }
    private var r: Readings { ctl.data }
    private var alertPressure: Bool { (r.usage.memoryPressureLevel ?? 1) >= 2 }
    private var visiblePage: Int {
        if case let .shortcut(index) = ctl.destination, layout.allows(index) { return index }
        return layout.pages.contains(page) ? page : layout.pages.first ?? 0
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if !ctl.wakeError.isEmpty {
                Label(ctl.wakeError, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            if let error = ctl.error {
                HStack {
                    Text(error).font(.caption).foregroundStyle(.orange)
                    Button("关闭") { ctl.error = nil }.buttonStyle(.plain)
                }
            }
            if ctl.destination == .layout {
                QuickLayoutEditor(raw: $layoutRaw, enabled: features.enabled, settings: { ctl.openFeatures?() }) { ctl.destination = nil }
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
                         compact: pages.count > 6) { ctl.navigate(pages[$0]) }
                    .padding(.top, 5).padding(.bottom, 12)
                switch visiblePage {
                case 1: hardwarePage
                case 2, 3:
                    if let item = QuickModule.pinned(visiblePage), features.enabled.contains(item.feature) {
                        QuickModulesView(current: item, active: ctl.panelOpen, control: ctl.verge, shortcuts: shortcuts)
                            .id(item)
                    }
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
            .help(ctl.keepingAwake ? "关闭保持唤醒" : "保持 Mac 唤醒，显示器仍可熄屏")
            VStack(alignment: .leading, spacing: 2) {
                Text("心狐管理").font(.system(size: 17, weight: .semibold))
                Text(HardwareProfile.chipName + "  ·  " + (ctl.keepingAwake ? "保持唤醒" : "\(ProcessInfo.processInfo.physicalMemory >> 30) GiB"))
                    .font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button { ctl.openFeatures?() } label: {
                Text("预览版").font(.system(size: 11, weight: .medium))
                    .foregroundStyle(FoxStyle.accent).padding(.horizontal, 8).padding(.vertical, 4)
                    .background(FoxStyle.accent.opacity(0.09), in: .capsule)
            }.buttonStyle(FoxControl()).help("功能设置与版本信息")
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
                SectionLine(title: "系统负载", note: "整机功耗  " + fmt(r.systemW, "%.1f", suffix: " W"))
                LoadLine(name: "CPU", series: r.cpuLine, value: r.usage.cpuPercent, watts: r.cpuW, temp: r.cpuC)
                LoadLine(name: "GPU", series: r.gpuLine, value: r.usage.gpuPercent, watts: r.gpuW, temp: r.gpuC)
                HStack(spacing: 11) {
                    Text("统一内存").fontWeight(.medium)
                    GeometryReader { g in
                        let used = r.usage.usedGiB ?? 0, total = max(1, r.usage.totalGiB ?? 1)
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.secondary.opacity(0.15))
                            Capsule().fill(alertPressure ? Color.orange : Color.primary.opacity(0.68))
                                .frame(width: g.size.width * min(1, max(used, 0) / total))
                        }
                    }.frame(height: 5)
                    Text(fmt(r.usage.usedGiB, "%.1f") + " / " + fmt(r.usage.totalGiB, "%.0f", suffix: " GiB"))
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
                    "PSVR",fmt(r.sensors.psvrWatts,"%.1f",suffix:" W"))
                    .help("网速汇总 en 系列物理网卡。PSVR 是独立的 SMC 读数。")
            }
            FoxRule()
            VStack(spacing: 10) {
                SectionLine(title: "磁盘活动", note: "可用空间  " + fmt(r.usage.diskAvailableGiB, "%.1f", suffix: " GiB"))
                row("读取", speedText(r.usage.diskReadBps), "写入", speedText(r.usage.diskWriteBps),
                    "交换空间", fmt(r.usage.swapUsedGiB, "%.1f", suffix: " GiB"))
            }
        }
    }

    private var hardwarePage: some View {
        let v = r.sensors
        let u = r.usage
        let mode = u.batteryPercent == nil ? "电源状态" : u.isCharging == true ? "充电中" : u.onACPower == true ? "外接供电" : u.onACPower == false ? "电池供电" : "供电未知"
        let pressure = [1:"内存压力正常",2:"内存压力偏高",4:"内存压力严重"][u.memoryPressureLevel ?? 0] ?? "内存压力未知"
        return VStack(spacing: 14) {
            VStack(spacing: 11) {
                SectionLine(title: "GPU 功耗", note: v.gpuPowerSource ?? "等待有效采样")
                row("GPU Energy", fmt(v.gpuReportWatts,"%.2f",suffix:" W"), "AppleCLPC", fmt(v.gpuCLPCWatts,"%.2f",suffix:" W"),
                    "整机 PSTR",fmt(v.systemWatts,"%.1f",suffix:" W"))
            }.help("当两路功耗差值同时超过 1 W 和较大读数的 25% 时，概览隐藏 GPU 主读数。整机功耗由 SMC 独立采集。")
            FoxRule()
            VStack(spacing: 11) {
                SectionLine(title: u.batteryPercent == nil ? "散热与功耗" : "散热与电池", note: u.batteryPercent == nil ? heatStatus(ProcessInfo.processInfo.thermalState) : mode + "  ·  " + fmt(u.batteryPercent,"%.0f",suffix:"%"))
                row("CPU 最高",fmt(v.cpuMaxCelsius,"%.1f",suffix:" °C"), "GPU 最高",fmt(v.gpuMaxCelsius,"%.1f",suffix:" °C"),"CPU 功耗",fmt(r.cpuW,"%.2f",suffix:" W"))
                if v.fan0RPM != nil || v.fan1RPM != nil || v.batteryCelsius != nil {
                    HStack(spacing: 9) {
                        if let rpm = v.fan0RPM { metric("风扇 1", fmt(rpm, "%.0f", suffix: " rpm")) }
                        if let rpm = v.fan1RPM { metric("风扇 2", fmt(rpm, "%.0f", suffix: " rpm")) }
                        if let temp = v.batteryCelsius { metric("电池温度", fmt(temp, "%.1f", suffix: " °C")) }
                    }
                }
            }.help("温度为本次采样中各 CPU、GPU 温区的最高值。风扇转速为只读数据。")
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

    private var settingsMenu: some View {
        Menu {
            Button("打开主窗口") { ctl.openCenter?() }
            Button("功能设置…") { ctl.openFeatures?() }
            Button("自定义布局…") { ctl.destination = .layout }
            Menu("进程管理") {
                ForEach(ResourceOrder.allCases, id: \.self) { order in
                    Button(order.menuLabel) { ctl.destination = .processes(order) }
                }
            }
            Picker("菜单栏显示",selection: $ctl.strip) {
                ForEach(Strip.allCases,id: \.self) { mode in Text(mode.title).tag(mode) }
            }.pickerStyle(.menu)
            ForEach(layout.modules, id: \.self) { item in
                Button(item.menuTitle) { ctl.navigate(item.page) }
            }
            Divider()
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
