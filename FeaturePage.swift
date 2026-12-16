import SwiftUI

struct FeaturePage: View {
    let monitor: Monitor
    @ObservedObject var features: Features
    @ObservedObject var tray: TrayVisibility
    @ObservedObject var verge: VergeControl
    @ObservedObject var codex: CodexRepairModel
    let showCodex: () -> Void
    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    var body: some View {
        let canRefresh = ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27
            && (features.shouldHide(.verge) || features.shouldHide(.usage))
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                CenterTitle("功能设置", "系统工具可以独立使用。需要连接其他应用时，在这里逐项开启。") {
                    Text("公开预览  \(version)").font(.callout.weight(.medium)).foregroundStyle(FoxStyle.accent)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(FoxStyle.accent.opacity(0.08), in: .capsule)
                }
                VStack(spacing: 0) {
                    ForEach(Integration.allCases) { item in
                        if item != .verge { Divider().padding(.leading, 69) }
                        feature(item)
                    }
                }
                .background(Color.primary.opacity(0.025), in: .rect(cornerRadius: 16))
                .overlay { RoundedRectangle(cornerRadius: 16).stroke(FoxStyle.hairline) }
                Label("菜单栏图标", systemImage: "menubar.rectangle").font(.headline)
                Text("接管 Clash Verge 或 CC Switch 后，默认隐藏原图标。关闭接管或正常退出会恢复本应用隐藏的图标，原应用窗口与服务保持运行。")
                    .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
                if !tray.message.isEmpty {
                    Label(tray.message, systemImage: "info.circle").foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("系统菜单栏设置…") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    if tray.needsAccess {
                        Button("完全磁盘访问权限…") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                    if canRefresh || !tray.message.isEmpty {
                        Button(tray.message.isEmpty ? "刷新菜单栏" : "重试") {
                            monitor.syncIcons(manual: true)
                        }
                        .help(canRefresh ? "重新应用图标设置，菜单栏可能短暂闪动。" : "重新应用图标设置。")
                    }
                    Spacer()
                    if tray.message.isEmpty { Text("在快捷面板的齿轮菜单中调整显示顺序。").font(.caption).foregroundStyle(.secondary) }
                }
            }.padding(26)
        }
    }

    private func feature(_ item: Integration) -> some View {
        let enabled = features.enabled.contains(item)
        return HStack(alignment: .top, spacing: 15) {
            Image(systemName: item.symbol).font(.system(size: 19, weight: .medium))
                .foregroundStyle(enabled ? FoxStyle.accent : .secondary)
                .frame(width: 39, height: 39)
                .background((enabled ? FoxStyle.accent : Color.secondary).opacity(0.09), in: .rect(cornerRadius: 11))
            VStack(alignment: .leading, spacing: 7) {
                Text(item.name).font(.system(size: 15, weight: .semibold))
                Text(item.summary).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if enabled {
                    if item == .codex {
                        Button("打开连接修复", action: showCodex)
                    } else {
                        Toggle("自动隐藏原应用的菜单栏图标", isOn: Binding(
                            get: { features.shouldHide(item) },
                            set: { features.setHidden(item, $0); monitor.syncIcons() }
                        )).toggleStyle(.checkbox).font(.callout)
                    }
                }
            }
            Spacer(minLength: 6)
            Toggle(item.name, isOn: Binding(get: { features.enabled.contains(item) }, set: { value in
                features.toggle(item, on: value)
                if item == .codex {
                    if !value { codex.deactivate() }
                } else {
                    if item == .verge && !value { verge.deactivate() }
                    monitor.syncIcons()
                }
            })).labelsHidden().toggleStyle(.switch).tint(.green)
                .disabled((item == .verge && verge.pending != nil) || (item == .codex && codex.action == .repair))
        }.padding(17)
    }
}
