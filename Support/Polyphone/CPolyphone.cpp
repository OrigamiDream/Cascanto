#include "CPolyphone.h"
#include "midiprocessor.h"
#include "synthchannels.h"
#include "synthcore.h"
#include "synthsoundfontfile.h"
#include "synthsoundfontset.h"

#include <dispatch/dispatch.h>
#include <atomic>
#include <cstring>
#include <fstream>

struct CPBank {
    std::shared_ptr<SynthSoundfontFile> file;
    std::vector<std::string> names;
};

CPBank *cp_open(const char *path) {
    try {
        // Polyphone accepts incomplete RIFF headers for editing. Cascanto
        // only registers complete playable banks.
        std::ifstream input(path, std::ios::binary | std::ios::ate);
        const auto size = input.tellg();
        char tag[4], type[4];
        uint32_t length;
        if (size < 12 || !input.seekg(0) || !input.read(tag, 4) ||
            !input.read(reinterpret_cast<char *>(&length), 4) || !input.read(type, 4) ||
            memcmp(tag, "RIFF", 4) || (memcmp(type, "sfbk", 4) && memcmp(type, "DLS ", 4)) ||
            int64_t(length) + 8 != size)
            return nullptr;

        auto bank = std::make_unique<CPBank>();
        std::string error;
        bank->file.reset(SynthSoundfontFile::open(path, error));
        if (!bank->file || bank->file->getPresetCount() == 0) return nullptr;
        for (int i = 0; i < bank->file->getPresetCount(); ++i)
            bank->names.push_back(bank->file->getPresetName(bank->file->getPresetAt(i)->getIndex()));
        return bank.release();
    } catch (...) { return nullptr; }
}

void cp_close(CPBank *bank) { delete bank; }
int cp_count(CPBank *bank) { return bank->file->getPresetCount(); }

const char *cp_preset(CPBank *bank, int index, int *bankNumber, int *program) {
    if (index < 0 || index >= cp_count(bank)) return nullptr;
    const auto preset = bank->file->getPresetAt(index);
    *bankNumber = preset->getBankNumber();
    *program = preset->getPresetNumber();
    return bank->names[index].c_str();
}

bool cp_load_samples(CPBank *bank) {
    try {
        auto &file = *bank->file;
        if (file.hasCompressedSamples()) {
            // Polyphone serializes reads and decompresses independent samples in parallel.
            struct Load {
                SynthSoundfontFile &file;
                std::atomic<bool> failed{false};
            } load{file};
            dispatch_apply_f(6, DISPATCH_APPLY_AUTO, &load, [](void *context, size_t) {
                auto &job = *static_cast<Load *>(context);
                try {
                    while (!job.failed && job.file.loadNextSample()) {}
                } catch (...) { job.failed = true; }
            });
            if (load.failed) return false;
        } else {
            file.loadAllSamples();
        }
        if (!file.isLoaded() || file.hasMemoryError()) return false;
        // The editor substitutes silence on a failed decode. Reject the
        // damaged bank before copying it into the user's library.
        bool hasData = false;
        for (int i = 0; auto sample = file.getSynthSample(i); ++i) {
            uint32_t count;
            int16_t *pcm;
            uint8_t *extra;
            sample->getData(count, pcm, extra, false);
            if (!count && sample->getLength()) return false;
            hasData |= count > 0;
        }
        return hasData;
    } catch (...) { return false; }
}

struct CPSynth {
    SynthSoundfontSet fonts{2};
    MidiProcessor midi;
    SynthCore core{&fonts};
    SynthChannels channels{&core, &fonts};
    int primary, secondary;

    CPSynth(CPBank *bank, CPBank *fallback, uint32_t rate, int voices) {
        primary = fonts.add(bank->file);
        secondary = fallback ? fonts.add(fallback->file) : -1;
        core.setMaxPolyphony(voices);
        core.setSampleRate(rate);
        core.setMaxBlockSize(4096);
        // Cascanto renders ahead in both modes and limits after mixing all ports.
        core.setRealTime(false);
        core.setClipping(false);
        midi.setListener(&channels);
        core.setMidiValues(&midi);
    }
};

CPSynth *cp_create(CPBank *primary, CPBank *secondary, uint32_t sampleRate, int voices) {
    try {
        SynthCore::prepareTables();
        return new CPSynth(primary, secondary, sampleRate, voices);
    } catch (...) { return nullptr; }
}

void cp_destroy(CPSynth *synth) { delete synth; }

void cp_select(CPSynth *synth, int channel, bool secondary, int program) {
    synth->channels.setChannel(channel, secondary ? synth->secondary : synth->primary, program);
}

void cp_midi(CPSynth *synth, uint8_t status, uint8_t a, uint8_t b) {
    const uint8_t message[] = {status, a, b};
    const bool shortMessage = (status >> 4) == 12 || (status >> 4) == 13;
    synth->midi.processMidiMessage(message, shortMessage ? 2 : 3, false);
}

void cp_render(CPSynth *synth, float *left, float *right, uint32_t frames) {
    SynthCore::Outputs output;
    output.left = left;
    output.right = right;
    synth->core.renderExact(output, frames);
}

// Finish the previous isolated key before rendering another one into the
// piano cache. Polyphone's fast stop fades voices over a few chunks.
bool cp_reset_key(CPSynth *synth) {
    synth->channels.forgetKeys();
    synth->midi.resetChannels();
    synth->core.stop(true, true);
    float left[512], right[512];
    for (int block = 0; block < 32 && synth->core.hasVoices(synth->primary); ++block)
        cp_render(synth, left, right, 512);
    return !synth->core.hasVoices(synth->primary);
}
