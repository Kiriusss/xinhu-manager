import SwiftUI
import AppKit
import ServiceManagement

private let sea = Color(red: 0.02, green: 0.56, blue: 0.52)
private let iris = Color(red: 0.41, green: 0.37, blue: 0.88)

private func fmt(_ value: Double?, _ pattern: String, suffix: String = "") -> String {
    guard let value, value.isFinite else { return "—" }
    return String(format: pattern, value) + suffix
}

/// Measured samples only. Newest values sit at the trailing edge.
private struct Trace: View {
    let samples: [Double]
    let color: Color
    var body: some View {
        Canvas { context, size in
            let line = Path { path in
                for (n, value) in samples.enumerated() {
                    let x = size.width - 2 - Double(samples.count - n - 1) * (size.width - 4) / 35
                    let y = 2 + (size.height - 4) * (1 - min(100, max(0, value)) / 100)
                    let p = CGPoint(x: x, y: y)
                    if n == 0 { path.move(to: p) } else { path.addLine(to: p) }
                }
            }
            let bottom = size.height - 0.5
            var guide = Path()
            guide.move(to: CGPoint(x: 0, y: bottom))
            guide.addLine(to: CGPoint(x: size.width, y: bottom))
            context.stroke(guide, with: .color(color.opacity(0.2)), lineWidth: 1)
            guard let last = line.currentPoint, !samples.isEmpty else { return }
            var fill = line
            fill.addLine(to: CGPoint(x: last.x, y: bottom))
            fill.addLine(to: CGPoint(x: size.width - 2 - Double(samples.count - 1) * (size.width - 4) / 35, y: bottom))
            fill.closeSubpath()
            context.fill(fill, with: .linearGradient(Gradient(colors: [color.opacity(0.34), color.opacity(0.03)]),
                                                startPoint: .zero, endPoint: CGPoint(x: 0, y: bottom)))
            context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
            context.fill(Path(ellipseIn: CGRect(x: last.x - 2, y: last.y - 2, width: 4, height: 4)), with: .color(color))
        }
        .frame(height: 28).accessibilityHidden(true)
    }
}

private struct DeviceRow: View {
    let label: String
    let tint: Color
    let load: Double?
    let watts: Double?
    let degrees: Double?
    let series: [Double]
    var body: some View {
        HStack(spacing: 8) {
            Text(label).font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(tint).frame(width: 30, alignment: .leading)
            Text(fmt(load, "%.0f", suffix: "%"))
                .font(.system(size: 17, weight: .semibold, design: .rounded))
                .frame(width: 52, alignment: .trailing)
            Trace(samples: series, color: tint).padding(.horizontal, 2)
            Text(fmt(watts, "%.1f", suffix: " W")).frame(width: 64, alignment: .trailing)
            Text(fmt(degrees, "%.0f", suffix: " °C")).frame(width: 50, alignment: .trailing)
        }
        .monospacedDigit().font(.system(size: 13, weight: .medium, design: .rounded))
        .accessibilityElement(children: .combine)
        .help("全机利用率、区间平均功耗、传感器平均温度。折线显示最近 36 次采样。")
    }
}

@MainActor
struct Panel: View {
    @ObservedObject var ctl: Monitor
    @Environment(\.colorScheme) private var scheme
    @AppStorage("panel.page") private var page = 0
    @State private var confirm = false
    @State private var restart = false
    private var e: EngineSnapshot { ctl.engine }
    private var r: Readings { ctl.data }
    private var alertPressure: Bool { e.pressure == "warning" || e.pressure == "critical" || (r.usage.memoryPressureLevel ?? 1) >= 2 }
    private var info: String {
        if let error = ctl.error { return error }
        if !ctl.feedback.isEmpty { return ctl.feedback }
        if e.conflict { return "端口 8000 正由其他进程使用" }
        if e.running && ctl.dirty { return "重启后生效，应用内指定的思考强度优先" }
        if e.released { return "收到新请求时自动载入模型" }
        if e.active > 0 {
            let used = e.contextUsed.map { $0.formatted() } ?? "—"
            return "上下文 \(used) tokens  ·  已生成 \(e.outputTokens ?? 0)"
        }
        return "应用内指定的思考强度优先"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            header
            if !ctl.wakeError.isEmpty {
                Label(ctl.wakeError, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            choices(["概览","硬件","模型","模块"], active: page, height: 31) { page = $0 }
            GlassEffectContainer(spacing: 5) {
                switch page {
                case 1: hardwarePage
                case 2: modelPage
                case 3: FoxModulesView()
                default: overview
                }
            }.frame(width: 354)
            if page == 0 || page == 2 { actions }
        }
        .frame(width: 354)
        .padding(16)
        .background {
            ZStack {
                (scheme == .dark ? Color(red:0.055,green:0.08,blue:0.14) : Color(red:0.92,green:0.95,blue:0.99)).opacity(0.68)
                RadialGradient(colors: [sea.opacity(0.15), .clear],
                               center: .topLeading, startRadius: 0, endRadius: 300)
                RadialGradient(colors: [iris.opacity(0.08), .clear],
                               center: .trailing, startRadius: 0, endRadius: 330)
            }
            .allowsHitTesting(false)
        }
        .fixedSize()
        .alert(restart ? "重启推理服务？" : "停止推理服务？", isPresented: $confirm) {
            Button("取消", role: .cancel) { }
            Button(restart ? "确认重启" : "确认停止", role: .destructive) { ctl.change(start: restart) }
        } message: { Text("当前有请求正在生成，停止服务会中断回复。") }
    }
    private func choices(_ names: [String], active: Int, height: CGFloat, apply: @escaping (Int) -> Void) -> some View {
        HStack(spacing: 2) {
            ForEach(names.indices, id: \.self) { i in
                let selected = active == i
                Button { apply(i) } label: {
                    Text(names[i])
                        .font(.system(size: height > 28 ? 13 : 12, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .frame(maxWidth: .infinity, minHeight: height)
                        .contentShape(Capsule())
                        .background {
                            if selected {
                                Capsule().fill(LinearGradient(colors: [Color(red:0.01,green:0.49,blue:0.50),Color(red:0.09,green:0.39,blue:0.61)],startPoint:.leading,endPoint:.trailing))
                                    .overlay(Capsule().stroke(.white.opacity(0.17), lineWidth:0.7))
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }.padding(3).glassEffect(.regular, in: .capsule)
    }
    private var header: some View {
        HStack(spacing: 10) {
            Button(action: ctl.toggleKeepAwake) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 44, height: 44)
                    .overlay(alignment: .bottomTrailing) {
                        if ctl.keepingAwake {
                            Image(systemName: "sun.max.fill").font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white).frame(width: 18, height: 18)
                                .background(.orange.gradient, in: Circle())
                                .overlay(Circle().stroke(.background, lineWidth: 1.4))
                        }
                    }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("keepAwakeLogo")
            .accessibilityLabel("保持唤醒")
            .accessibilityValue(ctl.keepingAwake ? "已开启" : "已关闭")
            .help(ctl.keepingAwake ? "点击关闭保持唤醒" : "点击让 Mac 保持唤醒，显示器仍可熄屏")
            VStack(alignment: .leading, spacing: 3) {
                Text("心狐管理").font(.system(size: 18, weight: .bold, design: .rounded))
                Text(ctl.keepingAwake ? "M5 Max · 保持唤醒" : "M5 Max   ·   36 GB")
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.86)
                    .help("M5 Max · 36 GB")
            }
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                if ctl.working != nil || e.busy {
                    ProgressView().controlSize(.mini)
                } else {
                    Circle().fill(ctl.statusColor).frame(width: 7, height: 7)
                }
                Text(ctl.title == "已停止" ? "模型已停" : (ctl.title == "运行中" ? "模型在线" : ctl.title)).font(.system(size: 12, weight: .medium))
            }
            .lineLimit(1).minimumScaleFactor(0.77)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(ctl.statusColor.opacity(0.12), in: Capsule())
            .help("Qwen4 本地推理服务")
            settingsMenu

        }.padding(.horizontal, 2)
    }
    private func metric(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 15, weight: .semibold, design: .rounded))
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.82)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
    private var inference: some View {
        VStack(spacing: 11) {
            HStack(spacing: 8) {
                Image(systemName: "waveform.path.ecg").font(.system(size: 18, weight: .medium))
                    .foregroundStyle(sea)
                Text("平均解码").font(.system(size: 14, weight: .semibold))
                Spacer()
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(fmt(e.tps, "%.1f")).font(.system(size: 29, weight: .bold, design: .rounded))
                        .monospacedDigit().contentTransition(.numericText())
                    Text("tok/s").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                }.accessibilityElement(children: .combine)
            }
            Divider()
            HStack(spacing: 12) {
                metric("首词延迟", (e.ttftMS ?? 0) > 1000 ? fmt(e.ttftMS.map { $0 / 1000 }, "%.2f", suffix: " s") : fmt(e.ttftMS, "%.0f", suffix: " ms"))
                    .help("自启动以来首个 token 延迟的中位数")
                metric("草稿接受率", fmt(e.acceptancePercent, "%.1f", suffix: "%"))
                    .help("DFlash2 被主模型接受的草稿 token 占比")
                metric("引擎内存", fmt(e.engineGiB, "%.1f", suffix: " GiB"))
                    .help("Splash 报告的当前引擎内存")
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 13)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
    }
    private var hardware: some View {
        VStack(spacing: 9) {
            HStack(spacing: 6) {
                Text("Apple M5 Max").font(.system(size: 14, weight: .semibold, design: .rounded))
                Spacer()
                Image(systemName: "bolt.fill").font(.system(size: 11)).foregroundStyle(.secondary)
                Text("整机 " + fmt(r.systemW, "%.1f", suffix: " W")).font(.system(size: 12, weight: .medium))
                    .monospacedDigit().foregroundStyle(.secondary).help("AppleSMC 报告的系统总功耗")
            }
            DeviceRow(label: "CPU", tint: sea, load: r.usage.cpuPercent, watts: r.cpuW, degrees: r.cpuC, series: r.cpuLine)
            DeviceRow(label: "GPU", tint: iris, load: r.usage.gpuPercent, watts: r.gpuW, degrees: r.gpuC, series: r.gpuLine)
            Divider()
            HStack(spacing: 9) {
                Text("统一内存").fontWeight(.medium)
                if alertPressure {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        .help("Splash 报告内存压力偏高，可缩短上下文或关闭占用内存较高的应用")
                }
                GeometryReader { g in
                    let used = r.usage.usedGiB ?? 0
                    let total = max(1, r.usage.totalGiB ?? 1)
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.secondary.opacity(0.15))
                        Capsule().fill(alertPressure ? Color.orange : sea)
                            .frame(width: g.size.width * min(1, max(used, 0) / total))
                    }
                }.frame(height: 6)
                Text(fmt(r.usage.usedGiB, "%.1f") + " / " + fmt(r.usage.totalGiB, "%.0f", suffix: " GiB"))
                    .monospacedDigit().foregroundStyle(.secondary)
            }.font(.system(size: 12))
            .help("按 Stats 口径计算，排除外部文件缓存和可回收内存。橙色表示模型或系统内存压力偏高。")
        }
        .padding(.horizontal, 16).padding(.vertical, 15)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
    }
    private func row(_ l: String, _ a: String, _ m: String, _ b: String, _ r: String, _ c: String) -> some View {
        HStack(spacing: 8) { metric(l, a); metric(m, b); metric(r, c) }
    }
    private func surface<Content: View>(_ title: String, _ icon: String, _ hint: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundStyle(sea)
                Text(title).font(.system(size: 14, weight: .semibold))
                Spacer(minLength: 2)
                Text(hint).foregroundStyle(.secondary).font(.system(size: 11, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
            }
            content()
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
    }
    private var overview: some View {
        VStack(spacing: 10) {
            hardware
            surface("网络与功耗", "arrow.up.arrow.down", "物理网卡  ·  SMC") {
                row("↑ 上传", speedText(r.usage.networkTxBps), "↓ 下载", speedText(r.usage.networkRxBps),
                    "PSVR", fmt(r.sensors.psvrWatts,"%.1f",suffix:" W"))
            }.help("统计 en 系列网卡。PSVR 为独立的 SMC 读数。")
            surface("Qwen4 35B-A3B", "waveform.path.ecg", "oQ4e  ·  DFlash2") {
                row("平均解码", fmt(e.tps,"%.1f",suffix:" tok/s"),"草稿接受率", fmt(e.acceptancePercent,"%.1f",suffix:"%"),
                    "引擎内存", fmt(e.engineGiB,"%.1f",suffix:" GiB"))
                Divider()
                HStack(spacing: 5) {
                    if ctl.error != nil { Image(systemName:"exclamationmark.circle").foregroundStyle(.red) }
                    Text(ctl.error ?? (!ctl.feedback.isEmpty ? ctl.feedback : (e.active > 0 || e.released ? info : "\(e.context ?? ctl.selection.context)  ·  \(e.running ? "仅本机 · 端口 8000" : "本地模型服务已停止")")))
                        .font(.system(size: 11.5)).lineLimit(1).foregroundStyle(.secondary).help(info)
                    Spacer(minLength: 0)
                    Button { page = 2 } label: {
                        HStack(spacing: 3) { Text("模型控制"); Image(systemName:"chevron.right") }
                            .font(.system(size: 12, weight: .medium))
                    }.buttonStyle(.plain).foregroundStyle(sea)
                }
            }
        }
    }
    private var hardwarePage: some View {
        let v = r.sensors
        let u = r.usage
        let mode = u.isCharging == true ? "充电中" : u.onACPower == true ? "外接供电" : u.onACPower == false ? "电池供电" : "供电未知"
        let pressure = [1:"内存压力正常",2:"内存压力偏高",4:"内存压力严重"][u.memoryPressureLevel ?? 0] ?? "内存压力未知"
        return VStack(spacing: 10) {
            surface("GPU 功耗", "bolt.circle", v.gpuPowerSource ?? "等待有效采样") {
                row("GPU Energy", fmt(v.gpuReportWatts,"%.2f",suffix:" W"), "AppleCLPC", fmt(v.gpuCLPCWatts,"%.2f",suffix:" W"),
                    "整机 PSTR",fmt(v.systemWatts,"%.1f",suffix:" W"))
            }.help("两路区间功耗差值同时超过 1 W 和较大读数的 25% 时，概览隐藏 GPU 主读数。整机功耗由 SMC 独立采集。")
            surface("散热与电池", "fanblades", mode + "  ·  " + fmt(u.batteryPercent,"%.0f",suffix:"%")) {
                row("CPU 最高",fmt(v.cpuMaxCelsius,"%.1f",suffix:" °C"), "GPU 最高",fmt(v.gpuMaxCelsius,"%.1f",suffix:" °C"),"电池温度",fmt(v.batteryCelsius,"%.1f",suffix:" °C"))
                row("风扇 1",fmt(v.fan0RPM,"%.0f",suffix:" rpm"), "风扇 2",fmt(v.fan1RPM,"%.0f",suffix:" rpm"),"CPU 功耗",fmt(r.cpuW,"%.2f",suffix:" W"))
            }.help("温度为本次采样中各 CPU、GPU 温区的最高值。风扇转速为只读数据。")
            surface("内存与磁盘", "internaldrive", pressure) {
                row("有线内存",fmt(u.wiredGiB,"%.1f",suffix:" GiB"), "压缩内存",fmt(u.compressedGiB,"%.1f",suffix:" GiB"), "已用交换空间",fmt(u.swapUsedGiB,"%.1f",suffix:" GiB"))
                row("磁盘读取", speedText(u.diskReadBps), "磁盘写入",speedText(u.diskWriteBps), "可用空间",fmt(u.diskAvailableGiB,"%.1f",suffix:" GiB"))
            }
        }
    }
    private var modelPage: some View {
        VStack(spacing: 10) {
            inference
            surface("Qwen4 35B-A3B", "cpu", "Uncensored · oQ4e · DFlash2") {
                row("预填速度",fmt(e.prefillTPS,"%.0f",suffix:" tok/s"),"缓存命中率",fmt(e.cacheHit,"%.1f",suffix:"%"),"首词 P95",fmt(e.ttftP95,"%.0f",suffix:" ms"))
                row("输入 token",e.totalPromptTokens?.formatted() ?? "—", "输出 token",e.totalOutputTokens?.formatted() ?? "—","词间延迟 P50",fmt(e.itlMS,"%.1f",suffix:" ms"))
                HStack {
                    Text("INT8 KV  ·  单并发")
                    Spacer()
                    Text("活跃 \(e.active)  ·  排队 \(e.waiting)")
                }.font(.system(size:11,weight:.medium)).foregroundStyle(.secondary)
            }.help("速度为服务启动后的平均值。输入和输出为累计值，首词延迟与词间延迟为分位数。")
            preferences.padding(.top,4)
        }
    }
    private var preferences: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
                Text("上下文").frame(width: 62, alignment: .leading)
                choices(Options.contexts, active: Options.contexts.firstIndex(of:ctl.selection.context) ?? 0, height: 23) { ctl.selection.context = Options.contexts[$0] }
                    .help("启动后同步本机 DSH 和 Claude Code。输入、思考、回答共用窗口。长对话会增加内存占用。")
            }
            HStack(spacing: 12) {
                Text("默认思考").frame(width: 62, alignment: .leading)
                choices(Options.names, active: Options.levels.firstIndex(of:ctl.selection.effort) ?? 0, height: 23) { ctl.selection.effort = Options.levels[$0] }
            }
            HStack(spacing: 4) {
                Text(info).font(.system(size: 11.5)).foregroundStyle(ctl.error != nil || e.conflict ? Color.red : .secondary)
                    .lineLimit(1).truncationMode(.middle).help(info)
                Spacer(minLength: 0)
                if ctl.error != nil {
                    Button("关闭") { ctl.error = nil }.buttonStyle(.plain).font(.caption)
                } else if ctl.dirty {
                    Button("还原") { ctl.reset() }.buttonStyle(.plain).font(.caption).foregroundStyle(sea)
                }
            }.frame(height: 16)
        }.font(.system(size: 13, weight: .medium))
        .disabled(ctl.working != nil || e.busy).padding(.horizontal, 6)
    }
    private func perform(start: Bool) {
        if e.active > 0 { restart = start; confirm = true } else { ctl.change(start: start) }
    }
    private var actions: some View {
        HStack(spacing: 8) {
            if !e.running || ctl.dirty {
                Button { perform(start: true) } label: {
                    Label(e.running ? "应用并重启" : "启动服务", systemImage: e.running ? "arrow.clockwise" : "play.fill")
                        .frame(maxWidth: .infinity)
                }.buttonStyle(.glassProminent).tint(sea).disabled(ctl.busy)
            }
            if e.running {
                Button { perform(start: false) } label: {
                    if ctl.dirty { Image(systemName: "stop.fill").foregroundStyle(.red) }
                    else { Label("停止服务", systemImage: "stop.fill").frame(maxWidth: .infinity) }
                }.buttonStyle(.glass).disabled(ctl.busy).help("停止服务").accessibilityLabel("停止服务")
            }
            Button { ctl.connection() } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(.glass).help("复制连接配置").accessibilityLabel("复制连接配置")
            Button { ctl.logs() } label: { Image(systemName: "doc.text.magnifyingglass") }
                .buttonStyle(.glass).help("查看服务日志").accessibilityLabel("查看服务日志")
        }.controlSize(.large).font(.system(size: 13, weight: .medium))
    }
    private var settingsMenu: some View {
            Menu {
                Picker("菜单栏显示",selection: $ctl.strip) {
                    ForEach(Strip.allCases,id: \.self) { mode in Text(mode.title).tag(mode) }
                }.pickerStyle(.menu)
                Divider()
                Text("本地接口 · Splash 1.8.1")
                Button("释放模型内存") { ctl.releaseMemory() }
                    .disabled(!e.running || e.released || ctl.busy || e.active > 0)
                Button("复制地址   \(serviceBase)") { ctl.copy(serviceBase, "API 地址已复制") }
                Button("复制模型   \(serviceModel)") { ctl.copy(serviceModel,"模型 ID 已复制") }
                Button("打开模型文件夹") { ctl.models() }
                Divider()
                if ctl.login == .requiresApproval {
                    Button("在系统设置中允许登录时启动") { ctl.toggleLogin() }
                } else {
                    Toggle("登录时启动管理器", isOn: Binding(get: { ctl.login == .enabled }, set: { _ in ctl.toggleLogin() }))
                }
                Divider()
                Button("退出管理器") { NSApp.terminate(nil) }.keyboardShortcut("q")
            } label: { Image(systemName: "gearshape") }
            .menuIndicator(.hidden).menuStyle(.button).buttonStyle(.glass)
            .help("更多选项").accessibilityLabel("更多选项")
    }
}
