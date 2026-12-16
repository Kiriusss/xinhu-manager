import Foundation
import Metal

@main struct BenchSmoke {
    static func main() async throws {
        let reference = BenchKind.allCases.map {
            BenchResult(kind: $0, value: $0.baseline, secondary: $0 == .disk ? $0.baseline : nil, seconds: 1)
        }
        precondition(BenchEngine.totalScore(reference) == 1_000)
        precondition(BenchEngine.totalScore(Array(reference.dropFirst())) == nil)
        precondition(BenchEngine.totalScore(Array(repeating: reference[0], count: 5)) == nil)
        precondition(BenchResult(kind: .disk, value: 6_000, secondary: 1_500, seconds: 1).score == 1_000)
        precondition(BenchResult(kind: .disk, value: 6_000, secondary: nil, seconds: 1).score == 0)
        print("PASS scoring, missing components and duplicate rejection")

        for invalid in [Set<BenchKind>(), [.single], [.disk], [.multi, .disk]] {
            do {
                try await BenchEngine.stress(invalid, seconds: 1, load: 10)
                fatalError("Unsupported stress mask was accepted")
            } catch { }
        }
        let gpu = MTLCreateSystemDefaultDevice() != nil
        for kind in BenchKind.allCases {
            if kind == .gpu, !gpu {
                do {
                    _ = try await BenchEngine.run(.gpu)
                    fatalError("Score returned without a Metal device")
                } catch { print("SKIP GPU unavailable, no value returned") }
                continue
            }
            let result = try await BenchEngine.run(kind)
            precondition(result.seconds > 0 && result.value.isFinite && result.value > 0 && result.score > 0)
            if kind == .disk { precondition(result.secondary.map { $0.isFinite && $0 > 0 } == true) }
            else { precondition(result.secondary == nil) }
            print("PASS", kind.rawValue, "integrity and throughput")
        }

        let work = Task { try await BenchEngine.stress([.multi, .memory], seconds: 1, load: 10) }
        try await Task.sleep(for: .milliseconds(100))
        work.cancel()
        do {
            try await work.value
            fatalError("Stress cancellation was ignored")
        } catch is CancellationError { print("PASS cancellation") }

        let combined: Set<BenchKind> = gpu ? [.multi, .gpu, .memory] : [.multi, .memory]
        try await BenchEngine.stress(combined, seconds: 1, load: 10)
        print("PASS combined stress at 10% duty and automatic stop")
    }
}
