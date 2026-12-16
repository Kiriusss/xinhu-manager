import SwiftUI

/// A bounded read of new records, independent of the heavier period aggregates.
struct RequestLog: View {
    let active: Bool
    @State private var entries: [CCUsage.LogEntry]?
    @State private var detail: CCUsage.LogEntry?
    @State private var failed = false
    @State private var hovered: Int64?

    @concurrent private static func latest() async throws -> [CCUsage.LogEntry] {
        try CCUsage.recent(limit: 5)
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                Text("请求日志").font(.system(size: 13, weight: .semibold))
                if let app = entries?.first?.app, entries?.allSatisfy({ $0.app == app }) == true, detail == nil {
                    Text(app).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if detail != nil {
                    Button { detail = nil } label: { Label("返回列表", systemImage: "chevron.left") }
                        .buttonStyle(.plain).font(.caption)
                } else {
                    Circle().fill(failed ? Color.orange : entries == nil ? Color.secondary : .green)
                        .frame(width: 6, height: 6)
                    Text(failed ? "更新失败" : entries == nil ? "正在读取" : "最近 5 条 · 每秒刷新")
                        .font(.caption).foregroundStyle(.secondary)
                        .help("只显示 CC Switch 已入库的请求。会话记录可能延迟导入，打开原应用用量页可加快同步。")
                }
            }
            if let detail {
                expanded(detail)
            } else if let entries, !entries.isEmpty {
                columns(nil)
                    .foregroundStyle(.secondary)
                    .help("首字为首个 Token 的等待时间。速度单位为 tok/s，≈ 表示会话估算值。数据不足时显示 —。")
                ForEach(entries) { row in
                    Button { detail = row } label: {
                        columns(row)
                            .background(hovered == row.id ? Color.primary.opacity(0.07) : .clear, in: .rect(cornerRadius: 5))
                    }
                    .buttonStyle(FoxControl())
                    .onHover { hovered = $0 ? row.id : nil }
                    .help("\(row.app) · \(row.model) · \(row.provider)\n新增输入 \(row.input) · 输出 \(row.output) · 缓存命中 \(row.read)")
                }
            } else {
                Text(failed ? "无法读取日志，将自动重试" : entries == nil ? "正在读取…" : "暂无请求记录")
                    .font(.caption).foregroundStyle(.secondary).frame(height: 33)
            }
        }
        .padding(.horizontal, 11).padding(.vertical, 9)
        .background(Color.primary.opacity(0.045), in: .rect(cornerRadius: 13))
        .task(id: active) {
            detail = nil
            entries = nil
            failed = false
            guard active else { return }
            while !Task.isCancelled {
                do {
                    let data = try await Self.latest()
                    guard !Task.isCancelled else { return }
                    if entries != data { entries = data }
                    if failed { failed = false }
                } catch {
                    guard !Task.isCancelled else { return }
                    failed = true
                }
                do { try await Task.sleep(for: .seconds(failed ? 3 : 1)) } catch { return }
            }
        }
    }

    private func time(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
        return String(format: "%02d:%02d:%02d", parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
    }

    private func price(_ row: CCUsage.LogEntry) -> String { String(format: "$%.4f", row.cost) }

    private func firstToken(_ row: CCUsage.LogEntry, precise: Bool = false) -> String {
        guard let ms = row.firstTokenMS else { return "—" }
        let prefix = row.imported ? "≈" : ""
        if ms < 100 { return prefix + "\(ms)ms" }
        return prefix + String(format: precise ? "%.2fs" : "%.1fs", Double(ms) / 1000)
    }

    private func rate(_ row: CCUsage.LogEntry) -> String {
        guard let speed = row.speed else { return "—" }
        return (row.speedEstimated ? "≈" : "") + String(format: "%.1f", speed)
    }

    private func columns(_ row: CCUsage.LogEntry?) -> some View {
        HStack(spacing: 5) {
            Text(row.map { Calendar.current.isDateInToday($0.date) ? time($0.date) :
                    $0.date.formatted(.dateTime.month(.defaultDigits).day(.defaultDigits)) } ?? "时间")
                .foregroundStyle(.secondary).frame(width: 53, alignment: .leading)
            HStack(spacing: 3) {
                if let row, row.status >= 400 {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
                }
                Text(row?.model ?? "模型").truncationMode(.middle)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(row.map(price) ?? "成本").frame(width: 56, alignment: .trailing)
            Text(row.map { firstToken($0) } ?? "首字")
                .frame(width: 50, alignment: .trailing)
            Text(row.map(rate) ?? "速度 tok/s").frame(width: 58, alignment: .trailing)
        }
        .font(.system(size: row == nil ? 10.5 : 11.5, weight: row == nil ? .medium : .regular))
        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.82)
        .frame(height: row == nil ? 15 : 19)
    }

    private func expanded(_ row: CCUsage.LogEntry) -> some View {
        let speed = row.speed == nil ? "—" : rate(row) + " tok/s"
        let first = firstToken(row, precise: true)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(row.date.formatted(.dateTime.month(.defaultDigits).day(.defaultDigits)) + "  " + time(row.date))
                Spacer()
                Text(row.app)
                Text(price(row)).bold()
            }
            HStack {
                Text(row.model).truncationMode(.middle).help(row.model)
                Spacer()
                Text(row.provider).foregroundStyle(.secondary).help(row.provider)
            }
            Divider()
            HStack {
                Text("新增输入 " + row.input.formatted())
                Spacer()
                Text("输出 " + row.output.formatted())
                Spacer()
                Text("缓存命中 " + row.read.formatted())
            }
            HStack {
                Text("状态 " + (row.status == 0 ? "—" : String(row.status)))
                Spacer()
                Text("速度 " + speed)
                Spacer()
                Text("首字 " + first)
            }
        }.font(.system(size: 11.5)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.83)
            .frame(height: 130)
    }
}
