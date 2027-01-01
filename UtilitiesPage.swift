import SwiftUI
import AppKit

struct UtilitiesPage: View {
    @ObservedObject var model: CodexRepairModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                CenterTitle("小功能", "心狐互联、剪贴板与应用连接修复") {
                    Button { model.start(.refresh) } label: {
                        Label("刷新 Codex 配置", systemImage: "arrow.clockwise")
                    }.disabled(model.action != nil)
                }
                Divider()
                InterconnectView(model: ClipboardSync.shared.interconnect)
                Divider()
                ClipboardSettings(sync: .shared)
                Divider()
                HStack(spacing: 14) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 22, weight: .medium)).foregroundStyle(FoxStyle.accent)
                        .frame(width: 44, height: 44)
                        .background(FoxStyle.accent.opacity(0.1), in: .rect(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Codex 重连修复").font(.system(size: 18, weight: .semibold))
                        Text("适用于 ChatGPT 桌面端的 Codex 反复显示“正在重新连接 5/5”。")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    controls
                }
                VStack(spacing: 0) {
                    line("network", "macOS 系统代理", model.proxy, nil)
                    Divider()
                    line("arrow.triangle.branch", "Codex 跟随系统代理",
                         model.config.map { $0.enabled ? "已开启" : "未开启" } ?? "—", model.config?.enabled)
                    Divider()
                    line("bolt.horizontal", "WebSocket 握手", handshake,
                         model.report.flatMap { $0.websocketDisabled ? nil : $0.websocketOK })
                    Divider()
                    line("lock.shield", "HTTPS 访问",
                         model.report.map { $0.httpsOK ? "连接成功" : "未通过" } ?? pending, model.report?.httpsOK)
                }
                .padding(.horizontal, 17)
                .background(Color.primary.opacity(0.028), in: .rect(cornerRadius: 13))
                .overlay { RoundedRectangle(cornerRadius: 13).stroke(FoxStyle.hairline) }
                VStack(alignment: .leading, spacing: 10) {
                    if let error = model.error {
                        message("exclamationmark.triangle", .orange, error)
                    } else if let report = model.report {
                        result(report)
                    } else if model.action == nil, let config = model.config {
                        if config.enabled {
                            message("checkmark.circle", .green, "已开启跟随系统代理，无需重复修复。可检测当前连接。")
                        } else {
                            message("wand.and.stars", FoxStyle.accent, "自动修复会先备份配置，再开启跟随系统代理并检测连接。")
                        }
                    }
                    if model.backup != nil, model.config?.enabled == true {
                        message("arrow.clockwise", FoxStyle.accent, "已备份并修改配置。请等任务结束后完全退出并重新打开 ChatGPT。")
                    }
                }
                Divider()
                VStack(alignment: .leading, spacing: 9) {
                    HStack {
                        Text("~/.codex/config.toml").font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled).foregroundStyle(.secondary)
                        Spacer()
                        if let backup = model.backup { reveal(backup, "显示备份") }
                        if model.config != nil { reveal(model.directory.appendingPathComponent("config.toml"), "显示配置文件") }
                    }
                    Text("只修改 [features] 下的 respect_system_proxy。保留 WebSocket 设置，不更改系统代理或 TUN。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }.padding(26)
        }
        .onAppear { model.start(.refresh) }
    }

    @ViewBuilder private var controls: some View {
        if let action = model.action {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                switch action {
                case .refresh: Text("正在读取…")
                case .repair: Text("正在修复…")
                case .test:
                    Text("正在检测…")
                    Button("取消") { model.cancel() }
                }
            }
        } else if let config = model.config {
            HStack(spacing: 9) {
                if config.enabled {
                    Button("自动修复") { model.start(.repair) }.disabled(true)
                        .help("已开启跟随系统代理，无需重复修复")
                    Button("检测连接") { model.start(.test) }.buttonStyle(.borderedProminent)
                } else {
                    Button("检测连接") { model.start(.test) }
                    Button("自动修复") { model.start(.repair) }.buttonStyle(.borderedProminent)
                }
            }.controlSize(.large)
        }
    }

    private var pending: String { model.action == .test ? "检测中…" : "待检测" }
    private var handshake: String {
        guard let result = model.report else { return pending }
        if result.websocketDisabled { return "当前提供方未启用" }
        guard result.websocketOK else { return "未通过" }
        return "HTTP 101" + (result.durationMS.map { "  ·  \($0) ms" } ?? "")
    }

    @ViewBuilder private func result(_ report: CodexDoctor) -> some View {
        if model.config?.enabled == false {
            message("info.circle", FoxStyle.gold, "尚未开启跟随系统代理。如遇反复重连，可点击“自动修复”。")
        } else if !report.proxyEnabled {
            message("exclamationmark.triangle", .orange, "Codex 未应用系统代理选项。请刷新配置并检查客户端版本。")
        } else if report.websocketDisabled {
            message("info.circle", FoxStyle.gold, "当前提供方未启用 WebSocket，无法验证握手。已保留原设置。")
        } else if !report.websocketOK || !report.httpsOK {
            message("exclamationmark.triangle", .orange, "连接未通过检测。请检查代理服务、分流规则和 ChatGPT 登录状态后重试。")
        } else {
            message("checkmark.circle.fill", .green, "Codex 连接正常，WebSocket 握手和 HTTPS 访问均已通过。")
        }
    }

    private func line(_ icon: String, _ title: String, _ value: String, _ ok: Bool?) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).frame(width: 19).foregroundStyle(.secondary)
            Text(title)
            Spacer()
            Text(value).monospacedDigit().foregroundStyle(.secondary)
            if let ok {
                Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(ok ? Color.green : Color.orange)
            }
        }.frame(minHeight: 46)
    }

    private func message(_ icon: String, _ color: Color, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: icon).foregroundStyle(color).frame(width: 19)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func reveal(_ file: URL, _ label: String) -> some View {
        Button(label) { NSWorkspace.shared.activateFileViewerSelecting([file]) }
    }
}
