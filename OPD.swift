import Foundation
import Darwin

// Opd2515TelemetryProto.h: CoreTelemetryV1. No serials or persistent device IDs.
struct OPDSample: Sendable {
    static let detected: Bool = {
        var size = 0
        return sysctlbyname("kern.opd2515.telemetry", nil, &size, nil, 0) == 0 && size > 0
    }()
    static func read() -> Self? {
        guard detected else { return nil }
        var bytes = [UInt8](repeating: 0, count: 296)
        var length = bytes.count
        let result = bytes.withUnsafeMutableBytes {
            sysctlbyname("kern.opd2515.telemetry", $0.baseAddress, &length, nil, 0)
        }
        guard result == 0, length == bytes.count else { return nil }
        return Self(bytes)
    }
    let perf, prime, gpuMHz, gpuBusy, hot, battery, volts, amps, watts, percent, refresh: Double?
    let cpu, gpu: [Double]
    let pressure: Int
    let plugged: Bool?
    var pressureName: String { ["正常","升高","严重","临界"][pressure] }
    var thermal: ProcessInfo.ThermalState { [ProcessInfo.ThermalState.nominal,.fair,.serious,.critical][pressure] }
    init?(_ b: [UInt8]) {
        guard b.count == 296 else { return nil }
        func i32(_ at: Int) -> Int {
            Int(Int32(littleEndian: b.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: Int32.self) }))
        }
        guard i32(0) == 1, i32(4) == 296, b[33] <= 3 else { return nil }
        let flags = i32(16)
        func valid(_ n: Int, _ range: ClosedRange<Int>, _ divisor: Double = 1) -> Double? {
            range.contains(n) ? Double(n) / divisor : nil
        }
        func zone(_ i: Int) -> Double? {
            let off = 40 + i * 2
            let raw = Int(Int16(bitPattern: UInt16(b[off]) | UInt16(b[off+1]) << 8))
            return valid(raw, -400...1600, 10)
        }
        let sensors = flags & 1 != 0 && (1...49).contains(b[35])
        cpu = sensors ? (Array(5...16) + Array(24...27)).compactMap(zone) : []
        gpu = sensors ? (33...40).compactMap(zone) : []
        hot = sensors ? valid(i32(36), -400...1600, 10) : nil
        perf = valid(i32(24), 1...5000)
        prime = valid(i32(28), 1...5000)
        pressure = Int(b[33])
        let graphics = flags & 2 != 0 && b[152] != 0
        gpuMHz = graphics ? valid(i32(160), 0...2000) : nil
        gpuBusy = graphics ? valid(Int(b[155]), 0...100) : nil
        refresh = flags & 4 != 0 ? valid(Int(b[171]), 1...240) : nil
        let bat = flags & 8 != 0 && b[208] == 1
        percent = bat ? valid(Int(b[209]), 0...100) : nil
        plugged = bat ? b[211] != 0 : nil
        battery = bat ? valid(i32(228), -4000...10000, 100) : nil
        volts = bat ? valid(i32(216), 1...12000, 1000) : nil
        amps = bat ? valid(i32(220), -30000...30000, 1000) : nil
        watts = bat ? valid(abs(i32(224)), 0...150000, 1000) : nil
    }
    var powerLabel: String {
        guard let amps else { return "电池功率" }
        return amps < 0 ? "电池放电" : amps > 0 ? "电池充电" : "电池功率"
    }
}
