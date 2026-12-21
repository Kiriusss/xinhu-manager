import Foundation
import AppKit
import Metal

@main
struct CenterSmoke {
    @MainActor static func main() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let prefs = "xinhu.center.tests." + UUID().uuidString
        let store = UserDefaults(suiteName:prefs)!
        defer { store.removePersistentDomain(forName:prefs) }
        let live = Telemetry()
        var frame = Readings()
        let base = Date(timeIntervalSince1970:100)
        func point(_ n: Int, _ level: Double?) {
            frame.timestamp = base.addingTimeInterval(Double(n))
            frame.usage.cpuPercent = level
            live.ingest(frame,[])
        }
        point(0,20)
        point(1,40)
        point(1,90)
        point(2,nil)
        let cpu = live.rows.first { $0.id == "cpu" }!
        precondition(cpu.current == nil && cpu.minimum == 20 && cpu.maximum == 40 && cpu.mean == 30 && cpu.count == 2)
        precondition(live.history.count == 3)
        point(902,0)
        precondition(live.history.count == 2 && live.history.first?.time == base.addingTimeInterval(2))
        let csv = ReportFile.samples(live.history, [cpu])
        precondition(csv.contains("CPU 总占用") && csv.contains("\"0.0\"") && csv.contains("\"\""))
        precondition(ReportFile.csv([["=1+2","A\"B","-5"]]).contains("\"'=1+2\",\"A\"\"B\",\"-5\""))
        live.reset()
        precondition(live.history.isEmpty && live.rows.isEmpty && live["cpu"] == nil && live.first == nil)
        print("PASS missing values, duplicate rejection, rolling history, CSV, reset")
        // Match the companion widget protocol without sending a notification.
        precondition(PadSection.allCases.map(\.rawValue) == ["overview","touch","keyboard","display","power","update"])
        precondition(PadSwitch.allCases.map { $0.command(true) } ==
            ["touch_mode=trackpad","keyboard=1","rotation_lock=1","auto_rotate=1","als_enable=1","charge_limit=1"])
        precondition(PadSwitch.allCases.map { $0.command(false) } ==
            ["touch_mode=touch","keyboard=0","rotation_lock=0","auto_rotate=0","als_enable=0","charge_limit=0"])
        print("PASS control center routes and switch commands")
        if !CommandLine.arguments.contains("--monitor-only") {
            try await exerciseLab(store: store)
        }
        let ctl = Monitor()
        ctl.setCenterFeed { data, more in live.ingest(data,more) }
        for _ in 0..<70 {
            if live.history.count >= 2 { break }
            try await Task.sleep(for:.milliseconds(100))
        }
        precondition(live.history.count >= 2 && live.rows.count > 25)
        if OPDSample.detected {
            precondition(live["hot"] != nil && live["pressure"] != nil)
        }
        let count = live.history.count
        ctl.setCenterFeed(nil)
        try await Task.sleep(for:.milliseconds(1500))
        precondition(live.history.count == count)
        print("PASS desktop monitoring starts and stops, sensors",live.rows.count)
    }

    @MainActor static func exerciseLab(store: UserDefaults) async throws {
        let lab = TestLab(store:store)
        func awaitStop() async throws {
            for _ in 0..<800 {
                if !lab.busy { return }
                try await Task.sleep(for:.milliseconds(50))
            }
            lab.stop()
            fatalError("timeout")
        }
        lab.ceiling = 85
        let hot = ReadingPoint(time:Date(),values:["cpuMax":90])
        lab.stress(device:"fixture",point:hot)
        precondition(!lab.busy && lab.recent.isEmpty)
        lab.chosen = [.multi]
        lab.duration = 10
        lab.duty = 10
        lab.stress(device:"fixture",point:nil)
        precondition(lab.busy)
        lab.sample(ReadingPoint(time:Date(),values:["cpuMax":86,"hot":86,"pressure":0]))
        try await awaitStop()
        precondition(lab.recent.first?.complete == false && lab.recent.first?.status.contains("85") == true)
        precondition(lab.recent.first?.peaks["cpuMax"] == 86)
        print("PASS thermal cutoff preflight and in-run cancellation with synthetic values")
        if MTLCreateSystemDefaultDevice() != nil {
            lab.score(BenchKind.allCases,device:"fixture")
            lab.stress(device:"fixture",point:nil)
            precondition(lab.run?.isStress == false)
            try await awaitStop()
            guard let record = lab.recent.first, let score = record.total, score > 0 else {
                fatalError(lab.notice ?? "missing result")
            }
            precondition(record.results.count == 5 && record.report.contains("综合分"))
            let second = TestLab(store:store)
            precondition(second.recent.first?.id == record.id && second.recent.first?.total == score)
            print("PASS five-stage run, exclusion, history, report")
        }
        lab.chosen = [.multi,.memory]
        lab.stress(device:"fixture",point:nil)
        try await Task.sleep(for:.milliseconds(90))
        lab.stop("窗口关闭")
        try await awaitStop()
        precondition(lab.recent.first?.status == "窗口关闭")
        lab.clear()
        precondition(TestLab(store:store).recent.isEmpty)
        print("PASS stop on close and isolated history clear")
    }
}
