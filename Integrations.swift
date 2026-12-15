import SwiftUI
import AppKit
import Observation

struct SyncReport: Decodable, Sendable {
    let schema: Int
    let pid: Int32
    let updatedAt: Int
    let scheduleEnabled, scheduleRunning: Bool
    let scheduleStatus: String
    let lastChecked: Int?
    let connectionLabel, destinationType: String
    let destinationAvailable: Bool
    let projectCount, pendingCount: Int?
    let transferCount: Int
    let transferring: Bool
    let progress: Double?
    let bytesPerSecond: Int64
    let login, loginNeedsApproval, trayVisible: Bool
    let scheduleError, transferError: Bool

    var warning: Bool { scheduleError || transferError || loginNeedsApproval }
    var target: String { destinationType.uppercased() }
    var speed: String { speedText(Double(bytesPerSecond)) }
    var checked: String {
        guard let t = lastChecked else { return "暂无记录" }
        let when = Date(timeIntervalSince1970: Double(t))
        return when.formatted(date: Calendar.current.isDateInToday(when) ? .omitted : .numeric, time: .shortened)
    }
}

/// An application and its primary actions share one compact, flat header.
private struct IntegrationHeader: View {
    let name, version, icon, detail, settings: String
    let shortcut: () -> Void
    let shortcutName: String
    let open: () -> Void

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(FoxStyle.accent)
                .frame(width: 24).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(name).font(.system(size: 14, weight: .semibold))
                    if !version.isEmpty {
                        Text(verbatim: version).font(.system(size: 11.5)).foregroundStyle(.secondary)
                    }
                }
                Text(verbatim: detail).font(.system(size: 12)).foregroundStyle(.secondary)
                    .lineLimit(1).help(detail)
            }
            Spacer(minLength: 0)
            Button(shortcutName, action: shortcut)
                .controlSize(.small).fixedSize()
            Button(action: open) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 24, height: 26).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel(settings).help(settings)
        }
    }
}

@MainActor
struct SyncDetail: View {
    let version: String
    let report: SyncReport?
    let live, recent: Bool
    let open: (FoxModules.Destination) -> Void
    @AppStorage("sync.integrated") private var integrated = false

    private var connection: String {
        guard let d = report else { return live ? "等待同步状态" : "同步未运行" }
        if d.connectionLabel.contains(d.target) { return d.connectionLabel }
        return d.target + " · " + d.connectionLabel
    }

    private var schedule: String {
        guard let d = report else { return "—" }
        if d.scheduleRunning { return "正在检查" }
        if d.scheduleStatus.hasPrefix("自动同步") { return String(d.scheduleStatus.dropFirst(4)) }
        return d.scheduleStatus
    }

    private var visible: Binding<Bool> {
        Binding(get: { !integrated }, set: { value in
            integrated = !value
            UserDefaults.standard.synchronize()
            DistributedNotificationCenter.default().postNotificationName(
                Notification.Name("local.kirius.xinhu-manager.refresh"), object: nil, userInfo: nil, deliverImmediately: true)
        })
    }

    private func metric(_ label: String, _ val: Int?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 12)).foregroundStyle(.secondary)
            Text(val?.formatted() ?? "—").font(.system(size: 22, weight: .semibold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.65)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func line(_ title: String, _ value: String, _ warn: Bool = false) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary).fixedSize()
            Spacer(minLength: 6)
            Text(value).foregroundStyle(warn ? Color.orange : .primary).lineLimit(1).help(value)
        }.frame(height: 21).accessibilityElement(children: .combine)
    }

    private func nav(_ title: String, _ symbol: String, _ page: FoxModules.Destination) -> some View {
        Button { open(page) } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol).foregroundStyle(.secondary).accessibilityHidden(true)
                Text(title)
            }.frame(maxWidth: .infinity, minHeight: 26).contentShape(Rectangle())
        }.buttonStyle(.plain).font(.system(size: 12.5, weight: .medium))
            .accessibilityLabel(title).help("在心狐同步中打开" + title)
    }

    @ViewBuilder private var activity: some View {
        if let d = report, d.transferring {
            HStack(spacing: 8) {
                if let fraction = d.progress {
                    let p = max(0, min(1, fraction))
                    ProgressView(value: p).progressViewStyle(.linear).tint(FoxStyle.accent)
                        .accessibilityLabel("传输进度")
                    Text(p.formatted(.percent.precision(.fractionLength(0))))
                } else { Text("正在传输"); Spacer() }
                Text(d.speed)
            }.monospacedDigit()
        } else if recent {
            Text("近 12 秒有传输记录")
        } else if !live {
            Text("打开快捷面板以启动同步")
        } else if report?.projectCount == nil || report?.pendingCount == nil {
            Text("打开快捷面板刷新项目和队列")
        } else {
            Text("当前没有传输任务")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            IntegrationHeader(name: "心狐同步", version: version, icon: "arrow.triangle.2.circlepath",
                              detail: connection, settings: "同步设置", shortcut: { open(.quick) },
                              shortcutName: "快捷面板", open: { open(.settings) })
            FoxRule()
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    metric("项目", report?.projectCount)
                    metric("待处理", report?.pendingCount)
                    metric("传输任务", report?.transferCount)
                }
                activity.font(.system(size: 12)).foregroundStyle(.secondary).frame(height: 16)
            }
            FoxRule()
            VStack(spacing: 8) {
                line("自动同步", schedule, report?.scheduleError == true)
                line("上次检查", report?.checked ?? "—")
                line("登录时启动", report.map { $0.loginNeedsApproval ? "等待系统允许" : ($0.login ? "已开启" : "已关闭") } ?? "—",
                     report?.loginNeedsApproval == true)
                if let d = report, d.scheduleError || d.transferError {
                    line("需要检查", d.scheduleError ? "调度异常，请查看同步总览" : "传输异常，请查看队列", true)
                }
                Toggle(isOn: visible) {
                    HStack {
                        Text("显示同步独立图标")
                        Spacer()
                        Text(report.map { $0.trayVisible ? "独立显示" : "已合并" } ?? "等待连接")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    }.font(.system(size: 13))
                }.toggleStyle(.switch).controlSize(.small).frame(height: 22)
                    .disabled(report == nil && !integrated)
                    .help("关闭后只显示心狐管理。退出管理器时，同步会恢复独立图标。")
            }
            FoxRule()
            HStack(spacing: 0) {
                nav("总览", "rectangle.grid.2x2", .overview)
                nav("项目", "folder", .projects)
                nav("队列", "list.bullet", .queue)
                nav("策略", "clock.arrow.circlepath", .strategy)
            }
        }.font(.system(size: 13))
    }
}

extension InputMode {
    var title: String { label == "中" ? "中文" : label == "英" ? "英文" : "越南语" }
}

@MainActor @Observable
final class InputPreferences {
    private(set) var config: InputConfig?
    private(set) var saving = false
    private(set) var issue: String?
    @ObservationIgnored private var revision = 0

    func refresh() async {
        guard !saving else { return }
        let generation = revision
        let result = await Task.detached(priority: .utility) { Result { try InputConfig.load() } }.value
        guard !Task.isCancelled, !saving, generation == revision else { return }
        switch result {
        case .success(let data):
            if config == nil { issue = nil }
            if config != data { config = data }
        case .failure(let error):
            config = nil
            issue = error.localizedDescription
        }
    }

    func save(_ change: InputChange) {
        guard let original = config, !saving else { return }
        revision &+= 1
        saving = true
        issue = nil
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try original.updating(change) }
            }.value
            saving = false
            switch result {
            case .success(let data): config = data
            case .failure(let error):
                issue = error.localizedDescription
                await refresh()
            }
        }
    }
}

@MainActor
struct InputDetail: View {
    let version: String
    let source: String
    let settings: InputPreferences
    let keyboard, open: () -> Void
    @ObservedObject private var relay = ModeRelay.shared
    @State private var tab = 0

    private var current: String {
        guard let mode = relay.current else { return source }
        let language = mode.active ? mode.title : source
        return language + (mode.cloud ? " · 云联想已启用" : " · 云联想未启用")
    }

    private func binding<T>(_ value: T, _ change: @escaping (T) -> InputChange) -> Binding<T> {
        Binding(get: { value }, set: { settings.save(change($0)) })
    }

    private func choice(_ title: String, _ value: String, _ options: [(key: String, label: String)],
                        _ change: @escaping (String) -> InputChange) -> some View {
        HStack {
            Text(title).accessibilityHidden(true)
            Spacer()
            Picker(title, selection: binding(value, change)) {
                if !options.contains(where: { $0.key == value }) { Text("自定义").tag(value) }
                ForEach(options, id: \.key) { opt in Text(opt.label).tag(opt.key) }
            }.labelsHidden().pickerStyle(.menu).frame(width: 154, alignment: .trailing)
        }.frame(height: 24)
    }

    private func toggle(_ label: String, _ flag: Bool, _ change: @escaping (Bool) -> InputChange) -> some View {
        Toggle(isOn: binding(flag, change)) {
            Text(label).font(.system(size: 13)).frame(maxWidth: .infinity, alignment: .leading)
        }.toggleStyle(.switch).controlSize(.small).frame(height: 24)
    }

    @ViewBuilder private func preferences(_ c: InputConfig) -> some View {
        Picker("输入法选项", selection: $tab) {
            Text("常用").tag(0)
            Text("切换").tag(1)
            Text("模糊音 \(c.fuzzy.values.filter { $0 }.count)").tag(2)
        }.pickerStyle(.segmented).labelsHidden().controlSize(.regular).frame(maxWidth: .infinity)

        VStack(spacing: 10) {
            if tab == 0 {
                choice("拼音方案", c.scheme, InputConfig.schemeChoices, InputChange.scheme)
                choice("输出字形", c.traditionalVariant, InputConfig.traditionalChoices, InputChange.traditionalVariant)
                choice("候选窗外观", c.appearance, InputConfig.appearanceChoices, InputChange.appearance)
                HStack {
                    Text("每页候选").accessibilityHidden(true)
                    Spacer()
                    Stepper("\(c.pageSize) 个", value: binding(c.pageSize, InputChange.pageSize), in: 1...10)
                        .monospacedDigit().accessibilityLabel("每页候选")
                }.frame(height: 24)
                toggle("全角标点", c.fullWidthPunctuation, InputChange.fullWidthPunctuation)
            } else if tab == 1 {
                toggle("内置英文模式", c.englishMode, InputChange.englishMode)
                toggle("单击 Shift 切换中英文", c.shiftSwitch, InputChange.shiftSwitch).disabled(!c.englishMode)
                toggle("默认使用英文", c.defaultEnglish, InputChange.defaultEnglish).disabled(!c.modePolicyEnabled)
                toggle("按应用记忆中英文", c.rememberModePerApp, InputChange.rememberModePerApp).disabled(!c.modePolicyEnabled)
                HStack {
                    Text("双击 Shift 切换越南语")
                    Spacer()
                    Text(c.vietnameseSwitch ? "已开启" : "已关闭")
                }.foregroundStyle(.secondary).frame(height: 24).accessibilityElement(children: .combine)
            } else {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 28), GridItem(.flexible())], spacing: 10) {
                    ForEach(InputConfig.fuzzyChoices, id: \.key) { opt in
                        toggle(opt.label, c.fuzzy[opt.key] == true) { .fuzzy(opt.key, $0) }
                    }
                }
            }
        }
        FoxRule()
        toggle("显示输入法独立图标", c.menubarIndicator, InputChange.menubarIndicator)
            .help("关闭后仍可在输入法页面查看当前模式，系统输入源菜单保持可用。")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            IntegrationHeader(name: "心狐输入法", version: version, icon: "keyboard", detail: current,
                              settings: "完整设置", shortcut: keyboard, shortcutName: "系统输入源", open: open)
            FoxRule()
            if let c = settings.config {
                preferences(c).disabled(settings.saving)
            } else if settings.issue == nil {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 225)
            }
            if let issue = settings.issue {
                Text(issue).font(.system(size: 12)).foregroundStyle(.orange).lineLimit(2)
            }
        }.controlSize(.small).font(.system(size: 13))
    }
}
