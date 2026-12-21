import SwiftUI

private func scoreDelta(_ score: Int, _ previous: Int?) -> String {
    guard let previous, previous > 0 else { return "—" }
    return String(format:"%+.1f%%",(Double(score)/Double(previous)-1)*100)
}

private func pace(_ result: BenchResult) -> String {
    if let write = result.secondary {
        return String(format:"读 %.0f  /  写 %.0f MB/s",result.value,write)
    }
    return quantity(result.value,result.kind.unit)
}

struct ScorePage: View {
    @ObservedObject var lab: TestLab
    @ObservedObject var live: Telemetry
    let blocked: Bool
    let history: () -> Void
    @State private var methods = false
    private var complete: [LabRecord] { lab.recent.filter { $0.total != nil } }
    private var latest: LabRecord? { complete.first }
    private var disabled: Bool { blocked || lab.busy || live.profile.isEmpty }
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:20) {
                CenterTitle("性能跑分",live.machine + "  ·  心狐基准 v1") {
                    Button("测试记录", action: history)
                    if lab.busy {
                        Button("停止测试") { lab.stop() }.disabled(lab.stopping)
                    } else {
                        Button { lab.score(BenchKind.allCases,device:live.machine) } label: {
                            Label("开始综合跑分",systemImage:"play.fill")
                        }.buttonStyle(.borderedProminent).disabled(disabled)
                    }
                }
                HStack(spacing:24) {
                    VStack(alignment:.leading,spacing:5) {
                        Text("最近综合分").font(.system(size:13,weight:.medium)).foregroundStyle(.secondary)
                        Text(latest?.total?.formatted() ?? "—").font(.system(size:46,weight:.bold,design:.rounded))
                            .foregroundStyle(FoxStyle.accent).monospacedDigit()
                    }.frame(minWidth:144,alignment:.leading)
                    Divider()
                    if let run = lab.run {
                        VStack(alignment:.leading,spacing:10) {
                            Text(lab.stopping ? "正在停止…" : ((lab.step?.title ?? run.label) + " · 运行中"))
                            if run.label == "综合跑分" {
                                ProgressView(value:Double(run.results.count),total:5)
                                Text("已完成 \(run.results.count) / 5 项").font(.caption).foregroundStyle(.secondary)
                            } else { ProgressView().controlSize(.small) }
                        }
                    } else if let latest, let total = latest.total {
                        InsightNumber(label:"较上次综合跑分",value:scoreDelta(total,complete.dropFirst().first?.total),
                                      note:latest.start.formatted())
                        InsightNumber(label:"历史最佳",value:complete.compactMap(\.total).max()?.formatted() ?? "—",
                                      note:"本机保留的 \(complete.count) 次综合跑分")
                    } else {
                        VStack(alignment:.leading,spacing:6) {
                            Text("完成五项测试，生成第一份综合成绩").font(.headline)
                            Text("可单独测试任一项目。对比成绩时，建议保持相同的电源模式和后台负载。")
                                .font(.system(size:12)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                        }
                    }
                    Spacer(minLength:0)
                }.frame(minHeight:92).padding(.horizontal,21).padding(.vertical,9)
                    .background(FoxStyle.accent.opacity(0.054),in:.rect(cornerRadius:16))
                if let note = lab.notice { Text(note).textSelection(.enabled).font(.callout) }
                if blocked { Text("等待空间分析或清理结束后再测试。").foregroundStyle(.orange) }
                VStack(spacing:0) {
                    HStack(spacing:10) {
                        Text("项目").frame(width:109,alignment:.leading)
                        Text("最近有效结果").frame(maxWidth:.infinity,alignment:.leading)
                        Text("分数").frame(width:64,alignment:.trailing)
                        Text("较上次").frame(width:70,alignment:.trailing)
                        Color.clear.frame(width:80,height:1)
                    }.font(.system(size:12)).foregroundStyle(.secondary).padding(.bottom,9)
                    ForEach(BenchKind.allCases) { kind in
                        FoxRule()
                        scoreLine(kind)
                    }
                    FoxRule()
                }
                VStack(alignment:.leading,spacing:8) {
                    Label("磁盘项向本机临时卷写入 256 MiB，并回读校验。测试结束即释放临时文件。",systemImage:"internaldrive")
                    Label("系统热压力严重或校验失败时自动停止。完整跑分期间会依次加载各项硬件。",systemImage:"thermometer.medium")
                    DisclosureGroup("计分方法与测试口径",isExpanded:$methods) {
                        VStack(alignment:.leading,spacing:7) {
                            Text("分项得分 = 实测速率 ÷ 基准速率 × 1,000。磁盘按读写几何平均，综合分按同一轮五项的未取整分数做几何平均。")
                            Text("单核、多核和 Metal 运行 FP32 乘加，内存测单路复制，磁盘测顺序读写。基准是固定刻度，分数只适合同版本比较。")
                            ForEach(BenchKind.allCases) { k in Text(k.title + "   " + quantity(k.baseline,k.unit)) }
                        }.frame(maxWidth:.infinity,alignment:.leading).padding(.top,7).textSelection(.enabled)
                    }
                }.font(.system(size:12)).foregroundStyle(.secondary)
            }.padding(26)
        }
    }
    private func scoreLine(_ k: BenchKind) -> some View {
        let past = lab.recent.filter(\.complete).compactMap { $0.results.first { $0.kind == k } }
        let active = lab.run?.results.first { $0.kind == k }
        let result = active ?? past.first
        let previous = active == nil ? past.dropFirst().first?.score : past.first?.score
        return HStack(spacing:10) {
            Text(k.title).fontWeight(.medium).frame(width:109,alignment:.leading)
            Group {
                if lab.step == k {
                    HStack { ProgressView().controlSize(.mini); Text("测量中") }
                } else {
                    Text(result.map(pace) ?? "尚未测试").foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
            Text(result?.score.formatted() ?? "—").fontWeight(.semibold).frame(width:64,alignment:.trailing)
            Text(result.map { scoreDelta($0.score,previous) } ?? "—").foregroundStyle(.secondary)
                .frame(width:70,alignment:.trailing)
            Button("单项测试") { lab.score([k],device:live.machine) }.disabled(disabled).frame(width:80)
        }.frame(height:48).monospacedDigit()
    }
}

struct BurnPage: View {
    @ObservedObject var lab: TestLab
    @ObservedObject var live: Telemetry
    let blocked: Bool
    @State private var confirm = false
    @State private var plot = PlotKind.temperature
    private var running: LabRecord? { lab.run?.isStress == true ? lab.run : nil }
    private var durationText: String { lab.duration < 60 ? "\(lab.duration) 秒" : "\(lab.duration / 60) 分钟" }
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:19) {
                CenterTitle("稳定性烤机",live.machine + "  ·  热压力" + heatStatus(live.thermal)) {
                    if lab.busy {
                        Button(lab.stopping ? "停止中…" : "立即停止") { lab.stop() }
                            .buttonStyle(.borderedProminent).disabled(lab.stopping)
                    } else {
                        Button { confirm = true } label: { Label("开始烤机",systemImage:"flame.fill") }
                            .buttonStyle(.borderedProminent).disabled(lab.chosen.isEmpty || blocked || live.latest == nil || live.profile.isEmpty)
                    }
                }
                if let run = running {
                    TimelineView(.periodic(from:run.start,by:1)) { _ in
                        let seconds = Int(lab.activeSeconds)
                        HStack {
                            Text(run.label).fontWeight(.semibold)
                            Spacer()
                            Text("已用 \(seconds) 秒  /  \(durationText)").monospacedDigit()
                        }
                        ProgressView(value:min(Double(seconds),Double(lab.duration)),total:Double(lab.duration))
                    }
                } else if let message = lab.notice {
                    Text(message).fontWeight(.medium).textSelection(.enabled)
                } else if blocked || lab.busy {
                    Text("请先结束当前任务。").foregroundStyle(.orange)
                }
                VStack(alignment:.leading,spacing:15) {
                    HStack(spacing:9) {
                        Text("负载组合").frame(width:75,alignment:.leading)
                        toggle(.multi,"CPU 多核")
                        toggle(.gpu,"Metal GPU")
                        toggle(.memory,"内存")
                        Spacer()
                        Picker("时长",selection:$lab.duration) {
                            ForEach([10,30,60,300,600,900,1800,3600],id:\.self) { t in
                                Text(t < 60 ? "\(t) 秒" : "\(t / 60) 分钟").tag(t)
                            }
                        }.frame(width:150)
                    }
                    HStack(spacing:11) {
                        Text("目标占空比").frame(width:75,alignment:.leading)
                        Slider(value:Binding(get:{Double(lab.duty)},set:{lab.duty = Int($0)}),in:10...100,step:5)
                            .accessibilityLabel("负载占空比")
                        Text("\(lab.duty)%").monospacedDigit().frame(width:44)
                        Spacer().frame(width:14)
                        Stepper("温度上限  \(lab.ceiling) °C",value:$lab.ceiling,in:65...100,step:5).monospacedDigit().fixedSize()
                    }
                }.disabled(lab.busy)
                Divider()
                HStack(spacing:16) {
                    InsightNumber(label:"CPU 最高温区",value:live.display("cpuMax"),note:"占用  " + live.display("cpu"))
                    InsightNumber(label:"GPU 最高温区",value:live.display("gpuMax"),note:"占用  " + live.display("gpu"))
                    if OPDSample.detected {
                        let pad = live.hardware.sensors.pad
                        InsightNumber(label:"芯片热点",value:live.display("hot"),note:"热压力 · " + (pad?.pressureName ?? "未知"))
                        InsightNumber(label:pad?.powerLabel ?? "电池功率",value:live.display(pad?.chargeEstimate == nil ? "batW" : "chargeW"),note:"电池  " + live.display("batT"))
                    } else {
                    InsightNumber(label:"整机功耗",value:live.display("totalW"),note:"GPU  " + live.display("gpuW"))
                    InsightNumber(label:"风扇 1",value:live.display("fan1"),note:"风扇 2  " + live.display("fan2"))
                    }
                }
                HStack {
                    Picker("曲线",selection:$plot) {
                        ForEach([PlotKind.temperature,.use,.power,.fans,.ram]) { item in Text(item.rawValue).tag(item) }
                    }.pickerStyle(.segmented).labelsHidden().frame(maxWidth:360)
                    Spacer()
                    Text(running != nil ? "本轮 · 最近 5 分钟" : "最近 5 分钟").font(.callout).foregroundStyle(.secondary)
                }
                LivePlot(live:live,keys:plot.keys,seconds:300,after:running?.start,height:145)
                if let record = running ?? lab.recent.first(where:\.isStress) {
                    HStack {
                        Text(running != nil ? "本轮峰值" : "上次峰值").fontWeight(.medium)
                        Spacer()
                        Text("CPU  "+quantity(record.peaks["cpuMax"],"°C"))
                        Spacer()
                        Text("GPU  "+quantity(record.peaks["gpuMax"],"°C"))
                        Spacer()
                        Text(OPDSample.detected ? "热点  "+quantity(record.peaks["hot"],"°C") : "整机  "+quantity(record.peaks["totalW"],"W"))
                    }.font(.callout).monospacedDigit()
                }
                Divider()
                Text("温度上限按可读的 CPU、GPU 最高温区判断。占空比是每 100 毫秒内的目标工作比例，实际占用见曲线。系统热压力严重、内存压力过高、校验失败或关闭窗口都会停止测试。")
                    .foregroundStyle(.secondary).font(.system(size:12)).fixedSize(horizontal:false,vertical:true)
                if live.hardware.usage.onACPower == false {
                    Label("当前使用电池供电，长时间烤机会明显增加耗电。",systemImage:"battery.50percent").font(.callout).foregroundStyle(.secondary)
                }
                if live["cpuMax"] == nil || live["gpuMax"] == nil {
                    Text("部分温度不可读，对应温度上限无法生效。系统热压力保护仍启用。").foregroundStyle(.orange)
                }
            }.padding(26)
        }.alert("启动高负载测试？",isPresented:$confirm) {
            Button("取消",role:.cancel) {}
            Button("开始烤机") {
                guard !blocked else { return }
                lab.stress(device:live.machine,point:live.latest)
            }
        } message: {
            Text("计划运行 \(durationText)，目标占空比 \(lab.duty)%，温度上限 \(lab.ceiling) °C。负载会增加发热和耗电，请先保存工作，保持通风。可随时停止。")
        }
    }
    private func toggle(_ k: BenchKind,_ title:String) -> some View {
        Toggle(title,isOn:Binding(get:{lab.chosen.contains(k)},set:{ on in
            if on { lab.chosen.insert(k) } else { lab.chosen.remove(k) }
        })).toggleStyle(.checkbox).fixedSize()
    }
}

struct RecordsPage: View {
    @ObservedObject var lab: TestLab
    @State private var selected: UUID?
    @State private var confirm = false
    private var current: LabRecord? { lab.recent.first { $0.id == selected } ?? lab.recent.first }
    var body: some View {
        VStack(alignment:.leading,spacing:17) {
            CenterTitle("测试记录","仅在本机保留最近 40 次跑分与烤机结果") {
                Button("清空") { confirm = true }.disabled(lab.recent.isEmpty || lab.busy)
                Button("导出报告") {
                    guard let record = current else { return }
                    ReportFile.save("测试报告") { record.report }
                }.disabled(current == nil)
            }
            if let current {
                Table(lab.recent,selection:$selected) {
                    TableColumn("时间") { r in Text(r.start.formatted(date:.abbreviated,time:.shortened)) }.width(min:135,ideal:165)
                    TableColumn("项目",value:\.label).width(min:102,ideal:155)
                    TableColumn("分数") { r in Text(r.displayedScore?.formatted() ?? "—").monospacedDigit() }.width(58)
                    TableColumn("用时") { r in Text(String(format:"%.1f s",r.elapsed)) }.width(69)
                    TableColumn("结果",value:\.status)
                }.frame(minHeight:130)
                ScrollView {
                    Text(current.report).font(.system(size:13)).lineSpacing(4).monospacedDigit()
                        .textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
                }.frame(maxHeight:240)
            } else {
                ContentUnavailableView("暂无测试记录",systemImage:"clock.arrow.circlepath",
                                       description:Text("运行单项、综合跑分或烤机后，可在这里查看结果并导出。"))
            }
        }.padding(26)
        .alert("清空本机测试记录？",isPresented:$confirm) {
            Button("取消",role:.cancel) {}
            Button("清空",role:.destructive) { lab.clear(); selected = nil }
        }
    }
}
