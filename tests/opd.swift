import Foundation
@main struct CheckOPD {
    static func main() {
        var raw = Opd2515CoreTelemetryV1()
        precondition(OPDSample(raw) == nil)
        raw.abiVersion = 1
        raw.structSize = 296
        raw.flags = 15
        raw.tsensValidCount = 49
        raw.tsensDeciC.0 = 755
        raw.tsensDeciC.5 = 700
        raw.tsensDeciC.33 = 600
        raw.tsensDeciC.34 = -1000
        raw.tsensDeciC.44 = 805
        raw.gpuUp = 1; raw.gpuBusyPct = 71; raw.dpuRefreshHz = 120
        raw.batValid = 1; raw.socPct = 54; raw.ibatMa = -1000
        raw.vbatMv = 4000; raw.powerMw = 4000
        let s = OPDSample(raw)!
        precondition(s.cpuPeak == 75.5 && s.gpuPeak == 60 && s.hot == 80.5)
        precondition(s.amps == -1 && s.percent == 54 && s.watts == 4 && s.chargeEstimate == nil)
        precondition(s.gpuBusy == 71 && s.refresh == 120)
        raw.ibatMa = 2000; raw.powerMw = 0
        precondition(OPDSample(raw)?.chargeEstimate == 8)
        raw.flags = 0
        precondition(OPDSample(raw)?.cpuPeak == nil && OPDSample(raw)?.percent == nil)
        raw.structSize = 295
        precondition(OPDSample(raw) == nil)
        raw.structSize = 296; raw.abiVersion = 2
        precondition(OPDSample(raw) == nil)
    }
}
