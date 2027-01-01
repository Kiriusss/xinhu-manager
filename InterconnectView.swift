import SwiftUI

struct InterconnectView: View {
    @ObservedObject var model: Interconnect
    @ObservedObject private var sender: DeskSender

    init(model: Interconnect) {
        self.model = model
        self.sender = model.sending
    }

    private var crossing: Bool { model.active || sender.controlling }
    private var badge: String {
        if model.authPaused { return "键鼠已暂停" }
        if model.active { return "指针在 Mac" }
        if sender.controlling { return "指针在 Windows" }
        return model.allowed ? "双向就绪" : "局域网已连接"
    }
    @State private var page = 0
    @State private var confirmLock = false
    @State private var confirmInput = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Image(systemName: "display.2")
                    .font(.system(size: 21, weight: .medium))
                    .foregroundStyle(FoxStyle.accent)
                    .frame(width: 44, height: 44)
                    .background(FoxStyle.accent.opacity(0.1), in: .rect(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 10) {
                        Text("心狐互联").font(.system(size: 18, weight: .semibold))
                        if model.connected {
                            Label(badge,
                                  systemImage: crossing ? "cursorarrow.rays" : "lock.fill")
                                .foregroundStyle(crossing ? FoxStyle.accent : .green).font(.callout)
                        }
                    }
                    Text(model.connected
                         ? "再按切屏键返回。Esc 交给当前应用。可在 Windows 端开启「边缘切换」。"
                         : "两端升级并在同一局域网连接后，可共享键鼠、系统声音和设备状态。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            if model.connected {
                Picker("功能", selection: $page) {
                    Text("键鼠跨屏").tag(0)
                    Text("监控与音频").tag(1)
                    Text("截图与操作").tag(2)
                }
                .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 410)
                VStack(alignment: .leading, spacing: 11) {
                    switch page {
                    case 1: media
                    case 2: actions
                    default: input
                    }
                }
                .padding(.vertical, 13).padding(.horizontal, 17)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.028), in: .rect(cornerRadius: 13))
                .overlay { RoundedRectangle(cornerRadius: 13).stroke(FoxStyle.hairline) }
                .onAppear { model.refresh() }
                if !model.taskEvent.isEmpty {
                    Label(model.taskEvent, systemImage: "bell.badge").foregroundStyle(FoxStyle.gold).font(.callout)
                }
                if !model.status.isEmpty {
                    Label(model.status, systemImage: "info.circle").font(.callout)
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onChange(of: model.connected) { _, connected in
            if !connected { confirmInput = false; confirmLock = false }
        }
        .alert("与这台 Windows 开启双向跨屏？", isPresented: $confirmInput) {
            Button("取消", role: .cancel) {}
            Button("开启双向跨屏") { model.enableInput(true) }
        } message: {
            Text(model.remembersPair
                 ? "两边的键鼠都可跨屏操作另一台设备。只对这对设备记住选择，重连后自动恢复。可随时在菜单栏关闭。"
                 : "两边的键鼠都可跨屏操作另一台设备。当前连接未提供配对标识，只在本次连接有效。")
        }
        .alert("请求锁定 Windows？", isPresented: $confirmLock) {
            Button("取消", role: .cancel) {}
            Button("发送锁屏请求", role: .destructive) { model.perform(.lock, confirmed: true) }
        } message: {
            Text("在 Windows 端确认后将锁屏，并暂停设备互联。")
        }
    }

    @ViewBuilder private var input: some View {
        HStack(spacing: 10) {
            Label("双向跨屏", systemImage: "arrow.left.arrow.right")
                .font(.system(size: 14, weight: .semibold))
            Spacer()
            Label("Mac", systemImage: model.duplexEnabled && model.trusted ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(model.duplexEnabled && model.trusted ? Color.green : .secondary)
            Label("Windows", systemImage: model.caps.ready ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(model.caps.ready ? Color.green : .secondary)
            Toggle("双向跨屏", isOn: Binding(get: { model.duplexEnabled }, set: { enable in
                if enable && !model.confirmed { confirmInput = true }
                else { model.enableInput(enable) }
            })).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
        if !model.trusted {
            HStack {
                Text("macOS 尚未允许发送键鼠事件。如果已授权，请退出并重新打开心狐管理。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("重新检查") { model.refresh() }
                Button("开启辅助功能…") { model.requestPermission() }
            }
        }
        if !model.caps.ready {
            Text(model.caps.duplex != true && model.caps.edge != nil
                ? "请将 Windows 端升级到支持双向跨屏的版本。"
                : "请在 Windows 托盘开启「双向跨屏」，并设置 Mac 的方位。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else if !model.duplexEnabled {
            Text(model.remembersPair ? "开启后只记住这对设备，暂停、锁屏或断线后重连可自动恢复。" : "本次连接未提供配对标识，设置不会保留。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else if model.screens.isEmpty {
            Text("未检测到可用的 Mac 显示器。").font(.callout).foregroundStyle(.secondary)
        }
        Divider()
        HStack(spacing: 22) {
            DeskArrangement(edge: model.caps.edge, ready: model.allowed,
                            onMac: model.active, onWindows: sender.controlling)
            VStack(alignment: .leading, spacing: 9) {
                Picker("本机屏幕", selection: Binding(get: { model.screenID }, set: model.selectScreen)) {
                    ForEach(model.screens) { s in
                        Text("\(s.name) · \(String(Int(s.bounds.width))) × \(String(Int(s.bounds.height)))").tag(s.id)
                    }
                }.disabled(crossing)
                HStack {
                    Picker("Mac 边缘停留", selection: Binding(get: { model.dwellMS }, set: model.setDwell)) {
                        ForEach([50, 90, 180, 300], id: \.self) { ms in Text("\(ms) 毫秒").tag(ms) }
                        Text("关闭自动移入").tag(0)
                    }.disabled(model.caps.edgeSwitch == false)
                    if model.dwellMS == 0 {
                        Button("移到 Windows") { sender.begin() }.disabled(!model.allowed || crossing)
                    }
                }
                Toggle("手动切屏后，Mac 验证时继续接收键鼠", isOn: Binding(
                    get: { model.manualSecureInput }, set: model.setManualSecureInput))
                    .disabled(!model.manualSecureInput && !model.canChooseManualInput)
                    .help("仅对此配对生效，包含安全输入框。系统可拒绝操作，触控 ID 仍需本人验证。")
                Text("Windows → Mac　Alt → ⌘　Win → ⌥　Ctrl → ⌃")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 7) {
                    Text("指针速度")
                    Slider(value: $model.speed, in: 0.5...2, step: 0.1) { Text("指针速度") }.labelsHidden()
                    Text(String(format: "%.1f×", model.speed))
                        .monospacedDigit().foregroundStyle(.secondary).frame(width: 38)
                }
            }.controlSize(.small)
        }
        if !model.inputStatus.isEmpty || (!sender.status.isEmpty && !crossing) {
            Text(model.inputStatus.isEmpty ? sender.status : model.inputStatus)
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        Text(sender.shortcutReady
            ? "⌃ + 反引号切换和返回。到 Windows 后，⌘ 对应 Ctrl，⌥ 对应 Alt。"
            : "从 Mac 到 Windows 时，⌘ 对应 Ctrl，⌥ 对应 Alt。")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var media: some View {
        HStack {
            Label("Windows 设备状态", systemImage: "gauge.with.dots.needle.50percent")
            Spacer()
            if !model.caps.monitor { Text("等待对方授权").font(.callout).foregroundStyle(.secondary) }
            Toggle("查看设备状态", isOn: Binding(get: { model.monitoring }, set: {
                model.setMedia(monitor: $0, audio: model.listening)
            })).labelsHidden().toggleStyle(.switch).controlSize(.small).disabled(!model.caps.monitor)
        }
        if model.monitoring {
            if let s = model.stats {
                HStack(alignment: .top, spacing: 13) {
                    metric("处理器", s.cpu.map { String(format: "%.0f%%", $0) })
                    metric("内存", memory(s.memoryUsedMiB, s.memoryTotalMiB))
                    metric("GPU", s.gpu.map { String(format: "%.0f%%", $0) })
                    metric("显存", memory(s.vramUsedMiB, s.vramTotalMiB))
                }
                let line = [s.gpuName, s.powerW.map { String(format: "%.0f W", $0) },
                            s.temperatureC.map { String(format: "%.0f °C", $0) }].compactMap { $0 }
                if !line.isEmpty {
                    Text(line.joined(separator: "   ·   ")).font(.callout).foregroundStyle(.secondary)
                }
            } else {
                Label("等待 Windows 更新读数…", systemImage: "clock").font(.callout).foregroundStyle(.secondary)
            }
        }
        Divider()
        HStack {
            Label("在 Mac 播放 Windows 系统声音", systemImage: "speaker.wave.2")
            Spacer()
            if !model.caps.audio { Text("等待对方授权").font(.callout).foregroundStyle(.secondary) }
            Toggle("播放系统声音", isOn: Binding(get: { model.listening }, set: {
                model.setMedia(monitor: model.monitoring, audio: $0)
            })).labelsHidden().toggleStyle(.switch).controlSize(.small).disabled(!model.caps.audio)
        }
        if model.listening {
            HStack {
                Slider(value: $model.volume, in: 0...1) { Text("播放音量") }.controlSize(.small)
                Text("\(Int((model.volume * 100).rounded()))%").monospacedDigit().frame(width: 42)
            }
        }
        Text("Windows 系统声音以 48 kHz 立体声传输，播放音量只影响本应用。")
            .font(.callout).foregroundStyle(.secondary)
    }

    @ViewBuilder private var actions: some View {
        HStack {
            Label("Windows 主屏幕", systemImage: "camera.viewfinder")
            Spacer()
            Button(model.capturing ? "等待截图…" : "截图到 Mac 剪贴板") { model.captureScreen() }
                .disabled(!model.caps.shot || model.capturing)
        }
        Divider()
        HStack {
            Label("Windows 快捷操作", systemImage: "square.grid.2x2")
            Spacer()
            Button { confirmLock = true } label: {
                Label("锁定 Windows…", systemImage: "lock")
            }.disabled(!model.caps.action)
        }
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 113), spacing: 8)], alignment: .leading, spacing: 8) {
            ForEach(DeskAction.allCases.filter { $0 != .lock }) { action in
                Button { model.perform(action) } label: {
                    Text(action.title).frame(maxWidth: .infinity)
                }
            }
        }.disabled(!model.caps.action)
        Text("由 Windows 端分别授权截图和快捷操作。发送操作请求后需在 Windows 上确认。")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func memory(_ used: Double?, _ total: Double?) -> String? {
        guard let used, let total else { return nil }
        return String(format: "%.1f / %.0f GiB", used / 1024, total / 1024)
    }
    private func metric(_ title: String, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.callout).foregroundStyle(.secondary)
            Text(value ?? "—").font(.system(size: 15, weight: .medium))
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct DeskArrangement: View {
    let edge: DeskEdge?
    let ready: Bool
    let onMac: Bool
    let onWindows: Bool

    var body: some View {
        VStack(spacing: 6) {
            if let edge {
                ZStack {
                    screen("Windows", remote: false)
                        .offset(x: edge.horizontal ? (edge == .left ? 47 : -47) : 0,
                                y: edge.horizontal ? 0 : (edge == .top ? 23 : -23))
                    Image(systemName: edge.horizontal ? "arrow.left.and.right" : "arrow.up.and.down").font(.caption.weight(.medium)).foregroundStyle(FoxStyle.accent)
                    screen("Mac", remote: true)
                        .offset(x: edge.horizontal ? (edge == .left ? -47 : 47) : 0,
                                y: edge.horizontal ? 0 : (edge == .top ? -23 : 23))
                }.frame(width: 180, height: edge.horizontal ? 62 : 84)
                Text("Mac 在 Windows \(edge.title)").font(.caption).foregroundStyle(.secondary)
            } else {
                Image(systemName: "display.2").font(.title2).foregroundStyle(.secondary)
                Text("等待 Windows 设置方向").font(.caption).foregroundStyle(.secondary)
            }
        }.frame(width: 180).accessibilityElement(children: .combine)
    }

    private func screen(_ title: String, remote: Bool) -> some View {
        let selected = ready && (onMac == onWindows || (remote ? onMac : onWindows))
        return Text(title)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(selected ? FoxStyle.accent : .secondary)
            .frame(width: 74, height: edge?.horizontal == true ? 43 : 30)
            .background(selected ? FoxStyle.accent.opacity(0.10) : Color.primary.opacity(0.045), in: .rect(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).stroke(selected ? FoxStyle.accent : FoxStyle.hairline) }
    }
}
