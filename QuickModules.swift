import SwiftUI
import AppKit
import Darwin

/// A single registry for the popover, the gear menu and status item shortcuts.
/// Local JSON modules stay in their restricted, read-only catalog.
extension QuickModule {
    var title: String {
        switch self {
#if !XINHU_TABLET
        case .sync: "同步"
        case .input: "输入法"
#endif
        case .verge: "Clash Verge"
        case .usage: "CC Switch"
#if !XINHU_TABLET
        case .local: "本地扩展"
#endif
        }
    }
    var menuTitle: String {
        switch self {
        case .verge: "Clash Verge 管理"
        case .usage: "CC Switch 用量"
#if !XINHU_TABLET
        case .sync, .input, .local: title
#endif
        }
    }
    var symbol: String {
        switch self {
#if !XINHU_TABLET
        case .sync: "arrow.triangle.2.circlepath"
        case .input: "keyboard"
#endif
        case .verge: "network"
        case .usage: "chart.bar.fill"
#if !XINHU_TABLET
        case .local: "puzzlepiece.extension"
#endif
        }
    }
    var bundleID: String? {
        switch self {
        case .verge: "io.github.clash-verge-rev.clash-verge-rev"
        case .usage: "com.ccswitch.desktop"
#if !XINHU_TABLET
        case .sync, .input, .local: nil
#endif
        }
    }
}

extension QuickModule {
    @MainActor func openApp(failure: @escaping @MainActor @Sendable () -> Void) {
#if XINHU_TABLET
        guard let id = bundleID else { return failure() }
        let roots = [URL(fileURLWithPath: "/Applications"),
                     FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
        for root in roots {
            let url = root.appendingPathComponent(title + ".app")
            guard TabletAppCheck.verify(url, id: id) else { continue }
            NSWorkspace.shared.openApplication(at: url, configuration: .init()) { _, error in
                if error != nil { Task { @MainActor in failure() } }
            }
            return
        }
        failure()
#else
        FoxModules.open(self, failure: failure)
#endif
    }
}

#if XINHU_TABLET
// Match FoxDisk's path, local volume, identity and executable checks without loading its catalog.
private enum TabletAppCheck {
    // Reject links in any path component, non-regular files, and non-local mounts.
    // Limit reads even if a writer replaces or grows a file during the scan.
    private static func descriptor(_ url: URL) -> Int32 {
        let flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY
        let fd = Darwin.open(url.path, flags)
        guard fd >= 0 else { return -1 }
        var fs = statfs()
        guard fstatfs(fd, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else {
            close(fd)
            return -1
        }
        return fd
    }

    private static func bytes(_ url: URL, limit: Int) -> Data? {
        let fd = descriptor(url)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= limit else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try? handle.read(upToCount: limit + 1), data.count == info.st_size else { return nil }
        return data
    }

    private static func safe(_ text: String, max: Int) -> Bool {
        !text.isEmpty && text.count <= max && text.utf8.count <= max * 4 &&
        text == text.trimmingCharacters(in: .whitespacesAndNewlines) &&
        !text.unicodeScalars.contains { CharacterSet.controlCharacters.union(.newlines).contains($0) }
    }

    private static func component(_ name: String) -> Bool {
        safe(name, max: 96) && !name.hasPrefix(".") &&
        !name.contains(where: { "/\\:".contains($0) })
    }

    static func verify(_ url: URL, id: String) -> Bool {
        guard let data = bytes(url.appendingPathComponent("Contents/Info.plist"), limit: 524288),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == id,
              info["CFBundlePackageType"] as? String == "APPL",
              let binary = info["CFBundleExecutable"] as? String, component(binary) else { return false }
        let fd = descriptor(url.appendingPathComponent("Contents/MacOS/" + binary))
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var infoFile = stat()
        guard fstat(fd, &infoFile) == 0, infoFile.st_mode & S_IFMT == S_IFREG,
              infoFile.st_mode & 0o111 != 0 else { return false }
        return true
    }
}
#endif

struct QuickModulesView: View {
    @Binding var selection: QuickModule
    let active: Bool
    let control: VergeControl
    let pinned: QuickModule?
    let moreItems: [QuickModule]
    let shortcuts: [VergeSwitch]
    @State private var failed: QuickModule?

    var body: some View {
#if XINHU_TABLET
        let current = pinned ?? selection
#else
        let current = pinned ?? (moreItems.contains(selection) ? selection : moreItems.first ?? .local)
#endif
        VStack(spacing: 10) {
            if pinned == nil && moreItems.count > 1 { tabs(current) }
            switch current {
#if !XINHU_TABLET
            case .sync: FoxModulesView(section: .sync)
            case .input: FoxModulesView(section: .input)
#endif
            case .verge:
                let remaining = VergeSwitch.allCases.filter { !shortcuts.contains($0) }
                if !remaining.isEmpty {
                    VergeSwitchRow(control: control, switches: remaining, active: active, poll: shortcuts.isEmpty)
                }
                VergePanel(active: active)
            case .usage: UsagePanel(active: active)
#if !XINHU_TABLET
            case .local: FoxModulesView(section: .extensions)
#endif
            }
            if current.bundleID != nil { launchButton(current) }
        }.frame(width: 352)
    }

    private func tabs(_ current: QuickModule) -> some View {
        HStack(spacing: 3) {
            ForEach(moreItems, id: \.self) { item in
                let selected = current == item
                Button { selection = item; failed = nil } label: {
                    HStack(spacing: 5) {
                        if moreItems.count <= 3 {
                            Image(systemName: item.symbol).accessibilityHidden(true)
                        }
                        Text(item == .verge ? "代理" : item.title).lineLimit(1).minimumScaleFactor(0.84)
                    }
                    .font(.system(size: 12, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? FoxStyle.accent : .secondary)
                    .frame(maxWidth: .infinity, minHeight: 30)
                    .background(selected ? FoxStyle.accent.opacity(0.12) : .clear, in: .rect(cornerRadius: 9))
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
                .buttonStyle(FoxControl())
            }
        }.padding(3).background(Color.primary.opacity(0.035), in: .rect(cornerRadius: 12))
    }

    @ViewBuilder private func launchButton(_ selection: QuickModule) -> some View {
        Button {
            let requested = selection
            failed = nil
            requested.openApp { failed = requested }
        } label: {
            HStack(spacing: 6) {
                Text("打开 \(selection.title)").fontWeight(.medium)
                Image(systemName: "arrow.up.forward").font(.caption)
            }.frame(maxWidth: .infinity)
        }
        .buttonStyle(GlassAction())
        .help("在原应用中查看详情和管理设置")
        if failed == selection {
            Text("未能打开 \(selection.title)，请检查应用是否已安装。")
                .font(.caption).foregroundStyle(.orange)
        }
    }
}

private struct VergePanel: View {
    let active: Bool
    @State private var status: VergeStatus?
    @State private var history: [VergeStatus] = []
    private var mode: String {
        switch status?.mode {
        case "global": "全局"
        case "rule": "规则"
        case "direct": "直连"
        default: "—"
        }
    }

    var body: some View {
        VStack(spacing: 13) {
            HStack {
                SectionLine(title: "实时流量", note: status?.version.map { "Mihomo  ·  " + $0 } ?? "")
                if status == nil { ProgressView().controlSize(.mini) }
            }
            HStack(spacing: 9) {
                rate("下载", "arrow.down", .blue, \.down, status?.downTotal)
                rate("上传", "arrow.up", FoxStyle.gold, \.up, status?.upTotal)
            }
            VStack(spacing: 11) {
                HStack {
                    Label("代理模式", systemImage: "arrow.triangle.branch")
                    Spacer()
                    Text(mode)
                    Divider().frame(height: 15).padding(.horizontal, 6)
                    Text("混合端口").foregroundStyle(.secondary)
                    Text(status?.port.map(String.init) ?? "—").monospacedDigit()
                }
            }
            .font(.system(size: 12.5)).padding(.horizontal, 13).padding(.vertical, 12)
            .background(Color.primary.opacity(0.045), in: .rect(cornerRadius: 12))
            if let status, status.version == nil || status.up == nil || status.down == nil {
                Label("内核数据不完整，请检查 Clash Verge 是否运行。", systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("开关显示系统和内核的实际状态。Clash Verge 重载后可能复原。")
                    .font(.system(size: 11)).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task(id: active) {
            status = nil
            history.removeAll()
            guard active else { return }
            while !Task.isCancelled {
                let next = ContinuousClock.now + .milliseconds(1500)
                let value = await Self.read()
                guard !Task.isCancelled else { return }
                status = value
                if value.up == nil || value.down == nil { history.removeAll() }
                else { history = Array((history + [value]).suffix(30)) }
                do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
            }
        }
    }

    @concurrent private static func read() async -> VergeStatus { VergeStatus.load() }

    private func rate(_ name: String, _ symbol: String, _ color: Color,
                      _ key: KeyPath<VergeStatus, Int64?>, _ total: Int64?) -> some View {
        let values = history.compactMap { $0[keyPath: key] }.map(Double.init)
        let peak = max(1, values.max() ?? 0)
        return VStack(alignment: .leading, spacing: 6) {
            Label(name, systemImage: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(color)
            Text(speedText(status?[keyPath: key].map(Double.init)))
                .font(.system(size: 20, weight: .semibold, design: .rounded)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.7)
            Trace(samples: values.map { 100 * $0 / peak }, color: color)
            Text("累计 " + (total.map { $0 == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—"))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
        .background(color.opacity(0.075), in: .rect(cornerRadius: 13))
    }
}
