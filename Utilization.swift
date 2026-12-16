struct MacUsage: Sendable {
    var cpuPercent, gpuPercent: Double?
    var usedGiB, totalGiB, wiredGiB, compressedGiB, swapUsedGiB: Double?
    var diskAvailableGiB, diskTotalGiB, diskReadBps, diskWriteBps: Double?
    var networkRxBps, networkTxBps: Double?
    var batteryPercent: Double?
    var isCharging, onACPower: Bool?
    var memoryPressureLevel: Int?
}

// The pointer is owned here and all mutable sample state is guarded by the C++ mutex.
final class MacUsageMeter: @unchecked Sendable {
    private let handle = HXHardwareCreate()

    init() {}
    deinit { HXHardwareDestroy(handle) }

    func sample() -> MacUsage {
        let s = HXHardwareRead(handle)
        return MacUsage(
            cpuPercent: HXMetric(s.cpuPercent), gpuPercent: HXMetric(s.gpuPercent),
            usedGiB: HXMetric(s.usedGiB), totalGiB: HXMetric(s.totalGiB),
            wiredGiB: HXMetric(s.wiredGiB), compressedGiB: HXMetric(s.compressedGiB),
            swapUsedGiB: HXMetric(s.swapUsedGiB),
            diskAvailableGiB: HXMetric(s.diskAvailableGiB), diskTotalGiB: HXMetric(s.diskTotalGiB),
            diskReadBps: HXMetric(s.diskReadBps), diskWriteBps: HXMetric(s.diskWriteBps),
            networkRxBps: HXMetric(s.networkRxBps), networkTxBps: HXMetric(s.networkTxBps),
            batteryPercent: HXMetric(s.batteryPercent),
            isCharging: s.isCharging < 0 ? nil : s.isCharging != 0,
            onACPower: s.onACPower < 0 ? nil : s.onACPower != 0,
            memoryPressureLevel: s.memoryPressureLevel < 0 ? nil : Int(s.memoryPressureLevel)
        )
    }

    private func HXMetric(_ value: Double) -> Double? {
        value.isFinite && value >= 0 ? value : nil
    }
}
