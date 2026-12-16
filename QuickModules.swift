import SwiftUI
import AppKit

@MainActor
enum FoxModules {
    static func open(_ module: QuickModule, failure: @escaping @MainActor @Sendable () -> Void) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: module.bundleID),
              url.isFileURL, url.pathExtension == "app", Bundle(url: url)?.bundleIdentifier == module.bundleID else {
            failure()
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: .init()) { _, error in
            if error != nil { Task { @MainActor in failure() } }
        }
    }
}

struct QuickModulesView: View {
    let current: QuickModule
    let active: Bool
    let control: VergeControl
    let shortcuts: [VergeSwitch]
    @State private var failed: QuickModule?

    var body: some View {
        VStack(spacing: 10) {
            switch current {
            case .verge:
                let remaining = VergeSwitch.allCases.filter { !shortcuts.contains($0) }
                if !remaining.isEmpty {
                    VergeSwitchRow(control: control, switches: remaining, active: active, poll: shortcuts.isEmpty)
                }
                VergePanel(active: active)
            case .usage: UsagePanel(active: active)
            }
            launchButton(current)
        }.frame(width: 352)
    }

    @ViewBuilder private func launchButton(_ selection: QuickModule) -> some View {
        Button {
            let requested = selection
            failed = nil
            FoxModules.open(requested) { failed = requested }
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
