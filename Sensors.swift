struct SensorValues: Sendable {
    var pad: OPDSample? = nil
    var cpuWatts: Double? = nil
    var gpuWatts: Double? = nil
    var systemWatts: Double? = nil
    var cpuCelsius: Double? = nil
    var gpuCelsius: Double? = nil
    var cpuMaxCelsius: Double? = nil
    var gpuMaxCelsius: Double? = nil
    var batteryCelsius: Double? = nil
    var fan0RPM: Double? = nil
    var fan1RPM: Double? = nil
    var psvrWatts: Double? = nil
    var gpuReportWatts: Double? = nil
    var gpuCLPCWatts: Double? = nil
    var gpuPowerSource: String? = nil
}

// Keep the native reader on its serial sampling queue. The first energy sample
// establishes the baseline, and all unavailable measurements stay nil.
final class MacSensors {
    private let reader = OPDSample.detected ? nil : HXEnergyCreate()

    init() {}
    deinit { if let reader { HXEnergyDestroy(reader) } }

    func sample(full: Bool) -> SensorValues {
        if OPDSample.detected {
            guard let p = OPDSample.read() else { return SensorValues() }
            func mean(_ a: [Double]) -> Double? { a.isEmpty ? nil : a.reduce(0, +) / Double(a.count) }
            return SensorValues(pad: p, cpuCelsius: mean(p.cpu), gpuCelsius: mean(p.gpu),
                                cpuMaxCelsius: p.cpu.max(), gpuMaxCelsius: p.gpu.max(), batteryCelsius: p.battery)
        }
        let data = HXEnergyRead(reader,full ? 1 : 0)
        func valid(_ value: Double) -> Double? { value.isFinite ? value : nil }
        let source: String? = switch data.gpuSource {
        case 1: "GPU Energy"
        case 2: "AppleCLPC"
        case 3: "GPU Energy · AppleCLPC 校验"
        case 4: "双源读数不一致"
        default: nil
        }
        return SensorValues(
            cpuWatts: valid(data.cpuWatts), gpuWatts: valid(data.gpuWatts),
            systemWatts: valid(data.systemWatts),
            cpuCelsius: valid(data.cpuCelsius), gpuCelsius: valid(data.gpuCelsius),
            cpuMaxCelsius: valid(data.cpuMaxCelsius), gpuMaxCelsius: valid(data.gpuMaxCelsius),
            batteryCelsius: valid(data.batteryCelsius),
            fan0RPM: valid(data.fan0RPM), fan1RPM: valid(data.fan1RPM),
            psvrWatts: valid(data.psvrWatts),
            gpuReportWatts: valid(data.gpuReportWatts), gpuCLPCWatts: valid(data.gpuCLPCWatts),
            gpuPowerSource: source
        )
    }
}
