import AppKit

// Deterministic stand-ins for Status.swift. No menu item or sensor device is opened.
struct Monitor {
    struct Usage {
        var cpuPercent = 60.0 as Double?
        var usedGiB = 24.0 as Double?
        var totalGiB = 48.0 as Double?
        var networkTxBps = 1_200_000.0 as Double?
        var networkRxBps = 999_000_000.0 as Double?
    }
    struct Sample {
        var usage = Usage()
        var sensors = Sensors()
        struct Sensors { var psvrWatts = 77.7 as Double? }
        var cpuW = 3.5 as Double?
        var gpuW = 12.3 as Double?
    }
    struct Engine {
        var tps = 30.0 as Double?
        var engineGiB = 9.5 as Double?
    }
    var data = Sample()
    var engine = Engine()
    var strip: Strip = .full
}

@main @MainActor
struct StatusSmoke {
    static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        var model = Monitor()
        let full = BarSnapshot(model)
        precondition(full.cpu == 9 && full.ram == 8)
        precondition(full.lines == ["↑1.2M", "↓999M", "CPU 3.5W", "GPU 12.3W"])
        model.data.sensors.psvrWatts = 96.5
        precondition(BarSnapshot(model) == full)
        model.strip = .power
        let power = BarSnapshot(model)
        precondition(power.lines == ["CPU 3.5W", "GPU 12.3W"])
        model.strip = .network
        precondition(BarSnapshot(model).lines == ["↑1.2M", "↓999M"])
        model.strip = .compact
        precondition(BarSnapshot(model).lines.isEmpty)
        model.strip = .model
        precondition(BarSnapshot(model).lines == ["T 30", "M 9.5"])
        precondition(Strip.allCases.map(\.width) == [16, 42, 72, 110, 42])

        for mode in [Strip.power, .full] {
            model.strip = mode
            for value: Double? in [nil, .nan, .infinity, -1, 0, 3.5, 99.9, 100, 999, 1000] {
                model.data.cpuW = value
                model.data.gpuW = value
                let state = BarSnapshot(model)
                let image = state.image()
                precondition(image.isTemplate && image.size == NSSize(width: mode.width, height: 21))
                if let value, value >= 0 && value.isFinite {
                    precondition(state.lines.suffix(2).allSatisfy { $0.hasSuffix("W") })
                    if value == 0 { precondition(state.lines.last == "GPU 0.0W") }
                } else {
                    precondition(state.lines.suffix(2) == ["CPU —", "GPU —"])
                }
                // Verify the actual pixels in the area reserved for the crossing dot.
                let bitmap = NSBitmapImageRep(data: image.tiffRepresentation!)!
                let margin = 7 * bitmap.pixelsWide / Int(mode.width)
                for x in (bitmap.pixelsWide - margin)..<bitmap.pixelsWide {
                    for y in 0..<bitmap.pixelsHigh {
                        precondition(bitmap.colorAt(x: x, y: y)!.alphaComponent == 0)
                    }
                }
            }
        }
        if CommandLine.arguments.count == 2 {
            try preview([power, full], to: URL(fileURLWithPath: CommandLine.arguments[1]))
        }
        print("PASS CPU/GPU source isolation, missing values, fixed widths, trailing dot clearance and all five strip modes")
    }

    static func preview(_ states: [BarSnapshot], to url: URL) throws {
        let canvas = NSImage(size: NSSize(width: 138, height: 72))
        canvas.lockFocus()
        NSColor.white.setFill()
        NSRect(origin: .zero, size: canvas.size).fill()
        for (i, state) in states.enumerated() {
            let image = state.image()
            let origin = CGPoint(x: 12, y: 42 - 32 * i)
            image.draw(at: origin, from: .zero, operation: .sourceOver, fraction: 1)
            NSColor.systemBlue.setFill()
            NSBezierPath(ovalIn: NSRect(x: origin.x + image.size.width - 6, y: origin.y + 14,
                                        width: 5, height: 5)).fill()
        }
        canvas.unlockFocus()
        let bitmap = NSBitmapImageRep(data: canvas.tiffRepresentation!)!
        try bitmap.representation(using: .png, properties: [:])!.write(to: url)
    }
}
