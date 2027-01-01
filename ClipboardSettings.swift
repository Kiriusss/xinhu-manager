import SwiftUI
import AppKit

struct ClipboardSettings: View {
    @ObservedObject var sync: ClipboardSync
    @State private var askToForget = false
    @State private var targeting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Image(systemName: "clipboard")
                    .font(.system(size: 22, weight: .medium)).foregroundStyle(FoxStyle.accent)
                    .frame(width: 44, height: 44)
                    .background(FoxStyle.accent.opacity(0.1), in: .rect(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 9) {
                        Text("剪贴板同步").font(.system(size: 18, weight: .semibold))
                        if sync.status == .connected {
                            Label("已连接", systemImage: "lock.fill").foregroundStyle(.green).font(.callout)
                        }
                    }
                    Text(detail).font(.callout).foregroundStyle(sync.status == .error ? Color.orange : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                controls
            }
            VStack(alignment: .leading, spacing: 0) {
                if !sync.code.isEmpty {
                    HStack(spacing: 16) {
                        Text(sync.code).font(.system(size: 26, weight: .semibold, design: .monospaced))
                            .tracking(3).foregroundStyle(FoxStyle.accent).fixedSize()
                        VStack(alignment: .leading, spacing: 4) {
                            Text("与 Windows 上的六位数字核对").fontWeight(.medium)
                            Text("一致时才在两台电脑上确认。如有不同，请取消。")
                                .foregroundStyle(.secondary).font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        if sync.status == .confirm {
                            let code = sync.code
                            Button("数字一致，确认") { sync.confirm(code) }.buttonStyle(.borderedProminent)
                        }
                    }.padding(.vertical, 14)
                    Divider()
                } else if [.pairing, .waiting].contains(sync.status), !sync.address.isEmpty {
                    let hosts = sync.address.components(separatedBy: ",")
                    ForEach(hosts, id: \.self) { host in
                        HStack {
                            Image(systemName: Self.isTailnet(host) ? "network" : "wifi")
                                .foregroundStyle(.secondary).frame(width: 19)
                            Text(Self.isTailnet(host) ? "本机 Tailscale" : "本机局域网")
                            Spacer()
                            Text(host).monospacedDigit().textSelection(.enabled)
                        }.frame(minHeight: 37)
                        Divider()
                    }
                }
                HStack(spacing: 10) {
                    Image(systemName: "arrow.left.arrow.right").foregroundStyle(.secondary).frame(width: 19)
                    Text("双向同步")
                    Spacer()
                    HStack(spacing: 20) {
                        Toggle("纯文字", isOn: $sync.textEnabled).disabled(!sync.imagesEnabled && !sync.filesEnabled)
                        Toggle("图片", isOn: $sync.imagesEnabled).disabled(!sync.textEnabled && !sync.filesEnabled)
                        Toggle("文件", isOn: $sync.filesEnabled).disabled(!sync.textEnabled && !sync.imagesEnabled)
                    }
                }.toggleStyle(.switch).controlSize(.small).frame(minHeight: 46)
                if sync.status == .connected {
                    Divider()
                    historyRow
                    if sync.filesEnabled {
                        Divider()
                        fileDrop
                    }
                }
                if !sync.imageStatus.isEmpty {
                    Divider()
                    Label(sync.imageStatus, systemImage: sync.imageWarning ? "exclamationmark.triangle" : "photo")
                        .font(.callout).foregroundStyle(sync.imageWarning ? Color.orange : .secondary)
                        .fixedSize(horizontal: false, vertical: true).padding(.vertical, 9)
                }
                if !sync.fileStatus.isEmpty {
                    Divider()
                    Label(sync.fileStatus, systemImage: sync.fileWarning ? "exclamationmark.triangle" : "doc.on.doc")
                        .font(.callout).foregroundStyle(sync.fileWarning ? Color.orange : .secondary)
                        .fixedSize(horizontal: false, vertical: true).padding(.vertical, 9)
                }
                if sync.paired {
                    Divider()
                    HStack(spacing: 10) {
                        Image(systemName: "desktopcomputer").foregroundStyle(.secondary).frame(width: 19)
                        Text("Windows")
                        if let date = sync.receivedAt {
                            Text("最近接收 \(date.formatted(date: .omitted, time: .standard))")
                                .foregroundStyle(.secondary).monospacedDigit().font(.callout)
                        }
                        Spacer()
                        Button("解除配对…") { askToForget = true }.disabled(sync.status == .forgetting)
                    }.frame(minHeight: 42)
                }
            }
            .padding(.horizontal, 17)
            .background(Color.primary.opacity(0.028), in: .rect(cornerRadius: 13))
            .overlay { RoundedRectangle(cornerRadius: 13).stroke(FoxStyle.hairline) }
            if sync.status == .connected && NSPasteboard.general.accessBehavior == .alwaysDeny {
                Label("系统已禁止读取剪贴板，请在系统设置中允许心狐管理粘贴。", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
            }
            VStack(alignment: .leading, spacing: 5) {
                if sync.imagesEnabled && sync.status == .connected {
                    Text(sync.imageReceipts
                         ? "静态图片转为 PNG 后最多 48 MiB，最多 16,777,216 像素。等对方写入剪贴板后再粘贴。"
                         : "当前连接的图片上限为 8 MiB。升级 Windows 端至 5.2.3 后支持大图和写入确认。")
                }
                if sync.filesEnabled {
                    Text("普通文件可直接复制粘贴。拖入文件夹会将其中的文件（含隐藏文件）打包为 ZIP。每批最多 128 项，合计 1 GiB。")
                }
                Text("仅同步连接后新复制的内容。未标记的密码和验证码也可能同步，复制前可右键菜单栏读数暂停。")
            }.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .alert("解除与 Windows 的配对？", isPresented: $askToForget) {
            Button("取消", role: .cancel) {}
            Button("解除配对", role: .destructive) { sync.forget() }
        } message: {
            Text("此 Mac 会删除配对凭据。下次连接前，请在 Windows 端也解除配对并重新核对数字。")
        }
    }

    private var historyRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary).frame(width: 19)
            VStack(alignment: .leading, spacing: 3) {
                Text("最近复制")
                Text(sync.textEnabled && sync.imagesEnabled
                     ? "仅本次连接，保留最近 10 条文字或图片，关闭即清空。"
                     : "同时开启纯文字和图片后可用。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if sync.historyEnabled {
                Menu("选取记录 · \(sync.history.count)") {
                    ForEach(sync.history) { entry in
                        Button(entry.label) { sync.historyCommand("recall", id: entry.id) }
                    }
                    Divider()
                    Button("清空记录") { sync.historyCommand("clear") }
                }.fixedSize().disabled(sync.history.isEmpty)
            }
            Toggle("最近复制", isOn: Binding(get: { sync.historyEnabled },
                set: { sync.historyCommand($0 ? "on" : "off") }))
                .labelsHidden().toggleStyle(.switch).controlSize(.small)
                .disabled(!sync.textEnabled || !sync.imagesEnabled)
        }.padding(.vertical, 10)
    }

    private var fileDrop: some View {
        HStack(spacing: 10) {
            Image(systemName: "tray.and.arrow.up").foregroundStyle(FoxStyle.accent).frame(width: 19)
            Text("将文件或文件夹拖到这里发送")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("选取…") {
                let panel = NSOpenPanel()
                panel.canChooseFiles = true
                panel.canChooseDirectories = true
                panel.allowsMultipleSelection = true
                panel.resolvesAliases = false
                panel.prompt = "发送到 Windows"
                panel.message = "文件夹会打包为 ZIP，包含隐藏文件。"
                if panel.runModal() == .OK { _ = sync.sendDrop(panel.urls) }
            }
            Button("收件区") { sync.openInbox() }
            Button("取消传输") { sync.cancelTransfer() }
        }
        .controlSize(.small).padding(.vertical, 13)
        .background(targeting ? FoxStyle.accent.opacity(0.10) : Color.clear, in: .rect(cornerRadius: 8))
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { items, _ in
            sync.sendDrop(items)
        } isTargeted: { targeting = $0 }
    }

    @ViewBuilder private var controls: some View {
        Group {
            switch sync.status {
            case .starting, .forgetting: ProgressView().controlSize(.small)
            case .pairing, .confirm: Button("取消配对") { sync.pause() }
            case .waiting, .connected: Button("暂停同步") { sync.pause() }
            case .paused where sync.paired, .error where sync.paired:
                Button("恢复同步") { sync.resume() }.buttonStyle(.borderedProminent)
            default:
                Button("配对 Windows") { sync.pair() }.buttonStyle(.borderedProminent)
            }
        }.controlSize(.large)
    }

    private var detail: String {
        switch sync.status {
        case .unpaired: "与一台 Windows 电脑共享剪贴板，优先使用局域网，也可通过 Tailscale 连接。"
        case .starting: "正在启动剪贴板服务…"
        case .forgetting: "正在解除配对…"
        case .paused: "已暂停。恢复后只同步新复制的内容。"
        case .connected: sync.localRoute.isEmpty ? "\(Self.isTailnet(sync.address) ? "Tailscale" : "局域网")  ·  \(sync.address)" : sync.localRoute
        case .confirm: "来自 Windows 的配对请求  ·  \(sync.address)"
        case .waiting, .pairing, .error: sync.message
        }
    }

    static func isTailnet(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".")
        return parts.count == 4 && parts[0] == "100" && (64...127).contains(Int(parts[1]) ?? -1)
    }
}
