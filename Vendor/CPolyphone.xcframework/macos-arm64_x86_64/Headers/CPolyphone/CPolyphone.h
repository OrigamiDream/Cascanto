#pragma once
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct CPBank CPBank;
typedef struct CPSynth CPSynth;

// Opening reads only the catalog. The caller owns the returned bank and
// loads its samples before attaching it to any synth.
CPBank *cp_open(const char *path);
void cp_close(CPBank *bank);
int cp_count(CPBank *bank);
const char *cp_preset(CPBank *bank, int index, int *bankNumber, int *program);
bool cp_load_samples(CPBank *bank);

// Each producer owns its synth. Both banks and all their samples are shared
// across MIDI ports. Passing NULL for secondary disables the fallback bank.
CPSynth *cp_create(CPBank *primary, CPBank *secondary, uint32_t sampleRate, int voices);
void cp_destroy(CPSynth *synth);
void cp_select(CPSynth *synth, int channel, bool secondary, int program);
void cp_midi(CPSynth *synth, uint8_t status, uint8_t a, uint8_t b);
void cp_render(CPSynth *synth, float *left, float *right, uint32_t frames);
bool cp_reset_key(CPSynth *synth);

#ifdef __cplusplus
}
#endif
