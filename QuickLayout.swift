import SwiftUI

enum Integration: String, CaseIterable, Identifiable {
    case verge, usage, codex
    var id: String { rawValue }
    var key: String { "integration." + rawValue }
    var name: String {
        switch self {
        case .verge: "Clash Verge"
        case .usage: "CC Switch"
        case .codex: "Codex 连接修复"
        }
    }
    var symbol: String {
        switch self {
        case .verge: "network"
        case .usage: "chart.bar.fill"
        case .codex: "wrench.and.screwdriver"
        }
    }
    var summary: String {
        switch self {
        case .verge: "在快捷面板查看本机流量。手动切换系统代理和 TUN 可能短暂影响网络。"
        case .usage: "打开用量页时，只读本机统计库，显示费用、用量趋势和最近五条请求。"
        case .codex: "按需检查或备份并修复本机代理配置。仅在点击联网检测后发出测试请求。"
        }
    }
}

@MainActor
final class Features: ObservableObject {
    @Published private(set) var enabled: Set<Integration>
    @Published private(set) var showOriginal: Set<Integration>
    private let defaults: UserDefaults
    func shouldHide(_ item: Integration) -> Bool {
        item != .codex && enabled.contains(item) && !showOriginal.contains(item)
    }
    func setHidden(_ item: Integration, _ hidden: Bool) {
        guard item != .codex, enabled.contains(item) else { return }
        defaults.set(!hidden, forKey: item.key + ".keepIcon")
        if hidden { showOriginal.remove(item) } else { showOriginal.insert(item) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        showOriginal = Set(Integration.allCases.filter { defaults.bool(forKey: $0.key + ".keepIcon") })
        enabled = Set(Integration.allCases.filter { item in
            guard let value = defaults.object(forKey: item.key) as? NSNumber,
                  CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
            return value.boolValue
        })
    }

    func toggle(_ feature: Integration, on: Bool) {
        guard enabled.contains(feature) != on else { return }
        defaults.set(on, forKey: feature.key)
        if on { enabled.insert(feature) } else { enabled.remove(feature) }
        layout.restoreSelection(in: defaults)
    }

    var layout: QuickLayout {
        QuickLayout(raw: defaults.string(forKey: QuickLayout.preference) ?? "", enabled: enabled)
    }
}

enum QuickModule: String, CaseIterable {
    case verge, usage
    var feature: Integration { self == .verge ? .verge : .usage }
    var page: Int { self == .verge ? 2 : 3 }
    var title: String { feature.name }
    var menuTitle: String { self == .verge ? "Clash Verge 管理" : "CC Switch 用量" }
    var bundleID: String { self == .verge ? "io.github.clash-verge-rev.clash-verge-rev" : "com.ccswitch.desktop" }
    static func pinned(_ page: Int) -> Self? { allCases.first { $0.page == page } }
}

/// Layout is presentation only. No persisted order or shortcut can unlock an integration.
struct QuickLayout: Equatable {
    static let preference = "panel.layout.v1"
    private static let titles = ["概览", "硬件", "代理", "CC Switch"]
    static func title(_ page: Int) -> String { titles.indices.contains(page) ? titles[page] : "未知" }

    struct Row<ID: Codable & Hashable>: Codable, Equatable, Identifiable {
        let id: ID
        var visible: Bool
    }
    private struct Stored: Codable, Equatable {
        var pages = titles.indices.map { Row(id: $0, visible: true) }
        var controls = ["proxy", "tun"].map { Row(id: $0, visible: true) }
    }

    private var stored = Stored()
    private let enabled: Set<Integration>
    var modules: [QuickModule] { QuickModule.allCases.filter { enabled.contains($0.feature) } }
    var pageRows: [Row<Int>] { stored.pages.filter { allows($0.id) } }
    var controlRows: [Row<String>] { enabled.contains(.verge) ? stored.controls : [] }
    var pages: [Int] { pageRows.filter(\.visible).map(\.id) }
    var controls: [String] { controlRows.filter(\.visible).map(\.id) }

    func allows(_ id: Int) -> Bool {
        guard let item = QuickModule.pinned(id) else { return id == 0 || id == 1 }
        return enabled.contains(item.feature)
    }

    init(raw: String, enabled: Set<Integration> = []) {
        self.enabled = enabled
        guard !raw.isEmpty, raw.utf8.count < 4096,
              let parsed = try? JSONDecoder().decode(Stored.self, from: Data(raw.utf8)),
              parsed.pages.map(\.id).sorted() == Array(Self.titles.indices),
              parsed.controls.map(\.id).sorted() == stored.controls.map(\.id),
              parsed.pages.contains(where: { $0.id < 2 && $0.visible }) else { return }
        stored = parsed
    }

    func restoreSelection(in defaults: UserDefaults) {
        if !pages.contains(defaults.integer(forKey: "panel.page")) {
            defaults.set(pages.first ?? 0, forKey: "panel.page")
        }
    }

    var raw: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(stored) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    enum Edit: Equatable { case show(Bool), up, down }
    var lastCorePage: Int? {
        let core = pages.filter { $0 < 2 }
        return core.count == 1 ? core[0] : nil
    }

    mutating func editPage(_ id: Int, _ edit: Edit) {
        guard !(id == lastCorePage && edit == .show(false)) else { return }
        Self.apply(edit, id: id, available: pageRows, to: &stored.pages)
    }

    mutating func editControl(_ id: String, _ edit: Edit) {
        Self.apply(edit, id: id, available: controlRows, to: &stored.controls)
    }

    private static func apply<ID>(_ edit: Edit, id: ID, available: [Row<ID>], to rows: inout [Row<ID>]) {
        guard let index = rows.firstIndex(where: { $0.id == id }),
              let visible = available.firstIndex(where: { $0.id == id }) else { return }
        switch edit {
        case .show(let value): rows[index].visible = value
        case .up, .down:
            let next = visible + (edit == .up ? -1 : 1)
            guard available.indices.contains(next),
                  let other = rows.firstIndex(where: { $0.id == available[next].id }) else { return }
            rows.swapAt(index, other)
        }
    }
}

struct QuickLayoutEditor: View {
    @Binding var raw: String
    let enabled: Set<Integration>
    let settings: () -> Void
    let done: () -> Void

    var body: some View {
        let layout = QuickLayout(raw: raw, enabled: enabled)
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("自定义布局").font(.system(size: 15, weight: .semibold))
                Spacer()
                Button("恢复默认") { raw = "" }.disabled(layout == QuickLayout(raw: "", enabled: enabled))
                Button("完成", action: done).buttonStyle(.borderedProminent)
            }
            section("一级页面", note: "至少保留一个系统页面", rows: layout.pageRows,
                    locked: layout.lastCorePage, label: QuickLayout.title) { id, edit in
                var next = layout
                next.editPage(id, edit)
                raw = next.raw
            }
            if !layout.controlRows.isEmpty {
                section("一级开关", note: "仅调整显示，不切换代理", rows: layout.controlRows,
                        label: { $0 == "proxy" ? "系统代理" : "TUN 模式" }) { id, edit in
                    var next = layout
                    next.editControl(id, edit)
                    raw = next.raw
                }
            }
            HStack {
                Text("在功能设置中选择要启用的集成。").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("功能设置…", action: settings)
            }
        }.frame(width: 352)
    }

    private func section<ID>(_ title: String, note: String, rows: [QuickLayout.Row<ID>],
                             locked: ID? = nil, label: @escaping (ID) -> String,
                             edit: @escaping (ID, QuickLayout.Edit) -> Void) -> some View {
        VStack(spacing: 5) {
            HStack {
                Text(title).font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    let name = label(row.id)
                    if index > 0 { Divider() }
                    HStack(spacing: 6) {
                        Toggle(name, isOn: Binding(get: { row.visible }, set: { edit(row.id, .show($0)) }))
                            .toggleStyle(.checkbox).disabled(locked == row.id)
                        Spacer()
                        Button { edit(row.id, .up) } label: { arrow("chevron.up") }
                            .disabled(index == 0).accessibilityLabel("上移" + name)
                        Button { edit(row.id, .down) } label: { arrow("chevron.down") }
                            .disabled(index + 1 == rows.count).accessibilityLabel("下移" + name)
                    }
                    .buttonStyle(.borderless).frame(height: 31)
                }
            }
            .padding(.horizontal, 11).padding(.vertical, 3)
            .background(.primary.opacity(0.04), in: .rect(cornerRadius: 11))
        }
    }

    private func arrow(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
            .frame(width: 26, height: 24).contentShape(Rectangle())
    }
}
