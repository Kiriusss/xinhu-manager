import SwiftUI

private enum UsageMetric: String, CaseIterable {
    case tokens = "Tokens", requests = "请求", cost = "成本"

    func value(_ totals: CCUsage.Totals) -> Double {
        switch self {
        case .tokens: Double(totals.tokens)
        case .requests: Double(totals.requests)
        case .cost: totals.cost
        }
    }

    func label(_ value: Double) -> String {
        self == .cost ? "$" + value.formatted(.number.precision(.fractionLength(2))) : shortCount(value)
    }
}

private func shortCount(_ value: Double) -> String {
    for (scale, unit) in [(1e12, "T"), (1e9, "B"), (1e6, "M"), (1e3, "K")] where value >= scale {
        return (value / scale).formatted(.number.precision(.significantDigits(1...3))) + unit
    }
    return value.formatted(.number.precision(.fractionLength(0)))
}

struct UsagePanel: View {
    let active: Bool
    @AppStorage("panel.usage.period") private var period = CCUsage.Period.today
    @AppStorage("panel.usage.metric") private var metric = UsageMetric.tokens
    @State private var usage: CCUsage?
    @State private var failure: String?
    @State private var lastRead: Date?
    @State private var refresh = 0
    @State private var loading = false
    @State private var naturalHeight: CGFloat = 506

    private struct Request: Equatable {
        let period: CCUsage.Period
        let refresh: Int
    }

    var body: some View {
        let request = active ? Request(period: period, refresh: refresh) : nil
        // Keep the tab rail and original-app button reachable on smaller displays.
        let available = max(195, (NSScreen.main?.visibleFrame.height ?? 820) - 325)
        ScrollView(.vertical) {
            content.fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { naturalHeight = ceil($0) }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: 352, height: min(available, naturalHeight))
        .task(id: request) { await load(request) }
    }

    private var content: some View {
        VStack(spacing: 8) {
            Picker("统计时段", selection: $period) {
                ForEach(CCUsage.Period.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().pickerStyle(.segmented)
            if let usage {
                metrics(usage.totals)
                VStack(spacing: 6) {
                    HStack(spacing: 8) {
                        Text("使用趋势").font(.system(size: 13, weight: .semibold))
                        Spacer(minLength: 0)
                        Picker("趋势指标", selection: $metric) {
                            ForEach(UsageMetric.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }.labelsHidden().pickerStyle(.segmented).controlSize(.small).frame(width: 177)
                    }
                    UsageTrend(buckets: usage.buckets, period: period, metric: metric)
                        .id(period)
                }.padding(.horizontal, 11).padding(.vertical, 9)
                    .background(Color.primary.opacity(0.045), in: .rect(cornerRadius: 13))
            } else {
                VStack(spacing: 12) {
                    if let failure {
                        Image(systemName: "chart.bar.xaxis").font(.title2)
                        Text(failure).font(.callout).multilineTextAlignment(.center)
                    } else { ProgressView().controlSize(.small) }
                }.foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 305)
            }
            RequestLog(active: active)
            HStack(spacing: 8) {
                if let lastRead {
                    Text("汇总于 " + lastRead.formatted(date: .omitted, time: .standard))
                } else { Text("读取 CC Switch 本地统计") }
                Spacer()
                Button { refresh += 1 } label: { Label("刷新", systemImage: "arrow.clockwise") }
                    .buttonStyle(.plain).disabled(loading)
            }.font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
    }

    private func load(_ request: Request?) async {
        usage = nil
        failure = nil
        lastRead = nil
        guard let request else { return }
        while !Task.isCancelled {
            loading = true
            do {
                let result = try await Self.read(request.period)
                try Task.checkCancellation()
                usage = result
                lastRead = Date()
                failure = nil
            } catch {
                guard !Task.isCancelled else { return }
                usage = nil
                lastRead = nil
                failure = error.localizedDescription
            }
            loading = false
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
        }
    }

    @concurrent private static func read(_ period: CCUsage.Period) async throws -> CCUsage {
        try CCUsage.load(period)
    }

    private func metrics(_ total: CCUsage.Totals) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                tile("总成本", UsageMetric.cost.label(total.cost))
                tile("总请求数", total.requests.formatted())
            }
            HStack(spacing: 8) {
                tile("真实消耗 Tokens", shortCount(Double(total.tokens)),
                     "输入 \(shortCount(Double(total.input))) · 输出 \(shortCount(Double(total.output)))")
                    .help("输入 \(total.input.formatted())，输出 \(total.output.formatted())，含缓存共 \(total.tokens.formatted())")
                tile("缓存命中率", String(format: "%.1f%%", total.hitRate),
                     "创建 \(shortCount(Double(total.created))) · 命中 \(shortCount(Double(total.read)))")
                    .help("缓存创建 \(total.created.formatted())，命中 \(total.read.formatted())")
            }
        }
    }

    private func tile(_ title: String, _ value: String, _ detail: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 20, weight: .semibold, design: .rounded)).monospacedDigit()
            if let detail { Text(detail).font(.system(size: 11)).foregroundStyle(.secondary) }
        }.lineLimit(1).minimumScaleFactor(0.73).frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 11).padding(.vertical, 9)
            .background(Color.primary.opacity(0.055), in: .rect(cornerRadius: 12))
            .accessibilityElement(children: .combine)
    }
}

private struct UsageTrend: View {
    let buckets: [CCUsage.Bucket]
    let period: CCUsage.Period
    let metric: UsageMetric
    @State private var hovered: Int?
    private var tint: Color {
        switch metric {
        case .tokens: .blue
        case .requests: .teal
        case .cost: FoxStyle.gold
        }
    }
    private func stamp(_ date: Date) -> String {
        if period == .today { return String(format: "%02d:00", Calendar.current.component(.hour, from: date)) }
        return date.formatted(.dateTime.month(.defaultDigits).day(.defaultDigits))
    }

    var body: some View {
        // Like the CC Switch tray, keep long histories legible by summing adjacent days.
        let strideDays = max(1, (buckets.count + 30) / 31)
        let groups = stride(from: 0, to: buckets.count, by: strideDays).map {
            $0..<min($0 + strideDays, buckets.count)
        }
        let values = groups.map { range in buckets[range].reduce(0.0) { $0 + metric.value($1.totals) } }
        let high = max(0, values.max() ?? 0)
        let count = values.count
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                Text("峰值 " + metric.label(high))
                Spacer()
                if let i = hovered, groups.indices.contains(i) {
                    let range = groups[i]
                    let start = stamp(buckets[range.lowerBound].date)
                    let end = range.count > 1 ? " – " + stamp(buckets[range.upperBound - 1].date) : ""
                    Text(start + end + "  ·  " + metric.label(values[i])).foregroundStyle(.primary)
                } else if high == 0 { Text("此时段暂无用量") }
                else if strideDays > 1 { Text("每 \(strideDays) 天一组") }
            }
            GeometryReader { geo in
                Canvas { context, size in
                    guard count > 0 else { return }
                    let step = size.width / Double(count)
                    for y in [0.0, size.height / 2, size.height] {
                        var line = Path()
                        line.move(to: CGPoint(x: 0, y: y))
                        line.addLine(to: CGPoint(x: size.width, y: y))
                        context.stroke(line, with: .color(.secondary.opacity(0.22)),
                                       style: StrokeStyle(lineWidth: 0.7, dash: [3, 3]))
                    }
                    guard high > 0 else { return }
                    let width = min(24, step * 0.72)
                    for (i, value) in values.enumerated() where value > 0 {
                        let height = max(1, value / high * size.height)
                        let x = (Double(i) + 0.5) * step - width / 2
                        let rect = CGRect(x: x, y: size.height - height, width: width, height: height)
                        let bar = Path(roundedRect: rect, cornerRadius: min(3, width / 2, height / 2))
                        context.fill(bar, with: .color(tint.opacity(hovered == nil || hovered == i ? 0.86 : 0.43)))
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    if case .active(let point) = phase, count > 0, geo.size.width > 0 {
                        hovered = min(count - 1, max(0, Int(point.x / geo.size.width * Double(count))))
                    } else { hovered = nil }
                }
            }.frame(height: 60)
            if count > 1 {
                HStack(spacing: 0) {
                    let labels = min(count, 4)
                    ForEach(0..<labels, id: \.self) { index in
                        if index > 0 { Spacer() }
                        let i = Int((Double(count - 1) * Double(index) / Double(labels - 1)).rounded())
                        Text(stamp(buckets[groups[i].lowerBound].date))
                    }
                }
            }
        }.font(.system(size: 10.5)).monospacedDigit().foregroundStyle(.secondary)
    }
}
