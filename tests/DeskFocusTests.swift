import AppKit

// Opt-in, visible AppKit focus test. It never starts forwarding or moves
// the pointer. Run from a terminal with an unlocked desktop, no modal UI.
@main struct DeskFocusTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(CommandLine.arguments.contains("--regular") ? .regular : .accessory)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(210))
            guard let display = DeskQuartz().displays.first else { fatalError("No display") }
            let pad = DeskLocalPad()
            let sender = DeskSender(pad: pad, clock: { ProcessInfo.processInfo.systemUptime }, change: {0})
            sender.configure(true, edge:.left) { _,_ in false }
            for _ in 0..<2 {
                sender.enable(on:display, screens:[display])
                print("Native Ctrl + grave registered", sender.shortcutReady)
                sender.disable()
                precondition(!sender.shortcutReady)
            }
            let background = !app.isActive
            precondition(!pad.focused)
            pad.show(display) { _ in }
            for _ in 0..<45 {
                if pad.focused { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            let gotFocus = pad.focused
            // Verify the real foreground hit target is the thin status
            // stripe and no instructional text or alert is displayed.
            if let window = app.keyWindow {
                precondition(window is NSPanel && window.frame.height <= 6)
                precondition(!window.ignoresMouseEvents && window.acceptsMouseMovedEvents)
                precondition(window.contentView?.subviews.isEmpty == true)
                let center = CGPoint(x: window.frame.midX, y: window.frame.midY)
                precondition(NSWindow.windowNumber(at: center, belowWindowWithWindowNumber: 0) == window.windowNumber)
            }
            pad.close(at:nil)
            precondition(gotFocus && !pad.focused)
            print("PASS native key panel acquired and released focus, initially in background",background)
            app.terminate(nil)
        }
        app.run()
    }
}
