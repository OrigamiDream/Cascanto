#pragma once
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// sfizz's C API exposes the synth. Its preprocessing listener is C++ only.
// A null value denotes a header. All strings are borrowed for the duration
// of one synchronous callback.
typedef void (*CascantoSFZToken)(void *context, const char *name, const char *value);
bool cascanto_sfz_parse(const char *path, const char *text, void *context, CascantoSFZToken receive);

#ifdef __cplusplus
}
#endif
