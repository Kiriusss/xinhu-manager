import Darwin
import Foundation

@main struct HardwareSmoke {
    static func main() async throws {
        let profile = await HardwareProfile.load()
        let facts = Dictionary(uniqueKeysWithValues: profile.map { ($0.id, $0.value) })
        precondition(facts["memory.total"] != nil)
        precondition(HardwareProfile.chipName == (facts["cpu.brand"] ?? facts["system.model"] ?? "Mac"))
        precondition(facts["system.model"] != nil && facts["system.arch"] != nil)
        precondition(profile.allSatisfy { !$0.value.isEmpty && !$0.value.contains("/Users/") })
        let monitor = ExtraSensors()
        let first = await monitor.sample()
        let cores = first.filter { $0.id.hasPrefix("core.") }
        precondition(cores.count == ProcessInfo.processInfo.processorCount)
        precondition(cores.allSatisfy { $0.value == nil })
        precondition(first.filter { $0.unit == "B/s" || $0.unit == "IOPS" }.allSatisfy { $0.value == nil })
        try await Task.sleep(for: .milliseconds(400))
        let second = await monitor.sample()
        let readings = Dictionary(uniqueKeysWithValues: second.map { ($0.id, $0) })
        precondition(readings["vm.active"]?.value != nil && readings["vm.in"]?.value != nil)
        precondition(second.allSatisfy { $0.value?.isFinite != false })
        let loads = second.filter { $0.id.hasPrefix("core.") }.compactMap(\.value)
        precondition(loads.count == cores.count && loads.allSatisfy { (0...100).contains($0) })
        let io = second.filter { $0.unit == "B/s" || $0.unit == "IOPS" }.compactMap(\.value)
        precondition(io.allSatisfy { $0 >= 0 })
        await monitor.reset()
        let reset = await monitor.sample()
        precondition(reset.filter { $0.id.hasPrefix("core.") || $0.unit == "B/s" }.allSatisfy { $0.value == nil })
        print("PASS hardware facts", facts.count, "readings", second.count, "cores", loads.count, "rates", io.count)
        if CommandLine.arguments.contains("--inspect") {
            for item in profile { print(item.id, item.name, item.value) }
            for item in second { print(item.id, item.name, item.value.map { String(format:"%.3f", $0) } ?? "—", item.unit) }
            let timer = ContinuousClock()
            let dt = await timer.measure { for _ in 0..<40 { _ = await monitor.sample() } }
            print("Mean warm sampling time",dt / 40)
        }
    }
}
