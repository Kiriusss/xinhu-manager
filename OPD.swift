import Foundation
import Darwin

// Use the same typed telemetry protocol and zone calculations as the port.
struct OPDSample: Sendable {
    private static let key = "kern.opd2515.telemetry"
    private static let size = MemoryLayout<Opd2515CoreTelemetryV1>.size
    static let detected: Bool = {
        var n = 0
        return sysctlbyname(key, nil, &n, nil, 0) == 0 && n > 0
    }()
    static func read() -> Self? {
        guard detected else { return nil }
        var raw = Opd2515CoreTelemetryV1()
        var length = size
        guard sysctlbyname(key, &raw, &length, nil, 0) == 0, length == size else { return nil }
        return Self(raw)
    }

    let perf, prime, gpuMHz, gpuBusy, hot, battery, volts, amps, watts, percent, refresh: Double?
    let cpuMean, gpuMean, cpuPeak, gpuPeak: Double?
    let pressure: Int
    let plugged, automaticBrightness, limitEnabled: Bool?
    var pressureName: String { ["正常","升高","严重","临界"][pressure] }
    var thermal: ProcessInfo.ThermalState { [ProcessInfo.ThermalState.nominal,.fair,.serious,.critical][pressure] }

    init?(_ raw: Opd2515CoreTelemetryV1) {
        guard raw.abiVersion == OPD_TELEMETRY_ABI_VERSION, Int(raw.structSize) == Self.size,
              raw.thermalPressure <= 3 else { return nil }
        func has(_ flag: UInt32) -> Bool { raw.flags & flag != 0 }
        func valid<T: BinaryInteger>(_ n: T, _ range: ClosedRange<Int>, _ divisor: Double = 1) -> Double? {
            range.contains(Int(n)) ? Double(n) / divisor : nil
        }
        let sensors = has(HXPadSensors) && (1...49).contains(raw.tsensValidCount)
        var zones = Opd2515TsensZones()
        let means: (Double?,Double?) = withUnsafeBytes(of: raw.tsensDeciC) { bytes in
            let values = bytes.bindMemory(to: Int16.self)
            opd_tsens_zone_summary(values.baseAddress, &zones)
            func mean(_ indices: ClosedRange<Int>) -> Double? {
                let samples = values[indices].filter { opd_tsens_is_valid(Int32($0)) != 0 }
                guard sensors, !samples.isEmpty else { return nil }
                return samples.reduce(0.0) { $0 + Double($1) } / Double(samples.count) / 10
            }
            return (mean(0...27), mean(33...40))
        }
        cpuMean = means.0
        gpuMean = means.1
        cpuPeak = sensors ? valid(zones.cpuDeciC, -400...1600, 10) : nil
        gpuPeak = sensors ? valid(zones.gpuDeciC, -400...1600, 10) : nil
        hot = sensors ? valid(zones.maxDeciC, -400...1600, 10) : nil
        perf = valid(raw.cpuPerfMhz, 1...5000)
        prime = valid(raw.cpuPrimeMhz, 1...5000)
        pressure = Int(raw.thermalPressure)
        let graphics = has(HXPadGPU) && raw.gpuUp != 0
        gpuMHz = graphics ? valid(raw.gpuMhz, 0...2000) : nil
        gpuBusy = graphics ? valid(raw.gpuBusyPct, 0...100) : nil
        refresh = has(HXPadDisplay) ? valid(raw.dpuRefreshHz, 1...240) : nil
        automaticBrightness = has(HXPadDisplay) ? raw.alsAutoOn != 0 : nil
        let bat = has(HXPadBattery) && raw.batValid == 1
        limitEnabled = bat ? raw.chgLimitOn != 0 : nil
        percent = bat ? valid(raw.socPct, 0...100) : nil
        plugged = bat ? raw.usbOnline != 0 : nil
        battery = bat ? valid(raw.batCentiC, -4000...10000, 100) : nil
        volts = bat ? valid(raw.vbatMv, 1...12000, 1000) : nil
        amps = bat ? valid(raw.ibatMa, -30000...30000, 1000) : nil
        watts = bat ? valid(raw.powerMw, 0...150000, 1000) : nil
    }
    var chargeEstimate: Double? {
        guard let volts, let amps, amps > 0 else { return nil }
        return volts * amps
    }
    var powerLabel: String { chargeEstimate == nil ? "电池放电" : "充电估算" }
    var batteryPower: Double? { chargeEstimate ?? watts }
}
