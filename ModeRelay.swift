import AppKit
import Combine
import notify

/// The input method publishes this five-bit value, never keystrokes or text.
struct InputMode: Equatable, Sendable {
    let label: String
    let active, cloud, indicator: Bool

    static func decode(_ state: UInt64) -> (pid: pid_t, mode: Self)? {
        guard state & 0xffff_ffe0 == 0,
              let pid = pid_t(exactly: state >> 32), pid > 1 else { return nil }
        let label: String
        switch state & 3 {
        case 1: label = "中"
        case 2: label = "英"
        case 3: label = "越"
        default: return nil
        }
        return (pid, Self(label: label, active: state & 4 != 0,
                          cloud: state & 8 != 0, indicator: state & 16 != 0))
    }
}

@MainActor
final class ModeRelay: ObservableObject {
    static let shared = ModeRelay()
    var changed: (() -> Void)?
    @Published private(set) var current: InputMode?

    private nonisolated static let inputID = "app.qingjian.inputmethod"
    private let name = "user.uid.\(getuid()).local.kirius.xinhu-manager.ime.v1"
    private var token: Int32 = -1
    private var owner: pid_t?
    private var exitMonitor: DispatchSourceProcess?
    private var observers = [NSObjectProtocol]()

    private init() {}

    func start() {
        guard token < 0 else { return }
        var next: Int32 = -1
        guard notify_register_dispatch(name, &next, .main, { @Sendable [weak self] token in
            MainActor.assumeIsolated {
                guard let self, self.token == token else { return }
                self.read()
            }
        }) == NOTIFY_STATUS_OK else { return }
        token = next

        let center = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(center.addObserver(forName: event, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == Self.inputID else { return }
                let pid = app.processIdentifier
                let didExit = note.name == NSWorkspace.didTerminateApplicationNotification
                MainActor.assumeIsolated {
                    if didExit { self?.invalidate(pid: pid) } else { self?.read() }
                }
            })
        }
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) {
            [weak self] _ in MainActor.assumeIsolated { self?.read() }
        })
        // A late listener must not wait for the next input mode change.
        read()
    }

    private func read() {
        var value: UInt64 = 0
        guard token >= 0, notify_get_state(token, &value) == NOTIFY_STATUS_OK,
              let (pid, mode) = InputMode.decode(value), Self.matchesInputMethod(pid) else {
            clear()
            return
        }
        if owner != pid {
            exitMonitor?.cancel()
            owner = pid
            // Background input methods may not send a workspace termination
            // event. Observe this exact PID as well, including abnormal exits.
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
            source.setEventHandler { [weak self] in self?.invalidate(pid: pid) }
            exitMonitor = source
            source.resume()
        }
        setCurrent(mode)
    }

    private static func matchesInputMethod(_ pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
              app.bundleIdentifier == inputID, app.processIdentifier == pid,
              let location = app.bundleURL?.standardizedFileURL.path,
              app.executableURL?.standardizedFileURL.path == location + "/Contents/MacOS/qingjian-macos"
        else { return false }
        let suffix = "/Library/Input Methods/Qingjian.app"
        return location == NSHomeDirectory() + suffix || location == suffix
    }

    private func invalidate(pid: pid_t) {
        if pid == owner { clear() }
    }

    private func clear() {
        exitMonitor?.cancel()
        exitMonitor = nil
        owner = nil
        setCurrent(nil)
    }

    private func setCurrent(_ value: InputMode?) {
        guard current != value else { return }
        current = value
        changed?()
    }
}
