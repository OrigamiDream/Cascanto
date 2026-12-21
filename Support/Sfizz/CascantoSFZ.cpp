#include "CascantoSFZ.h"
#include "sfizz/parser/Parser.h"
#include "sfizz/parser/ParserListener.h"
#include "sfizz/sfizz_private.hpp"
#include "sfizz/Effects.h"
#include "sfizz/Region.h"
#include "sfizz/utility/bit_array/BitArray.h"

namespace {
class Listener final : public sfz::ParserListener {
    void *context;
    CascantoSFZToken receive;
    size_t remaining = 2000000;
public:
    Listener(void *context, CascantoSFZToken receive) : context(context), receive(receive) {}

    void onParseFullBlock(const std::string& header, const std::vector<sfz::Opcode>& opcodes) override {
        if (opcodes.size() >= remaining)
            throw std::length_error("SFZ expansion exceeds import limit");

        remaining -= opcodes.size() + 1;
        receive(context, header.c_str(), nullptr);
        for (const auto& opcode : opcodes)
            receive(context, opcode.name.c_str(), opcode.value.c_str());
    }
};
}

bool cascanto_sfz_parse(const char *path, const char *text, void *context, CascantoSFZToken receive) {
    try {
        sfz::Parser parser;
        Listener listener(context, receive);
        parser.setMaximumIncludeDepth(16);
        parser.setMaximumExpansionSize(32 * 1024 * 1024);
        parser.setListener(&listener);
        parser.parseString(path, text);
        return parser.getErrorCount() == 0;
    } catch (...) {
        return false;
    }
}

bool cascanto_sfz_uses_cc(sfizz_synth_t *handle, int cc) {
    if (!handle || cc < 0 || cc >= sfz::config::numCCs)
        return false;
    const auto& synth = handle->synth;
    if (synth.getUsedCCs().test(cc))
        return true;

    // sfizz tracks pedal assignments and effect parameters separately from
    // region conditions, triggers and modulation sources.
    int lastOutput = 0;
    for (int i = 0; i < synth.getNumRegions(); ++i) {
        const auto* region = synth.getRegionView(i);
        if (cc == region->sustainCC || cc == region->sostenutoCC)
            return true;
        lastOutput = std::max(lastOutput, int(region->output));
    }
    for (int output = 0; output <= lastOutput; ++output) {
        for (int i = 0; i <= sfz::config::maxEffectBuses; ++i) {
            const auto* bus = synth.getEffectBusView(i, output);
            if (!bus)
                continue;
            for (unsigned j = 0; j < bus->numEffects(); ++j) {
                const auto* fx = bus->effectView(j);
                const int offset = fx->paramOffset();
                if (offset >= 0 && cc >= offset && cc - offset < fx->numParams())
                    return true;
            }
        }
    }
    return false;
}

float cascanto_sfz_cc_value(sfizz_synth_t *handle, int cc) {
    if (!handle || cc < 0 || cc >= sfz::config::numCCs)
        return 0;
    return handle->synth.getHdcc(cc);
}
