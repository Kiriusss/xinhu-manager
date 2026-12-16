import SwiftUI
import AppKit
import Darwin

@MainActor
final class VergeControl: ObservableObject {
    @Published private(set) var flags = VergeFlags()
    @Published private(set) var pending: VergeChange?
    private var generation = 0
    private let features: Features
    init(features: Features) { self.features = features }
    func deactivate() {
        generation &+= 1
        flags = VergeFlags()
    }

    @concurrent private static func sample() async -> VergeFlags { VergeFlags.load() }
    enum Failure: LocalizedError {
        case unavailable, guardEnabled, readSettings, tun, unconfirmed
        var errorDescription: String? {
            switch self {
            case .unavailable: "无法确认当前代理状态。请检查 Clash Verge 内核以及系统代理设置。"
            case .guardEnabled: "Clash Verge 的系统代理守卫已开启。请先在原应用关闭守卫，再手动切换。"
            case .readSettings: "无法核对 Clash Verge 的代理守卫设置。请在原应用中确认。"
            case .tun: "Mihomo 未确认 TUN 切换。请检查 Clash Verge 服务是否正常运行。"
            case .unconfirmed: "未检测到目标状态。请检查网络是否变化，或 Clash Verge 是否重新应用了设置。"
            }
        }
    }

    @concurrent private static func send(_ change: VergeChange) async throws -> VergeFlags {
        let initial = VergeFlags.load()
        guard let current = initial[change.key] else { throw Failure.unavailable }
        if current != change.target {
            switch change.key {
            case .tun:
                guard let core = VergeCore(timeout: .seconds(4)) else { throw Failure.unavailable }
                let acknowledged = core.setTun(change.target)
                if !acknowledged && !VergeFlags.load().confirms(change) { throw Failure.tun }
            case .proxy:
                guard let port = initial.port else { throw Failure.unavailable }
                guard try !proxyGuardEnabled() else { throw Failure.guardEnabled }
                try VergeSystemProxy.setEnabled(change.target, port: port)
            }
        }
        // A write acknowledgement alone does not prove that the device came up.
        let deadline = ContinuousClock.now + .seconds(4)
        var confirmed = false
        repeat {
            try await Task.sleep(for: .milliseconds(180))
            let state = VergeFlags.load()
            if state.confirms(change) {
                if confirmed { return state }
                confirmed = true
            } else { confirmed = false }
        } while ContinuousClock.now < deadline
        throw Failure.unconfirmed
    }

    // Inspect only this top-level preference on an explicit proxy change.
    nonisolated private static func proxyGuardEnabled() throws -> Bool {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/io.github.clash-verge-rev.clash-verge-rev/verge.yaml")
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.readSettings }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
              (1...524288).contains(info.st_size),
              let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 524289),
              data.count == info.st_size else { throw Failure.readSettings }
        guard let enabled = VergeFlags.proxyGuard(in: data) else { throw Failure.readSettings }
        return enabled
    }

    func refresh() async {
        guard features.enabled.contains(.verge), pending == nil else { return }
        generation &+= 1
        let ticket = generation
        let snapshot = await Self.sample()
        if ticket == generation && !Task.isCancelled && flags != snapshot { flags = snapshot }
    }

    // Keep the operation alive even if the user dismisses the panel.
    func request(_ change: VergeChange) {
        guard features.enabled.contains(.verge), pending == nil, flags[change.key] == !change.target else { return }
        pending = change
        generation &+= 1
        Task {
            defer { pending = nil }
            do {
                flags = try await Self.send(change)
            } catch {
                flags = await Self.sample()
                let alert = NSAlert()
                alert.messageText = "未能确认" + change.key.title + "切换"
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: "知道了")
                alert.addButton(withTitle: "打开 Clash Verge")
                NSApp.activate()
                if alert.runModal() == .alertSecondButtonReturn {
                    FoxModules.open(.verge) { NSSound.beep() }
                }
            }
        }
    }
}

struct VergeSwitchRow: View {
    @ObservedObject var control: VergeControl
    let switches: [VergeSwitch]
    let active: Bool
    var poll = true

    var body: some View {
        HStack(spacing: 8) {
            ForEach(switches, id: \.self) { key in
                let state = control.flags[key]
                HStack(spacing: 6) {
                    Image(systemName: key == .proxy ? "network" : "point.3.connected.trianglepath.dotted")
                        .foregroundStyle(state == true ? FoxStyle.accent : .secondary)
                        .accessibilityHidden(true)
                    Text(key.title)
                    Spacer(minLength: 0)
                    if control.pending?.key == key {
                        ProgressView().controlSize(.small)
                    } else if let state {
                        Toggle(key.title, isOn: Binding(get: { state }, set: { target in
                            control.request(VergeChange(key: key, target: target))
                        })).toggleStyle(.switch).labelsHidden().controlSize(.small).tint(.green)
                            .disabled(control.pending != nil)
                    } else {
                        Text(control.flags.foreign && key == .proxy ? "其他" : "—")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 11).frame(maxWidth: .infinity, minHeight: 31)
                .background(Color.primary.opacity(0.045), in: .rect(cornerRadius: 10))
                .help(control.flags.hint(key))
            }
        }
        .task(id: active && poll) {
            guard active && poll else { return }
            while !Task.isCancelled {
                await control.refresh()
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }
}
