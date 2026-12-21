import AppKit
import SwiftUI
import Darwin

// The OPPO Pad Control Center owns both this snapshot and all setting changes.
// Read the same non-sensitive fields as its WidgetKit extension, without writing /tmp.
struct PadState: Decodable, Equatable, Sendable {
    let touchMode: String
    let keyboardVisible, rotationLocked, autoRotate, alsEnable, chargeLimitOn: Bool
    let chargeLimitPct: Int

    static func read() -> Self? {
        let fd = Darwin.open("/tmp/opd2515_control_state.json", O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid(),
              st.st_mode & 0o022 == 0, (1...4096).contains(st.st_size) else { return nil }
        var bytes = [UInt8](repeating: 0, count: Int(st.st_size) + 1)
        let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        guard count == Int(st.st_size) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: Data(bytes.prefix(count)))
    }
}

enum PadSection: String, CaseIterable {
    case overview, touch, keyboard, display, power, update
    var title: String {
        switch self {
        case .overview: "硬件总览"
        case .touch: "触控与手势"
        case .keyboard: "虚拟键盘"
        case .display: "显示与传感"
        case .power: "电源与系统"
        case .update: "系统更新"
        }
    }
    var symbol: String {
        switch self {
        case .overview: "cpu"
        case .touch: "hand.tap"
        case .keyboard: "keyboard"
        case .display: "display"
        case .power: "battery.75percent"
        case .update: "arrow.triangle.2.circlepath"
        }
    }
}

enum PadSwitch: String, CaseIterable {
    case trackpad = "touch_mode", keyboard, lock = "rotation_lock", rotate = "auto_rotate"
    case brightness = "als_enable", limit = "charge_limit"

    var title: String {
        switch self {
        case .trackpad: "虚拟触控板"
        case .keyboard: "屏幕键盘"
        case .lock: "锁定方向"
        case .rotate: "自动旋转"
        case .brightness: "自动亮度"
        case .limit: "充电上限"
        }
    }
    func value(_ state: PadState) -> Bool {
        switch self {
        case .trackpad: state.touchMode == "trackpad"
        case .keyboard: state.keyboardVisible
        case .lock: state.rotationLocked
        case .rotate: state.autoRotate
        case .brightness: state.alsEnable
        case .limit: state.chargeLimitOn
        }
    }
    func command(_ enabled: Bool) -> String {
        let value = self == .trackpad ? (enabled ? "trackpad" : "touch") : (enabled ? "1" : "0")
        return rawValue + "=" + value
    }
}

@MainActor enum PadCenter {
    static let id = "org.unixnu.OPDTouchControl"
    static let url = URL(fileURLWithPath: "/Applications/OPDTouchControl.app")
    static var running: Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: id).contains { $0.isFinishedLaunching && !$0.isTerminated }
    }
    static func open(_ section: PadSection) async -> Bool {
        if !running {
            guard Bundle(url: url)?.bundleIdentifier == id else { return false }
            let options = NSWorkspace.OpenConfiguration()
            options.activates = true
            guard (try? await NSWorkspace.shared.openApplication(at: url, configuration: options)) != nil else { return false }
            for _ in 0..<40 {
                if running { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        guard running else { return false }
        DistributedNotificationCenter.default().postNotificationName(
            .init("org.unixnu.opdtouch.OpenWindow"), object: section.rawValue, userInfo: nil, deliverImmediately: true)
        return true
    }
    static func request(_ item: PadSwitch, enabled: Bool) {
        DistributedNotificationCenter.default().postNotificationName(
            .init("org.unixnu.opdtouch.ControlAction"), object: item.command(enabled), userInfo: nil, deliverImmediately: true)
    }
}

@MainActor struct PadControls: View {
    @State private var state: PadState?
    @State private var pending: PadSwitch?
    @State private var notice: String?
    private let grid = [GridItem(.adaptive(minimum: 224), spacing: 12)]

    private func refresh() {
        let snapshot = PadCenter.running ? PadState.read() : nil
        if state != snapshot { state = snapshot }
    }
    private func change(_ item: PadSwitch, to enabled: Bool) {
        refresh()
        guard pending == nil, let state, item.value(state) != enabled else { return }
        pending = item
        notice = nil
        PadCenter.request(item, enabled: enabled)
        Task { @MainActor in
            defer { pending = nil }
            for _ in 0..<12 {
                try? await Task.sleep(for: .milliseconds(220))
                refresh()
                guard let snapshot = self.state, item.value(snapshot) == enabled else { continue }
                if item == .limit && OPDSample.read()?.limitEnabled != enabled { continue }
                if item == .brightness && OPDSample.read()?.automaticBrightness != enabled { continue }
                return
            }
            notice = item.title + "未收到确认，请在 OPPO Pad 控制中心核对。"
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                CenterTitle("平板控制", "由 OPPO Pad 控制中心执行并同步设置") {
                    Button("刷新") { refresh() }
                }
                if let state {
                    LazyVGrid(columns: grid, spacing: 12) {
                        ForEach(PadSwitch.allCases, id: \.self) { item in
                            HStack {
                                if pending == item { ProgressView().controlSize(.small) }
                                Toggle(isOn: Binding(get: { item.value(state) }, set: { change(item, to: $0) })) {
                                    Text(item.title)
                                    if item == .limit && state.chargeLimitOn {
                                        Text("\(state.chargeLimitPct)%").foregroundStyle(.secondary)
                                    }
                                }.toggleStyle(.switch)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).padding(.horizontal, 14).padding(.vertical, 5)
                            .background(Color.primary.opacity(0.045), in: .rect(cornerRadius: 12))
                        }
                    }.disabled(pending != nil)
                    Text("关闭虚拟触控板会恢复直触。当前模式 · " + (["touch":"直触","trackpad":"触控板","mouse":"鼠标"][state.touchMode] ?? "未知"))
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("控制中心尚未就绪。点下方任一入口打开它，再返回此页。").foregroundStyle(.secondary)
                }
                if let notice { Text(notice).foregroundStyle(.orange) }
                Divider()
                Text("在 OPPO Pad 控制中心打开").font(.headline)
                LazyVGrid(columns: grid, spacing: 12) {
                    ForEach(PadSection.allCases, id: \.self) { section in
                        Button {
                            Task {
                                let ok = await PadCenter.open(section)
                                notice = ok ? nil : "无法启动 OPPO Pad 控制中心，请确认应用已安装。"
                                refresh()
                            }
                        } label: {
                            HStack {
                                Image(systemName: section.symbol).foregroundStyle(FoxStyle.accent).frame(width: 24)
                                Text(section.title)
                                Spacer()
                                Image(systemName: "arrow.up.forward").foregroundStyle(.secondary)
                            }.padding(.horizontal, 10).frame(minHeight: 44).contentShape(Rectangle())
                        }.buttonStyle(.bordered)
                    }
                }
            }.padding(26)
        }
        .task {
            while !Task.isCancelled {
                refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }
}
