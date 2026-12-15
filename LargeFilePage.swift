import AppKit
import SwiftUI

private func largeSize(_ bytes: some BinaryInteger) -> String {
    let units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB", "ZiB", "YiB"]
    var value = Double(bytes)
    var unit = 0
    while value >= 1024 && unit < units.count - 1 {
        value /= 1024
        unit += 1
    }
    return value.formatted(.number.precision(.fractionLength(0...2))) + " " + units[unit]
}

@MainActor
final class LargeFileModel: ObservableObject {
    enum State { case idle, scanning, pausing, paused, stopping }
    @Published private(set) var state = State.idle
    @Published private(set) var report: LargeFileReport?
    @Published private(set) var rows: [LargeFileItem] = []
    @Published private(set) var folder: URL
    @Published private(set) var thresholdMB = 100
    @Published private(set) var includeHidden = false
    @Published private(set) var status = ""
    @Published var search = "" { didSet { filter() } }
    @Published var type: LargeFileType? { didSet { filter() } }
    @Published var sort = [KeyPathComparator(\LargeFileItem.logicalBytes, order:.reverse)] {
        didSet { filter() }
    }
    private var cursor: LargeFileScan?
    private var worker: Task<Void,Never>?
    private var filterJob: Task<Void,Never>?
    private let onBusy: (Bool) -> Void
    var busy: Bool { state != .idle }
    var showingRows: Bool { state == .paused || state == .idle }
    var thresholdName: String { Self.thresholdName(thresholdMB) }
    static func thresholdName(_ mb: Int) -> String {
        mb >= 1024 ? "\(mb / 1024) GiB" : "\(mb) MiB"
    }
    init(onBusy: @escaping (Bool) -> Void = { _ in }) {
        folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads",isDirectory:true)
        self.onBusy = onBusy
    }
    func configure(folder: URL? = nil, thresholdMB: Int? = nil, includeHidden: Bool? = nil) {
        guard !busy else { return }
        if let folder { self.folder = folder }
        if let thresholdMB, (1...102_400).contains(thresholdMB) { self.thresholdMB = thresholdMB }
        if let includeHidden { self.includeHidden = includeHidden }
        clear()
    }
    private func clear() {
        filterJob?.cancel()
        report = nil
        rows = []
        status = ""
        type = nil
        search = ""
    }
    private func filter() {
        filterJob?.cancel()
        guard let items = report?.items else { return }
        let query = search.trimmingCharacters(in:.whitespacesAndNewlines)
        let category = type, order = sort
        if category == nil && query.isEmpty && order.first?.keyPath == \LargeFileItem.logicalBytes
            && order.first?.order == .reverse && order.count == 1 {
            rows = items
            return
        }
        filterJob = Task.detached(priority:.userInitiated) { [weak self] in
            if !query.isEmpty {
                do { try await Task.sleep(for:.milliseconds(100)) } catch { return }
            }
            var matches = [LargeFileItem]()
            for file in items {
                if Task.isCancelled { return }
                guard category == nil || file.type == category else { continue }
                if query.isEmpty || file.path.localizedCaseInsensitiveContains(query) { matches.append(file) }
            }
            let sorted = matches.sorted(using:order)
            await self?.apply(sorted)
        }
    }
    private func apply(_ results:[LargeFileItem]) {
        if !Task.isCancelled { rows = results }
    }

    func start() {
        guard !busy else { return }
        clear()
        let scan = LargeFileScan(root:folder, threshold:Int64(thresholdMB)*1_048_576,
                                 includeHidden:includeHidden)
        cursor = scan
        status = "正在读取文件元数据…"
        onBusy(true)
        run(scan)
    }
    private func run(_ scan: LargeFileScan) {
        state = .scanning
        worker = Task(priority:.utility) {
            var last = ContinuousClock.now
            while !Task.isCancelled {
                let done = await scan.advance()
                if done { break }
                if state == .pausing {
                    let result = await scan.snapshot()
                    if Task.isCancelled { break }
                    state = .paused
                    publish(result)
                    worker = nil
                    return
                }
                if ContinuousClock.now - last > .milliseconds(180) {
                    let p = await scan.progress()
                    status = "已检查 \(p.visited.formatted()) 项  ·  命中 \(p.matches.formatted()) 个  ·  未覆盖 \(p.skipped) 处"
                    last = .now
                }
            }
            let result = await scan.stop()
            finish(result)
        }
    }
    private func publish(_ result: LargeFileReport) {
        report = result
        let prefix = state == .paused ? "已暂停  ·  " : (result.stopped ? "已停止  ·  " : "")
        status = prefix + "已检查 " + result.visited.formatted() + " 项"
        filter()
    }
    private func finish(_ result: LargeFileReport) {
        state = .idle
        cursor = nil
        worker = nil
        publish(result)
        onBusy(false)
    }
    func pause() {
        if state == .scanning { state = .pausing }
    }
    func resume() {
        guard state == .paused, let cursor else { return }
        status = "正在继续扫描…"
        run(cursor)
    }
    func cancel() {
        guard busy, state != .stopping, let cursor else { return }
        state = .stopping
        if let worker { worker.cancel() }
        else { worker = Task { finish(await cursor.stop()) } }
    }
    func reveal(_ file: LargeFileItem) {
        guard file.isCurrent() else {
            status = "文件已变化或无法访问，请重新分析。"
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath:file.path)])
    }
}

struct ScanDetails: View {
    let title: String
    let summary: String
    let guidance: String
    let issues: [String]
    let omitted: Int
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        let filtered = issues.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }
        VStack(alignment:.leading,spacing:13) {
            Text(title).font(.title2.bold())
            Text(verbatim:summary).font(.callout).textSelection(.enabled).lineLimit(6).truncationMode(.middle).fixedSize(horizontal:false,vertical:true)
            TextField("搜索路径或原因",text:$search).textFieldStyle(.roundedBorder)
            ScrollView {
                LazyVStack(alignment:.leading,spacing:8) {
                    if filtered.isEmpty {
                        Text(issues.isEmpty ? "没有需要列出的路径" : "没有匹配项").foregroundStyle(.secondary)
                    }
                    ForEach(filtered.indices,id:\.self) { i in
                        Text(verbatim:filtered[i]).font(.callout).lineSpacing(3)
                            .textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
                        Divider()
                    }
                }.padding(10)
            }.frame(height:215).background(.primary.opacity(0.04),in:.rect(cornerRadius:9))
            if omitted > 0 { Text("另有 \(omitted) 条明细未保留，已计入统计。").font(.caption) }
            Text(guidance).foregroundStyle(.secondary).font(.callout).fixedSize(horizontal:false,vertical:true)
            HStack {
                Text("显示 \(filtered.count) 条").foregroundStyle(.secondary)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width:558)
    }
}

struct LargeFilePage: View {
    @ObservedObject var model: LargeFileModel
    let blocked: Bool
    @State private var details = false
    private var pathLabel: String {
        let path = model.folder.path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path == home ? "~" : (path.hasPrefix(home+"/") ? "~" + path.dropFirst(home.count) : path)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            HStack(spacing:10) {
                scope
                Picker("大小至少",selection:Binding(get:{ model.thresholdMB },set:{ model.configure(thresholdMB:$0) })) {
                    ForEach([10,50,100,250,500,1024,2048,5120,10240],id:\.self) { mb in
                        Text(LargeFileModel.thresholdName(mb)).tag(mb)
                    }
                }.frame(width:150).disabled(model.busy)
                Toggle("含隐藏项",isOn:Binding(get:{ model.includeHidden },set:{ model.configure(includeHidden:$0) }))
                    .toggleStyle(.checkbox).fixedSize().disabled(model.busy)
                Spacer(minLength:0)
                actions
            }
            HStack(spacing:7) {
                Image(systemName:"folder").foregroundStyle(.secondary)
                Text(verbatim:pathLabel).lineLimit(1).truncationMode(.middle).help(model.folder.path)
                Spacer()
                Label("只读分析",systemImage:"lock").fixedSize()
            }.foregroundStyle(.secondary).font(.callout)
            Divider()
            if let report = model.report, model.showingRows {
                result(report)
            } else if model.busy {
                VStack(spacing:14) {
                    ProgressView().controlSize(.regular)
                    Text(model.state == .stopping ? "正在停止…" : model.status).monospacedDigit()
                    Text("暂停可查看已找到的文件，继续时从当前位置接着扫描。").font(.callout).foregroundStyle(.secondary)
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            } else {
                introduction
            }
            if blocked { Text("性能测试正在运行，结束后可开始新的分析。").foregroundStyle(.secondary) }
        }
        .sheet(isPresented:$details) {
            if let r = model.report {
                ScanDetails(title:"大文件扫描范围",summary:summary(r),
                            guidance:"可在「选择文件夹」中单独选择未覆盖的目录再分析。权限不足时，可在系统设置的「隐私与安全性」中检查「文件与文件夹」授权。其他卷请单独选择，云端占位项待下载后再分析。",
                            issues:r.issues,omitted:r.unlistedIssues)
            }
        }
    }

    private var scope: some View {
        Menu {
            Button("选择文件夹…",action:choose)
            Divider()
            ForEach([("下载","Downloads"),("桌面","Desktop"),("文稿","Documents"),
                     ("影片","Movies"),("图片","Pictures"),("音乐","Music"),("用户主目录","")],id:\.0) { title,component in
                Button(title) {
                    let home = FileManager.default.homeDirectoryForCurrentUser
                    model.configure(folder:component.isEmpty ? home : home.appendingPathComponent(component,isDirectory:true))
                }
            }
        } label: {
            Label("选择文件夹",systemImage:"folder.badge.gearshape")
        }.fixedSize().disabled(model.busy)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.title = "选择大文件分析范围"
        panel.prompt = "选择"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        panel.showsHiddenFiles = model.includeHidden
        if panel.runModal() == .OK, let url = panel.url { model.configure(folder:url) }
    }

    @ViewBuilder private var actions: some View {
        if model.busy {
            if model.state == .paused {
                Button("继续",action:model.resume).disabled(blocked)
            } else {
                Button("暂停",action:model.pause).disabled(model.state != .scanning)
            }
            Button("停止",action:model.cancel).disabled(model.state == .stopping)
        } else {
            Button { model.start() } label: {
                Label(model.report == nil ? "开始分析" : "重新分析",systemImage:"magnifyingglass")
            }.buttonStyle(.borderedProminent).tint(FoxStyle.accent).disabled(blocked)
        }
    }

    private var introduction: some View {
        VStack(spacing:16) {
            Spacer()
            Image(systemName:"doc.text.magnifyingglass").font(.system(size:34,weight:.light))
                .foregroundStyle(FoxStyle.accent).accessibilityHidden(true)
            Text("查找至少 \(model.thresholdName) 的文件").font(.title3.weight(.semibold))
            Text("按文件大小筛选，分别查看逻辑大小和磁盘占用。\n结果可搜索、排序和定位到访达，不会加入清理清单。")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(4)
            Spacer()
            Divider()
            Text("只读取所选目录中的本地文件元数据，跳过符号链接、其他卷和未下载的云端占位项。硬链接只计一次。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }

    private func summary(_ r: LargeFileReport) -> String {
        let mode = model.state == .paused ? "暂停中" : (r.stopped ? "已停止" : "本次扫描")
        return """
        \(mode) · \(model.folder.path)
        ≥ \(model.thresholdName) · \(model.includeHidden ? "含隐藏项" : "不含隐藏项") · 已检查 \(r.visited) 项，普通文件 \(r.files) 个
        无法访问 \(r.inaccessible) 处（权限不足 \(r.denied)，已变化 \(r.vanished)，其他 \(r.inaccessible - r.denied - r.vanished)），范围受限 \(r.limited) 处
        跳过隐藏项 \(r.hidden)、符号链接 \(r.links)、跨卷项 \(r.nonlocal)、云端占位项 \(r.placeholders)，去重硬链接 \(r.duplicates) 个
        """
    }

    @ViewBuilder private func result(_ r: LargeFileReport) -> some View {
        HStack(spacing:18) {
            metric("符合条件",r.matches.formatted()+" 个")
            metric("逻辑大小",largeSize(r.logicalBytes))
            metric("磁盘占用",largeSize(r.allocatedBytes))
        }
        HStack {
            Text(model.status).monospacedDigit().lineLimit(1)
            Spacer()
            let missed = r.inaccessible + r.limited
            if r.partial || model.state == .paused {
                Text(missed == 0 ? "部分结果" : "部分结果 · 未覆盖 \(missed) 处")
                    .foregroundStyle(FoxStyle.gold).fixedSize()
            }
            Button("扫描详情") { details = true }
        }.font(.callout)
        HStack {
            Picker("类型",selection:$model.type) {
                Text("全部类型").tag(nil as LargeFileType?)
                ForEach(LargeFileType.allCases,id:\.self) { t in Text(t.rawValue).tag(Optional(t)) }
            }.frame(width:170).labelsHidden()
            Text("列表 \(model.rows.count.formatted()) 项").foregroundStyle(.secondary).fixedSize()
            Spacer()
            TextField("搜索文件名或路径",text:$model.search).textFieldStyle(.roundedBorder).frame(width:208)
        }
        if !model.rows.isEmpty {
            Table(model.rows,sortOrder:$model.sort) {
                TableColumn("文件与位置",value:\.name) { file in
                    VStack(alignment:.leading,spacing:3) {
                        Text(verbatim:file.name).lineLimit(1).truncationMode(.middle)
                        Text(verbatim:file.path).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary).font(.caption)
                    }.help(file.path)
                }.width(min:155,ideal:206)
                TableColumn("修改日期",value:\.date) { file in
                    Text(file.date,format:.dateTime.year().month(.twoDigits).day()).font(.callout)
                }.width(100)
                TableColumn("文件大小",value:\.logicalBytes) { file in
                    Text(largeSize(file.logicalBytes)).monospacedDigit().help("\(file.logicalBytes) 字节")
                }.width(95).alignment(.numeric)
                TableColumn("磁盘占用",value:\.allocatedBytes) { file in
                    Text(largeSize(file.allocatedBytes)).monospacedDigit().help("\(file.allocatedBytes) 字节")
                }.width(95).alignment(.numeric)
                TableColumn("") { file in
                    Button { model.reveal(file) } label: { Image(systemName:"magnifyingglass") }
                        .buttonStyle(.borderless).help("在访达中显示").accessibilityLabel("在访达中显示 " + file.name)
                }.width(27)
            }.environment(\.defaultMinListRowHeight,46)
        } else {
            Text(r.matches > 0 ? "当前筛选没有匹配项" :
                    (r.partial && r.visited == 0 ? "没有可供分析的结果，请查看扫描详情。" : "已检查的范围内未发现符合条件的文件"))
                .foregroundStyle(.secondary).frame(maxWidth:.infinity,maxHeight:.infinity)
        }
        if r.truncated {
            Text("列表仅保留最大的 \(r.items.count.formatted()) 个文件，筛选与搜索仅作用于列表。上方总数与大小包含全部已命中项。")
                .foregroundStyle(FoxStyle.gold).font(.callout)
        }
        Text("占用按已分配磁盘块估算，稀疏文件、压缩或 APFS 共享块会影响实际可释放空间。")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
    }
    private func metric(_ name:String,_ value:String) -> some View {
        VStack(alignment:.leading,spacing:5) {
            Text(name).foregroundStyle(.secondary).font(.callout)
            Text(value).font(.system(size:21,weight:.semibold,design:.rounded)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.8)
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
}
