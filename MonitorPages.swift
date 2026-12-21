import SwiftUI
import AppKit

struct InsightNumber: View {
    let label, value: String
    var note: String?
    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            Text(label).foregroundStyle(.secondary).font(.system(size:12.5,weight:.medium))
            Text(value).font(.system(size:23,weight:.semibold,design:.rounded))
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.72)
            if let note { Text(note).font(.system(size:12)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8) }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
}

enum PlotKind: Hashable, CaseIterable, Identifiable {
    case use, temperature, power, ram, network, disk, fans
    var rawValue: String {
        switch self {
        case .use: "负载"
        case .temperature: "温度"
        case .power: OPDSample.detected ? "电池" : "功耗"
        case .ram: "内存"
        case .network: "网络"
        case .disk: "磁盘"
        case .fans: OPDSample.detected ? "频率" : "风扇"
        }
    }
    var id: Self { self }
    var keys: [String] {
        switch self {
        case .use: ["cpu","gpu"]
        case .temperature: ["cpuMax","gpuMax"]
        case .power: OPDSample.detected ? ["batW","chargeW"] : ["cpuW","gpuW","totalW"]
        case .ram: ["memory","compressed","swap"]
        case .network: ["rx","tx"]
        case .disk: ["read","write"]
        case .fans: OPDSample.detected ? ["perf","prime","adreno"] : ["fan1","fan2"]
        }
    }
}

struct LivePlot: View {
    let live: Telemetry
    let keys: [String]
    var seconds = 60
    var after: Date?
    var height: CGFloat = 155
    @State private var cursor: CGFloat?
    private var colors: [Color] { [FoxStyle.accent,FoxStyle.gold,Color.teal] }
    var body: some View {
        let end = live.history.last?.time ?? Date()
        let first = max(live.history.first?.time ?? end,after ?? .distantPast)
        let start = max(end.addingTimeInterval(-Double(seconds)),min(first,end.addingTimeInterval(-5)))
        let points = live.history.filter { $0.time >= start }
        let rows = keys.compactMap { key in live.rows.first { $0.id == key } }
        let unit = rows.first?.unit ?? ""
        let values = rows.map { row in points.map { $0.values[row.id] } }
        let all = values.flatMap { $0.compactMap { $0 } }
        let low = min(0, (all.min() ?? 0).rounded(.down))
        let maxValue = all.max() ?? 0
        let top = (unit == "%" || unit == "°C") && maxValue <= 100 ? 100 : max(1,(maxValue * 1.05).rounded(.up))
        let target = cursor.map { start.addingTimeInterval(Double($0) * max(1,end.timeIntervalSince(start))) }
        let idx = target.flatMap { t in points.indices.min { abs(points[$0].time.timeIntervalSince(t)) < abs(points[$1].time.timeIntervalSince(t)) } }
        let selected = idx.map { points[$0] } ?? points.last
        return VStack(alignment:.leading,spacing:10) {
            HStack(spacing:17) {
                ForEach(Array(rows.enumerated()),id:\.element.id) { index,row in
                    HStack(spacing:6) {
                        Circle().fill(colors[index % colors.count]).frame(width:7,height:7)
                        Text(row.name).foregroundStyle(.secondary)
                        Text(quantity(selected?.values[row.id],row.unit)).fontWeight(.medium)
                    }.lineLimit(1).minimumScaleFactor(0.78)
                }
                Spacer(minLength:0)
                if let selected { Text(selected.time.formatted(date:.omitted,time:.standard)).foregroundStyle(.secondary) }
            }.font(.system(size:12)).monospacedDigit().frame(height:17)
            HStack(spacing:10) {
                VStack(alignment:.trailing,spacing:0) {
                    ForEach(0...4,id:\.self) { i in
                        if i != 0 { Spacer(minLength:1) }
                        Text(quantity(top - Double(i) * (top-low)/4,unit,digits:top > 6 ? 0 : 1))
                            .lineLimit(1).minimumScaleFactor(0.65)
                    }
                }.font(.system(size:10.5)).foregroundStyle(.secondary).monospacedDigit().frame(width:unit == "B/s" ? 74 : 52,alignment:.trailing)
                GeometryReader { geo in
                    Canvas { ctx, size in
                        let width = size.width-5, h = size.height-14
                        func x(_ i: Int) -> CGFloat { 2 + width * points[i].time.timeIntervalSince(start) / max(1,end.timeIntervalSince(start)) }
                        func y(_ v: Double) -> CGFloat { 7 + h * (1 - (v-low)/(top-low)) }
                        for n in 0...4 {
                            var grid = Path()
                            grid.move(to:CGPoint(x:0,y:7 + h * Double(n)/4))
                            grid.addLine(to:CGPoint(x:size.width,y:7 + h * Double(n)/4))
                            ctx.stroke(grid,with:.color(FoxStyle.hairline),style:StrokeStyle(lineWidth:1,dash:n == 4 ? [] : [4,4]))
                        }
                        for (index,series) in values.enumerated() {
                            let color = colors[index % colors.count]
                            var line = Path(), first: CGFloat?, last: CGPoint?
                            func flush() {
                                if let first, let last {
                                    var area = line
                                    area.addLine(to:CGPoint(x:last.x,y:7+h))
                                    area.addLine(to:CGPoint(x:first,y:7+h))
                                    area.closeSubpath()
                                    ctx.fill(area,with:.linearGradient(.init(colors:[color.opacity(0.16),color.opacity(0.008)]),
                                        startPoint:.zero,endPoint:CGPoint(x:0,y:h+7)))
                                    ctx.stroke(line,with:.color(color),style:.init(lineWidth:1.8,lineCap:.round,lineJoin:.round))
                                }
                            }
                            for i in series.indices {
                                if series[i] == nil || (i > 0 && points[i].time.timeIntervalSince(points[i-1].time) > 5) {
                                    flush(); first = nil; last = nil; line = Path()
                                }
                                guard let n = series[i] else { continue }
                                let p = CGPoint(x:x(i),y:y(n))
                                if first == nil { line.move(to:p); first = p.x } else { line.addLine(to:p) }
                                last = p
                            }
                            flush()
                            if let i = idx ?? series.indices.last, let v = series[i] {
                                ctx.fill(Path(ellipseIn:CGRect(x:x(i)-3,y:y(v)-3,width:6,height:6)),with:.color(color))
                            }
                        }
                        if let idx {
                            ctx.fill(Path(CGRect(x:x(idx),y:7,width:1,height:h)),with:.color(.secondary.opacity(0.45)))
                        }
                    }.contentShape(Rectangle()).onTapGesture { p in cursor = min(1,max(0,p.x / max(1,geo.size.width))) }.onContinuousHover { state in
                        if case .active(let p) = state { cursor = min(1,max(0,p.x / max(1,geo.size.width))) }
                        else { cursor = nil }
                    }
                    if all.isEmpty {
                        Text(points.count <= 1 ? "正在采样…" : "暂无可用读数").foregroundStyle(.secondary)
                            .frame(maxWidth:.infinity,maxHeight:.infinity).allowsHitTesting(false)
                    }
                }
            }.frame(height:height)
            HStack {
                Text(start.formatted(date:.omitted,time:.standard))
                Spacer()
                if let idx { Text(points[idx].time.formatted(date:.omitted,time:.standard)) }
                Spacer()
                Text(end.formatted(date:.omitted,time:.standard))
            }.font(.system(size:11)).monospacedDigit().foregroundStyle(.secondary).padding(.leading,62)
        }
    }
}

struct OverviewPage: View {
    @ObservedObject var live: Telemetry
    let go: (CenterPage) -> Void
    @State private var kind = PlotKind.use
    @State private var seconds = 60
    private var pad: Bool { OPDSample.detected }
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:21) {
                CenterTitle("系统概览", pad ? live.machine : live.machine + "  ·  " + (live.fact("system.os") ?? "macOS")) {
                    if pad { Button { go(.pad) } label: { Label("平板控制",systemImage:"slider.horizontal.3") } }
                    Button { go(.sensors) } label: { Label("全部传感器",systemImage:"waveform.path.ecg") }
                    Button { go(.score) } label: { Label("性能跑分",systemImage:"gauge.with.dots.needle.67percent") }
                        .buttonStyle(.borderedProminent)
                }
                HStack(spacing:16) {
                    InsightNumber(label:"CPU 占用",value:live.display("cpu"),note:live.display("cpuT") + "   " + live.display(pad ? "perf" : "cpuW"))
                    InsightNumber(label:"GPU 占用",value:live.display("gpu"),note:live.display("gpuT") + "   " + live.display(pad ? "adreno" : "gpuW"))
                    InsightNumber(label:pad ? "已用内存" : "统一内存",value:live.display("memory"),note:pad ? "总计 " + HardwareProfile.padMemory : live.display("memoryPct") + " 已使用")
                    if pad {
                        InsightNumber(label:live.hardware.sensors.pad?.powerLabel ?? "电池功率",value:live.display(live.hardware.sensors.pad?.chargeEstimate == nil ? "batW" : "chargeW"),note:live.display("batT"))
                    } else {
                        InsightNumber(label:"整机功耗",value:live.display("totalW"),note:"PSVR   " + live.display("psvr"))
                    }
                }.padding(.vertical,3)
                Divider()
                HStack {
                    Picker("趋势",selection:$kind) {
                        ForEach(PlotKind.allCases) { k in Text(k.rawValue).tag(k) }
                    }.pickerStyle(.segmented).labelsHidden()
                    Spacer(minLength:10)
                    Picker("时间",selection:$seconds) {
                        Text("1 分钟").tag(60); Text("5 分钟").tag(300); Text("15 分钟").tag(900)
                    }.labelsHidden().frame(width:96)
                }
                LivePlot(live:live,keys:kind.keys,seconds:seconds,height:174)
                Divider()
                HStack(alignment:.top,spacing:34) {
                    VStack(spacing:13) {
                        SectionLine(title:"网络与磁盘")
                        line("arrow.down","下载","rx")
                        line("arrow.up","上传","tx")
                        line("internaldrive","读取 / 写入","read","write")
                        line("externaldrive","磁盘可用","storage")
                    }
                    Divider()
                    VStack(spacing:13) {
                        SectionLine(title:"散热与供电")
                        if pad { line("cpu","Perf / Prime","perf","prime") } else { line("fan","风扇 1 / 2","fan1","fan2") }
                        line("battery.75percent", live.hardware.usage.isCharging == true ? "电池 · 充电中" : "电池电量","bat")
                        line("thermometer.medium","最高温区  CPU / GPU","cpuMax","gpuMax")
                        HStack {
                            Text(pad ? "热点 · 热压力" : "GPU 功耗来源").foregroundStyle(.secondary)
                            Spacer()
                            Text(pad ? live.display("hot") + " · " + (live.hardware.sensors.pad?.pressureName ?? "未知") : (live.hardware.sensors.gpuPowerSource ?? "等待采样")).font(.system(size:12)).lineLimit(1).minimumScaleFactor(0.75)
                        }
                    }
                }.font(.system(size:12.5))
            }.padding(26)
        }
    }
    private func line(_ symbol:String,_ title:String,_ id:String,_ second:String? = nil) -> some View {
        HStack(spacing:7) {
            Image(systemName:symbol).frame(width:15).foregroundStyle(.secondary)
            Text(title).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength:2)
            Text(live.display(id) + (second.map { " / " + live.display($0) } ?? ""))
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.73)
        }
    }
}

struct SensorsPage: View {
    @ObservedObject var live: Telemetry
    @State private var sort = [KeyPathComparator<MetricRow>]()
    @State private var query = ""
    @State private var group = ""
    @State private var selected: String? = "cpu"
    @State private var seconds = 60
    @State private var pinned = false
    @AppStorage("desktop.pins") private var pins = ""
    private var pinnedIDs: Set<String> { Set(pins.split(separator:"|").map(String.init)) }
    private var results: [MetricRow] {
        let ids = pinnedIDs
        let matches = live.rows.filter { row in
            (group.isEmpty || group == row.group) && (!pinned || ids.contains(row.id))
                && (query.isEmpty || (row.group + row.name).localizedCaseInsensitiveContains(query))
        }
        return sort.isEmpty ? matches : matches.sorted(using:sort)
    }
    var body: some View {
        let lines = results
        let target = lines.first(where: { $0.id == selected }) ?? lines.first
        VStack(alignment:.leading,spacing:15) {
            CenterTitle("传感器", "\(lines.count) 项  ·  自 " + (live.first?.formatted(date:.omitted,time:.standard) ?? "—") + " 开始统计") {
                Button("重置统计") { live.reset() }
                Menu("导出 CSV") {
                    Button("当前表格") {
                        let snapshot = lines
                        ReportFile.save("传感器",csv:true) {
                            var data = [["分组","名称","单位","当前","最小","最大","平均","有效次数"]]
                            for row in snapshot {
                                let values = [row.current,row.minimum,row.maximum,row.mean].map { n in n.map { String($0) } ?? "" }
                                data.append([row.group,row.name,row.unit] + values + [String(row.count)])
                            }
                            return ReportFile.csv(data)
                        }
                    }
                    Button("全部采样记录 · 最多 15 分钟") {
                        let points = live.history, rows = live.rows
                        ReportFile.save("采样记录",csv:true) { ReportFile.samples(points,rows) }
                    }
                }.fixedSize()
            }
            HStack {
                Picker("分组",selection:$group) {
                    Text("全部分组").tag("")
                    ForEach(Array(Set(live.rows.map(\.group))).sorted(),id:\.self) { Text($0).tag($0) }
                }.labelsHidden().frame(width:135)
                Toggle("仅收藏",systemImage:"star",isOn:$pinned).toggleStyle(.button)
                TextField("搜索传感器",text:$query).textFieldStyle(.roundedBorder)
            }
            Table(lines, selection:$selected, sortOrder:$sort) {
                TableColumn("传感器",value:\.name) { row in
                    HStack(spacing:6) {
                        let saved = pinnedIDs.contains(row.id)
                        Button {
                            var ids = pinnedIDs
                            if saved { ids.remove(row.id) } else { ids.insert(row.id) }
                            pins = ids.sorted().joined(separator:"|")
                        } label: {
                            Image(systemName:saved ? "star.fill" : "star")
                                .foregroundStyle(saved ? FoxStyle.gold : Color.secondary.opacity(0.7))
                        }.buttonStyle(.borderless).help(saved ? "取消收藏" : "收藏传感器")
                        Text(row.name).lineLimit(1).help(row.name)
                    }
                }.width(min:140,ideal:210)
                TableColumn("分组",value:\.group).width(min:64,ideal:83)
                TableColumn("当前", value:\.currentKey) { r in cell(r.current,r.unit).fontWeight(.semibold) }.width(min:81,ideal:109)
                TableColumn("最低", value:\.minKey) { r in cell(r.minimum,r.unit) }.width(min:81,ideal:105)
                TableColumn("最高", value:\.maxKey) { r in cell(r.maximum,r.unit) }.width(min:81,ideal:105)
                TableColumn("平均", value:\.meanKey) { r in cell(r.mean,r.unit) }.width(min:81,ideal:105)
            }.tableStyle(.inset(alternatesRowBackgrounds:true))
            .overlay { if lines.isEmpty { Text("没有匹配的传感器").foregroundStyle(.secondary) } }
            if let target {
                HStack {
                    Text("趋势").font(.headline)
                    Text("·  \(target.count) 次有效读数").foregroundStyle(.secondary)
                    Spacer()
                    Picker("时间",selection:$seconds) {
                        Text("1 分钟").tag(60); Text("5 分钟").tag(300); Text("15 分钟").tag(900)
                    }.pickerStyle(.segmented).labelsHidden().frame(width:204)
                }
                LivePlot(live:live,keys:[target.id],seconds:seconds,height:96)
            }
        }.padding(26)
    }
    private func cell(_ value: Double?,_ unit:String) -> some View {
        Text(quantity(value,unit)).font(.system(size:12)).monospacedDigit().lineLimit(1)
            .minimumScaleFactor(0.78).frame(maxWidth:.infinity,alignment:.trailing)
    }
}

struct HardwarePage: View {
    @ObservedObject var live: Telemetry
    @State private var search = ""
    var body: some View {
        let rows = live.profile.filter { search.isEmpty || ($0.group + $0.name + $0.value).localizedCaseInsensitiveContains(search) }
        let groups = rows.reduce(into:[String]()) { if !$0.contains($1.group) { $0.append($1.group) } }
        VStack(alignment:.leading,spacing:18) {
            CenterTitle("硬件档案",live.machine) {
                Button("刷新") { live.refreshProfile() }
                Button("导出报告") {
                    let all = live.profile
                    ReportFile.save("硬件档案") {
                        "心狐管理 · 硬件档案\n" + all.map { "[\($0.group)]  \($0.name)    \($0.value)" }.joined(separator:"\n")
                    }
                }.disabled(live.profile.isEmpty)
            }
            TextField("搜索硬件、接口、规格或系统版本",text:$search).textFieldStyle(.roundedBorder)
            ScrollView {
                LazyVStack(alignment:.leading,spacing:0) {
                    ForEach(groups,id:\.self) { group in
                        Text(group).font(.headline).foregroundStyle(FoxStyle.accent).padding(.top,14).padding(.bottom,5)
                        ForEach(rows.filter { $0.group == group }) { row in
                            HStack(alignment:.firstTextBaseline,spacing:18) {
                                Text(row.name).foregroundStyle(.secondary).frame(width:175,alignment:.leading)
                                Text(row.value).textSelection(.enabled)
                                Spacer()
                            }.padding(.vertical,8)
                            FoxRule()
                        }
                    }
                    if rows.isEmpty { Text(live.profile.isEmpty ? "正在读取设备…" : "没有匹配项").foregroundStyle(.secondary) }
                }.padding(.trailing,12)
            }
        }.padding(26)
    }
}
