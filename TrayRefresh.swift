import AppKit
import ApplicationServices
import Darwin

struct TrayAgent: Equatable {
    let pid: pid_t
    let started: UInt64
}

enum TrayDisplay {
    case matched, mismatch, unknown, inactive
}

// Only the logged-in user's macOS 27 menu renderer is eligible. Never send
// events to status items, ask for AX permission or restart a managed app.
struct TrayRefresh {
    let agent: () -> TrayAgent?
    let inspect: (TrayAgent, [TrayApp: Bool]) -> TrayDisplay
    let reload: (TrayAgent) -> Bool
    var waitForLayout: () -> Void = {}

    static var system: Self? {
        guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27 else { return nil }
        return Self(agent: current, inspect: display, reload: restart, waitForLayout: {
            if AXIsProcessTrusted() { usleep(650_000) }
        })
    }

    private static func current() -> TrayAgent? {
        let agents = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent")
        guard agents.count == 1, let pid = agents.first?.processIdentifier, pid > 1,
              getuid() == geteuid(), getuid() != 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        var path = [UInt8](repeating: 0, count: 4096)
        let n = proc_pidpath(pid, &path, UInt32(path.count))
        guard n > 0, String(decoding: path.prefix(Int(n)), as: UTF8.self) ==
                "/System/Library/CoreServices/MenuBarAgent.app/Contents/MacOS/MenuBarAgent",
              proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == getuid(), info.pbi_ruid == getuid() else { return nil }
        return TrayAgent(pid: pid, started: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec)
    }

    private static func restart(_ original: TrayAgent) -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session["kCGSSessionOnConsoleKey"] as? Bool == true,
              session["CGSSessionScreenIsLocked"] as? Bool != true,
              current() == original else { return false }
        // launchd relaunches the agent. Never escalate or try a second signal.
        return kill(original.pid, SIGTERM) == 0
    }

    private static func display(_ agent: TrayAgent, _ expected: [TrayApp: Bool]) -> TrayDisplay {
        let running = expected.compactMap { app, visible -> (Set<pid_t>, Bool)? in
            let ids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID)
                .map(\.processIdentifier).filter { $0 > 1 })
            return ids.isEmpty ? nil : (ids, visible)
        }
        guard !running.isEmpty else { return .inactive }
        guard AXIsProcessTrusted(), let owners = menuOwners(agent.pid) else { return .unknown }
        for (ids, visible) in running {
            let shown = !ids.isDisjoint(with: owners)
            if shown != visible { return .mismatch }
        }
        return .matched
    }

    // On macOS 27 the agent composites all icons. A target's own extras menu
    // can still contain the item after it disappears from the rendered bar.
    private static func menuOwners(_ pid: pid_t) -> Set<pid_t>? {
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.15)
        let deadline = ContinuousClock.now + .milliseconds(700)
        func attribute(_ item: AXUIElement, _ key: String) -> CFTypeRef? {
            var value: CFTypeRef?
            guard ContinuousClock.now < deadline,
                  AXUIElementCopyAttributeValue(item, key as CFString, &value) == .success else { return nil }
            return value
        }
        func children(_ item: AXUIElement) -> [AXUIElement]? {
            attribute(item, kAXChildrenAttribute) as? [AXUIElement]
        }
        guard let windows = attribute(root, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
        var result = Set<pid_t>()
        for window in windows {
            guard let raw = attribute(window, kAXSizeAttribute), CFGetTypeID(raw) == AXValueGetTypeID() else { continue }
            var size = CGSize.zero
            guard AXValueGetValue(raw as! AXValue, .cgSize, &size), size.width > 0, size.height > 0,
                  let items = children(window) else { continue }
            for item in items {
                var node = item
                for _ in 0...3 {
                    var owner: pid_t = 0
                    if AXUIElementGetPid(node, &owner) == .success, owner > 1, owner != pid {
                        result.insert(owner)
                        break
                    }
                    let role = attribute(node, kAXRoleAttribute) as? String
                    guard role == nil || role == kAXGroupRole, let first = children(node)?.first else { break }
                    node = first
                }
            }
        }
        guard ContinuousClock.now < deadline, !result.isEmpty else { return nil }
        return result
    }
}
