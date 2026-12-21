#pragma once
#include <stdbool.h>
#include "sfizz.h"

#ifdef __cplusplus
extern "C" {
#endif

// sfizz's C API exposes the synth. Its preprocessing listener is C++ only.
// A null value denotes a header. All strings are borrowed for the duration
// of one synchronous callback.
typedef void (*CascantoSFZToken)(void *context, const char *name, const char *value);
bool cascanto_sfz_parse(const char *path, const char *text, void *context, CascantoSFZToken receive);

// Inspect the resolved instrument at load time. The value is the normalized
// controller target, including file defaults and MIDI controller resets.
bool cascanto_sfz_uses_cc(sfizz_synth_t *synth, int cc);
float cascanto_sfz_cc_value(sfizz_synth_t *synth, int cc);

#ifdef __cplusplus
}
#endif
