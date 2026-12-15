#ifndef SAMPLE_ENGINE_H
#define SAMPLE_ENGINE_H
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Synthetic input. The generated file must never contain /sample/build/hidden.c. */
typedef struct SampleHandle SampleHandle;
typedef int32_t (*SampleVerify)(void *context, const char *value);
typedef SampleVerify SampleCallback;
typedef struct UnusedHandle UnusedHandle;

// void vortx_missing(void);
void vortx_unlisted(UnusedHandle *handle);
bool vortx_check(const SampleHandle *handle, /* drop me */ uint64_t key,
                 SampleCallback verify, void *context);
SampleHandle *vortx_open(bool enabled, int32_t (*verify)(void *, const char *));
void vortx_close(SampleHandle *handle);

#ifdef __cplusplus
}
#endif
#endif
