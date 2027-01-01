import AppKit

enum Strip: Int, CaseIterable {
    // Preserve the saved variant numbers. The old icon slot now shows two load bars.
    case compact, network, power, full, model
    var title: String {
        switch self {
        case .compact: "仅 CPU 与内存条"
        case .network: "上下行网速"
        case .power: "CPU 与 GPU 功耗"
        case .full: "网速与 CPU、GPU 功耗"
        case .model: "解码与内存"
        }
    }
    var width: CGFloat {
        switch self {
        case .compact: 16
        case .network, .model: 42
        case .power: 72
        case .full: 110
        }
    }
}
func speedText(_ bytes: Double?, compact: Bool = false) -> String {
    guard var n = bytes, n.isFinite, n >= 0 else { return "—" }
    let units = compact ? ["B", "K", "M", "G"] : [" B/s", " KB/s", " MB/s", " GB/s"]
    var i = 0
    while n >= 999.5 && i < 3 { i += 1; n /= 1000 }
    return String(format: (i == 0 || n >= (compact ? 9.95 : 100)) ? "%.0f" : "%.1f", n) + units[i]
}

@MainActor
struct BarSnapshot: Equatable {
    let strip: Strip
    let cpu, ram: Int
    let lines: [String]

    static func watts(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return "—" }
        return String(format: value < 99.95 ? "%.1fW" : "%.0fW", value)
    }

    init(_ model: Monitor) {
        let e = model.engine
        let d = model.data
        let u = d.usage
        strip = model.strip
        cpu = Int(((u.cpuPercent ?? 0) * 0.15).rounded())
        ram = Int((15 * (u.usedGiB ?? 0) / max(u.totalGiB ?? 1, 1)).rounded())
        let net = ["↑" + speedText(u.networkTxBps, compact: true), "↓" + speedText(u.networkRxBps, compact: true)]
        let power = ["CPU " + Self.watts(d.cpuW), "GPU " + Self.watts(d.gpuW)]
        switch strip {
        case .compact: lines = []
        case .network: lines = net
        case .power: lines = power
        case .full: lines = net + power
        case .model:
            let memory = e.engineGiB.map { String(format: $0 < 99.95 ? "%.1f" : "%.0f", $0) } ?? "–"
            lines = ["T " + (e.tps.map { String(format: "%.0f", $0) } ?? "–"), "M " + memory]
        }
    }
    // Keep the click target steady while fitting wide readings such as ↑999M.
    func textScale(at index: Int, wordWidth: CGFloat) -> CGFloat {
        // Reserve the trailing seven points for the crossing dot.
        let available: CGFloat = switch strip {
        case .power: 56
        case .full: index < 2 ? 35 : 56
        default: 33
        }
        return min(1, available / max(1, wordWidth))
    }

    func image() -> NSImage {
        let size = NSSize(width: strip.width, height: 21)
        let image = NSImage(size: size)
        image.lockFocus()
        defer { image.unlockFocus() }
        let compact = strip == .compact
        let barWidth: CGFloat = compact ? 4 : 2.5
        for (i, value) in [cpu, ram].enumerated() {
            let x: CGFloat = compact ? 2.5 + CGFloat(i) * 7 : CGFloat(i) * 3.5
            var bar = NSRect(x: x, y: 3, width: barWidth, height: 15)
            NSColor.black.withAlphaComponent(0.22).setFill()
            NSBezierPath(roundedRect: bar, xRadius: 1, yRadius: 1).fill()
            bar.size.height = CGFloat(min(15, max(1, value)))
            NSColor.black.setFill()
            NSBezierPath(roundedRect: bar, xRadius: 1, yRadius: 1).fill()
        }
        let attr: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold),
            .foregroundColor: NSColor.black
        ]
        for (i, text) in lines.enumerated() {
            let word = text as NSString
            let w = word.size(withAttributes: attr)
            let x = 8.5 + CGFloat(i / 2) * 37.5
            let y = (i % 2 == 0 ? 15.5 : 5.5) - w.height / 2
            guard let ctx = NSGraphicsContext.current?.cgContext else { continue }
            ctx.saveGState()
            ctx.translateBy(x: x, y: y)
            ctx.scaleBy(x: textScale(at: i, wordWidth: w.width), y: 1)
            word.draw(at: .zero, withAttributes: attr)
            ctx.restoreGState()
        }
        image.isTemplate = true
        return image
    }
}
