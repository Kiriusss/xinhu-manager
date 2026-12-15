import AppKit
import Darwin

// Read-only smoke test. No endpoint, application name or account is logged.
@main
struct ProcessSmoke {
    @MainActor static func main() async throws {
        let meter = ProcessMeter()
        let network = NetworkMeter()
        let initial = await meter.sample()
        let first = await network.sample()
        guard let mine = initial.first(where: { $0.pid == getpid() }) else {
            fatalError("Missing own process")
        }
        precondition(mine.cpu == nil && !mine.canQuit)
        precondition(mine.startMicros > 0 && mine.startMicros == HXProcessStartMicros(getpid()))
        precondition(HXProcessCheckOwner(getpid(), mine.startMicros) == 0)
        precondition(HXProcessStartMicros(-1) == 0)
        precondition(first.values.allSatisfy { $0.downBps == nil && $0.upBps == nil })
        try await Task.sleep(for: .milliseconds(450))
        let rows = await meter.sample()
        let current = await network.sample()
        guard let ownRow = rows.first(where: { $0.id == mine.id }) else {
            fatalError("Unstable process identity")
        }
        precondition(ownRow.cpu != nil && ownRow.memory > 0 && ownRow.readBps != nil)
        let stale = await network.connections(mine.pid, startMicros: mine.startMicros + 1)
        let staleError = await network.connectionIssue
        precondition(stale.isEmpty && staleError != nil)
        let joined = rows.filter { current[$0.pid]?.startMicros == $0.startMicros }
        let known = joined.filter { current[$0.pid]?.downBps != nil }
        print("PASS processes", rows.count, "network", joined.count, "rates", known.count, "rejected stale PID")
        if let example = known.max(by: { (current[$0.pid]?.received ?? 0) < (current[$1.pid]?.received ?? 0) }) {
            let flows = await network.connections(example.pid, startMicros: example.startMicros)
            let error = await network.connectionIssue
            precondition(error == nil || HXProcessStartMicros(example.pid) != example.startMicros)
            precondition(Set(flows.map(\.id)).count == flows.count)
            precondition(flows.allSatisfy { !$0.local.isEmpty && !$0.remote.isEmpty })
            print("PASS selected process flows", flows.count, "RTT samples", flows.filter { $0.rttMS != nil }.count)
        }
        await network.reset()
        let reset = await network.sample()
        precondition(reset.values.allSatisfy { $0.downBps == nil && $0.upBps == nil })
        print("PASS rate reset")
    }
}
