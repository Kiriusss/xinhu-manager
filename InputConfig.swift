import Foundation

enum InputChange: Sendable {
    case menubarIndicator(Bool), fullWidthPunctuation(Bool)
    case defaultEnglish(Bool), englishMode(Bool), rememberModePerApp(Bool), shiftSwitch(Bool)
    case pageSize(Int)
    case scheme(String), appearance(String), traditionalVariant(String)
    case fuzzy(String, Bool)

    fileprivate var edit: (String, String) {
        switch self {
        case .menubarIndicator(let x): ("menubarIndicator", String(x))
        case .fullWidthPunctuation(let x): ("fullWidthPunctuation", String(x))
        case .defaultEnglish(let x): ("defaultEnglish", String(x))
        case .englishMode(let x): ("englishMode", String(x))
        case .rememberModePerApp(let x): ("rememberModePerApp", String(x))
        case .shiftSwitch(let x): ("shiftSwitch", String(x))
        case .pageSize(let x): ("pageSize", String(x))
        case .scheme(let x): ("scheme", x)
        case .appearance(let x): ("appearance", x)
        case .traditionalVariant(let x): ("traditionalVariant", x)
        case .fuzzy(let key, let enabled): ("fuzzy." + key, String(enabled))
        }
    }
}

/// A saved policy snapshot. The IME owns its live Chinese / English state.
struct InputConfig: Equatable, Sendable, Decodable {
    let menubarIndicator, fullWidthPunctuation, englishMode, shiftSwitch: Bool
    /// Used for initial mode and per-app defaults only when modePolicyEnabled.
    let defaultEnglish, rememberModePerApp: Bool
    let vietnameseSwitch: Bool
    /// The stored request only. Whether the host attached a predictor is private to its engine.
    let cloudConfigured: Bool
    let fuzzy: [String: Bool]
    let pageSize: Int
    let scheme, appearance, traditionalVariant: String
    private let revision: String
    var modePolicyEnabled: Bool { englishMode && shiftSwitch }

    static let schemeChoices: [(key: String, label: String)] = [
        ("pinyin", "全拼"), ("xiaohe", "小鹤双拼"), ("ziranma", "自然码双拼"),
        ("microsoft", "微软双拼"), ("sogou", "搜狗双拼"), ("abc", "智能 ABC 双拼"),
        ("xiaolang", "小浪双拼"), ("shoudao", "首道双拼"), ("jiajia", "拼音加加双拼"),
        ("ziguang", "紫光双拼"), ("zhuyin", "大千注音")
    ]
    static let appearanceChoices: [(key: String, label: String)] = [
        ("system", "跟随系统"), ("light", "浅色"), ("dark", "深色")
    ]
    static let traditionalChoices: [(key: String, label: String)] = [
        ("off", "简体"), ("standard", "通用繁体"), ("taiwan", "台湾繁体"), ("hongkong", "香港繁体")
    ]
    static let fuzzyChoices: [(key: String, label: String)] = [
        "z_zh", "c_ch", "s_sh", "n_l", "f_h", "l_r", "an_ang", "en_eng", "in_ing", "eng_ong"
    ].map { ($0, $0.replacingOccurrences(of: "_", with: " = ")) }

    private static var liveDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Qingjian", isDirectory: true)
    }

    static func load() throws -> Self { try load(in: liveDirectory) }
    func updating(_ change: InputChange) throws -> Self { try updating(change, in: Self.liveDirectory) }

    // Explicit directory overloads let tests work entirely in isolated fixtures.
    static func load(in directory: URL) throws -> Self {
        try exchange(directory, "", "", "")
    }
    func updating(_ change: InputChange, in directory: URL) throws -> Self {
        let (key, value) = change.edit
        return try Self.exchange(directory, key, value, revision)
    }

    private static func exchange(_ directory: URL, _ field: String, _ value: String,
                                 _ revision: String) throws -> Self {
        guard directory.isFileURL, !field.utf8.contains(0), !value.utf8.contains(0), !directory.path.utf8.contains(0)
        else { throw HXInputError(code: -4) }
        var buffer = [UInt8](repeating: 0, count: 2048)
        let n = buffer.withUnsafeMutableBufferPointer {
            HXInputConfig(directory.path, field, value, revision, $0.baseAddress, $0.count)
        }
        guard n > 0, n <= buffer.count else { throw HXInputError(code: n) }
        do { return try JSONDecoder().decode(Self.self, from: Data(buffer.prefix(Int(n)))) }
        catch { throw HXInputError(code: -7) }
    }
}

private struct HXInputError: LocalizedError {
    let code: Int32
    var errorDescription: String? {
        switch code {
        case -1: "未找到心狐输入法配置，请先在输入法设置中保存配置。"
        case -2: "配置文件或目录权限异常，已停止访问。"
        case -3: "输入法配置格式异常，请在原输入法设置中检查。"
        case -4: "输入法不支持此选项或取值。"
        case -5: "配置已被修改或正在写入，请刷新后重试。"
        case -6: "当前配置写法不支持安全编辑，请使用原输入法设置。"
        default: "无法读写心狐输入法配置，请刷新后检查。"
        }
    }
}
