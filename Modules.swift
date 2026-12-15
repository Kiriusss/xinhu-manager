import SwiftUI
import AppKit
import Carbon
import Darwin

// No commands, arguments, URLs, scripts, or plugin binaries cross the module API.
// Built-in functions are separate from the file-based, read-only extension API.
private enum FoxDisk {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let support = home.appendingPathComponent("Library/Application Support")
    static let folder = support.appendingPathComponent("XinhuManager/Modules")
    static let syncID = "local.kirius.xinhu"
    static let inputID = "app.qingjian.inputmethod"

    struct App: Sendable, Equatable {
        let url: URL
        let identifier: String
        let version: String
    }

    struct Definition: Decodable, Sendable {
        let schema: Int
        let id, name: String
        let app, bundleID: String?
        let allowOpen: Bool?
    }
    struct Report: Decodable, Sendable {
        enum State: String, Decodable, Sendable {
            case idle, busy, ok, warning, error
            var label: String {
                switch self {
                case .idle: "空闲"
                case .busy: "忙碌"
                case .ok: "正常"
                case .warning: "提醒"
                case .error: "异常"
                }
            }
        }
        let schema: Int
        let state: State
        let updatedAt: Int64
        let message: String?
    }
    struct Item: Sendable {
        let spec: Definition
        let app: App?
        var report: Report?
        var issue: String?
        var warning: Bool {
            issue != nil || report?.state == .warning || report?.state == .error
        }
    }
    struct Catalog: Sendable {
        var sync, input: App?
        var details: SyncReport?
        var transfer = false
        var extensions: [Item] = []
        var invalid = 0
        var warnings: Int { invalid + extensions.filter(\.warning).count + (details?.warning == true ? 1 : 0) }
    }

    // Reject links in any path component, non-regular files, and non-local mounts.
    // Limit reads even if a writer replaces or grows a file during the scan.
    private static func descriptor(_ url: URL, directory: Bool = false) -> Int32 {
        let flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY
        let fd = open(url.path, flags | (directory ? O_DIRECTORY : 0))
        guard fd >= 0 else { return -1 }
        var fs = statfs()
        guard fstatfs(fd, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else {
            close(fd)
            return -1
        }
        return fd
    }

    private static func bytes(_ url: URL, limit: Int = 8192, fresh: TimeInterval? = nil) -> Data? {
        let fd = descriptor(url)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= limit else { return nil }
        if let fresh {
            let stamp = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) * 1e-9
            guard (0...fresh).contains(Date().timeIntervalSince1970 - stamp) else { return nil }
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try? handle.read(upToCount: limit + 1), data.count == info.st_size else { return nil }
        return data
    }

    // Enumerate one directory only. A missing module directory is the default.
    private static func names(_ url: URL, invalid: inout Int) -> [String] {
        let fd = descriptor(url, directory: true)
        guard fd >= 0 else {
            if errno != ENOENT { invalid += 1 }
            return []
        }
        guard let directory = fdopendir(fd) else { close(fd); invalid += 1; return [] }
        defer { closedir(directory) }
        var files: [String] = []
        var scanned = 0
        while let entry = readdir(directory) {
            scanned += 1
            guard scanned <= 128 else { invalid += 1; break }
            let size = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(decoding: $0.prefix(size), as: UTF8.self) }
            if !name.hasPrefix("."), name.hasSuffix(".json"), !name.hasSuffix(".status.json") {
                files.append(name)
            }
        }
        return files.sorted()
    }

    private static func safe(_ text: String, max: Int) -> Bool {
        !text.isEmpty && text.count <= max && text.utf8.count <= max * 4 &&
        text == text.trimmingCharacters(in: .whitespacesAndNewlines) &&
        !text.unicodeScalars.contains { CharacterSet.controlCharacters.union(.newlines).contains($0) }
    }

    private static func component(_ name: String) -> Bool {
        safe(name, max: 96) && !name.hasPrefix(".") &&
        !name.contains(where: { "/\\:".contains($0) })
    }

    static func verify(_ url: URL, id: String) -> App? {
        guard let data = bytes(url.appendingPathComponent("Contents/Info.plist"), limit: 524288),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == id,
              info["CFBundlePackageType"] as? String == "APPL",
              let binary = info["CFBundleExecutable"] as? String, component(binary) else { return nil }
        let fd = descriptor(url.appendingPathComponent("Contents/MacOS/" + binary))
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var infoFile = stat()
        guard fstat(fd, &infoFile) == 0, infoFile.st_mode & S_IFMT == S_IFREG,
              infoFile.st_mode & 0o111 != 0 else { return nil }
        let version = info["CFBundleShortVersionString"] as? String ?? ""
        return App(url: url, identifier: id, version: safe(version, max: 20) ? version : "")
    }

    static func resolve(_ spec: Definition) -> App? {
        guard let name = spec.app, let id = spec.bundleID else { return nil }
        for base in [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")] {
            if let app = verify(base.appendingPathComponent(name), id: id) { return app }
        }
        return nil
    }

    private static func knownKeys(_ data: Data, allowed: Set<String>) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return Set(object.keys).isSubset(of: allowed) && !object.values.contains { $0 is NSNull }
    }
    static func definition(_ data: Data, file: String) -> Definition? {
        guard data.count <= 8192,
              knownKeys(data, allowed: ["schema","id","name","app","bundleID","allowOpen"]),
              let spec = try? JSONDecoder().decode(Definition.self, from: data),
              spec.schema == 1, spec.id.wholeMatch(of: /[a-z][a-z0-9-]{0,39}/) != nil,
              file == spec.id + ".json", !["sync","input"].contains(spec.id),
              safe(spec.name, max: 24), !["心狐同步","心狐输入法"].contains(spec.name) else { return nil }
        if let app = spec.app, let id = spec.bundleID {
            guard component(app), app.hasSuffix(".app"), id.utf8.count <= 128,
                  id.wholeMatch(of: /[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+/) != nil,
                  id != syncID, id != inputID, id != Bundle.main.bundleIdentifier else { return nil }
        } else if spec.app != nil || spec.bundleID != nil || spec.allowOpen == true {
            return nil
        }
        return spec
    }
    static func report(_ data: Data) -> Report? {
        guard data.count <= 8192, knownKeys(data, allowed: ["schema","state","updatedAt","message"]),
              let note = try? JSONDecoder().decode(Report.self, from: data),
              note.schema == 1, note.message.map({ safe($0, max: 60) }) ?? true else { return nil }
        return note
    }

    // Mirrors KiriusDrive's 12-second heartbeat expiration. Only the transfer ID
    // and phase are decoded. The API does not invoke kdrive or delete old files.
    private static func recentTransfer() -> Bool {
        struct Target: Decodable { let activeId: String }
        struct File: Decodable { let phase: String }
        struct Beat: Decodable { let id, phase: String; let files: [File]? }
        var base = support.appendingPathComponent("XinhuSync")
        let targets = base.appendingPathComponent("backup-targets.json")
        let valid = /[0-7][0-9A-HJKMNP-TV-Z]{25}/
        if FileManager.default.fileExists(atPath: targets.path) {
            guard let data = bytes(targets, limit: 65536),
                  let id = (try? JSONDecoder().decode(Target.self, from: data))?.activeId else { return false }
            if id != "nas" {
                guard id.wholeMatch(of: valid) != nil else { return false }
                base = base.appendingPathComponent("usb-profiles/" + id)
            }
        }
        let transfers = base.appendingPathComponent("transfers")
        var ignored = 0
        for name in names(transfers, invalid: &ignored).prefix(32) {
            let id = String(name.dropLast(5))
            guard id.wholeMatch(of: valid) != nil,
                  let data = bytes(transfers.appendingPathComponent(name), limit: 65536, fresh: 12),
                  let beat = try? JSONDecoder().decode(Beat.self, from: data), beat.id == id else { continue }
            if let files = beat.files, !files.isEmpty {
                if files.contains(where: { $0.phase == "transferring" }) { return true }
            } else if beat.phase == "transferring" { return true }
        }
        return false
    }

    static func scan() -> Catalog {
        var result = Catalog()
        result.sync = verify(URL(fileURLWithPath: "/Applications/心狐同步.app"), id: syncID)
        result.input = verify(home.appendingPathComponent("Library/Input Methods/Qingjian.app"), id: inputID)
            ?? verify(URL(fileURLWithPath: "/Library/Input Methods/Qingjian.app"), id: inputID)
        if result.sync != nil, let data = bytes(support.appendingPathComponent("XinhuManager/Bridge/sync.json"), fresh: 12),
           let d = try? JSONDecoder().decode(SyncReport.self, from: data), d.schema == 1,
           d.pid > 0, ["nas","usb"].contains(d.destinationType),
           safe(d.scheduleStatus, max: 80), safe(d.connectionLabel, max: 42),
           (0...12).contains(Date().timeIntervalSince1970 - Double(d.updatedAt)) {
            result.details = d
        } else if result.sync != nil { result.transfer = recentTransfer() }
        let files = names(folder, invalid: &result.invalid)
        result.invalid += max(0, files.count - 16)
        for name in files.prefix(16) {
            guard let data = bytes(folder.appendingPathComponent(name)), let spec = definition(data, file: name) else {
                result.invalid += 1
                continue
            }
            var item = Item(spec: spec, app: resolve(spec))
            let status = folder.appendingPathComponent(spec.id + ".status.json")
            var info = stat()
            if lstat(status.path, &info) == 0 {
                if let data = bytes(status), let note = report(data) {
                    if (-5...90).contains(Date().timeIntervalSince1970 - Double(note.updatedAt)) {
                        item.report = note
                    } else { item.issue = "快照已过期或时间有误" }
                } else { item.issue = "无法读取快照" }
            }
            result.extensions.append(item)
        }
        return result
    }
}

@MainActor
enum FoxModules {
    private static var current: FoxDisk.Catalog?
    private static var pending: Task<FoxDisk.Catalog, Never>?
    private static var checkedAt: TimeInterval = -100

    // The collapsed control only consults a cache. Reads happen off the main thread.
    static var transferring: Bool { current?.transfer == true }
    static func summary() -> (text: String, warning: Bool) {
        if pending == nil && ProcessInfo.processInfo.systemUptime - checkedAt >= 8 {
            Task { _ = await refresh() }
        }
        if let n = current?.warnings, n > 0 { return ("\(n) 项提醒", true) }
        if transferring { return ("正在同步", false) }
        return ("\(2 + (current?.extensions.count ?? 0)) 个模块", false)
    }

    fileprivate static func refresh() async -> FoxDisk.Catalog {
        if let pending { return await pending.value }
        let job = Task { @MainActor in
            var value = await Task.detached(priority: .utility) { FoxDisk.scan() }.value
            if let d = value.details {
                if let app = NSRunningApplication(processIdentifier: d.pid), !app.isTerminated,
                   app.bundleIdentifier == FoxDisk.syncID,
                   app.bundleURL?.standardizedFileURL.path == value.sync?.url.standardizedFileURL.path {
                    value.transfer = d.transferring
                } else { value.details = nil }
            }
            return value
        }
        pending = job
        let result = await job.value
        checkedAt = ProcessInfo.processInfo.systemUptime
        current = result
        pending = nil
        return result
    }

    fileprivate static func running(_ app: FoxDisk.App?) -> Bool {
        guard let app else { return false }
        return NSRunningApplication.runningApplications(withBundleIdentifier: app.identifier).contains {
            !$0.isTerminated && $0.bundleURL?.standardizedFileURL.path == app.url.standardizedFileURL.path
        }
    }

    enum Destination: String { case quick, overview, projects, queue, settings, strategy, inputSettings }
    static func open(_ page: Destination, failure: @escaping @MainActor @Sendable () -> Void) {
        let completion: @Sendable (NSRunningApplication?, (any Error)?) -> Void = { _, error in
            if error != nil { Task { @MainActor in failure() } }
        }
        if page == .inputSettings {
            let path = "Contents/Applications/QingjianSettings.app"
            for base in [FoxDisk.home.appendingPathComponent("Library"), URL(fileURLWithPath: "/Library")] {
                guard let ime = FoxDisk.verify(base.appendingPathComponent("Input Methods/Qingjian.app"), id: FoxDisk.inputID),
                      let app = FoxDisk.verify(ime.url.appendingPathComponent(path), id: "app.qingjian.settings") else { continue }
                NSWorkspace.shared.openApplication(at: app.url, configuration: .init(), completionHandler: completion)
                return
            }
            return failure()
        }
        guard let sync = FoxDisk.verify(URL(fileURLWithPath: "/Applications/心狐同步.app"), id: FoxDisk.syncID),
              let url = URL(string: "xinhu-sync://manager/" + page.rawValue) else { return failure() }
        NSWorkspace.shared.open([url], withApplicationAt: sync.url, configuration: .init(), completionHandler: completion)
    }

    fileprivate static func inputState() -> (String, Bool) {
        let id = FoxDisk.inputID
        func value(_ source: TISInputSource, _ key: CFString) -> String? {
            guard let raw = TISGetInputSourceProperty(source, key) else { return nil }
            return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
        }
        if let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
           value(source, kTISPropertyBundleID) == id || value(source, kTISPropertyInputSourceID) == id + ".Hans" {
            return ("当前输入法", true)
        }
        let filter = [kTISPropertyInputSourceID as String: id + ".Hans"] as CFDictionary
        guard let all = TISCreateInputSourceList(filter, true)?.takeRetainedValue(),
              CFArrayGetCount(all) > 0 else { return ("未检测到输入源", false) }
        guard let enabled = TISCreateInputSourceList(filter, false)?.takeRetainedValue() else {
            return ("状态未知", false)
        }
        return CFArrayGetCount(enabled) > 0 ? ("已启用", true) : ("未启用", false)
    }
}

@MainActor
struct FoxModulesView: View {
    private let sea = Color(red: 0.02, green: 0.56, blue: 0.52)
    private let iris = Color(red: 0.41, green: 0.37, blue: 0.88)
    @State private var catalog: FoxDisk.Catalog?
    @State private var confirm: FoxDisk.App?
    @State private var copied = false
    @ObservedObject private var relay = ModeRelay.shared
    @State private var settings = InputPreferences()
    private enum Page { case home, sync, input }
    @State private var page = Page.home
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let c = catalog {
                if page == .home {
                    if c.extensions.count > 1 {
                        ScrollView { rows(c).padding(.vertical, 2) }.frame(height: 348)
                    } else { rows(c) }
                    footer(c)
                } else {
                    HStack(spacing: 8) {
                        Button { page = .home; failure = nil } label: {
                            Label("模块", systemImage: "chevron.left")
                        }.buttonStyle(.glass).controlSize(.small)
                        Text(page == .sync ? "心狐同步" : "心狐输入法").font(.headline)
                        Spacer()
                        Button(page == .sync ? "同步设置" : "完整设置") {
                            open(page == .sync ? .settings : .inputSettings)
                        }.buttonStyle(.glass).controlSize(.small)
                    }.padding(.horizontal, 2)
                    if page == .sync {
                        SyncDetail(report: c.details, live: FoxModules.running(c.sync), open: open)
                    } else {
                        InputDetail(settings: settings, mode: relay.current, source: FoxModules.inputState().0,
                                    keyboard: keyboardSettings)
                    }
                }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity).frame(height: 213)
            }
            if let failure {
                Text(verbatim: failure).foregroundStyle(.orange).font(.caption).lineLimit(2)
            }
        }
        .frame(width: 354)
        .task {
            while !Task.isCancelled {
                let result = await FoxModules.refresh()
                guard !Task.isCancelled else { break }
                catalog = result
                if result.input != nil { await settings.refresh() }
                do { try await Task.sleep(for: .seconds(3)) } catch { break }
            }
        }
        .alert("打开本机应用？", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
               presenting: confirm) { app in
            Button("取消", role: .cancel) {}
            Button("打开") { launch(app) }
        } message: { app in
            Text(verbatim: app.url.path + "\n" + app.identifier)
        }
    }

    private func rows(_ c: FoxDisk.Catalog) -> some View {
        let syncLive = FoxModules.running(c.sync)
        let d = c.details
        let input = relay.current
        let source = c.input == nil ? "未安装" : FoxModules.inputState().0
        let syncLabel = c.sync == nil ? "未安装" : d?.warning == true ? "需关注" :
            c.transfer ? "传输中" : d?.connectionLabel ?? (syncLive ? "运行中" : "未运行")
        let syncInfo = d.map { $0.target + " · " + ($0.transferring ? $0.speed : $0.scheduleStatus) }
            ?? (c.transfer ? "近 12 秒有传输记录" : "查看调度与传输队列")
        let imeInfo = settings.config.map { $0.schemeLabel + " · \($0.pageSize) 选 · " + $0.traditionalLabel }
            ?? (c.input == nil ? "系统输入源设置" : "查看输入偏好")
        return GlassEffectContainer(spacing: 5) {
            VStack(spacing: 10) {
                card(name: "心狐同步", icon: "arrow.triangle.2.circlepath", app: c.sync,
                     state: syncLabel, detail: syncInfo, color: d?.warning == true ? .orange : sea,
                     active: syncLive, button: c.sync == nil ? nil : "管理") { failure = nil; page = .sync }
                card(name: "心狐输入法", icon: "keyboard", app: c.input,
                     state: input.flatMap { $0.active ? $0.title : nil } ?? source, detail: imeInfo,
                     color: iris, active: c.input != nil, button: c.input == nil ? "键盘设置" : "管理") {
                    failure = nil
                    if c.input == nil { keyboardSettings() } else { page = .input }
                }
                ForEach(c.extensions, id: \.spec.id) { item in
                    let running = FoxModules.running(item.app)
                    let state = item.spec.app == nil ? "状态模块" :
                        item.app == nil ? "未找到应用" : running ? "运行中" : "未运行"
                    let info = item.report.map { note in
                        "报告 · " + note.state.label + (note.message.map { " · " + $0 } ?? "")
                    }
                    card(name: item.spec.name, icon: "puzzlepiece.extension", app: item.app,
                         state: item.warning ? "需关注" : state,
                         detail: item.issue ?? info ?? "尚无状态快照",
                         color: item.warning ? .orange : sea, active: item.warning || running,
                         button: item.spec.allowOpen == true && item.app != nil ? "打开应用" : nil) {
                        confirm = item.app
                    }
                }
            }
        }
    }

    private func card(name: String, icon: String, app: FoxDisk.App?, state: String, detail: String,
                      color: Color, active: Bool, button: String?, action: @escaping () -> Void) -> some View {
        let tint = active ? color : Color.secondary
        let text = (app?.version.isEmpty == false ? "v" + (app?.version ?? "") + "  ·  " : "") + detail
        return HStack(spacing: 11) {
            Group {
                if let app {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: app.url.path)).resizable().scaledToFit()
                } else {
                    Image(systemName: icon).font(.system(size: 21)).foregroundStyle(color)
                }
            }.frame(width: 43, height: 43).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 7) {
                    Text(verbatim: name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    Text(verbatim: state).font(.system(size: 10.5, weight: .medium))
                        .padding(.horizontal, 7).padding(.vertical, 3).foregroundStyle(tint)
                        .background(tint.opacity(0.11), in: Capsule()).fixedSize()
                }
                Text(verbatim: text).font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.tail).help(text)
            }
            Spacer(minLength: 0)
            if let button {
                Button(button, action: action).buttonStyle(.glass).controlSize(.small).fixedSize()
            }
        }
        .padding(.horizontal, 13).frame(maxWidth: .infinity, minHeight: 80)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
    }

    private func footer(_ c: FoxDisk.Catalog) -> some View {
        HStack(spacing: 9) {
            if c.invalid > 0 {
                Label("\(c.invalid) 项未载入", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    .help("请检查模块目录权限、定义文件格式和数量限制")
            } else {
                Label("本地扩展 \(c.extensions.count)", systemImage: "puzzlepiece.extension")
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let doc = Bundle.main.url(forResource: "MODULES", withExtension: "md") {
                Button("接口说明") { NSWorkspace.shared.activateFileViewerSelecting([doc]) }
                    .help("在访达中显示 MODULES.md")
            }
            Button(copied ? "已复制" : "复制目录") {
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(FoxDisk.folder.path, forType: .string)
            }.help(FoxDisk.folder.path)
        }
        .font(.system(size: 12, weight: .medium))
        .controlSize(.small).buttonStyle(.glass).padding(.horizontal, 4)
    }

    private func launch(_ app: FoxDisk.App) {
        failure = nil
        guard FoxDisk.verify(app.url, id: app.identifier) == app else {
            failure = "应用信息已改变，请刷新后重试。"
            return
        }
        NSWorkspace.shared.openApplication(at: app.url, configuration: .init()) { _, error in
            if error != nil { Task { @MainActor in failure = "无法打开应用，请在访达中检查安装。" } }
        }
    }

    private func open(_ page: FoxModules.Destination) {
        failure = nil
        FoxModules.open(page) { failure = "打开失败，请检查应用是否已安装。" }
    }

    private func keyboardSettings() {
        failure = nil
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension"),
              NSWorkspace.shared.urlForApplication(toOpen: url)?.path == "/System/Applications/System Settings.app",
              NSWorkspace.shared.open(url) else {
            failure = "请在系统设置的「键盘」中管理输入源。"
            return
        }
    }
}
