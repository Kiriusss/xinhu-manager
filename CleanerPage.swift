import SwiftUI
import AppKit

private func cleanerSize(_ bytes: Int64) -> String {
    bytes == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

@MainActor
final class CleanerModel: ObservableObject {
    @Published private(set) var report: CleanerReport?
    @Published private(set) var busy = false
    @Published var largeMode = false
    private(set) lazy var large = LargeFileModel { [weak self] value in self?.busy = value }
    @Published private(set) var stopping = false
    @Published private(set) var note = ""
    @Published private(set) var selected = Set<Int>()
    @Published private(set) var selectedBytes: Int64 = 0
    @Published private(set) var rows: [CleanerItem] = []
    @Published private(set) var groups: [CleanerUsage] = []
    @Published var kind: CleanerKind? { didSet { filter() } }
    @Published var search = "" { didSet { filter() } }
    @Published var showUsage = false
    @Published var sort = [KeyPathComparator(\CleanerItem.bytes, order: .reverse)] { didSet { filter() } }
    @Published var groupSort = [KeyPathComparator(\CleanerUsage.bytes, order: .reverse)] { didSet { filter() } }
    private(set) var summary: [CleanerKind: (count: Int, bytes: Int64)] = [:]
    private(set) var cachedBytes: Int64 = 0
    private var job: Task<Void, Never>?
    private var generation = 0
    private let engine: CleanerEngine

    #if CLEANER_TESTING
    init(engine: CleanerEngine) { self.engine = engine }
    #else
    init() { engine = CleanerEngine() }
    #endif

    var chosen: [CleanerItem] { report?.items.filter { selected.contains($0.id) } ?? [] }

    private func filter() {
        guard let report else { rows = []; groups = []; return }
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        rows = report.items.filter { item in
            (kind == nil || kind == item.kind) && (q.isEmpty || item.path.localizedCaseInsensitiveContains(q))
        }.sorted(using: sort)
        groups = report.usage.filter { q.isEmpty || $0.name.localizedCaseInsensitiveContains(q) }.sorted(using: groupSort)
    }

    func choose(_ item: CleanerItem, _ value: Bool) {
        guard !busy else { return }
        if value {
            if selected.insert(item.id).inserted { selectedBytes += item.bytes }
        } else if selected.remove(item.id) != nil { selectedBytes -= item.bytes }
    }

    func chooseVisible() {
        guard !busy else { return }
        selected.formUnion(rows.map(\.id))
        selectedBytes = chosen.reduce(0) { $0 + $1.bytes }
    }

    func clear() { selected.removeAll(); selectedBytes = 0 }

    func cancel() {
        guard busy else { return }
        if large.busy { large.cancel(); return }
        stopping = true
        job?.cancel()
    }

    private func begin(moving: Bool) -> CleanerEngine.Progress {
        busy = true
        stopping = false
        generation += 1
        let token = generation
        note = moving ? "正在复核并移入废纸篓…" : "正在读取文件元数据…"
        return { [weak self] kind, value, count in
            Task { @MainActor [weak self] in
                guard let self, self.busy, self.generation == token else { return }
                self.note = moving ? "已处理 \(value) / \(count) 项" :
                    "\(kind.title)  ·  已检查 \(value.formatted()) 项，找到 \(count.formatted()) 个候选文件"
            }
        }
    }

    func scan(expanded: Bool = false) {
        guard !largeMode, !busy else { return }
        let progress = begin(moving: false)
        report = nil
        clear()
        summary = [:]
        cachedBytes = 0
        kind = nil
        search = ""
        showUsage = false
        let engine = engine
        job = Task.detached(priority: .utility) { [weak self] in
            guard let result = try? engine.scan(expanded: expanded, progress: progress) else {
                await self?.finish(nil, message: "已停止扫描")
                return
            }
            let size = cleanerSize(result.items.reduce(0) { $0 + $1.bytes })
            let note = "已检查 \(result.visited.formatted()) 项  ·  \(result.items.count.formatted()) 个候选文件，\(size)"
            await self?.finish(result, message: note)
        }
    }

    func move() {
        guard !largeMode, !busy, !selected.isEmpty else { return }
        let files = chosen
        let progress = begin(moving: true)
        let engine = engine
        job = Task.detached(priority: .utility) { [weak self] in
            let result = engine.move(files, progress: progress)
            await self?.completeMove(result)
        }
    }

    private func completeMove(_ result: CleanerResult) {
        var next = report
        next?.removeMoved(result.moved)
        var text = result.cancelled ? "已停止  ·  " : ""
        text += "已移入废纸篓 \(result.moved.count) 项，\(cleanerSize(result.bytes))"
        if result.skipped > 0 { text += "  ·  复核跳过 \(result.skipped) 项" }
        if result.failed > 0 { text += "  ·  移入失败 \(result.failed) 项" }
        finish(next, message: text)
    }

    private func finish(_ report: CleanerReport?, message: String) {
        self.report = report
        clear()
        summary = [:]
        for file in report?.items ?? [] {
            summary[file.kind, default: (0, 0)].count += 1
            summary[file.kind, default: (0, 0)].bytes += file.bytes
        }
        cachedBytes = report?.usage.reduce(0) { $0 + $1.bytes } ?? 0
        filter()
        job = nil
        stopping = false
        busy = false
        note = message
    }

    func reveal(_ item: CleanerItem) {
        guard engine.isCurrent(item) else { note = "文件状态已改变，请重新扫描。"; return }
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    func reveal(_ group: CleanerUsage) {
        guard engine.isCurrent(group) else { note = "目录已改变，请重新扫描。"; return }
        NSWorkspace.shared.activateFileViewerSelecting([group.url])
    }
}

struct CleanerPage: View {
    @ObservedObject var model: CleanerModel
    var blocked = false
    @State private var confirm = false

    @State private var showDiagnostics = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Text("空间清理").font(.system(size: 25, weight: .semibold))
                Picker("分析类型", selection: $model.largeMode) {
                    Text("垃圾文件").tag(false)
                    Text("大文件分析").tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 202).disabled(model.busy)
                Spacer(minLength: 0)
                if !model.largeMode {
                    if model.busy {
                        ProgressView().controlSize(.small)
                        Button(model.stopping ? "正在停止" : "停止", action: model.cancel).disabled(model.stopping)
                    } else {
                        if model.report?.canExpand == true {
                            Button("扩大扫描范围") { model.scan(expanded: true) }.disabled(blocked)
                                .help("重新扫描，每类最多检查 50 万项，列出 2 万个候选文件。")
                        }
                        Button { model.scan() } label: {
                            Label(model.report == nil ? "开始分析" : "重新分析", systemImage: "arrow.clockwise")
                        }.buttonStyle(.borderedProminent).tint(FoxStyle.accent).disabled(blocked)
                    }
                }
            }
            if model.largeMode {
                LargeFilePage(model: model.large, blocked: blocked)
            } else {
                status
                if model.report != nil {
                    statistics
                    tools
                    if model.showUsage {
                        usage
                        Text("仅统计缓存目录中已扫描的普通文件，包含无扩展名文件。文件夹仅供查看。")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        candidates
                        selection
                    }
                } else {
                    introduction
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(24)
        .sheet(isPresented: $confirm) { review }
        .sheet(isPresented: $showDiagnostics) {
            if let r = model.report {
                ScanDetails(title: "垃圾文件扫描范围",
                            summary: "检查 \(r.visited.formatted()) 项，列出 \(r.items.count.formatted()) 个候选文件。\n无法访问 \(r.inaccessible) 处（权限不足 \(r.denied)，其他不可用 \(r.unavailable)），按策略跳过 \(r.policySkipped) 处。" +
                                (r.limited ? "\n触及扫描限制，下方列出每类限制首次出现的位置。" : ""),
                            guidance: (r.canExpand ? "点击「扩大扫描范围」可重新扫描，每类最多检查 50 万项、列出 2 万个候选。扩大范围不会改变访问权限。" : "") +
                                "可在「大文件分析」中单独选择目录。权限不足时请在系统设置的「隐私与安全性」中检查授权。",
                            issues: r.diagnostics, omitted: r.suppressedDiagnostics)
            }
        }
    }

    private var status: some View {
        HStack(spacing: 8) {
            Text(blocked ? "测试进行中，结束后可以分析和清理。" :
                    model.note.isEmpty ? "按需分析文件占用。确认前不会移动任何文件。" : model.note)
                .lineLimit(2).help(model.note)
            Spacer(minLength: 0)
            if let r = model.report {
                if r.limited || r.inaccessible > 0 {
                    Text("部分结果" + (r.inaccessible > 0 ? " · 未访问 \(r.inaccessible) 处" : "") + (r.limited ? " · 已触限" : ""))
                        .foregroundStyle(FoxStyle.gold).fixedSize()
                }
                Button("扫描详情") { showDiagnostics = true }.fixedSize()
            }
        }.foregroundStyle(.secondary).font(.system(size: 12.5))
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            ForEach(CleanerKind.allCases, id: \.self) { k in
                HStack(spacing: 14) {
                    Image(systemName: k.symbol).font(.system(size: 21, weight: .medium))
                        .foregroundStyle(k == .log ? FoxStyle.gold : FoxStyle.accent).frame(width: 32)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(k.title).font(.headline)
                        Text(k.location).foregroundStyle(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 5) {
                        Text("\(k.days) 天未使用")
                        Text(k.formats).foregroundStyle(.secondary).font(.callout)
                    }
                }.padding(.vertical, 16)
                Divider()
            }
            Spacer(minLength: 10)
            Label("仅在本机分析", systemImage: "lock.shield").font(.headline)
            Text("缓存目录按应用汇总实际占用。清理候选仅限指定格式，且访问和修改时间都已超过上列期限。手动勾选后可逐项核对，移入废纸篓的文件仍会占用磁盘空间。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.top, 7)
        }
    }

    private var statistics: some View {
        HStack(spacing: 10) {
            ForEach(CleanerKind.allCases, id: \.self) { k in
                let entry = model.summary[k]
                let picked = !model.showUsage && model.kind == k
                Button {
                    model.showUsage = false
                    model.kind = picked ? nil : k
                } label: {
                    VStack(alignment: .leading, spacing: 7) {
                        Label(k.title, systemImage: k.symbol)
                            .foregroundStyle(picked ? FoxStyle.accent : Color.secondary)
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(cleanerSize(entry?.bytes ?? 0)).font(.system(size: 20, weight: .semibold, design: .rounded))
                            Text("\(entry?.count ?? 0) 项").foregroundStyle(.secondary).font(.caption)
                        }.lineLimit(1).minimumScaleFactor(0.78)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    .background(picked ? FoxStyle.accent.opacity(0.09) : Color.primary.opacity(0.045),
                                in: RoundedRectangle(cornerRadius: 12))
                }.buttonStyle(.plain).help("筛选\(k.title)，再次点击显示全部候选文件")
            }
        }.disabled(model.busy)
    }

    private var tools: some View {
        HStack {
            Picker("视图", selection: $model.showUsage) {
                Text("候选文件").tag(false)
                Text("缓存占用").tag(true)
            }.pickerStyle(.segmented).labelsHidden().frame(width: 195)
            if model.showUsage {
                Text("总计 " + cleanerSize(model.cachedBytes)).foregroundStyle(.secondary)
            } else {
                Text("\(model.kind?.title ?? "全部") · \(model.rows.count) 项").foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            TextField(model.showUsage ? "搜索目录" : "搜索文件或路径", text: $model.search)
                .textFieldStyle(.roundedBorder).frame(width: 176)
            if !model.search.isEmpty {
                Button { model.search = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).accessibilityLabel("清空搜索")
            }
        }.disabled(model.busy).onChange(of: model.showUsage) { model.search = "" }
    }

    @ViewBuilder private var usage: some View {
        if model.groups.isEmpty {
            empty("未找到匹配的缓存目录")
        } else {
            Table(model.groups, sortOrder: $model.groupSort) {
                TableColumn("缓存目录", value: \.name) { row in
                    Text(verbatim: row.name).lineLimit(1).truncationMode(.middle).help(row.id)
                }
                TableColumn("文件数", value: \.files) { row in
                    Text(row.files.formatted()).monospacedDigit()
                }.width(75)
                TableColumn("磁盘占用", value: \.bytes) { row in
                    HStack(spacing: 8) {
                        ProgressView(value: Double(row.bytes) / Double(max(1, model.cachedBytes)))
                            .tint(FoxStyle.gold).frame(width: 70)
                        Text(cleanerSize(row.bytes)).monospacedDigit()
                    }
                }.width(160)
                TableColumn("") { row in finder { model.reveal(row) } }.width(28)
            }.disabled(model.busy)
        }
    }

    @ViewBuilder private var candidates: some View {
        if model.rows.isEmpty {
            empty(model.search.isEmpty && model.kind == nil ? "已检查的范围内未发现符合条件的文件" : "未找到匹配的文件")
        } else {
            Table(model.rows, sortOrder: $model.sort) {
                TableColumn("") { item in
                    Toggle("选取", isOn: Binding(get: { model.selected.contains(item.id) },
                                                set: { model.choose(item, $0) }))
                        .toggleStyle(.checkbox).labelsHidden().accessibilityLabel("选取 " + item.name)
                }.width(24)
                TableColumn("文件与位置", value: \.name) { item in
                    fileLabel(item)
                }
                TableColumn("修改日期", value: \.date) { item in
                    Text(item.date, format: .dateTime.year().month(.twoDigits).day()).font(.callout)
                }.width(112)
                TableColumn("占用", value: \.bytes) { item in
                    Text(cleanerSize(item.bytes)).monospacedDigit()
                        .help("逻辑大小 " + cleanerSize(item.logicalBytes))
                }.width(93)
                TableColumn("") { item in finder { model.reveal(item) } }.width(28)
            }.environment(\.defaultMinListRowHeight, 45).disabled(model.busy)
        }
    }

    private func fileLabel(_ item: CleanerItem) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: item.name).lineLimit(1).truncationMode(.middle)
            Text(verbatim: item.path).font(.caption).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
        }.help(item.path)
    }

    private func finder(_ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "magnifyingglass") }
            .buttonStyle(.borderless).help("在访达中显示").accessibilityLabel("在访达中显示")
    }

    private func empty(_ message: String) -> some View {
        Text(message).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var selection: some View {
        HStack(spacing: 12) {
            Button("选中当前列表", action: model.chooseVisible).disabled(model.rows.isEmpty)
            Button("清空", action: model.clear).disabled(model.selected.isEmpty)
            Spacer()
            Text("共选 \(model.selected.count) 项 · \(cleanerSize(model.selectedBytes))")
                .lineLimit(1).minimumScaleFactor(0.75).monospacedDigit()
            Button("核对并清理…") { confirm = true }
                .buttonStyle(.borderedProminent).tint(FoxStyle.accent)
                .disabled(model.selected.isEmpty || blocked)
        }.disabled(model.busy)
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("确认移入废纸篓？").font(.title2.bold())
            Text("请核对所有分类下的勾选项。移动前会再次检查并跳过已变化的文件。文件可从废纸篓放回，清倒废纸篓后才可能释放空间。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            List(model.chosen) { file in
                HStack {
                    Button {
                        model.choose(file, false)
                    } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .accessibilityLabel("取消选取 " + file.name).help("取消选取")
                    fileLabel(file)
                    Spacer()
                    Text(cleanerSize(file.bytes)).monospacedDigit()
                    finder { model.reveal(file) }
                }.padding(.vertical, 3)
            }.frame(height: 210)
            HStack {
                Text("\(model.selected.count) 项 · \(cleanerSize(model.selectedBytes))").monospacedDigit()
                Spacer()
                Button("取消") { confirm = false }.keyboardShortcut(.cancelAction)
                Button("移入废纸篓", role: .destructive) {
                    guard !blocked, !model.busy else { return }
                    confirm = false
                    model.move()
                }.disabled(model.selected.isEmpty || blocked || model.busy)
            }
        }.frame(width: 475).padding(22)
    }
}
