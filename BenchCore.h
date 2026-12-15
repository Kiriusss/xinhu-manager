#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

enum {
    HXBenchSingle = 1, HXBenchMulti = 2, HXBenchGPU = 4, HXBenchMemory = 8, HXBenchDisk = 16
};
enum {
    HXBenchOK = 0, HXBenchCancelled, HXBenchBusy, HXBenchInvalid, HXBenchThermal,
    HXBenchPressure, HXBenchNoGPU, HXBenchMetalError, HXBenchVerification,
    HXBenchDiskSpace, HXBenchDiskError, HXBenchResource
};
typedef struct HXBenchReply {
    int32_t code;
    double value, secondary, seconds;
} HXBenchReply;

// One token per run. Cancellation is thread safe. The caller keeps the token
// alive until both the synchronous run and any cancellation handler return.
void *HXBenchCreate(void);
void HXBenchCancel(void *token);
void HXBenchDestroy(void *token);
HXBenchReply HXBenchRun(void *token, int32_t mask, int32_t stressSeconds, int32_t duty);

#ifdef __cplusplus
}
#endif
