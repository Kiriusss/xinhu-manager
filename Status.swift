import AppKit
import CoreText

enum Strip: Int, CaseIterable {
    case icon, network, power, full, model
    var title: String {
        switch self {
        case .icon: "仅狐尾"
        case .network: "上下行网速"
        case .power: "PSVR 与 GPU 功耗"
        case .full: "网速与功耗"
        case .model: "解码与内存"
        }
    }
    var width: CGFloat { self == .icon ? 18 : (self == .full ? 100 : 62) }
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
    let mode: InputMode?
    let badge: Int
    let cpu, ram: Int
    let lines: [String]
    init(_ model: Monitor, warning: Bool, transfer: Bool) {
        let e = model.engine
        let d = model.data
        let u = d.usage
        strip = model.strip
        let input = ModeRelay.shared.current
        mode = input?.active == true && input?.indicator == false ? input : nil
        badge = e.conflict || warning || u.memoryPressureLevel == 4 ? 3 :
                 (transfer || e.active > 0 || e.busy || model.working != nil ? 2 : (e.running ? 1 : 0))
        cpu = Int(((u.cpuPercent ?? 0) * 0.15).rounded())
        ram = Int((15 * (u.usedGiB ?? 0) / max(u.totalGiB ?? 1, 1)).rounded())
        func power(_ x: Double?) -> String { x.map { String(format: $0 < 99.95 ? "%.1f" : "%.0f", $0) } ?? "–" }
        let net = ["↑" + speedText(u.networkTxBps, compact: true), "↓" + speedText(u.networkRxBps, compact: true)]
        let watts = ["P " + power(d.sensors.psvrWatts), "G " + power(d.gpuW)]
        switch strip {
        case .icon: lines = []
        case .network: lines = net
        case .power: lines = watts
        case .full: lines = net + watts
        case .model: lines = ["T " + (e.tps.map { String(format: "%.0f", $0) } ?? "–"), "M " + power(e.engineGiB)]
        }
    }
    func image() -> NSImage {
        let size = NSSize(width: strip.width, height: 21)
        let image = NSImage(size: size)
        image.lockFocus()
        defer { image.unlockFocus() }
        if let mode { drawMode(mode) } else { drawFox() }
        if strip != .icon {
            for (i,value) in [cpu,ram].enumerated() {
                let x = 20.0 + 3.5 * Double(i)
                NSColor.black.withAlphaComponent(0.22).setFill()
                NSBezierPath(roundedRect: NSRect(x:x,y:3,width:2.5,height:15),xRadius:1,yRadius:1).fill()
                NSColor.black.setFill()
                NSBezierPath(roundedRect: NSRect(x:x,y:3,width:2.5,height:Double(min(15,max(1,value)))),xRadius:1,yRadius:1).fill()
            }
            for (i,text) in lines.enumerated() {
                let attr: [NSAttributedString.Key:Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold),.foregroundColor:NSColor.black]
                let word = text as NSString
                let w = word.size(withAttributes:attr)
                word.draw(at: NSPoint(x: 28.5 + Double(i/2)*37.5, y:(i%2==0 ? 15.5 : 5.5) - w.height/2),withAttributes:attr)
            }
        }
        image.isTemplate = true
        return image
    }

    // Reuse the fox's 18 pt slot. The bottom row has independent space for
    // cloud prediction and the existing model/transfer/alert indicators.
    private func drawMode(_ mode: InputMode) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let hasMarks = mode.cloud || badge != 0
        let font = NSFont.systemFont(ofSize: hasMarks ? 14 : 16, weight: .semibold)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: mode.label,
            attributes: [.font: font, .foregroundColor: NSColor.black]))
        let glyph = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        let centerY = hasMarks ? 13.65 : 10.5
        context.saveGState()
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: ((9 - glyph.midX) * 2).rounded() / 2,
                                       y: ((centerY - glyph.midY) * 2).rounded() / 2)
        CTLineDraw(line, context)
        context.restoreGState()

        NSColor.black.setFill()
        if mode.cloud {
            let x = badge == 0 ? 4.5 : 0.25
            let cloud = NSBezierPath()
            cloud.appendOval(in: NSRect(x: x, y: 0.75, width: 4.2, height: 4.2))
            cloud.appendOval(in: NSRect(x: x + 2.15, y: 1.0, width: 5.35, height: 5.35))
            cloud.appendOval(in: NSRect(x: x + 5.6, y: 0.75, width: 3.65, height: 3.65))
            cloud.appendRect(NSRect(x: x + 2.1, y: 0.75, width: 5.35, height: 2.6))
            cloud.fill()
        }
        let x: CGFloat = mode.cloud ? 14 : 9
        switch badge {
        case 1:
            NSBezierPath(ovalIn: NSRect(x: x - 2, y: 1.5, width: 4, height: 4)).fill()
        case 2:
            for (index, height) in [3.0, 5.5, 4.0].enumerated() {
                let left = x - 3.5 + CGFloat(index) * 2.75
                NSBezierPath(roundedRect: NSRect(x: left, y: 0.75, width: 1.5, height: height),
                             xRadius: 0.75, yRadius: 0.75).fill()
            }
        case 3:
            NSBezierPath(roundedRect: NSRect(x: x - 1, y: 2.75, width: 2, height: 3.75),
                         xRadius: 0.75, yRadius: 0.75).fill()
            NSBezierPath(ovalIn: NSRect(x: x - 1, y: 0.25, width: 2, height: 2)).fill()
        default: break
        }
    }

    private func drawFox() {
        NSColor.black.setFill()
        let tail = NSBezierPath()
        tail.move(to: .init(x: 1, y: 2))
        tail.curve(to: .init(x: 5.3, y: 13.6), controlPoint1: .init(x: 0, y: 6), controlPoint2: .init(x: 4.6, y: 10.6))
        tail.line(to: .init(x: 5.8, y: 12.1))
        tail.curve(to: .init(x: 15.8, y: 17.7), controlPoint1: .init(x: 8, y: 17.4), controlPoint2: .init(x: 12.6, y: 20.8))
        tail.curve(to: .init(x: 13, y: 10.1), controlPoint1: .init(x: 19.3, y: 15.4), controlPoint2: .init(x: 17.3, y: 9.4))
        tail.curve(to: .init(x: 8.8, y: 9.4), controlPoint1: .init(x: 17.4, y: 15.6), controlPoint2: .init(x: 11.1, y: 13.5))
        tail.line(to: .init(x: 10.3, y: 9.5))
        tail.curve(to: .init(x: 1, y: 2), controlPoint1: .init(x: 7, y: 6), controlPoint2: .init(x: 3.5, y: 7.3))
        tail.close()
        tail.fill()
        NSColor.clear.setFill()
        let star = NSBezierPath()
        for (i,p) in [(11.2,17.9),(11.7,15.8),(13.6,15.3),(11.7,14.8),(11.2,12.8),(10.6,14.8),(8.8,15.3),(10.6,15.8)].enumerated() {
            let point = NSPoint(x:p.0, y:p.1)
            if i == 0 { star.move(to: point) } else { star.line(to: point) }
        }
        star.close()
        let cg = NSGraphicsContext.current!.cgContext
        cg.saveGState(); cg.setBlendMode(.clear); star.fill(); cg.restoreGState()
        NSColor.black.setFill()
        if badge == 1 { NSBezierPath(ovalIn: NSRect(x:12, y:2, width:5, height:5)).fill() }
        if badge == 2 {
            for (i,h) in [3,7,5].enumerated() {
                NSBezierPath(roundedRect: NSRect(x: 10 + Double(i)*3, y: 1.5, width: 2, height: Double(h)), xRadius: 1, yRadius: 1).fill()
            }
        }
        if badge == 3 {
            NSBezierPath(roundedRect: NSRect(x: 13, y: 4, width: 2.5, height: 5), xRadius: 1, yRadius: 1).fill()
            NSBezierPath(ovalIn: NSRect(x: 13, y: 1, width: 2.5, height: 2.5)).fill()
        }
    }
}
