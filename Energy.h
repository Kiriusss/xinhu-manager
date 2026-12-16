#pragma once

#ifdef __cplusplus
extern "C" {
#endif

// Single-owner reader, sampled on one serial background queue. Missing readings are NaN.
typedef struct HXEnergy HXEnergy;
typedef struct {
    double cpuWatts, gpuWatts, systemWatts, psvrWatts;
    double cpuCelsius, gpuCelsius, cpuMaxCelsius, gpuMaxCelsius;
    double batteryCelsius, fan0RPM, fan1RPM;
    double gpuReportWatts, gpuCLPCWatts;
    int gpuSource;
} HXEnergySample;

HXEnergy *HXEnergyCreate(void);
void HXEnergyDestroy(HXEnergy *reader);
HXEnergySample HXEnergyRead(HXEnergy *reader, int full);

#ifdef __cplusplus
}
#endif
