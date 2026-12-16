#pragma once

#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

// Members are absolute counters from a single process, not its children.
typedef struct HXProcessCounter {
    int32_t pid;
    uint32_t uid;
    uint64_t startMicros;
    uint64_t resident, footprint, diskRead, diskWrite;
    double cpuSeconds;   // negative if the kernel denied the request
    char name[128];
} HXProcessCounter;

HXProcessCounter *HXProcessSnapshot(size_t *count);
void HXProcessFree(HXProcessCounter *rows);
uint64_t HXProcessStartMicros(int32_t pid);
int HXProcessCheckOwner(int32_t pid, uint64_t startMicros);

#ifdef __cplusplus
}
#endif
