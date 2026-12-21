import SwiftUI

/// Raw values and page numbers are persisted across layout changes.
enum QuickModule: String, CaseIterable {
#if XINHU_TABLET
    case verge, usage
#else
    case sync, input, verge, usage, local
#endif
    static let preference = "panel.extension"
    static let morePage = 5

    var page: Int {
        switch self {
        case .verge: 6
        case .usage: 7
#if !XINHU_TABLET
        case .sync: 3
        case .input: 4
        case .local: Self.morePage
#endif
        }
    }

    static func pinned(_ page: Int) -> Self? {
        page == Self.morePage ? nil : allCases.first { $0.page == page }
    }

    func destination(in layout: QuickLayout) -> Int {
#if XINHU_TABLET
        page
#else
        layout.pages.contains(page) ? page : Self.morePage
#endif
    }
}

/// Page IDs are shared with panel.page. Hiding a row preserves its place in the list.
struct QuickLayout: Equatable, Codable {
    static let preference = "panel.quickLayout.v1"
#if XINHU_TABLET
    private static let defaultPages = [0, 1, 6, 7]
    static func title(_ page: Int) -> String {
        [0:"概览", 1:"硬件", 6:"代理", 7:"CC Switch"][page] ?? "未知"
    }
    static let hiddenHint = "未勾选的代理和 CC Switch 仍可通过齿轮菜单打开。"
    static let hiddenDestination = "齿轮菜单"
#else
    private static let titles = ["概览", "硬件", "模型", "同步", "输入法", "更多", "代理", "CC Switch"]
    private static let defaultPages = [0, 1, 2, 6, 7, QuickModule.morePage]

    static func title(_ page: Int) -> String {
        titles.indices.contains(page) ? titles[page] : "未知"
    }

    static let hiddenHint = "未勾选的应用可在「更多」中查看。用箭头排序，修改即时保存。"
    static let hiddenDestination = "更多"
#endif

    struct Row<ID: Codable & Hashable>: Codable, Equatable, Identifiable {
        let id: ID
        var visible: Bool
    }

#if XINHU_TABLET
    private(set) var pageRows = defaultPages.map { Row(id: $0, visible: true) }
#else
    private(set) var pageRows = defaultPages.map { Row(id: $0, visible: true) }
        + [QuickModule.sync, .input].map { Row(id: $0.page, visible: false) }
#endif
    private(set) var controlRows = ["proxy", "tun"].map { Row(id: $0, visible: true) }
    var pages: [Int] { pageRows.filter(\.visible).map(\.id) }
    var controls: [String] { controlRows.filter(\.visible).map(\.id) }
#if XINHU_TABLET
    var moreItems: [QuickModule] { [] }
#else
    var moreItems: [QuickModule] {
        pageRows.compactMap { $0.visible ? nil : QuickModule.pinned($0.id) } + [.local]
    }

#endif
    init(raw: String) {
        guard !raw.isEmpty, raw.utf8.count < 4096,
              let stored = try? JSONDecoder().decode(Self.self, from: Data(raw.utf8)),
              stored.controlRows.map(\.id).sorted() == controlRows.map(\.id),
              !stored.pages.isEmpty else { return }
#if XINHU_TABLET
        let ids = stored.pageRows.map(\.id).sorted()
        guard ids == Self.defaultPages || ids == Array(0...7) else { return }
        let supported = stored.pageRows.filter { Self.defaultPages.contains($0.id) }
        if supported.contains(where: { $0.visible }) { pageRows = supported }
        controlRows = stored.controlRows
#else
        guard stored.pageRows.map(\.id).sorted() == Array(Self.titles.indices) else { return }
        self = stored
#endif
    }

    /// Keep the current content selected when it changes levels.
    func restoreSelection(in defaults: UserDefaults) {
        let page = defaults.integer(forKey: "panel.page")
        let stored = defaults.string(forKey: QuickModule.preference).flatMap(QuickModule.init(rawValue:))
#if XINHU_TABLET
        let target = page == QuickModule.morePage ? (stored?.page ?? page) : page
        defaults.set(pages.contains(target) ? target : (pages.first ?? 0), forKey: "panel.page")
        if stored == nil { defaults.set(QuickModule.usage.rawValue, forKey: QuickModule.preference) }
#else
        if page == QuickModule.morePage, let stored, stored != .local, pages.contains(stored.page) {
            defaults.set(stored.page, forKey: "panel.page")
        } else if let item = QuickModule.pinned(page), moreItems.contains(item), pages.contains(QuickModule.morePage) {
            defaults.set(item.rawValue, forKey: QuickModule.preference)
            defaults.set(QuickModule.morePage, forKey: "panel.page")
            return
        }
        if let stored, !moreItems.contains(stored) {
            defaults.set(moreItems.first?.rawValue, forKey: QuickModule.preference)
        }
#endif
    }

    var raw: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(self) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    enum Edit: Equatable { case show(Bool), up, down }

    mutating func editPage(_ id: Int, _ edit: Edit) {
        Self.apply(edit, id: id, to: &pageRows, minimum: 1)
    }

    mutating func editControl(_ id: String, _ edit: Edit) {
        Self.apply(edit, id: id, to: &controlRows, minimum: 0)
    }

    private static func apply<ID>(_ edit: Edit, id: ID, to rows: inout [Row<ID>], minimum: Int) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        switch edit {
        case .show(let value):
            guard value || rows.filter(\.visible).count > minimum else { return }
            rows[index].visible = value
        case .up, .down:
            let target = index + (edit == .up ? -1 : 1)
            if rows.indices.contains(target) { rows.swapAt(index, target) }
        }
    }
}

struct QuickLayoutEditor: View {
    @Binding var raw: String
    @Binding var hideVerge: Bool
    @Binding var hideUsage: Bool
    let trayMessage: String
    let needsAccess: Bool
    let retryTray: () -> Void
    @State private var settingsUnavailable = false
    let done: () -> Void

    var body: some View {
        let layout = QuickLayout(raw: raw)
        let canRefresh = ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27 && (hideVerge || hideUsage)
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("自定义布局").font(.system(size: 15, weight: .semibold))
                Spacer()
                Button("重置布局") { raw = "" }
                    .disabled(layout == QuickLayout(raw: ""))
                Button("完成", action: done).buttonStyle(.borderedProminent)
            }
            section("一级开关", note: "仅调整显示，不切换代理", rows: layout.controlRows,
                    label: { $0 == "proxy" ? "系统代理" : "TUN 模式" }) { id, edit in
                var next = QuickLayout(raw: raw)
                next.editControl(id, edit)
                raw = next.raw
            }
            section("一级页面", note: "至少保留一个页面", rows: layout.pageRows,
                    required: layout.pages.count == 1, label: QuickLayout.title) { id, edit in
                var next = QuickLayout(raw: raw)
                next.editPage(id, edit)
                raw = next.raw
            }
            Text(QuickLayout.hiddenHint)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text("接管后隐藏原图标").font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Button("菜单栏设置…") {
                        guard let url = URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension") else { return }
                        settingsUnavailable = !NSWorkspace.shared.open(url)
                    }.buttonStyle(.link).font(.caption)
                }
                HStack(spacing: 12) {
                    Toggle("Clash Verge", isOn: $hideVerge)
                    Divider().frame(height: 17)
                    Toggle("CC Switch", isOn: $hideUsage)
                }
                .toggleStyle(.switch).controlSize(.small)
                .padding(.horizontal, 11).padding(.vertical, 8).frame(maxWidth: .infinity)
                .background(.primary.opacity(0.04), in: .rect(cornerRadius: 11))
                HStack {
                    Text("关闭开关或正常退出管理器时恢复原设置。")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if canRefresh || !trayMessage.isEmpty {
                        Button(trayMessage.isEmpty ? "刷新菜单栏" : "重试") {
                            settingsUnavailable = false
                            retryTray()
                        }
                        .controlSize(.small)
                        .help(canRefresh ? "重新应用图标设置，菜单栏可能短暂闪动。" : "重新应用图标设置。")
                    }
                }
                if needsAccess {
                    Button("完全磁盘访问权限…") {
                        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") else { return }
                        settingsUnavailable = !NSWorkspace.shared.open(url)
                    }.buttonStyle(.link)
                }
                if !trayMessage.isEmpty || settingsUnavailable {
                    Label(settingsUnavailable ? "请在系统设置中打开「菜单栏」。" : trayMessage,
                          systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }.frame(width: 352)
    }

    private func section<ID>(_ title: String, note: String, rows: [QuickLayout.Row<ID>],
                             required: Bool = false, label: @escaping (ID) -> String,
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
                            .toggleStyle(.checkbox).disabled(required && row.visible)
                        if let page = row.id as? Int, let item = QuickModule.pinned(page) {
                            if item == .verge { Text("Clash Verge").font(.caption).foregroundStyle(.secondary) }
                            if !row.visible {
                                Text(QuickLayout.hiddenDestination).font(.caption).foregroundStyle(.secondary)
                            }
                        }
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
