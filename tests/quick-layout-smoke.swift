import Foundation

@main
struct QuickLayoutSmoke {
    @MainActor static func main() {
        let suite = "xinhu.layout." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let features = Features(defaults: prefs)
        let initial = features.layout
        precondition(features.enabled.isEmpty && initial.pages == [0, 1])
        precondition(initial.modules.isEmpty && initial.controls.isEmpty)
        prefs.set("true", forKey: Integration.verge.key)
        precondition(Features(defaults: prefs).enabled.isEmpty)
        prefs.removeObject(forKey: Integration.verge.key)
        for mask in 0..<8 {
            for (index, item) in Integration.allCases.enumerated() {
                features.toggle(item, on: mask & (1 << index) != 0)
            }
            let restored = Features(defaults: prefs)
            precondition(restored.enabled == features.enabled)
            for visible in 0..<16 {
                var layout = restored.layout
                for id in 0..<4 { layout.editPage(id, .show(visible & (1 << id) != 0)) }
                for id in 0..<4 { layout.editPage(id, .up) }
                precondition(layout.pages.contains(0) || layout.pages.contains(1))
                precondition(layout.controls.isEmpty == !features.enabled.contains(.verge))
                for module in QuickModule.allCases {
                    let enabled = features.enabled.contains(module.feature)
                    precondition(layout.allows(module.page) == enabled && layout.modules.contains(module) == enabled)
                    precondition(layout.pages.contains(module.page) == (enabled && visible & (1 << module.page) != 0))
                }
                precondition(QuickLayout(raw: layout.raw, enabled: features.enabled) == layout)
                let gated = QuickLayout(raw: layout.raw)
                precondition(gated.controls.isEmpty && gated.pages.allSatisfy { $0 < 2 })
            }
        }
        precondition(features.shouldHide(.usage) && features.shouldHide(.verge) && !features.shouldHide(.codex))
        features.setHidden(.usage, false)
        precondition(!Features(defaults: prefs).shouldHide(.usage) && features.shouldHide(.verge))
        features.setHidden(.usage, true)
        var custom = features.layout
        custom.editControl("tun", .up)
        custom.editPage(3, .up)
        precondition(custom.controls == ["tun", "proxy"] && custom.pages == [0,1,3,2])
        prefs.set(custom.raw, forKey: QuickLayout.preference)
        prefs.set(3, forKey: "panel.page")
        features.toggle(.usage, on: false)
        precondition(prefs.integer(forKey: "panel.page") == 0)
        features.toggle(.verge, on: false)
        precondition(features.layout.pages == [0, 1] && features.layout.controls.isEmpty)
        for raw in ["{", "null", "{}", String(repeating: " ", count: 4096) + custom.raw,
                    custom.raw.replacingOccurrences(of: "\"id\":3", with: "\"id\":1")] {
            precondition(QuickLayout(raw: raw) == initial)
        }
        print("PASS default opt-out, 8 integration sets × 16 layouts, persistence, stale selections, corrupt data")
    }
}
