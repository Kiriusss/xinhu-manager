#pragma once
#ifdef __cplusplus
extern "C" {
#endif

// All metrics are system-wide. Negative means unavailable, including the initial
// CPU and throughput readings. Byte rates are raw bytes per elapsed second.
typedef struct HXHardwareSample {
    double cpuPercent, gpuPercent;
    double usedGiB, totalGiB, wiredGiB, compressedGiB, swapUsedGiB;
    double diskAvailableGiB, diskTotalGiB, diskReadBps, diskWriteBps;
    double networkRxBps, networkTxBps;
    double batteryPercent;
    int isCharging, onACPower;
    int memoryPressureLevel;
} HXHardwareSample;

typedef struct HXHardwareMeter HXHardwareMeter;
HXHardwareMeter *HXHardwareCreate(void);
void HXHardwareDestroy(HXHardwareMeter *meter);
HXHardwareSample HXHardwareRead(HXHardwareMeter *meter);

#ifdef __cplusplus
}
#endif
