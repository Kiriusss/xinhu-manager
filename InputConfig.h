#pragma once
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

// Empty field/value/revision reads only. Returns the byte count of a restricted
// JSON snapshot, or a negative status. Never returns config text or diagnostics.
int32_t HXInputConfig(const char *directory, const char *field, const char *value,
                      const char *revision, uint8_t *output, size_t capacity);

// Empty revision inspects only. A matching revision enables respect_system_proxy.
// Returns the byte count of {enabled, revision, backup} or a negative status.
int32_t HXCodexProxy(const char *directory, const char *revision,
                     uint8_t *output, size_t capacity);
#ifdef __cplusplus
}
#endif
