import AppKit
import SwiftUI

enum ResourceOrder: Int, CaseIterable, Hashable, Sendable {
    case cpu, memory, receive, send, read, write
    var menuLabel: String { ["CPU 占用","内存占用","网络下载","网络上传","磁盘读取","磁盘写入"][rawValue] }
    var label: String { ["CPU","内存","下载","上传","读取","写入"][rawValue] }
    var group: Int { rawValue / 2 }
    var hint: String {
        switch group {
        case 0: "单核满载为 100% · 受限进程使用驻留内存"
        case 1: "含回环流量 · 点按进程查看连接"
        default: "按采样间隔计算 · 无权限的数值显示为横线"
        }
    }
}

private func byteLabel(_ bytes: UInt64?) -> String {
    guard let bytes else { return "—" }
    var n = Double(bytes), k = 0
    let units = ["B","KiB","MiB","GiB","TiB"]
    while n >= 1024, k < units.count-1 { n /= 1024; k += 1 }
    return String(format: n >= 100 || k == 0 ? "%.0f" : "%.1f", n) + " " + units[k]
}

struct LiveProcess: Identifiable, Sendable {
    let item: ProcessRow
    let net: ProcessTraffic?
    var id: String { item.id }
    func amount(_ order: ResourceOrder) -> Double? {
        switch order {
        case .cpu: item.cpu
        case .memory: Double(item.memory)
        case .receive: net?.downBps
        case .send: net?.upBps
        case .read: item.readBps
        case .write: item.writeBps
        }
    }
    func text(_ order: ResourceOrder) -> String {
        switch order {
        case .cpu: item.cpu.map { String(format: "%.1f%%", $0) } ?? "—"
        case .memory: byteLabel(item.memory)
        default: speedText(amount(order))
        }
    }
    static func ordered(_ rows: [Self], by order: ResourceOrder, filter: String) -> [Self] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        return rows.filter { row in
            if order.group == 1 && row.net == nil { return false }
            return query.isEmpty || row.item.name.localizedCaseInsensitiveContains(query)
                || String(row.item.pid).contains(query)
        }.sorted { a,b in
            let x = a.amount(order) ?? -1, y = b.amount(order) ?? -1
            if x != y { return x > y }
            if order.group == 1 {
                let aBytes = order == .receive ? a.net?.received : a.net?.sent
                let bBytes = order == .receive ? b.net?.received : b.net?.sent
                if let aBytes, let bBytes, aBytes != bBytes { return aBytes > bBytes }
            }
            if a.item.memory != b.item.memory { return a.item.memory > b.item.memory }
            return a.item.pid < b.item.pid
        }
    }
}

// Keep the process list and endpoints in this view only. No timer is owned by
// the status strip. Reopening starts with a fresh pair of counter snapshots.
@MainActor
struct ProcessPanel: View {
    let active: Bool
    let close: () -> Void
    @State private var order: ResourceOrder
    @State private var query = ""
    @State private var all: [LiveProcess] = []
    @State private var selected: ProcessRow?
    @State private var sampled = false
    @State private var warmedUp = false
    @State private var issue: String?
    @State private var paused = false
    @State private var message: String?

    init(initial: ResourceOrder, active: Bool, close: @escaping () -> Void) {
        _order = State(initialValue: initial)
        self.active = active
        self.close = close
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Button {
                    if selected != nil { selected = nil } else { close() }
                } label: {
                    Image(systemName: "chevron.left").font(.system(size: 13, weight: .semibold))
                        .frame(width: 20,height: 24,alignment:.leading)
                }.buttonStyle(FoxControl()).accessibilityLabel("返回")
                Text(selected?.name ?? "进程管理").font(.system(size: 15,weight: .semibold))
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if let selected {
                    Text("PID \(String(selected.pid))").monospacedDigit().foregroundStyle(.secondary).font(.caption)
                } else {
                    Button { paused.toggle() } label: {
                        Image(systemName: paused ? "play.fill" : "pause.fill").frame(width: 24, height: 24)
                    }.buttonStyle(FoxControl()).font(.system(size: 11))
                        .accessibilityLabel(paused ? "继续采样" : "暂停采样").help(paused ? "继续采样" : "暂停采样")
                }
                Button {
                    let url = URL(fileURLWithPath:"/System/Applications/Utilities/Activity Monitor.app")
                    if !NSWorkspace.shared.open(url) { message = "无法打开系统活动监视器" }
                } label: { Image(systemName: "arrow.up.forward.app").frame(width: 23,height: 23) }
                    .buttonStyle(FoxControl()).accessibilityLabel("打开活动监视器").help("打开活动监视器")
            }
            if let message { Text(message).font(.caption).foregroundStyle(.orange) }
            if let item = selected {
                if let process = all.first(where: { $0.id == item.id }) {
                    ProcessDetails(process: process, active: active, issue: issue).id(item.id)
                } else {
                    Text("该进程已结束").foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 230)
                }
            } else {
                list
            }
        }.task(id: active && !paused) {
            guard active, !paused else { return }
            let primary = ProcessMeter()
            let network = NetworkMeter()
            var pass = 0
            while !Task.isCancelled {
                async let rowTask = primary.sample()
                async let netTask = network.sample()
                let (rows, traffic) = await (rowTask, netTask)
                let warning = await network.issue
                guard !Task.isCancelled else { break }
                all = rows.map { row in
                    let net = traffic[row.pid]
                    return LiveProcess(item: row, net: net?.startMicros == row.startMicros ? net : nil)
                }
                sampled = true
                warmedUp = pass > 0
                issue = warning
                pass += 1
                do { try await Task.sleep(for: .milliseconds(pass == 1 ? 850 : 2_000), tolerance: .milliseconds(100)) }
                catch { break }
            }
            await network.reset()
        }
    }

    private var list: some View {
        let rows = LiveProcess.ordered(all, by: order, filter: query)
        let first = ResourceOrder.allCases[order.group * 2]
        let second = ResourceOrder.allCases[order.group * 2 + 1]
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                Picker("资源", selection: Binding(get: { order.group }, set: { order = ResourceOrder.allCases[$0*2] })) {
                    Text("资源").tag(0)
                    Text("网络").tag(1)
                    Text("磁盘").tag(2)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 168)
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary)
                    TextField("进程名或 PID", text: $query).textFieldStyle(.plain).font(.system(size: 12.5))
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName:"xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("清空搜索")
                    }
                }.padding(.horizontal, 8).frame(height: 26)
                    .background(.primary.opacity(0.055), in: .rect(cornerRadius: 7))
            }
            HStack(spacing: 5) {
                Text("进程 · \(rows.count)").foregroundStyle(.secondary)
                Spacer(minLength: 1)
                sortButton(first)
                sortButton(second)
                Color.clear.frame(width: 11)
            }.font(.system(size: 11.5,weight: .medium)).padding(.top, 4)
            FoxRule()
            if rows.isEmpty {
                Text(!sampled ? "正在读取进程…" : order.group == 1 && issue != nil ? (issue ?? "") :
                        !query.isEmpty ? "未找到匹配的进程" : order.group == 1 ? "暂无可见的网络进程" : "未能读取进程")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 272)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { row in
                            Button {
                                selected = row.item
                                paused = false
                            } label: {
                                ProcessLine(row: row, first: first, second: second)
                            }.buttonStyle(FoxControl())
                        }
                    }
                }.frame(height: 272).id("\(order.rawValue):\(query)")
            }
            FoxRule()
            Text(paused ? "已暂停自动更新" : !warmedUp ? "正在测量变化速率…" : order.hint)
                .foregroundStyle(.secondary).font(.system(size:11.5)).lineLimit(1).minimumScaleFactor(0.85)
        }
    }
    private func sortButton(_ key: ResourceOrder) -> some View {
        Button { order = key } label: {
            HStack(spacing: 3) {
                if order == key { Image(systemName: "arrow.down").font(.system(size: 9, weight: .bold)) }
                Text(key.label)
            }.frame(width: 77,alignment:.trailing)
        }.buttonStyle(FoxControl()).foregroundStyle(order == key ? FoxStyle.accent : .secondary)
         .help("按\(key.menuLabel)从高到低排列")
    }
}

private struct ProcessLine: View {
    let row: LiveProcess
    let first, second: ResourceOrder
    @State private var hover = false
    var body: some View {
        HStack(spacing: 5) {
            VStack(alignment: .leading,spacing: 1) {
                Text(verbatim: row.item.name).font(.system(size: 12.5,weight: .medium))
                    .lineLimit(1).truncationMode(.middle)
                Text(verbatim: "PID \(row.item.pid)").font(.system(size: 10,design: .rounded))
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Text(row.text(first)).frame(width: 77,alignment:.trailing)
            Text(row.text(second)).frame(width: 77,alignment:.trailing)
            Image(systemName:"chevron.right").font(.system(size: 9)).frame(width: 11).foregroundStyle(.tertiary)
        }.font(.system(size: 12,weight:.medium)).monospacedDigit()
            .lineLimit(1).minimumScaleFactor(0.82).frame(height: 39)
            .background(Color.primary.opacity(hover ? 0.065 : 0),in:.rect(cornerRadius:5))
            .onHover { hover = $0 }.help(row.item.name + " · " + row.item.user)
    }
}

@MainActor
private struct ProcessDetails: View {
    let process: LiveProcess
    let active: Bool
    let issue: String?
    @State private var flows = [TrafficFlow]()
    @State private var fetching = true
    @State private var error: String?
    @State private var quitMessage: String?
    @State private var confirm = false

    var body: some View {
        let row = process.item
        return VStack(alignment: .leading,spacing: 11) {
            HStack {
                Label(row.user,systemImage:"person").lineLimit(1).truncationMode(.middle)
                Spacer()
                if row.canQuit {
                    Button("请求退出") { confirm = true }.controlSize(.small)
                } else { Text("仅查看") }
            }.foregroundStyle(.secondary).font(.system(size: 12))
            if let quitMessage {
                Text(quitMessage).font(.caption).foregroundStyle(.secondary)
            }
            pair("CPU",process.text(.cpu),row.memoryIsFootprint ? "内存" : "驻留",process.text(.memory))
            pair("读盘", process.text(.read),"写盘",process.text(.write))
            FoxRule()
            pair("↓ 下载",process.text(.receive),"↑ 上传",process.text(.send))
            pair("接收",byteLabel(process.net?.received),"发送",byteLabel(process.net?.sent))
            HStack {
                Text("网络连接 \(flows.count)").font(.system(size:13,weight:.semibold))
                Spacer()
                Text("收发量为当前连接累计").foregroundStyle(.secondary).font(.caption)
            }.padding(.top, 2)
            FoxRule()
            if flows.isEmpty {
                Text(fetching ? "正在读取连接…" : error ?? issue ?? "暂无可见的 TCP 或 UDP 连接")
                    .font(.system(size:12)).foregroundStyle(.secondary)
                    .frame(maxWidth:.infinity,minHeight:184)
            } else {
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:9) {
                        ForEach(flows) { connection in
                            ConnectionItem(flow: connection)
                            FoxRule()
                        }
                    }
                }.frame(height:184)
            }
        }
        .alert("请求退出「\(row.name)」？",isPresented: $confirm) {
            Button("取消",role:.cancel) {}
            Button("请求退出",role:.destructive) {
                do { try requestProcessQuit(row); quitMessage = "已请求正常退出，请检查应用的保存提示。" }
                catch { quitMessage = error.localizedDescription }
            }
        } message: { Text("将请求应用正常退出。应用可能正在工作，请先保存文件。") }
        .task(id:active) {
            guard active else { return }
            let network = NetworkMeter()
            while !Task.isCancelled {
                let items = await network.connections(row.pid, startMicros: row.startMicros)
                let issue = await network.connectionIssue
                guard !Task.isCancelled else { break }
                fetching = false
                error = issue
                flows = items
                do { try await Task.sleep(for: .seconds(2), tolerance: .milliseconds(150)) }
                catch { break }
            }
        }
    }
    private func pair(_ l:String, _ lv:String, _ r:String, _ rv:String) -> some View {
        HStack(spacing:18) {
            value(l,lv)
            value(r,rv)
        }.font(.system(size: 12.5)).monospacedDigit()
    }
    private func value(_ k:String,_ v:String) -> some View {
        HStack(spacing:3) {
            Text(k).foregroundStyle(.secondary)
            Spacer(minLength:0)
            Text(v).fontWeight(.medium)
        }.lineLimit(1).minimumScaleFactor(0.82).frame(maxWidth:.infinity)
    }
}

private struct ConnectionItem: View {
    let flow: TrafficFlow
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing:7) {
                Text(flow.transport).fontWeight(.semibold)
                Text(flow.state).foregroundStyle(.secondary)
                if flow.interface != "—" { Text(flow.interface).foregroundStyle(.secondary) }
                Spacer()
                if let rtt = flow.rttMS, rtt > 0 { Text(String(format:"RTT %.1f ms",rtt)).foregroundStyle(.secondary) }
            }
            endpoint("远端",flow.remote)
            endpoint("本机",flow.local)
            Text("↓ \(byteLabel(flow.received))      ↑ \(byteLabel(flow.sent))")
                .foregroundStyle(.secondary)
        }.font(.system(size:11.5)).monospacedDigit().frame(maxWidth:.infinity,alignment:.leading)
    }
    private func endpoint(_ name:String,_ address:String) -> some View {
        HStack(alignment:.top,spacing:8) {
            Text(name).foregroundStyle(.secondary)
            Text(verbatim:address).font(.system(size:11.5,design:.monospaced))
                .textSelection(.enabled).lineLimit(2).fixedSize(horizontal:false,vertical:true)
        }.help(address)
    }
}
