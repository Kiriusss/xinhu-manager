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

private let teal = Color(red: 0, green: 0.51, blue: 0.49)
private let violet = Color(red: 0.41, green: 0.37, blue: 0.88)

private extension View {
    func sheetSurface() -> some View {
        padding(13).frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }
}

@MainActor
struct SyncDetail: View {
    let report: SyncReport?
    let live: Bool
    let open: (FoxModules.Destination) -> Void
    @AppStorage("sync.integrated") private var integrated = false

    private func metric(_ label: String, _ val: String) -> some View {
        VStack(spacing: 3) {
            Text(val).font(.system(size: 18, weight: .semibold, design: .rounded)).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity).accessibilityElement(children: .combine)
    }
    private func line(_ title: String, _ value: String, _ warn: Bool = false) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).foregroundStyle(warn ? Color.orange : .primary).lineLimit(1).help(value)
        }.font(.system(size: 12.5, weight: .medium))
    }
    private func nav(_ title: String, _ page: FoxModules.Destination) -> some View {
        Button { open(page) } label: { Text(title).frame(maxWidth: .infinity) }
            .buttonStyle(.glass).controlSize(.small)
    }
    private var visible: Binding<Bool> {
        Binding(get: { !integrated }, set: { value in
            integrated = !value
            UserDefaults.standard.synchronize()
            DistributedNotificationCenter.default().postNotificationName(
                Notification.Name("local.kirius.xinhu-manager.refresh"), object: nil, userInfo: nil, deliverImmediately: true)
        })
    }

    var body: some View {
        VStack(spacing: 10) {
            VStack(spacing: 12) {
                HStack {
                    Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(teal)
                    if let d = report {
                        Text("\(d.target) · \(d.connectionLabel)").font(.headline).lineLimit(1)
                    } else { Text(live ? "等待同步状态" : "同步未运行").font(.headline) }
                    Spacer(minLength: 2)
                    Button("快捷面板") { open(.quick) }.buttonStyle(.glassProminent).controlSize(.small)
                        .tint(teal).help("打开原菜单，可暂停自动同步、检查项目和管理上传")
                }
                if let d = report {
                    HStack(spacing: 0) {
                        metric("项目", d.projectCount.map(String.init) ?? "—")
                        Divider().frame(height: 26)
                        metric("待处理", d.pendingCount.map(String.init) ?? "—")
                        Divider().frame(height: 26)
                        metric("传输任务", String(d.transferCount))
                    }
                    if d.transferring {
                        HStack {
                            if let fraction = d.progress {
                                ProgressView(value: max(0, min(1, fraction))).tint(teal)
                                Text(fraction.formatted(.percent.precision(.fractionLength(0))))
                            } else { Text("传输中"); Spacer() }
                            Text(d.speed)
                        }.font(.caption).monospacedDigit()
                    } else if d.projectCount == nil || d.pendingCount == nil {
                        Text("打开快捷面板刷新项目和队列").font(.caption).foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 7) {
                    nav("总览", .overview); nav("项目", .projects); nav("队列", .queue); nav("策略", .strategy)
                }
            }.sheetSurface()
            if let d = report {
                VStack(spacing: 9) {
                    line("自动同步", d.scheduleRunning ? "正在检查" : d.scheduleStatus, d.scheduleError)
                    line("上次检查", d.checked)
                    line("登录时启动", d.loginNeedsApproval ? "等待系统允许" : (d.login ? "已开启" : "已关闭"), d.loginNeedsApproval)
                    if d.scheduleError || d.transferError {
                        line("需要检查", d.scheduleError ? "调度异常，请查看同步总览" : "传输异常，请查看队列", true)
                    }
                }.sheetSurface()
            }
            HStack {
                Toggle("显示同步独立图标", isOn: visible).toggleStyle(.switch).controlSize(.small)
                    .disabled(report == nil && !integrated)
                Spacer()
                Text(report.map { $0.trayVisible ? "独立显示" : "已合并" } ?? "等待连接")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(.horizontal, 7).help("关闭后只显示心狐管理。退出管理器时，同步会恢复独立图标。")
        }
    }
}

extension InputMode {
    var title: String { label == "中" ? "中文" : label == "英" ? "英文" : "越南语" }
}
extension InputConfig {
    var schemeLabel: String { Self.schemeChoices.first { $0.key == scheme }?.label ?? "自定义" }
    var traditionalLabel: String { Self.traditionalChoices.first { $0.key == traditionalVariant }?.label ?? "自定义" }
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
    let settings: InputPreferences
    let mode: InputMode?
    let source: String
    let keyboard: () -> Void
    @State private var tab = 0

    private func binding<T>(_ value: T, _ change: @escaping (T) -> InputChange) -> Binding<T> {
        Binding(get: { value }, set: { settings.save(change($0)) })
    }
    private func choice(_ title: String, _ value: String, _ options: [(key: String, label: String)],
                        _ change: @escaping (String) -> InputChange) -> some View {
        HStack {
            Text(title)
            Spacer()
            Picker(title, selection: binding(value, change)) {
                if !options.contains(where: { $0.key == value }) { Text("自定义").tag(value) }
                ForEach(options, id: \.key) { opt in Text(opt.label).tag(opt.key) }
            }.labelsHidden().pickerStyle(.menu).frame(width: 155)
        }
    }
    private func toggle(_ label: String, _ flag: Bool, _ change: @escaping (Bool) -> InputChange) -> some View {
        HStack { Text(label); Spacer(minLength: 3); Toggle(label, isOn: binding(flag, change)).labelsHidden() }
            .frame(maxWidth: .infinity).accessibilityElement(children: .combine)
    }
    private func prefs(_ c: InputConfig) -> some View {
        VStack(spacing: 9) {
            Picker("输入法选项", selection: $tab) {
                Text("常用").tag(0)
                Text("切换").tag(1)
                Text("模糊音 \(c.fuzzy.values.filter { $0 }.count)").tag(2)
            }.pickerStyle(.segmented).labelsHidden().controlSize(.regular)
            if tab == 0 {
                choice("拼音方案", c.scheme, InputConfig.schemeChoices, InputChange.scheme)
                choice("输出字形", c.traditionalVariant, InputConfig.traditionalChoices, InputChange.traditionalVariant)
                choice("候选窗外观", c.appearance, InputConfig.appearanceChoices, InputChange.appearance)
                HStack {
                    Text("每页候选")
                    Spacer()
                    Stepper("\(c.pageSize) 个", value: binding(c.pageSize, InputChange.pageSize), in: 1...10)
                        .monospacedDigit()
                }
                toggle("全角标点", c.fullWidthPunctuation, InputChange.fullWidthPunctuation)
            } else if tab == 1 {
                toggle("内置英文模式", c.englishMode, InputChange.englishMode)
                toggle("单击 Shift 切换中英文", c.shiftSwitch, InputChange.shiftSwitch)
                    .disabled(!c.englishMode)
                toggle("默认使用英文", c.defaultEnglish, InputChange.defaultEnglish)
                    .disabled(!c.modePolicyEnabled)
                toggle("按应用记忆中英文", c.rememberModePerApp, InputChange.rememberModePerApp)
                    .disabled(!c.modePolicyEnabled)
                HStack {
                    Text("双击 Shift 切换越南语")
                    Spacer()
                    Text(c.vietnameseSwitch ? "已开启" : "已关闭")
                }.foregroundStyle(.secondary).font(.caption)
            } else {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    ForEach(InputConfig.fuzzyChoices, id: \.key) { opt in
                        toggle(opt.label, c.fuzzy[opt.key] == true) { .fuzzy(opt.key, $0) }.padding(.horizontal, 4)
                    }
                }
            }
        }.sheetSurface()
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Text(mode.flatMap { $0.active ? $0.label : nil } ?? "拼")
                    .font(.system(size: 17, weight: .semibold)).foregroundStyle(violet)
                    .frame(width: 38, height: 38).background(violet.opacity(0.13), in: .rect(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 4) {
                    Text(mode.flatMap { $0.active ? "正在使用" + $0.title : nil } ?? source).font(.headline)
                    if let mode {
                        Label(mode.cloud ? "云联想已启用" : "云联想未启用", systemImage: mode.cloud ? "cloud.fill" : "icloud.slash")
                            .foregroundStyle(.secondary).font(.caption)
                    } else {
                        Text("等待输入法报告模式").foregroundStyle(.secondary).font(.caption)
                    }
                }
                Spacer()
                Button("系统输入源", action: keyboard).buttonStyle(.glass)
            }.sheetSurface()
            if let c = settings.config {
                prefs(c)
                toggle("显示输入法独立图标", c.menubarIndicator, InputChange.menubarIndicator)
                    .padding(.horizontal, 7)
                    .help("关闭后在心狐管理图标位置显示中、英或越。系统输入源菜单仍然保留。")
            }
            if let issue = settings.issue {
                Text(issue).font(.caption).foregroundStyle(.orange).lineLimit(2)
            }
        }.toggleStyle(.switch).controlSize(.small).disabled(settings.saving)
         .font(.system(size: 13, weight: .medium))
    }
}
