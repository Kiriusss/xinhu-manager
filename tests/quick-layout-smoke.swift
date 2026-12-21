import Foundation

@main
struct QuickLayoutSmoke {
    static func main() throws {
        let initial = QuickLayout(raw: "")
#if XINHU_TABLET
        precondition(initial.pages == [0,1,6,7] && initial.controls == ["proxy","tun"])
        precondition(initial.pages.map(QuickLayout.title) == ["概览","硬件","代理","CC Switch"])
        precondition(QuickModule.allCases == [.verge, .usage] && initial.moreItems.isEmpty)
        let suite = "xinhu.layout." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let legacy: [String: Any] = [
            "pageRows": [7,3,1,5,2,4,0,6].map { ["id": $0, "visible": $0 != 1] as [String: Any] },
            "controlRows": [["id":"tun","visible":true],["id":"proxy","visible":false]]
        ]
        let oldData = try JSONSerialization.data(withJSONObject: legacy)
        let migrated = QuickLayout(raw: String(decoding: oldData, as: UTF8.self))
        precondition(migrated.pages == [7,0,6] && migrated.controls == ["tun"])
        prefs.set(5, forKey:"panel.page")
        prefs.set("verge", forKey:QuickModule.preference)
        migrated.restoreSelection(in:prefs)
        precondition(prefs.integer(forKey:"panel.page") == 6)
        prefs.set(2, forKey:"panel.page")
        migrated.restoreSelection(in:prefs)
        precondition(prefs.integer(forKey:"panel.page") == 7)
        for mask in 1...15 {
            var custom = initial
            for (i,id) in initial.pages.enumerated() where mask & (1 << i) == 0 { custom.editPage(id, .show(false)) }
            precondition(QuickModule.usage.destination(in: custom) == 7 && QuickModule.verge.destination(in: custom) == 6)
            precondition(QuickLayout(raw:custom.raw) == custom)
        }
        var layout = initial
        layout.editControl("tun", .up)
        layout.editPage(7, .up)
        layout.editPage(7, .up)
        layout.editPage(7, .up)
        precondition(layout.pages == [7,0,1,6])
        print("PASS tablet layout migration, all 15 page combinations and shortcuts")
#else
        precondition(initial.pages == [0,1,2,6,7,5] && initial.controls == ["proxy", "tun"])
        precondition(initial.pages.map(QuickLayout.title) == ["概览","硬件","模型","代理","CC Switch","更多"])
        precondition(initial.moreItems == [.sync,.input,.local])
        precondition(QuickModule.usage.destination(in: initial) == 7 && QuickModule.verge.destination(in: initial) == 6)
        precondition(QuickModule.input.destination(in: initial) == 5 && QuickModule.sync.destination(in: initial) == 5)
        let suite = "xinhu.layout." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(5, forKey: "panel.page")
        prefs.set("usage", forKey: QuickModule.preference)
        initial.restoreSelection(in: prefs)
        precondition(prefs.integer(forKey: "panel.page") == 7)
        precondition(prefs.string(forKey: QuickModule.preference) == "sync")
        prefs.set(4, forKey: "panel.page")
        initial.restoreSelection(in: prefs)
        precondition(prefs.integer(forKey: "panel.page") == 5)
        precondition(prefs.string(forKey: QuickModule.preference) == "input")
        var old = initial
        old.editPage(3, .show(true))
        old.editPage(4, .show(true))
        old.editPage(6, .show(false))
        old.editPage(7, .show(false))
        old.restoreSelection(in: prefs)
        precondition(prefs.integer(forKey: "panel.page") == 4)
        precondition(QuickLayout(raw: old.raw).moreItems == [.verge, .usage, .local])
        precondition(QuickModule.usage.destination(in: old) == 5)
        for mask in 1...255 {
            var custom = initial
            for page in 0...7 { custom.editPage(page, .show(true)) }
            for page in 0...7 where mask & (1 << page) == 0 { custom.editPage(page, .show(false)) }
            let primary = custom.pages.compactMap(QuickModule.pinned)
            let items = primary + custom.moreItems
            precondition(items.count == QuickModule.allCases.count && Set(items) == Set(QuickModule.allCases))
            precondition(QuickLayout(raw: custom.raw) == custom)
        }
        print("PASS selected content migration and unique module destinations across 255 layouts")
        var layout = initial
        layout.editControl("tun", .up)
        precondition(layout.controls == ["tun", "proxy"])
        layout.editControl("tun", .show(false))
        layout.editControl("proxy", .show(false))
        precondition(QuickLayout(raw: layout.raw).controls.isEmpty)
        layout.editControl("proxy", .show(true))
        layout.editControl("tun", .show(true))
        layout.editPage(3, .show(true))
        layout.editPage(4, .show(true))
        for _ in 0..<8 { layout.editPage(7, .up) }
        precondition(layout.pages == [7, 0, 1, 2, 6, 5, 3, 4])
        layout.editPage(4, .down)
        layout.editPage(99, .show(true))
        layout.editControl("unknown", .show(true))
        layout.editPage(1, .show(false))
        layout.editPage(1, .show(true))
        precondition(layout.pages == [7, 0, 1, 2, 6, 5, 3, 4])
#endif
        for id in 0...7 { layout.editPage(id, .show(false)) }
        precondition(layout.pages == [7] && layout.controls == ["tun", "proxy"])
        let restored = QuickLayout(raw: layout.raw)
        precondition(restored == layout && restored.raw == layout.raw)
        print("PASS panel defaults, order, visibility, last page protection and serialization")

        let data = Data(layout.raw.utf8)
        var object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let pages = object["pageRows"] as! [[String: Any]]
        let controls = object["controlRows"] as! [[String: Any]]
        func checkInvalid(_ key: String, _ rows: [[String: Any]]) throws {
            object[key] = rows
            let value = try JSONSerialization.data(withJSONObject: object)
            precondition(QuickLayout(raw: String(decoding: value, as: UTF8.self)) == initial)
        }
        try checkInvalid("pageRows", pages.map { ["id":$0["id"]!, "visible":false] })
        try checkInvalid("pageRows", [pages[1]] + pages.dropFirst())
        try checkInvalid("pageRows", [["id": 8, "visible": true]] + pages.dropFirst())
        object["pageRows"] = pages
        try checkInvalid("controlRows", [controls[0], controls[0]])
        try checkInvalid("controlRows", [])
        try checkInvalid("controlRows", [["id":"other", "visible":true], controls[1]])
        for raw in ["{", "null", "{}", String(repeating: " ", count: 4096) + layout.raw] {
            precondition(QuickLayout(raw: raw) == initial)
        }
        print("PASS corrupt, duplicate, missing, oversized and unrecognized preferences restore defaults")
    }
}
