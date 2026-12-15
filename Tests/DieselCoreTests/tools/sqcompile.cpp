// sqcompile SRC DST [SOURCE_NAME]: compiles a Squirrel 2.2.4 text script into the SCRP-wrapped
// 32-bit bytecode loaded by DieselCore (used to build fixtures/demo-diesel).
#include <cstdio>
#include <string>
#include <vector>

#include "DieselVM.h"

int main(int argc, char **argv) {
    if (argc < 3) {
        std::fprintf(stderr, "usage: sqcompile SRC DST [SOURCE_NAME]\n");
        return 2;
    }
    FILE *in = std::fopen(argv[1], "rb");
    if (!in) {
        std::fprintf(stderr, "cannot open %s\n", argv[1]);
        return 1;
    }
    std::string source;
    char buf[65536];
    size_t n;
    while ((n = std::fread(buf, 1, sizeof(buf), in)) > 0) source.append(buf, n);
    std::fclose(in);
    if (source.size() >= 3 && static_cast<unsigned char>(source[0]) == 0xEF) source.erase(0, 3);
    std::vector<uint8_t> out;
    std::string error;
    std::string name = argc > 3 ? argv[3] : argv[1];
    if (!diesel::DieselVM::compileToScrp(source, name, out, &error)) {
        std::fprintf(stderr, "compile error: %s\n", error.c_str());
        return 1;
    }
    FILE *f = std::fopen(argv[2], "wb");
    if (!f || std::fwrite(out.data(), 1, out.size(), f) != out.size()) {
        std::fprintf(stderr, "cannot write %s\n", argv[2]);
        if (f) std::fclose(f);
        return 1;
    }
    std::fclose(f);
    std::printf("%s: %zu bytes (SCRP + 32-bit bytecode)\n", argv[2], out.size());
    return 0;
}
