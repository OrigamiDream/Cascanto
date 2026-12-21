#include "CascantoSFZ.h"
#include "sfizz/parser/Parser.h"
#include "sfizz/parser/ParserListener.h"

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
