import AppKit
import SwiftUI

/// Keep missing counters below valid ones in both sort directions. A PID
/// remains a tie breaker only; row identity also includes process birth.
private struct ProcessColumnSort: SortComparator {
    let resource: ResourceOrder?
    var order: SortOrder = .reverse

    func compare(_ lhs: LiveProcess, _ rhs: LiveProcess) -> ComparisonResult {
        let result: ComparisonResult
        if let resource {
            switch (lhs.amount(resource), rhs.amount(resource)) {
            case (nil, .some): return .orderedDescending
            case (.some, nil): return .orderedAscending
            case (nil, nil): result = .orderedSame
            case let (x?, y?): result = x == y ? .orderedSame : x < y ? .orderedAscending : .orderedDescending
            }
        } else {
            result = lhs.item.name.localizedStandardCompare(rhs.item.name)
        }
        if result == .orderedSame {
            if lhs.item.pid == rhs.item.pid { return .orderedSame }
            return lhs.item.pid < rhs.item.pid ? .orderedAscending : .orderedDescending
        }
        if order == .forward { return result }
        return result == .orderedAscending ? .orderedDescending : .orderedAscending
    }
}

/// Owned by the visible page, shared with the selected process sheet. The
/// sheet requests endpoints for its one live process through ProcessDetails.
@MainActor private final class DesktopProcessFeed: ObservableObject {
    @Published private(set) var rows: [LiveProcess] = []
    @Published private(set) var issue: String?
    @Published private(set) var time: Date?
    @Published private(set) var ready = false

    func sample() async {
        let meter = ProcessMeter()
        let network = NetworkMeter()
        var first = true
        while !Task.isCancelled {
            async let counters = meter.sample()
            async let net = network.sample()
            let (items, traffic) = await (counters, net)
            let warning = await network.issue
            guard !Task.isCancelled else { return }
            rows = items.map { item in
                let usage = traffic[item.pid]
                return LiveProcess(item: item, net: usage?.startMicros == item.startMicros ? usage : nil)
            }
            time = Date()
            issue = warning
            ready = !first
            do { try await Task.sleep(for: .milliseconds(first ? 850 : 2_000), tolerance: .milliseconds(100)) }
            catch { return }
            first = false
        }
    }
}

struct DesktopProcesses: View {
    @StateObject private var feed = DesktopProcessFeed()
    @State private var paused = false
    @State private var query = ""
    @State private var filter = 0
    @State private var selection: String?
    @State private var detail: ProcessRow?
    @State private var sort = [ProcessColumnSort(resource: .cpu)]
    @State private var launchFailed = false

    private var visible: [LiveProcess] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = sort.first ?? ProcessColumnSort(resource: .cpu)
        return feed.rows.filter { row in
            if filter == 1 && row.net == nil { return false }
            if filter == 2 && !row.item.canQuit { return false }
            return term.isEmpty || row.item.name.localizedCaseInsensitiveContains(term)
                || String(row.item.pid).contains(term)
        }.sorted(using: key)
    }
    private var detailLabel: String { paused ? "恢复并查看详情" : "进程详情" }
    private var status: String {
        guard let time = feed.time else { return "正在读取进程…" }
        let when = time.formatted(date: .omitted, time: .standard)
        let note = paused ? "已暂停" : feed.ready ? "每 2 秒更新" : "正在测量速率"
        return "\(feed.rows.count) 个进程  ·  \(note)  ·  \(when)"
    }

    var body: some View {
        let rows = visible
        VStack(alignment: .leading, spacing: 16) {
            CenterTitle("进程管理", status) {
                Button { paused.toggle() } label: {
                    Label(paused ? "继续" : "暂停", systemImage: paused ? "play.fill" : "pause.fill")
                }.disabled(feed.time == nil)
                Button {
                    let app = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
                    launchFailed = !NSWorkspace.shared.open(app)
                } label: { Label("活动监视器", systemImage: "arrow.up.forward.app") }
            }
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索进程名或 PID", text: $query).textFieldStyle(.plain)
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).accessibilityLabel("清空搜索")
                    }
                }.padding(.horizontal, 9).frame(maxWidth: 265, minHeight: 28)
                    .background(.primary.opacity(0.055), in: .rect(cornerRadius: 8))
                Picker("范围", selection: $filter) {
                    Text("全部").tag(0)
                    Text("有网络统计").tag(1)
                    Text("可退出应用").tag(2)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer(minLength: 0)
                Button(detailLabel) { inspect(selection) }
                    .disabled(!rows.contains { $0.id == selection })
            }
            if let issue = feed.issue {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
            }
            if !rows.isEmpty {
                table(rows)
            } else if feed.time == nil {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text(feed.rows.isEmpty ? "暂时无法读取进程" : "没有符合条件的进程")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Text("单核满载为 100%   ·   * 驻留内存   ·   网络含回环流量   ·   — 暂无可用统计")
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text("\(rows.count) 项").foregroundStyle(FoxStyle.accent).monospacedDigit()
            }.font(.system(size: 11.5))
        }
        .padding(26)
        .task(id: paused) { if !paused { await feed.sample() } }
        .sheet(item: $detail) { item in DesktopProcessSheet(feed: feed, original: item) }
        .alert("无法打开活动监视器", isPresented: $launchFailed) { Button("好") {} }
    }

    private func inspect(_ id: String?) {
        guard let row = feed.rows.first(where: { $0.id == id }) else { return }
        paused = false
        selection = row.id
        detail = row.item
    }

    private func table(_ rows: [LiveProcess]) -> some View {
        Table(rows, selection: $selection, sortOrder: $sort) {
            TableColumn("进程", sortUsing: ProcessColumnSort(resource: nil, order: .forward)) { row in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: row.item.name).fontWeight(.medium).truncationMode(.middle)
                    Text(verbatim: "PID \(row.item.pid) · \(row.item.user)")
                        .font(.system(size: 10.5)).foregroundStyle(.secondary).monospacedDigit()
                }.lineLimit(1).padding(.vertical, 3).help(row.item.name + " · 双击查看进程及网络连接")
            }.width(min: 110, ideal: 120)
            column(.cpu, "CPU")
            column(.memory, "内存")
            column(.read, "磁盘读取")
            column(.write, "磁盘写入")
            column(.receive, "网络下载")
            column(.send, "网络上传")
        }
        .environment(\.defaultMinListRowHeight, 45)
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first { Button(detailLabel) { inspect(id) } }
        } primaryAction: { ids in inspect(ids.first) }
    }

    private func column(_ key: ResourceOrder, _ title: String) -> some TableColumnContent<LiveProcess, ProcessColumnSort> {
        TableColumn(title, sortUsing: ProcessColumnSort(resource: key)) { row in
            let resident = key == .memory && !row.item.memoryIsFootprint
            Text(row.text(key) + (resident ? "*" : ""))
                .font(.system(size: 12)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.8)
                .foregroundStyle(row.amount(key) == nil ? .tertiary : .primary)
                .help(resident ? "系统未提供物理占用，显示驻留内存" : key.menuLabel)
        }.width(min: key == .cpu ? 47 : 60, ideal: key == .cpu ? 52 : 67).alignment(.numeric)
    }
}

private struct DesktopProcessSheet: View {
    @ObservedObject var feed: DesktopProcessFeed
    let original: ProcessRow
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Text(verbatim: original.name).font(.title2.bold()).lineLimit(1).truncationMode(.middle)
                Text(verbatim: "PID \(original.pid)").monospacedDigit().foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            if let row = feed.rows.first(where: { $0.id == original.id }) {
                ProcessDetails(process: row, active: true, issue: feed.issue).id(original.id)
            } else {
                Text("进程已结束或暂时不可见").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 370)
            }
        }.padding(24).frame(width: 500)
    }
}
