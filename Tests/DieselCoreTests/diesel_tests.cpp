// DieselCore C++ test suite (Squirrel 2.2.4 + DieselCore). Built and run by
// tools/run_dieselcore_tests.py with g++ (Windows/Linux) or clang++ (macOS / Codemagic).
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <functional>
#include <limits>
#include <memory>
#include <set>
#include <string>
#include <vector>

#include "DieselConfig.h"
#include "DieselGestures.h"
#include "DieselObjects.h"
#include "DieselVM.h"
#include "DieselVorbis.h"
#include "SQPakArchive.h"
#include "SettingIni.h"
#include "TextUtil.h"

#include "sqpcheader.h"
#include "sqopcodes.h"

using namespace diesel;
namespace fs = std::filesystem;

// ------------------------------------------------------------------ mini framework

namespace {

struct TestCase {
    const char *name;
    void (*fn)();
};

std::vector<TestCase> &registry() {
    static std::vector<TestCase> r;
    return r;
}

struct Registrar {
    Registrar(const char *name, void (*fn)()) { registry().push_back({name, fn}); }
};

int gFailures = 0;
int gChecks = 0;
std::string gCurrent;

#define TEST(name)                                       \
    static void test_##name();                           \
    static Registrar registrar_##name(#name, test_##name); \
    static void test_##name()

#define CHECK(cond)                                                                                  \
    do {                                                                                             \
        ++gChecks;                                                                                   \
        if (!(cond)) {                                                                               \
            ++gFailures;                                                                             \
            std::printf("    FALLO %s:%d: %s\n", __FILE__, __LINE__, #cond);                         \
        }                                                                                            \
    } while (0)

#define CHECK_EQ(a, b)                                                                               \
    do {                                                                                             \
        ++gChecks;                                                                                   \
        auto _va = (a);                                                                              \
        auto _vb = (b);                                                                              \
        if (!(_va == _vb)) {                                                                         \
            ++gFailures;                                                                             \
            std::printf("    FALLO %s:%d: %s == %s\n      obtenido: %s\n      esperado: %s\n", __FILE__, __LINE__, #a, #b, \
                        toText(_va).c_str(), toText(_vb).c_str());                                   \
        }                                                                                            \
    } while (0)

std::string toText(const std::string &s) { return "\"" + s + "\""; }
std::string toText(const char *s) { return toText(std::string(s)); }
template <typename T>
std::string toText(const T &v) {
    return std::to_string(v);
}

// ------------------------------------------------------------------ helpers

struct TestHost : DieselHost {
    std::vector<LogLine> lines;
    std::function<bool(const std::string &, uint32_t, const std::string &, int, int, int)> onSaveImage;
    void log(int level, const std::string &text) override {
        lines.push_back(LogLine{level, text});
        if (std::getenv("DIESEL_TEST_VERBOSE")) std::printf("      [log %d] %s\n", level, text.c_str());
    }
    uint32_t lastCaptureIndex = 0;
    bool saveSpriteImage(const std::string &realPath, uint32_t screenVersion, const std::string &textureKey,
                         int width, int height, int format, uint32_t captureIndex) override {
        lastCaptureIndex = captureIndex;
        if (onSaveImage) return onSaveImage(realPath, screenVersion, textureKey, width, height, format);
        return false;
    }
    bool contains(const std::string &needle) const {
        for (const auto &l : lines) {
            if (l.text.find(needle) != std::string::npos) return true;
        }
        return false;
    }
    int warnings() const {
        int n = 0;
        for (const auto &l : lines) n += l.level == LogWarning ? 1 : 0;
        return n;
    }
    int errors() const {
        int n = 0;
        for (const auto &l : lines) n += l.level == LogError ? 1 : 0;
        return n;
    }
};

std::vector<uint8_t> bytes(const std::string &s) { return std::vector<uint8_t>(s.begin(), s.end()); }

std::vector<uint8_t> scrp(const std::string &source, const std::string &name) {
    std::vector<uint8_t> out;
    std::string error;
    if (!DieselVM::compileToScrp(source, name, out, &error)) {
        std::printf("    compile error: %s\n", error.c_str());
        ++gFailures;
    }
    return out;
}

fs::path testDir(const std::string &name) {
    fs::path p = fs::path(".build") / "dieselcore" / "testdata" / name;
    std::error_code ec;
    fs::remove_all(p, ec);
    fs::create_directories(p, ec);
    return p;
}

const char *kSetting =
    "; DieselCore test\n"
    "[Init]\nSCREEN_WIDTH=1280\nSCREEN_HEIGHT=720\nWINDOW_NAME=Demo Diesel\nCODE_PAGE=65001\n"
    "[App]\nVERSION=1.0.0\nSAVE_PATH=DemoDiesel\n"
    "[Font]\nMAIN=media/font/demo.ttf\n";

struct Env {
    TestHost host;
    std::shared_ptr<SQPakArchive> pak = std::make_shared<SQPakArchive>();
    std::unique_ptr<DieselVM> vm;
    fs::path dir;
    bool booted = false;

    Env(SQPakWriter &w, const std::string &name) {
        dir = testDir(name);
        std::string err;
        if (!pak->openMemory(w.finish(), &err)) {
            std::printf("    pak error: %s\n", err.c_str());
            ++gFailures;
            return;
        }
        vm.reset(new DieselVM(pak, &host));
        booted = vm->boot((dir / "save").generic_string(), (dir / "tmp").generic_string(), &err);
        if (!booted) {
            std::printf("    boot error: %s\n", err.c_str());
            ++gFailures;
        }
    }

    bool run(const std::string &code) {
        HSQUIRRELVM v = vm->vm();
        SQInteger top = sq_gettop(v);
        bool ok = SQ_SUCCEEDED(sq_compilebuffer(v, code.c_str(), static_cast<SQInteger>(code.size()), "test.nut", SQTrue));
        if (ok) {
            sq_pushroottable(v);
            ok = SQ_SUCCEEDED(sq_call(v, 1, SQFalse, SQTrue));
        }
        if (!ok) {
            std::printf("    script error: %s\n", vm->lastError().c_str());
            for (const auto &l : host.lines) {
                if (l.level == LogError) std::printf("      %s\n", l.text.c_str());
            }
        }
        sq_settop(v, top);
        return ok;
    }

    /// Value of a Squirrel expression as text ("null", "true", "42", "1.5", "abc").
    std::string eval(const std::string &expr) {
        std::string code = "::__out <- (function(x) { if (x == null) return \"null\"; return x.tostring(); })(" + expr + ");";
        if (!run(code)) return "<error>";
        HSQUIRRELVM v = vm->vm();
        SQInteger top = sq_gettop(v);
        sq_pushroottable(v);
        sq_pushstring(v, "__out", -1);
        std::string out = "<missing>";
        if (SQ_SUCCEEDED(sq_get(v, -2))) {
            const SQChar *s = nullptr;
            if (SQ_SUCCEEDED(sq_getstring(v, -1, &s))) out = s;
        }
        sq_settop(v, top);
        return out;
    }
};

std::string readFile(const fs::path &p) {
    FILE *f = std::fopen(p.string().c_str(), "rb");
    if (!f) return std::string();
    std::string s;
    char buf[4096];
    size_t n;
    while ((n = std::fread(buf, 1, sizeof(buf), f)) > 0) s.append(buf, n);
    std::fclose(f);
    return s;
}

// Independent reader of the Squirrel 2.2.4 closure stream with 4-byte SQInteger / 8-byte
// SQInstruction / 8-byte SQLineInfo: if the build used _SQ64 layouts the PART tags would not line up.
struct BytecodeWalker {
    const uint8_t *p;
    size_t n;
    size_t pos = 0;
    int functions = 0;
    std::vector<std::string> names;

    static constexpr uint32_t kPart = 0x50415254;  // 'PART'
    bool need(size_t k) const { return pos + k <= n; }
    uint32_t u32() {
        if (!need(4)) {
            pos = n + 1;
            return 0;
        }
        uint32_t v;
        std::memcpy(&v, p + pos, 4);
        pos += 4;
        return v;
    }
    bool skip(size_t k) {
        if (!need(k)) return false;
        pos += k;
        return true;
    }
    bool object(std::string *text = nullptr) {
        uint32_t t = u32();
        switch (t) {
            case 0x08000010: {  // OT_STRING
                uint32_t len = u32();
                if (!need(len)) return false;
                if (text) text->assign(reinterpret_cast<const char *>(p + pos), len);
                pos += len;
                return true;
            }
            case 0x05000002:  // OT_INTEGER (4 bytes)
            case 0x05000004:  // OT_FLOAT (4 bytes)
                return skip(4);
            case 0x01000001:  // OT_NULL
                return true;
            default: return false;
        }
    }
    bool proto() {
        ++functions;
        std::string source, name;
        if (u32() != kPart || !object(&source) || !object(&name)) return false;
        names.push_back(name);
        if (u32() != kPart) return false;
        uint32_t c[8];
        for (uint32_t &x : c) x = u32();
        if (pos > n) return false;
        uint32_t nlit = c[0], npar = c[1], nout = c[2], nloc = c[3], nline = c[4], ndef = c[5], ninst = c[6], nfun = c[7];
        if (u32() != kPart) return false;
        for (uint32_t i = 0; i < nlit; ++i) if (!object()) return false;
        if (u32() != kPart) return false;
        for (uint32_t i = 0; i < npar; ++i) if (!object()) return false;
        if (u32() != kPart) return false;
        for (uint32_t i = 0; i < nout; ++i) if (!skip(4) || !object() || !object()) return false;
        if (u32() != kPart) return false;
        for (uint32_t i = 0; i < nloc; ++i) if (!object() || !skip(12)) return false;
        if (u32() != kPart || !skip(nline * 8u)) return false;
        if (u32() != kPart || !skip(ndef * 4u)) return false;
        if (u32() != kPart || !skip(ninst * 8u)) return false;
        if (u32() != kPart) return false;
        for (uint32_t i = 0; i < nfun; ++i) if (!proto()) return false;
        return skip(4 + 1 + 1);  // stacksize (SQInteger), bgenerator (bool), varparams (bool)
    }
};

}  // namespace

// ------------------------------------------------------------------ tests

TEST(type_sizes_are_32bit_squirrel) {
    CHECK_EQ(sizeof(SQInteger), size_t(4));
    CHECK_EQ(sizeof(SQUnsignedInteger), size_t(4));
    CHECK_EQ(sizeof(SQFloat), size_t(4));
    CHECK_EQ(sizeof(SQChar), size_t(1));
    CHECK_EQ(sizeof(SQInstruction), size_t(8));
    CHECK(sizeof(SQRawObjectVal) >= sizeof(void *));
    CHECK_EQ(sizeof(void *) == 8 ? 1 : 0, 1);  // the suite is meant to run on 64-bit hosts
}

TEST(scrp_bytecode_header_and_layout) {
    const std::string src =
        "function Twice(x) { return x * 2; }\n"
        "function Mix(a, b = 3) { local s = \"k\" + a; return s.len() + b + 0.5; }\n"
        "Result <- Twice(21);\n";
    std::vector<uint8_t> out = scrp(src, "media/script/sample.nut");
    CHECK(out.size() > 40);
    if (out.size() <= 40) return;
    CHECK(std::memcmp(out.data(), "SCRP", 4) == 0);
    uint32_t off, body, total;
    std::memcpy(&off, out.data() + 4, 4);
    std::memcpy(&body, out.data() + 8, 4);
    std::memcpy(&total, out.data() + 12, 4);
    CHECK_EQ(off, 16u);
    CHECK_EQ(total, static_cast<uint32_t>(out.size()));
    CHECK_EQ(body, static_cast<uint32_t>(out.size() - 16));
    const uint8_t *b = out.data() + 16;
    // FA FA | "RIQS" | sizeof(SQChar)=1 as a 4-byte SQInteger | "TRAP" (first PART tag)
    const uint8_t expect[] = {0xFA, 0xFA, 'R', 'I', 'Q', 'S', 0x01, 0x00, 0x00, 0x00, 'T', 'R', 'A', 'P'};
    CHECK(std::memcmp(b, expect, sizeof(expect)) == 0);
    BytecodeWalker w{b + 10, body - 10};
    bool ok = w.proto();
    CHECK(ok);
    CHECK_EQ(w.functions, 3);  // main + Twice + Mix
    CHECK_EQ(w.u32(), 0x5441494Cu);  // 'TAIL'
    CHECK_EQ(w.pos, static_cast<size_t>(body - 10));
}

TEST(scrp_bytecode_runs_on_64bit_host) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.add("media/script/main.nut", scrp("Answer <- 0; for (local i = 0; i < 6; i++) Answer += 7;\n"
                                        "Name <- \"diesel\" + Answer; Half <- 2.5 * 2;\n"
                                        "Nested <- (function() { local t = {v = [1, 2, 3]}; return t.v[2] * 100; })();\n",
                                        "media/script/main.nut"),
          "script", "scrp");
    Env env(w, "scrp_run");
    CHECK(env.booted);
    CHECK(env.vm->start());
    CHECK_EQ(env.eval("Answer"), std::string("42"));
    CHECK_EQ(env.eval("Name"), std::string("diesel42"));
    CHECK_EQ(env.eval("Half"), std::string("5"));
    CHECK_EQ(env.eval("Nested"), std::string("300"));
    // Plain FAFA bytecode without the SCRP header loads too.
    std::vector<uint8_t> raw = scrp("RawOk <- true;", "raw.nut");
    raw.erase(raw.begin(), raw.begin() + 16);
    SQPakWriter w2;
    w2.add("media/script/main.nut", raw, "script", "bytecode");
    Env env2(w2, "scrp_raw");
    CHECK(env2.vm->start());
    CHECK_EQ(env2.eval("RawOk"), std::string("true"));
}

TEST(setting_ini_defaults_and_values) {
    DieselSettings s;
    s.load("");
    CHECK_EQ(s.screenWidth, 1024);
    CHECK_EQ(s.screenHeight, 576);
    DieselSettings t;
    t.load(std::string("\xEF\xBB\xBF") + kSetting);
    CHECK_EQ(t.screenWidth, 1280);
    CHECK_EQ(t.screenHeight, 720);
    CHECK_EQ(t.windowName, std::string("Demo Diesel"));
    CHECK_EQ(t.version, std::string("1.0.0"));
    CHECK_EQ(t.savePath, std::string("DemoDiesel"));
    CHECK_EQ(t.codePage, 65001);
    CHECK(t.fonts.count("MAIN") == 1 || t.fonts.count("main") == 1);
    std::string h1 = DieselVM::gameHash(t, "a.pak"), h2 = DieselVM::gameHash(t, "b.pak");
    CHECK_EQ(h1, h2);
    CHECK_EQ(h1.size(), size_t(16));
}

TEST(sqpak_reader_case_and_paths) {
    SQPakWriter w;
    w.addText("Media/Script/Main.nut", "x <- 1;", "script", "nut");
    w.add("media/image/bg.png", bytes("\x89PNG...."), "image", "png", 640, 360);
    std::vector<uint8_t> img = w.finish();
    CHECK(SQPakArchive::sniff(img.data(), img.size()));
    SQPakArchive a;
    std::string err;
    CHECK(a.openMemory(img, &err));
    CHECK(a.contains("MEDIA/SCRIPT/MAIN.NUT"));
    CHECK(a.contains("media\\script\\main.nut"));
    CHECK(a.contains("media/image/../script/./main.nut"));
    const SQPakEntry *e = a.find("media/image/BG.png");
    CHECK(e != nullptr);
    if (e) {
        CHECK_EQ(e->origW, 640);
        CHECK_EQ(e->origH, 360);
    }
    std::string text;
    CHECK(a.readText("media/script/main.nut", text));
    CHECK_EQ(text, std::string("x <- 1;"));
    CHECK(a.hasPrefix("media/image"));
    std::vector<uint8_t> part;
    CHECK(a.readRange(*a.find("media/script/main.nut"), 2, 3, part));
    CHECK_EQ(std::string(part.begin(), part.end()), std::string("<- "));
    CHECK(a.readRange(*a.find("media/script/main.nut"), 5, 100, part));
    CHECK_EQ(std::string(part.begin(), part.end()), std::string("1;"));
    CHECK(!a.hasPrefix("media/sound"));
    std::vector<uint8_t> broken = img;
    broken[0] = 'X';
    SQPakArchive b;
    CHECK(!b.openMemory(broken, &err));
}

TEST(import_and_includefile) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.addText("media/script/main.nut",
              "Count <- 0; Incl <- 0;\n"
              "Import(\"System/Util.nut\");\n"
              "Import(\"system/util\");\n"           // runs every time so scene switches redefine ::main
              "IncludeFile(\"Inc.nut\");\n"
              "IncludeFile(\"media/script/INC.nut\");\n"  // IncludeFile runs every time
              "Import(\"Compiled\");\n"
              "FromBytecode <- Compiled(7);\n"
              "UtilName <- Util();\n",
              "script", "nut");
    w.addText("media/script/System/Util.nut", "\xEF\xBB\xBF" "Count += 1; function Util() { return \"util\"; }\n", "script", "nut");
    w.addText("media/script/inc.nut", "Incl += 1;\n", "script", "nut");
    w.add("media/script/compiled.nut", scrp("function Compiled(x) { return x * 6; }", "media/script/compiled.nut"), "script",
          "scrp");
    Env env(w, "import");
    CHECK(env.vm->start());
    CHECK_EQ(env.eval("Count"), std::string("2"));
    CHECK_EQ(env.eval("Incl"), std::string("2"));
    CHECK_EQ(env.eval("FromBytecode"), std::string("42"));
    CHECK_EQ(env.eval("UtilName"), std::string("util"));
    CHECK_EQ(env.vm->resolveScriptPath("System/Util"), std::string("media/script/system/util.nut"));
    CHECK_EQ(env.vm->resolveScriptPath("media/script/inc.nut"), std::string("media/script/inc.nut"));
    // A missing import is reported, not fatal for the engine.
    CHECK(!env.run("Import(\"no/such/file.nut\");") || env.host.contains("no/such/file"));
}

TEST(sqfile_sandbox_and_archive) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.addText("media/data/info.txt", "primera linea\r\nsegunda\r\n", "data", "txt");
    Env env(w, "sqfile");
    CHECK(env.run(
        "local f = SQFile();\n"
        "OkW <- f.open(\"data/test.bin\", \"w\");\n"
        "f.writeInteger(1234); f.writeFloat(2.5); f.writeString(\"hola\\nmundo\\n\");\n"
        "f.close();\n"
        "local g = SQFile();\n"
        "OkR <- g.open(\"data/test.bin\", \"r\");\n"
        "RI <- g.readInteger(); RF <- g.readFloat(); L1 <- g.readString(); L2 <- g.readString();\n"
        "Eof <- g.isEOF(); Size <- g.getFileSize(); g.close();\n"
        "local h = SQFile();\n"
        "Arch <- h.open(\"media/data/info.txt\", \"r\"); Line <- h.readString(); Line2 <- h.readString();\n"
        "ArchWrite <- h.writeString(\"x\"); h.close();\n"
        "local bad = SQFile();\n"
        "Escape <- bad.open(\"../outside.txt\", \"w\");\n"
        "local ap = SQFile(); ap.open(\"data/test.bin\", \"a\"); ap.writeString(\"!\"); ap.close();\n"
        "FileCopy(\"media/data/info.txt\", \"copy/info.txt\");\n"
        "CopyExists <- SQApp().isExistFile(\"copy/info.txt\");\n"));
    CHECK_EQ(env.eval("OkW >= 0"), std::string("true"));
    CHECK_EQ(env.eval("OkR >= 0"), std::string("true"));
    CHECK_EQ(env.eval("RI"), std::string("1234"));
    CHECK_EQ(env.eval("RF"), std::string("2.5"));
    CHECK_EQ(env.eval("L1"), std::string("hola"));
    CHECK_EQ(env.eval("L2"), std::string("mundo"));
    CHECK_EQ(env.eval("Eof"), std::string("true"));
    CHECK_EQ(env.eval("Size"), std::string("19"));
    CHECK_EQ(env.eval("Arch >= 0"), std::string("true"));
    CHECK_EQ(env.eval("Line"), std::string("primera linea"));
    CHECK_EQ(env.eval("Line2"), std::string("segunda"));
    CHECK_EQ(env.eval("ArchWrite < 0"), std::string("true"));
    CHECK_EQ(env.eval("Escape < 0"), std::string("true"));
    CHECK_EQ(env.eval("CopyExists"), std::string("true"));
    std::string disk = readFile(env.dir / "save" / "data" / "test.bin");
    CHECK_EQ(disk.size(), size_t(20));
    CHECK(disk.size() == 20 && disk.substr(8) == "hola\nmundo\n!");
    CHECK(!fs::exists(env.dir / "outside.txt"));
    CHECK(!fs::exists(env.dir / "save" / "data" / "test.bin.tmp"));
}

TEST(serializer_graph_cycles_closures_threads) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "serializer");
    CHECK(env.run(
        "class Item {\n"
        "  name = null; count = 0; hooked = null;\n"
        "  constructor(n) { name = n; }\n"
        "  function serialize() { return { extra = \"hook-\" + name }; }\n"
        "  function deserialize(d) { hooked = d.extra; }\n"
        "}\n"
        "function counter(n) { local acc = n; while (true) { local add = ::suspend(acc); acc += add; } }\n"
        "function makeAdder(k) { return function(x):(k) { return x + k; } }\n"
        "save <- {};\n"
        "save.num <- 42; save.f <- 1.5; save.s <- \"hola\"; save.b <- true; save.n <- null;\n"
        "save.self <- save;\n"
        "save.list <- [1, \"dos\", save, [3, [4]]];\n"
        "save.item <- Item(\"espada\"); save.item.count = 3;\n"
        "save.item2 <- save.item;\n"
        "save.adder <- makeAdder(5);\n"
        "save.fn <- counter;\n"
        "save.cls <- Item;\n"
        "save.native <- print;\n"
        "save.native2 <- CountTextLength;\n"

        "save.co <- ::newthread(counter);\n"
        "save.first <- save.co.call(10);\n"
        "save.idle <- ::newthread(makeAdder);\n"
        "save.wk <- save.item.weakref();\n"
        "save.dyn <- compilestring(\"return 7;\");\n"
        "save.skip <- \"no\";\n"
        "save.nested <- { deep = { deeper = save.list } };\n"
        "Saved <- SerializeRootTable(\"save/slot1.dat\", save, [\"skip\"], null);\n"));
    CHECK_EQ(env.eval("Saved"), std::string("true"));
    std::string file = readFile(env.dir / "save" / "save" / "slot1.dat");
    CHECK(file.size() > 64);
    // Four sections in order, each tag + NUL.
    size_t pr = file.find(std::string("ROOT\0", 5)), pc = file.find(std::string("INSC\0", 5)),
           pt = file.find(std::string("REFT\0", 5)), ps = file.find(std::string("INSR\0", 5));
    CHECK_EQ(pr, size_t(0));
    CHECK(pc != std::string::npos && pt != std::string::npos && ps != std::string::npos);
    CHECK(pr < pc && pc < pt && pt < ps);
    for (const char *tag : {"STRI", "TABL", "TABI", "ARRY", "INST", "CLOS", "CLOP", "THRD", "WEKI", "CLSI", "NTCI", "FUNC",
                            "FNCI"}) {
        bool found = file.find(tag) != std::string::npos;
        if (!found) std::printf("    falta la etiqueta %s\n", tag);
        CHECK(found);
    }

    CHECK(env.run(
        "loaded <- {};\n"
        "Loaded <- DeserializeRootTable(\"save/slot1.dat\", loaded, [\"skip\"], null);\n"));
    CHECK_EQ(env.eval("Loaded"), std::string("true"));
    CHECK_EQ(env.eval("loaded.num"), std::string("42"));
    CHECK_EQ(env.eval("loaded.f"), std::string("1.5"));
    CHECK_EQ(env.eval("loaded.s"), std::string("hola"));
    CHECK_EQ(env.eval("loaded.b"), std::string("true"));
    CHECK_EQ(env.eval("(\"n\" in loaded) && loaded.n == null"), std::string("true"));
    CHECK_EQ(env.eval("loaded.self == loaded"), std::string("true"));
    CHECK_EQ(env.eval("loaded.list[2] == loaded"), std::string("true"));
    CHECK_EQ(env.eval("loaded.list[3][1][0]"), std::string("4"));
    CHECK_EQ(env.eval("loaded.nested.deep.deeper == loaded.list"), std::string("true"));
    CHECK_EQ(env.eval("loaded.item instanceof Item"), std::string("true"));
    CHECK_EQ(env.eval("loaded.item.name + loaded.item.count"), std::string("espada3"));
    CHECK_EQ(env.eval("loaded.item.hooked"), std::string("hook-espada"));
    CHECK_EQ(env.eval("loaded.item2 == loaded.item"), std::string("true"));
    CHECK_EQ(env.eval("loaded.item != save.item"), std::string("true"));
    CHECK_EQ(env.eval("loaded.adder(1)"), std::string("6"));
    CHECK_EQ(env.eval("loaded.fn == counter"), std::string("true"));
    CHECK_EQ(env.eval("loaded.cls == Item"), std::string("true"));
    CHECK_EQ(env.eval("loaded.native == print"), std::string("true"));
    CHECK_EQ(env.eval("loaded.native2 == CountTextLength"), std::string("true"));
    CHECK_EQ(env.eval("loaded.first"), std::string("10"));
    CHECK_EQ(env.eval("loaded.co.getstatus()"), std::string("suspended"));
    CHECK_EQ(env.eval("loaded.co.wakeup(5)"), std::string("15"));
    CHECK_EQ(env.eval("loaded.co.wakeup(1)"), std::string("16"));
    CHECK_EQ(env.eval("save.co.wakeup(100)"), std::string("110"));  // the original keeps its own state
    CHECK_EQ(env.eval("loaded.idle.getstatus()"), std::string("idle"));
    CHECK_EQ(env.eval("loaded.idle.call(4)(1)"), std::string("5"));
    // Weak references are transparent when read from a table; identity must survive.
    CHECK_EQ(env.eval("loaded.wk == loaded.item"), std::string("true"));
    CHECK_EQ(env.eval("loaded.dyn()"), std::string("7"));  // FUNC: bytecode of an anonymous prototype
    CHECK_EQ(env.eval("\"skip\" in loaded"), std::string("false"));

    // Closure filter + deserialize callback.
    CHECK(env.run(
        "Saved2 <- SerializeRootTable(\"save/slot2.dat\", save, function(k, v) { return k != \"num\"; }, null);\n"
        "seen <- [];\n"
        "loaded2 <- {};\n"
        "Loaded2 <- DeserializeRootTable(\"save/slot2.dat\", loaded2, null, null, function(k, v) { seen.append(k); return k != \"s\"; });\n"));
    CHECK_EQ(env.eval("Saved2 && Loaded2"), std::string("true"));
    CHECK_EQ(env.eval("\"num\" in loaded2"), std::string("false"));
    CHECK_EQ(env.eval("\"s\" in loaded2"), std::string("false"));
    CHECK_EQ(env.eval("loaded2.f"), std::string("1.5"));
    CHECK_EQ(env.eval("seen.len() > 5"), std::string("true"));

    // Corrupted files are rejected without touching the target.
    std::string bad = file;
    bad[0] = 'X';
    FILE *f = std::fopen((env.dir / "save" / "save" / "bad.dat").string().c_str(), "wb");
    std::fwrite(bad.data(), 1, bad.size(), f);
    std::fclose(f);
    CHECK(env.run("target <- {keep = 1}\nBadLoad <- DeserializeRootTable(\"save/bad.dat\", target, null, null);"));
    CHECK_EQ(env.eval("BadLoad"), std::string("false"));
    CHECK_EQ(env.eval("target.keep"), std::string("1"));
    // Paths outside the save sandbox are refused.
    CHECK(env.run("Outside <- SerializeRootTable(\"../escape.dat\", save, null, null);"));
    CHECK_EQ(env.eval("Outside"), std::string("false"));

    // Version 1 files (written before CLOP / FNCS) still load.
    CHECK(env.run("plain <- { a = 1, list = [\"x\", 2.5] };\nSavedV1 <- SerializeRootTable(\"save/v1.dat\", plain, null, null);"));
    CHECK_EQ(env.eval("SavedV1"), std::string("true"));
    std::string v1 = readFile(env.dir / "save" / "save" / "v1.dat");
    CHECK(v1.size() > 17 && v1[13] == 2);
    if (v1.size() > 17) v1[13] = 1;  // ROOT\0 + u32 length + u32 magic, then u32 version
    f = std::fopen((env.dir / "save" / "save" / "v1.dat").string().c_str(), "wb");
    std::fwrite(v1.data(), 1, v1.size(), f);
    std::fclose(f);
    CHECK(env.run("backV1 <- {};\nLoadedV1 <- DeserializeRootTable(\"save/v1.dat\", backV1, null, null);"));
    CHECK_EQ(env.eval("LoadedV1 && backV1.a == 1 && backV1.list[1] == 2.5"), std::string("true"));
}

TEST(serializer_root_table_and_reference_table) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "serializer_root");
    CHECK(env.run(
        "class Player { hp = 10; function heal() { hp += 5; } }\n"
        "gPlayer <- Player();\n"
        "gFlags <- { opened = false };\n"
        "gHistory <- [];\n"
        "Refs <- CreateReferenceTable();\n"
        "gPlayer.hp = 3; gFlags.opened = true; gHistory.append(\"c1\"); gScore <- 99;\n"
        "flagsAlias <- gFlags;\n"
        "SavedRoot <- SerializeRootTable(\"root.dat\", getroottable(), [\"Refs\", \"SavedRoot\"], null);\n"
        "gPlayer.hp = 0; gFlags.opened = false; gScore = 0; gHistory = [];\n"));
    CHECK_EQ(env.eval("Refs > 10"), std::string("true"));
    CHECK_EQ(env.eval("SavedRoot"), std::string("true"));
    CHECK(env.run("LoadedRoot <- DeserializeRootTable(\"root.dat\", getroottable(), null, null);"));
    CHECK_EQ(env.eval("LoadedRoot"), std::string("true"));
    CHECK_EQ(env.eval("gScore"), std::string("99"));
    CHECK_EQ(env.eval("gFlags.opened"), std::string("true"));
    CHECK_EQ(env.eval("flagsAlias == gFlags"), std::string("true"));  // restored in place
    CHECK_EQ(env.eval("gPlayer.hp"), std::string("3"));
    CHECK(env.run("gPlayer.heal();"));  // methods of the restored instance still work
    CHECK_EQ(env.eval("gPlayer.hp"), std::string("8"));
    CHECK_EQ(env.eval("gHistory.len() == 1 && gHistory[0] == \"c1\""), std::string("true"));
    CHECK_EQ(env.eval("typeof SQSprite"), std::string("class"));  // natives survive
    CHECK(env.run("ClearReferenceTable();"));
}

TEST(native_object_state_roundtrip) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.add("media/image/bg.png", bytes("\x89PNG"), "image", "png", 640, 360);
    Env env(w, "native_state");
    CHECK(env.run(
        "local s = SQSprite(); s.create(\"media/image/bg\"); s.setPosition(Vector2D(10, 20)); s.setAlpha(0.5); s.setPriority(7);\n"
        "data <- { spr = s };\n"
        "Ok <- SerializeRootTable(\"n.dat\", data, null, null);\n"
        "back <- {};\n"
        "Ok2 <- DeserializeRootTable(\"n.dat\", back, null, null);\n"));
    CHECK_EQ(env.eval("Ok && Ok2"), std::string("true"));
    CHECK_EQ(env.eval("back.spr.getPosition().x"), std::string("10"));
    CHECK_EQ(env.eval("back.spr.getPosition().y"), std::string("20"));
    CHECK_EQ(env.eval("back.spr.getAlpha()"), std::string("0.5"));
    CHECK_EQ(env.eval("back.spr.getPriority()"), std::string("7"));
    CHECK_EQ(env.eval("back.spr.getTexturePath()"), std::string("media/image/bg.png"));
}

TEST(action1d_keys_and_timing) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "action1d");
    CHECK(env.run(
        "a <- SQAction1D();\n"
        "a.push(0, 0); a.push(1000, 100); a.push(2000, 50);\n"
        "a.begin(false);\n"
        "V0 <- a.getValue(); a.update(500); V1 <- a.getValue(); a.update(1000); V2 <- a.getValue();\n"
        "Active <- a.isActive(); a.update(1000); V3 <- a.getValue(); Done <- !a.isActive();\n"
        "Total <- a.getTotalTime();\n"
        "b <- SQAction1D(); b.set(10, 20, 100); b.begin(true); b.update(150); Loop <- b.getValue();\n"
        "c <- SQAction1D(); c.push(0, 0); c.push(100, 10); c.push(200, 0); c.setBezier(true); Smooth <- c.getValueAt(50);\n"));
    CHECK_EQ(env.eval("V0"), std::string("0"));
    CHECK_EQ(env.eval("V1"), std::string("50"));
    CHECK_EQ(env.eval("V2"), std::string("75"));
    CHECK_EQ(env.eval("Active"), std::string("true"));
    CHECK_EQ(env.eval("V3"), std::string("50"));
    CHECK_EQ(env.eval("Done"), std::string("true"));
    CHECK_EQ(env.eval("Total"), std::string("2000"));
    CHECK_EQ(env.eval("Loop"), std::string("15"));
    CHECK_EQ(env.eval("Smooth > 5"), std::string("true"));  // Hermite overshoots the linear 5
}

TEST(count_text_length_with_ruby) {
    TextLength n = countTextLength("ab<RUBY text=\"かな\">漢字</RUBY>c");
    CHECK_EQ(n.text, 5);
    CHECK_EQ(n.ruby, 2);
    TextLength m = countTextLength("<ruby text='よ'>読</ruby>み<BR>次\n行");
    CHECK_EQ(m.text, 4);
    CHECK_EQ(m.ruby, 1);
    TextLength tags = countTextLength("<COLOR=0xFF00FF00>色</COLOR><WAIT=10>");
    CHECK_EQ(tags.text, 1);
    std::vector<TextToken> toks = tokenizeText("a<RUBY text=\"b\">c</RUBY><BR>");
    CHECK_EQ(toks.size(), size_t(3));
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "textlen");
    CHECK_EQ(env.eval("CountTextLength(\"ab<RUBY text=\\\"かな\\\">漢字</RUBY>c\").text"), std::string("5"));
    CHECK_EQ(env.eval("CountTextLength(\"ab<RUBY text=\\\"かな\\\">漢字</RUBY>c\").ruby"), std::string("2"));
    CHECK_EQ(env.eval("TokenizeText(\"x<RUBY text=\\\"y\\\">z</RUBY>\").len()"), std::string("2"));
    CHECK_EQ(env.eval("ConvertToUTF16(\"aé漢\").len()"), std::string("3"));
}

TEST(tasks_suspend_and_kill) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.addText("media/script/main.nut",
              "Frames <- 0; Waited <- 0; Side <- 0;\n"
              "local app = SQApp();\n"
              "SideTask <- app.callTask(function(step) { while (true) { Side += step; Suspend(); } }, 2);\n"
              "while (Frames < 5) { Frames++; Suspend(); }\n"
              "Suspend(3); Waited = 1;\n"
              "app.killTask(SideTask);\n"
              "SideAlive <- app.isTaskAlive(SideTask);\n",
              "script", "nut");
    Env env(w, "tasks");
    CHECK(env.vm->start());
    CHECK_EQ(env.eval("Frames"), std::string("1"));  // main.nut runs until the first Suspend
    for (int i = 0; i < 4; ++i) env.vm->tick(1.0 / 60);
    CHECK_EQ(env.eval("Frames"), std::string("5"));
    CHECK_EQ(env.eval("Waited"), std::string("0"));
    for (int i = 0; i < 6; ++i) env.vm->tick(1.0 / 60);
    CHECK_EQ(env.eval("Waited"), std::string("1"));
    CHECK_EQ(env.eval("SideAlive"), std::string("false"));
    std::string side = env.eval("Side");
    env.vm->tick(1.0 / 60);
    CHECK_EQ(env.eval("Side"), side);  // killed task no longer runs
    CHECK_EQ(env.host.errors(), 0);
}

TEST(message_box_suspends_until_answer) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.addText("media/script/main.nut",
              "Answer <- -1;\n"
              "function ask() { return SQApp().showMessageBox(\"¿Guardar?\", \"Demo\", MB_YESNO); }\n"
              "Answer = ask();\n"
              "After <- true;\n",
              "script", "nut");
    Env env(w, "msgbox");
    CHECK(env.vm->start());
    MessageBoxRequest req;
    CHECK(env.vm->takeMessageBox(req));
    CHECK_EQ(req.text, std::string("¿Guardar?"));
    CHECK_EQ(req.buttons, 4);
    env.vm->tick(1.0 / 60);
    CHECK_EQ(env.eval("Answer"), std::string("-1"));  // still waiting
    env.vm->answerMessageBox(req.token, 6);
    env.vm->tick(1.0 / 60);
    CHECK_EQ(env.eval("Answer"), std::string("6"));
    CHECK_EQ(env.eval("After"), std::string("true"));
}

TEST(text_wraps_words_preserving_typing_and_explicit_breaks) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "wrap");
    TextObj text(env.vm.get());
    text.fontSize = 20;  // test host advances ASCII by 10, other characters by 20
    text.fieldW = 100;
    text.print("prueba <COLOR=#ff0000>á</COLOR>gil. fin", false);
    text.layout();
    const auto &g = text.glyphs;
    CHECK_EQ(text.glyphCount, 16);
    CHECK(g[7].x == 0 && g[7].y > g[6].y && g[7].customColor);
    CHECK(g[11].y == g[7].y && g[11].order == 11);
    CHECK(g[15].y == g[7].y && g[15].x + g[15].w <= text.fieldW);
    text.fieldW = 40;
    text.print("abcd ef<br>gh\nabcdef", false);
    text.layout();
    CHECK(g[5].x == 0 && g[5].y == 25);
    CHECK(g[7].x == 0 && g[7].y == 50);
    CHECK(g[9].y == 75 && g[13].y == 100);
    text.print("漢字語<RUBY text=\"a\">文</RUBY>", false);
    text.layout();
    CHECK(g[2].x == 0 && g[2].y == 25 && g[3].y == 25);
    CHECK(g[4].ruby && g[4].order == g[3].order);
    text.fieldW = 80;
    text.print("uno dos.", false);
    text.layout();
    CHECK(g.back().y == 0);
    text.pitch = 1;
    text.layout();
    CHECK(g[4].x == 0 && g.back().y == g[4].y);
}

TEST(display_list_sprites_text_and_fade) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.add("media/image/bg.png", bytes("\x89PNG"), "image", "png", 1280, 720);
    w.add("media/image/chara.webp", bytes("RIFF\0\0\0\0WEBP"), "image", "webp", 300, 600);
    w.addText("media/script/main.nut",
              "bg <- SQSprite(); bg.create(\"media/image/bg.png\"); bg.setPriority(0);\n"
              "ch <- SQSprite(); ch.create(\"media/image/chara.png\"); ch.setPriority(5); ch.setPosition(Vector2D(100, 50));\n"
              "ch.move(200, 50, 1000, 0);\n"
              "tx <- SQText(); tx.create(\"MAIN\", 24); tx.setPriority(9); tx.print(\"Hi<RUBY text=\\\"r\\\">漢</RUBY>\");\n"
              "while (true) Suspend();\n",
              "script", "nut");
    Env env(w, "display");
    CHECK(env.vm->start());
    for (int i = 0; i < 30; ++i) env.vm->tick(1.0 / 60);  // 500 ms (dt is clamped per frame)
    const auto &items = env.vm->drawItems();
    int images = 0, glyphs = 0;
    const DrawItem *chara = nullptr;
    for (const auto &it : items) {
        if (it.kind == DrawItem::Image) {
            ++images;
            if (it.texture == "media/image/chara.webp") chara = &it;
        }
        if (it.kind == DrawItem::Glyph) ++glyphs;
    }
    CHECK_EQ(images, 2);
    CHECK(glyphs >= 4);  // H, i, 漢 + ruby r
    CHECK(chara != nullptr);
    if (chara) {
        CHECK(std::fabs(chara->x - 150) < 1.0f);  // halfway through move(1000ms) from 100 to 200
        CHECK(std::fabs(chara->w - 300) < 0.5f);
    }
    // Sorted by priority: background first, text last.
    CHECK(!items.empty() && items.front().texture == "media/image/bg.png");
    CHECK(!items.empty() && items.back().kind == DrawItem::Glyph);
    CHECK_EQ(env.vm->screenWidth(), 1280);
}

TEST(unknown_methods_are_safe_and_3d_stubs) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "fallback");
    CHECK(env.run(
        "local s = SQSprite();\n"
        "Unknown <- s.getSomethingNew();\n"
        "s.setSomethingNew(3);\n"
        "local m = SQModel(); m.load(\"x\"); m.setPosition(Vector3D(1, 2, 3));\n"
        "local p = SQParticle(); p.create(\"media/image/spark.png\"); p.start(); Particle <- p.isActivle();\n"
        "local d = SQDes(\"DES\"); Des <- d.getLatestDroppedFileName() + \"|\" + d.isDroppedFile() + \"|\" + d.getRunStates();\n"
        "Rand <- RandomI(3, 3); Rf <- RandomF(); W <- GetScreenWidth();\n"));
    CHECK_EQ(env.eval("Unknown"), std::string("0"));
    CHECK_EQ(env.eval("Particle"), std::string("true"));
    CHECK_EQ(env.eval("Des"), std::string("|false|1"));
    CHECK_EQ(env.eval("Rand"), std::string("3"));
    CHECK_EQ(env.eval("Rf >= 0 && Rf < 1"), std::string("true"));
    CHECK_EQ(env.eval("W"), std::string("1280"));
    CHECK(env.host.contains("getSomethingNew"));
}

TEST(sound_commands_and_volumes) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.add("media/sound/bgm/title.ogg", bytes("OggS"), "sound", "ogg");
    Env env(w, "sound");
    CHECK(env.run(
        "snd <- SQSound(); snd.create(\"media/sound/bgm/title.ogg\"); snd.setType(1); snd.addSoundGroup(2);\n"
        "snd.setVolume(80); snd.play(true, 500);\n"
        "snd2 <- SQSound(); snd2.create(\"media/sound/bgm/title.ogg\"); snd2.setVolume(1.0); snd2.play(false);\n"
        "SQSoundDevice().setMasterVolume(0.5);\n"));
    std::vector<MediaCommand> cmds = env.vm->takeMediaCommands();
    bool load = false, play = false;
    for (const auto &c : cmds) {
        load |= c.op == MediaCommand::Load && c.path == "media/sound/bgm/title.ogg";
        play |= c.op == MediaCommand::Play;
    }
    CHECK(load);
    CHECK(play);
    env.vm->tick(1.0 / 60);
    std::vector<MediaState> early = env.vm->mediaStates();
    for (int i = 0; i < 40; ++i) env.vm->tick(1.0 / 60);  // the 500 ms fade-in is over
    const auto &states = env.vm->mediaStates();
    CHECK_EQ(states.size(), size_t(2));
    if (states.size() == 2 && early.size() == 2) {
        const MediaState &bgm = states[0].id < states[1].id ? states[0] : states[1];
        const MediaState &se = states[0].id < states[1].id ? states[1] : states[0];
        const MediaState &bgmEarly = early[0].id < early[1].id ? early[0] : early[1];
        CHECK(bgmEarly.volume < 0.1f);                 // fading in
        CHECK(std::fabs(bgm.volume - 0.4f) < 0.01f);   // 0.8 x master 0.5
        CHECK(std::fabs(se.volume - 0.5f) < 0.01f);    // 1.0 x master 0.5
    }
}

TEST(audio_restore_requeues_position_pause_groups_fades_and_one_shots) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.add("loop.ogg", bytes("OggS"), "audio", "ogg");
    Env env(w, "audio_restore");
    CHECK(env.run(R"(
        mix <- SQSoundDevice(); mix.setMasterVolume(0.5); mix.setTypeVolume(2, 0.5);
        mix.setGroupVolume("music", 0.5); mix.setGroupVolume(7, 0.8);
        snd <- SQSound("loop.ogg"); snd.setType(2); snd.setVolume(0.8);
        snd.addSoundGroup("music"); snd.addSoundGroup(7); snd.play(true, 1000);
        fx <- SQSound("loop.ogg"); fx.play(false);
    )"));
    auto &vm = *env.vm;
    for (int i = 0; i < 4; ++i) vm.tick(0.1);
    for (const auto &state : vm.mediaStates()) {
        vm.reportMedia(state.id, false, true, false, state.loop ? 2600 : 75, 4000, 0, 0);
    }
    CHECK(env.run(R"(
        snd.pause(); saved <- { music = snd, effect = fx };
        ok <- SerializeRootTable("audio.dat", saved, null, null);
        snd.stop(); fx.stop();
        mix.setGroupVolume("music", 0.25);
    )"));
    vm.takeMediaCommands();
    CHECK(env.run("back <- {};\nok = ok && DeserializeRootTable(\"audio.dat\", back, null, null);"));
    CHECK_EQ(env.eval("ok && back.music.isPaused() && back.effect.isPlaying()"), std::string("true"));
    CHECK_EQ(env.eval("back.music.isFading() && back.music.getVolumeTimer() == 400"), std::string("true"));
    CHECK_EQ(env.eval("back.music.getDurationTime() == back.music.getTotalTime() && back.music.getTotalTime() == 4000"), std::string("true"));
    CHECK_EQ(env.eval("back.music.getRemainTime()"), std::string("1400"));
    CHECK_EQ(env.eval("back.music.serialize().groups.len()"), std::string("2"));
    uint32_t id = static_cast<uint32_t>(std::strtoul(env.eval("back.music.getObjectId()").c_str(), nullptr, 10));
    CHECK(id != 0);
    std::vector<int> batch;
    bool oneShotSeek = false;
    for (const auto &c : vm.takeMediaCommands()) {
        if (c.id == id) {
            batch.push_back(c.op);
            if (c.op == MediaCommand::Seek) CHECK(c.valueMs == 2600);
        } else if (c.op == MediaCommand::Seek && c.valueMs == 75) oneShotSeek = true;
    }
    CHECK(batch == std::vector<int>({MediaCommand::Load, MediaCommand::Play, MediaCommand::Seek, MediaCommand::Pause}));
    CHECK(oneShotSeek);
    CHECK(env.run("back.music.onResume();"));
    vm.tick(0.1);
    auto volume = [&](uint32_t soundId) {
        for (const auto &m : vm.mediaStates()) if (m.id == soundId) return m.volume;
        return -1.0f;
    };
    // 0.4 halfway through fade, with the current master, type and both groups.
    CHECK(std::fabs(volume(id) - 0.02f) < 0.0001f);
    CHECK(env.run("back.music.stop(400);"));
    vm.tick(0.1);
    CHECK(std::fabs(volume(id) - 0.015f) < 0.0001f);
    CHECK(env.run(R"(
        stopState <- back.music.serialize();
        late <- SQSound(); late.deserialize(stopState);
    )"));
    CHECK_EQ(env.eval("late.isFading() && late.isPlaying()"), std::string("true"));
    for (int i = 0; i < 3; ++i) vm.tick(0.1);
    CHECK_EQ(env.eval("!late.isFading() && !late.isPlaying() && !late.isPaused()"), std::string("true"));
    CHECK(env.run("legacy <- SQSound(); legacy.deserialize({path=\"loop.ogg\", loop=true, playing=true, volume=0.6});"));
    CHECK_EQ(env.eval("legacy.isPlaying() && !legacy.isFading() && legacy.getDurationTime()==0"), std::string("true"));
    CHECK_EQ(env.host.errors(), 0);
}

TEST(reboot_separates_pending_media_input_and_dialogs) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.add("loop.ogg", bytes("OggS"), "audio", "ogg");
    w.addText("media/script/main.nut", "snd <- SQSound(\"loop.ogg\"); snd.play(true); RebootRequest(); "
              "SQApp().showMessageBox(\"Prompt\", \"Demo\", 0);", "script", "nut");
    Env env(w, "reboot");
    env.vm->setTouches({{5, 11, 9, 0}});
    CHECK(env.vm->start());
    CHECK(env.vm->rebootRequested());
    env.vm.reset();
    env.vm = std::make_unique<DieselVM>(env.pak, &env.host);
    std::string error;
    CHECK(env.vm->boot((env.dir / "save").generic_string(), (env.dir / "tmp").generic_string(), &error));
    MessageBoxRequest box;
    CHECK(!env.vm->takeMessageBox(box) && !env.vm->rebootRequested());
    CHECK(env.vm->takeMediaCommands().empty() && env.vm->input().touches.empty() && !env.vm->input().left);
    CHECK_EQ(env.host.errors(), 0);
}

TEST(touch_drives_mouse_and_right_click) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.add("media/image/btn.png", bytes("\x89PNG"), "image", "png", 100, 50);
    w.addText("media/script/main.nut",
              "Clicks <- 0; RightPush <- 0; RightRelease <- 0;\n"
              "local app = SQApp();\n"
              "b <- SQSprite(); b.create(\"media/image/btn.png\"); b.setPosition(Vector2D(100, 100)); b.setClickable(true);\n"
              "while (true) {\n"
              "  if (b.isUp()) Clicks++;\n"
              "  local r = app.getMouseButtonStateR();\n"
              "  if (r == MOUSE_PUSH) RightPush++;\n"
              "  if (r == MOUSE_RELEASE) RightRelease++;\n"
              "  Suspend();\n"
              "}\n",
              "script", "nut");
    Env env(w, "touch");
    CHECK(env.vm->start());
    auto touch = [](int id, float x, float y, int phase) {
        TouchPoint t;
        t.id = id;
        t.x = x;
        t.y = y;
        t.phase = phase;
        return t;
    };
    env.vm->setTouches({touch(1, 150, 120, 0)});
    env.vm->tick(1.0 / 60);
    env.vm->setTouches({touch(1, 151, 121, 1)});
    env.vm->tick(1.0 / 60);
    env.vm->setTouches({touch(1, 151, 121, 3)});
    env.vm->tick(1.0 / 60);
    env.vm->setTouches({});
    env.vm->tick(1.0 / 60);
    CHECK_EQ(env.eval("Clicks"), std::string("1"));
    // Two-finger gesture: the primary touch is cancelled (no click) and a right click is pulsed.
    env.vm->setTouches({touch(2, 150, 120, 0)});
    env.vm->tick(1.0 / 60);
    env.vm->setTouches({touch(2, 150, 120, 2), touch(3, 300, 300, 0)});
    env.vm->cancelPointer();
    env.vm->tick(1.0 / 60);
    env.vm->setTouches({touch(2, 150, 120, 3), touch(3, 300, 300, 3)});
    env.vm->rightClick(150, 120);
    env.vm->tick(1.0 / 60);
    env.vm->setTouches({});
    for (int i = 0; i < 3; ++i) env.vm->tick(1.0 / 60);
    CHECK_EQ(env.eval("Clicks"), std::string("1"));
    CHECK_EQ(env.eval("RightPush"), std::string("1"));
    CHECK_EQ(env.eval("RightRelease"), std::string("1"));
    CHECK_EQ(env.eval("SQApp().getTouchContactNum()"), std::string("0"));
}

TEST(gesture_arbitration_hover_drag_wheel_and_cancel) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.addText("media/script/main.nut", R"(
        local app = SQApp();
        local b = SQSprite(); b.createColor(100,50,0xffffffff); b.setClickable(true);
        log <- []; steps <- 0; right <- 0; ups <- 0;
        while(true) {
            local w = app.getMouseWheelState();
            if (w != 4) steps += w == 6 ? 1 : -1;
            if (app.getMouseButtonStateR() == MOUSE_PUSH) right++;
            if (b.isUp()) ups++;
            log.append([app.getMouseButtonStateL(),app.getTouchState(0),
                        app.getCursorPosition().x,app.getMouseMove().x,b.isDown()]);
            Suspend();
        }
    )", "script", "nut");
    Env env(w, "gestures");
    CHECK(env.vm->start());
    auto &vm = *env.vm;
    DieselGestures input;
    auto tick = [&]() { input.advance(vm, 1.0 / 60); vm.tick(1.0 / 60); };
    auto one = [&](int phase, float x, float y) {
        return input.submit(vm, {{{1, x, y, phase}, x, y}}, 200, 1);
    };
    auto pair = [&](int phase, float y, double t) {
        return input.submit(vm, {{{1, 10, y, phase}, 10, y}, {{2, 60, y, phase}, 60, y}}, 200, t);
    };
    one(0, 15, 30);
    one(1, 23, 30);
    one(1, 34, 30);
    tick();
    CHECK_EQ(env.eval("log.top()[0]==0 && log.top()[1]==0 && log.top()[2]==15"), std::string("true"));
    tick();
    CHECK_EQ(env.eval("log.top()[0]==2 && log.top()[1]==0 && log.top()[4]"), std::string("true"));
    tick();
    CHECK_EQ(env.eval("log.top()[0]==3 && log.top()[1]==0 && log.top()[3]==19"), std::string("true"));
    one(3, 34, 30);
    tick();
    CHECK_EQ(env.eval("ups"), std::string("1"));
    one(0, 20, 20);
    tick();
    pair(0, 100, 1.05);
    CHECK(!pair(1, 50, 1.1));
    tick();
    CHECK(!pair(1, 180, 1.2));  // direction reversal stays a wheel
    pair(3, 180, 1.3);
    for (int i = 0; i < 10; ++i) tick();
    CHECK_EQ(env.eval("steps"), std::string("-3"));
    CHECK_EQ(env.eval("ups==1 && right==0 && log.top()[1]==0"), std::string("true"));
    // A fast two-finger swipe down scrolls; it never opens the menu.
    pair(0, 30, 2);
    CHECK(!pair(1, 135, 2.2));
    pair(3, 135, 2.21);
    for (int i = 0; i < 6; ++i) tick();
    CHECK_EQ(env.eval("steps"), std::string("-7"));
    pair(0, 30, 3);
    CHECK(!pair(1, 140, 3.5));
    pair(3, 140, 3.6);
    for (int i = 0; i < 6; ++i) tick();
    CHECK_EQ(env.eval("steps"), std::string("-12"));
    // Scrolling starts on the next frame in either direction, before the fingers lift.
    pair(0, 100, 5);
    CHECK(!pair(1, 123, 5.01));
    tick();
    CHECK_EQ(env.eval("steps"), std::string("-13"));
    CHECK(!pair(1, 78, 5.05));
    tick();
    CHECK_EQ(env.eval("steps"), std::string("-12"));
    pair(3, 78, 5.1);  // 45 points back up: two steps
    for (int i = 0; i < 4; ++i) tick();
    CHECK_EQ(env.eval("steps"), std::string("-11"));
    // A vertical pinch is not a scroll.
    input.submit(vm, {{{1, 10, 100, 0}, 10, 100}, {{2, 60, 100, 0}, 60, 100}}, 200, 6);
    input.submit(vm, {{{1, 10, 40, 1}, 10, 40}, {{2, 60, 170, 1}, 60, 170}}, 200, 6.1);
    input.submit(vm, {{{1, 10, 40, 3}, 10, 40}, {{2, 60, 170, 3}, 60, 170}}, 200, 6.2);
    for (int i = 0; i < 4; ++i) tick();
    CHECK_EQ(env.eval("steps"), std::string("-11"));
    // One finger swiping down from the top edge still opens the menu.
    CHECK(!one(0, 30, 10));
    CHECK(one(1, 32, 110));
    one(3, 32, 110);
    tick();
    pair(0, 30, 4);
    input.submit(vm, {{{1, 10, 30, 3}, 10, 30}, {{2, 60, 30, 2}, 60, 30}}, 200, 4.1);
    tick();
    input.submit(vm, {{{2, 60, 30, 3}, 60, 30}}, 200, 4.2);
    tick();
    one(0, 15, 30);
    one(4, 15, 30);
    tick();
    CHECK_EQ(env.eval("ups==1 && right==1 && log.top()[1]==0"), std::string("true"));
    one(0, 15, 30);
    one(3, 15, 30);
    tick(); tick(); tick();
    CHECK_EQ(env.eval("ups"), std::string("2"));
    CHECK_EQ(env.host.errors(), 0);
}

TEST(vorbis_wrapper_rejects_garbage) {
    const unsigned char junk[] = "OggS this is not vorbis";
    CHECK(dv_open_memory(junk, sizeof(junk)) == nullptr);
    CHECK(dv_open_memory(nullptr, 0) == nullptr);
    CHECK_EQ(dv_channels(nullptr), 0);
    CHECK_EQ(dv_read_looped(nullptr, nullptr, 2, 8192), 0);
}

TEST(save_sandbox_and_config) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "sandbox");
    CHECK(env.vm->sandboxPath("../x").empty());
    CHECK(env.vm->sandboxPath("/etc/passwd").empty());
    CHECK(env.vm->sandboxPath("C:/Windows/x").empty());
    CHECK(!env.vm->sandboxPath("slot/01.dat").empty());
    CHECK(env.run("SetClearTrue(); Clear <- GetClearFlag(); SQApp().saveSystemConfig();"));
    CHECK_EQ(env.eval("Clear"), std::string("true"));
    CHECK(fs::exists(env.dir / "save" / "system_config.json"));
}

TEST(save_paths_from_an_earlier_install_are_rebased) {
    // A loaded save brings back the absolute save folder the scripts stored in a global; after
    // the app moved to another data container that folder only shares its last two names.
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "moved_container");
    const std::string save = env.vm->saveRoot();
    const std::string temp = env.vm->tempRoot();
    const std::string old = "/old/container/A1B2/Library/moved_container";
    CHECK_EQ(env.vm->sandboxPath(old + "/save//0007/val.npf"), save + "0007/val.npf");
    CHECK_EQ(env.vm->sandboxPath("file:///" + old + "/save//0007/thum.npf"), save + "0007/thum.npf");
    CHECK_EQ(env.vm->sandboxPath(old + "/tmp/cap.png"), temp + "cap.png");
    CHECK_EQ(env.vm->sandboxPath(old + "/save/"), save);
    CHECK(env.vm->sandboxPath(old + "/save/../../escape").empty());
    CHECK(env.vm->sandboxPath("/old/container/other/save/0007").empty());
    CHECK(env.vm->sandboxPath("/etc/passwd").empty());
    CHECK(env.run("Made <- SQApp().createDirectory(\"" + old + "/save//0009\");"));
    CHECK_EQ(env.eval("Made"), std::string("0"));
    CHECK(fs::is_directory(env.dir / "save" / "0009"));
}

TEST(fixture_pak_end_to_end) {
    const char *path = std::getenv("DIESEL_TEST_PAK");
    if (!path || !*path) {
        std::printf("    (omitido: define DIESEL_TEST_PAK con un SQPAK01 de fixtures/demo-diesel)\n");
        return;
    }
    auto pak = std::make_shared<SQPakArchive>();
    std::string err;
    CHECK(pak->open(path, &err));
    TestHost host;
    fs::path dir = testDir("fixture");
    DieselVM vm(pak, &host);
    CHECK(vm.boot((dir / "save").generic_string(), (dir / "tmp").generic_string(), &err));
    CHECK(vm.start());
    for (int i = 0; i < 240; ++i) {
        vm.tick(1.0 / 60);
        MessageBoxRequest req;
        if (vm.takeMessageBox(req)) vm.answerMessageBox(req.token, 6);
        TouchPoint t;
        t.x = 512;
        t.y = 400;
        t.phase = (i % 30 == 10) ? 0 : (i % 30 == 12 ? 3 : 2);
        if (i % 30 >= 10 && i % 30 <= 12) vm.setTouches({t});
        else vm.setTouches({});
    }
    for (const auto &l : host.lines) {
        if (l.level == LogError) std::printf("    error del fixture: %s\n", l.text.c_str());
    }
    CHECK_EQ(host.errors(), 0);
    CHECK(!vm.drawItems().empty());
    CHECK(host.contains("demo-diesel: ok"));
}

TEST(scrp_constant_table_trailer_loads_into_const_and_root) {
    std::vector<uint8_t> blob = scrp("LoadedOk <- true;\n", "media/script/consts.nut");
    auto pushU16 = [&](uint16_t v) {
        blob.push_back(static_cast<uint8_t>(v));
        blob.push_back(static_cast<uint8_t>(v >> 8));
    };
    auto pushU32 = [&](uint32_t v) {
        for (int i = 0; i < 4; ++i) blob.push_back(static_cast<uint8_t>(v >> (8 * i)));
    };
    auto pushName = [&](const std::string &name) {
        pushU16(static_cast<uint16_t>(name.size() + 1));
        blob.insert(blob.end(), name.begin(), name.end());
        blob.push_back(0);
    };
    // Append 4 constants: int, float, string, null.
    pushU32(4u);
    pushName("TEST_CONST_INT");
    pushU32(0x05000002u);
    pushU32(12345u);
    pushName("TEST_CONST_FLT");
    pushU32(0x05000004u);
    float f = 2.5f;
    uint32_t fu = 0;
    std::memcpy(&fu, &f, 4);
    pushU32(fu);
    pushName("TEST_CONST_STR");
    pushU32(0x08000010u);
    std::string s = "diesel";
    pushU32(static_cast<uint32_t>(s.size()));
    blob.insert(blob.end(), s.begin(), s.end());
    pushName("TEST_CONST_NULL");
    pushU32(0x01000001u);

    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.add("media/script/consts.nut", blob, "script", "scrp");
    Env env(w, "scrp_consts");
    CHECK(env.run("Rc <- Import(\"consts.nut\");"));
    CHECK_EQ(env.eval("Rc"), std::string("0"));
    CHECK_EQ(env.eval("LoadedOk"), std::string("true"));
    CHECK_EQ(env.eval("TEST_CONST_INT"), std::string("12345"));
    CHECK_EQ(env.eval("TEST_CONST_FLT"), std::string("2.5"));
    CHECK_EQ(env.eval("TEST_CONST_STR"), std::string("diesel"));
    CHECK_EQ(env.eval("getconsttable().TEST_CONST_INT"), std::string("12345"));
    CHECK_EQ(env.eval("TEST_CONST_NULL == null"), std::string("true"));
}

TEST(stream_load_preserves_task_receiver) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.addText("media/script/main.nut", R"(
        class Controller {
            request = 0;
            function run() {
                while (true) {
                    ::observed = request;
                    ::same = (this == ::controller);
                    ::Suspend();
                }
            }
        }
        observed <- 0;
        same <- false;
        controller <- Controller();
        controller.request = 7;
        links <- [controller, controller.weakref()];
        controller.run();
    )", "script", "nut");
    Env env(w, "task_receiver");
    CHECK(env.vm->start());
    CHECK_EQ(env.eval("observed"), std::string("7"));
    CHECK(env.run(R"(
        function orderCb(o) { return 0; }
        CreateReferenceTable(orderCb, []);
        local f = SQFile("::SAVEFILE::");
        f.open("controller.sav", 1);
        wrote <- SerializeRootTable("::SAVEFILE::", orderCb, orderCb);
        f.close();
        ClearReferenceTable();
        controller.request = 99;
        local r = SQFile("::LOADFILE::");
        r.open("controller.sav", 0);
        loaded <- DeserializeRootTable("::LOADFILE::", orderCb, orderCb, orderCb);
        r.close();
    )"));
    CHECK_EQ(env.eval("wrote"), std::string("0"));
    CHECK_EQ(env.eval("loaded"), std::string("0"));
    CHECK_EQ(env.eval("controller.request"), std::string("7"));
    CHECK_EQ(env.eval("links[0] == controller && links[1] == controller"), std::string("true"));
    CHECK(env.run("controller.request = 2;"));
    env.vm->tick(1.0 / 60);
    CHECK_EQ(env.eval("same"), std::string("true"));
    CHECK_EQ(env.eval("observed"), std::string("2"));
    CHECK_EQ(env.host.errors(), 0);
}

TEST(diesel_stream_serializer_and_nul_strings) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "stream_save");
    CHECK(env.run(
        "class Singleton { tag = \"live\"; }\n"
        "gSingle <- Singleton();\n"
        "gState <- { hp = 77, msg = \"ok\" };\n"
        "function story() { local n = 10; n += ::suspend(n); return n; }\n"
        "gCo <- ::newthread(story);\n"
        "First <- gCo.call();\n"
        "function orderCb(o) { return 0; }\n"
        "function dummyCb(o = null) { return 0; }\n"
        "CreateReferenceTable(orderCb, [gSingle]);\n"
        "local f = SQFile(\"::SAVEFILE::\");\n"
        "OpenW <- f.open(\"slot_stream.sav\", 1);\n"
        "f.writeInteger(2026);\n"
        "f.writeString(\"linea1\\nlinea2\", true);\n"
        "SerRc <- SerializeRootTable(\"::SAVEFILE::\", dummyCb, dummyCb);\n"
        "f.close();\n"
        "ClearReferenceTable();\n"
        "gSingle.tag = \"kept\";\n"
        "gState = { hp = 0, msg = \"wiped\" };\n"
        "gCo = null;\n"
        "local r = SQFile(\"::LOADFILE::\");\n"
        "OpenR <- r.open(\"slot_stream.sav\", 0);\n"
        "HdrInt <- r.readInteger();\n"
        "HdrStr <- r.readString(0);\n"
        "DesRc <- DeserializeRootTable(\"::LOADFILE::\", dummyCb, dummyCb, dummyCb);\n"
        "r.close();\n"));
    CHECK_EQ(env.eval("OpenW"), std::string("0"));
    CHECK_EQ(env.eval("SerRc"), std::string("0"));
    CHECK_EQ(env.eval("OpenR"), std::string("0"));
    CHECK_EQ(env.eval("HdrInt"), std::string("2026"));
    CHECK_EQ(env.eval("HdrStr"), std::string("linea1\nlinea2"));
    CHECK_EQ(env.eval("DesRc"), std::string("0"));
    CHECK_EQ(env.eval("gState.hp"), std::string("77"));
    CHECK_EQ(env.eval("gSingle.tag"), std::string("kept"));
    CHECK_EQ(env.eval("gCo.getstatus()"), std::string("suspended"));
    CHECK_EQ(env.eval("gCo.wakeup(5)"), std::string("15"));
}

TEST(stream_load_excluded_transient_instances_restore_null_quietly) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "excluded_instances");
    // The process performing a save excludes itself; it is gone by the time a load runs.
    CHECK(env.run(
        "class Proc { name = \"\"; }\n"
        "gNuts <- { table = {} };\n"
        "gNuts.table[\"::SAVING::\"] <- Proc();\n"
        "gProcs <- [{ name = \"::SAVING::\", val = gNuts.table[\"::SAVING::\"] }];\n"
        "gKeep <- Proc(); gKeep.name = \"live\";\n"
        "function orderCb(o) { return 0; }\n"
        "function dummyCb(o = null) { return 0; }\n"
        "CreateReferenceTable(orderCb, [gNuts.table[\"::SAVING::\"], gKeep]);\n"
        "local f = SQFile(\"::SAVEFILE::\");\n"
        "f.open(\"slot_excluded.sav\", 1);\n"
        "SerRc <- SerializeRootTable(\"::SAVEFILE::\", dummyCb, dummyCb);\n"
        "f.close();\n"
        "ClearReferenceTable();\n"
        "delete gNuts.table[\"::SAVING::\"];\n"
        "gProcs.remove(0);\n"
        "gKeep.name = \"kept\";\n"
        "local r = SQFile(\"::LOADFILE::\");\n"
        "r.open(\"slot_excluded.sav\", 0);\n"
        "DesRc <- DeserializeRootTable(\"::LOADFILE::\", dummyCb, dummyCb, dummyCb);\n"
        "r.close();\n"));
    CHECK_EQ(env.eval("SerRc"), std::string("0"));
    CHECK_EQ(env.eval("DesRc"), std::string("0"));
    CHECK_EQ(env.eval("gKeep.name"), std::string("kept"));  // still linked to the live object
    CHECK_EQ(env.eval("gNuts.table[\"::SAVING::\"] == null && gProcs[0].val == null"), std::string("true"));
    int warnings = 0;
    bool noted = false;
    for (const auto &l : env.host.lines) {
        if (l.level == LogWarning) ++warnings;
        if (l.level == LogInfo && l.text.find("excluida") != std::string::npos) noted = true;
    }
    CHECK_EQ(warnings, 0);
    CHECK(noted);
    CHECK_EQ(env.host.errors(), 0);
}

TEST(diesel_real_api_conventions) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "real_api");
    CHECK(env.run(
        "act <- SQAction1D();\n"
        "act.setPower(0.5);\n"
        "act.setAction(0, 100, 1000, 0);\n"
        "act.setTimer(500);\n"
        "ActNow <- act.getNow();\n"
        "ActRaw <- act.getNowNoPower();\n"
        "spr <- SQSprite(\"logical_name\");\n"
        "spr.move(12, 34, 0, 0);\n"
        "spr.setZ(5);\n"
        "spr.rotate(0, 0, 45, 0, 0);\n"
        "spr.setColor(-1, 0.25, 0.5, 0.75, 0, 0);\n"
        "spr.getMove(); MX <- SQMATH_RET_1; MY <- SQMATH_RET_2; MZ <- SQMATH_RET_3;\n"
        "spr.getRotate(); RZ <- SQMATH_RET_3;\n"
        "spr.getColor(-1); CR <- SQMATH_RET_1; CG <- SQMATH_RET_2; CB <- SQMATH_RET_3; CR4 <- SQMATH_RET_13;\n"));
    CHECK_EQ(env.eval("ActNow"), std::string("25"));
    CHECK_EQ(env.eval("ActRaw"), std::string("50"));
    CHECK_EQ(env.eval("MX"), std::string("12"));
    CHECK_EQ(env.eval("MY"), std::string("34"));
    CHECK_EQ(env.eval("MZ"), std::string("5"));
    CHECK_EQ(env.eval("RZ"), std::string("45"));
    CHECK_EQ(env.eval("CR"), std::string("0.25"));
    CHECK_EQ(env.eval("CG"), std::string("0.5"));
    CHECK_EQ(env.eval("CB"), std::string("0.75"));
    CHECK_EQ(env.eval("CR4"), std::string("0.25"));
    // Quick tap (began + ended before tick) must latch MOUSE_PUSH (2) then release (1).
    TouchPoint down;
    down.id = 10;
    down.x = 100;
    down.y = 100;
    down.phase = 0;
    TouchPoint up = down;
    up.phase = 3;
    env.vm->setTouches({down});
    env.vm->setTouches({up});
    env.vm->setTouches({});
    CHECK_EQ(env.eval("SQApp().getMouseButtonStateL()"), std::string("2"));
    env.vm->tick(1.0 / 60);
    CHECK_EQ(env.eval("SQApp().getMouseButtonStateL()"), std::string("1"));
    // Keyboard state uses KEY_INPUT_STATE_* (0 free, 1 down, 2 hold, 3 up).
    env.vm->setKey(13, true);
    CHECK_EQ(env.eval("SQApp().getKeyState(13)"), std::string("1"));
    env.vm->tick(1.0 / 60);
    CHECK_EQ(env.eval("SQApp().getKeyState(13)"), std::string("2"));
    env.vm->setKey(13, false);
    CHECK_EQ(env.eval("SQApp().getKeyState(13)"), std::string("3"));
    // Safe time/clock/date globals (from Squirrel system library subset).
    CHECK_EQ(env.eval("time() > 1700000000 && date().year >= 2024 && clock() >= 0"), std::string("true"));
    // setMaxFrameTime caps lag spikes for one tick without ever dropping below 1 nominal frame.
    CHECK(env.run("SQApp().setMaxFrameTime(2.0);"));
    env.vm->tick(0.05);  // 50 ms lag spike capped to 1 nominal 60Hz frame (~16.67 ms -> frameSpeed ~1.0)
    CHECK_EQ(env.eval("SQApp().getFrameSpeed() > 0.9 && SQApp().getFrameSpeed() < 1.1"), std::string("true"));
    env.vm->tick(0.05);  // next tick is uncapped again (~3.0)
    CHECK_EQ(env.eval("SQApp().getFrameSpeed() > 2.5"), std::string("true"));
}

TEST(diesel_op_tostring_and_save_return_codes) {
    // Patch a compiled SCRP closure's _OP_NEG (0x2D) instruction to custom Diesel opcode
    // _OP_TOSTRING (0x3D) to verify bytecode execution on int, float, bool, string, and in-place slots.
    std::vector<uint8_t> sc = scrp("function Conv(x) { return -x; }\nfunction ConvInPlace(x) { x = -x; return x; }\n",
                                   "media/script/op61.nut");
    int patched = 0;
    for (size_t i = 16; i + 8 <= sc.size(); ++i) {
        // In SQInstruction: SQInt32 _arg1 (bytes 0..3), unsigned char op (byte 4).
        // Replace _OP_NEG (0x2D) where _arg1 is a small stack slot (1..4) and _arg2/_arg3 are 0.
        if (sc[i + 4] == _OP_NEG && sc[i + 6] == 0 && sc[i + 7] == 0) {
            int32_t a1 = 0;
            std::memcpy(&a1, sc.data() + i, 4);
            if (a1 >= 1 && a1 <= 4 && sc[i + 5] >= 1 && sc[i + 5] <= 4) {
                sc[i + 4] = _OP_TOSTRING;
                ++patched;
                i += 7;
            }
        }
    }
    CHECK_EQ(patched, 2);

    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.add("media/script/op61.nut", sc, "script", "scrp");
    w.add("media/image/btn.png", bytes("\x89PNG"), "image", "png", 100, 50);
    w.addText("media/script/main.nut",
              "Import(\"op61.nut\");\n"
              "RInt <- Conv(305); RNeg <- Conv(-305); RFlt <- Conv(2.5); RBool <- Conv(true); RStr <- Conv(\"ok\");\n"
              "RInPlace <- ConvInPlace(0);\n"
              "DirOk <- SQApp().createDirectory(\"0001\");\n"
              "DirEsc <- SQApp().createDirectory(\"../escape\");\n"
              "s1 <- SQSprite(); s1.create(\"media/image/btn.png\"); s1.setPosition(Vector2D(10, 10)); s1.setPriority(500); s1.setClickable(true);\n"
              "s2 <- SQSprite(); s2.create(\"media/image/btn.png\"); s2.setPosition(Vector2D(10, 10)); s2.setPriority(500); s2.setClickable(true);\n",
              "script", "nut");
    Env env(w, "op61_and_save");
    CHECK(env.vm->start());
    CHECK_EQ(env.eval("typeof RInt == \"string\" && RInt == \"305\""), std::string("true"));
    CHECK_EQ(env.eval("typeof RNeg == \"string\" && RNeg == \"-305\""), std::string("true"));
    CHECK_EQ(env.eval("typeof RFlt == \"string\" && RFlt == \"2.5\""), std::string("true"));
    CHECK_EQ(env.eval("typeof RBool == \"string\" && RBool == \"true\""), std::string("true"));
    CHECK_EQ(env.eval("typeof RStr == \"string\" && RStr == \"ok\""), std::string("true"));
    CHECK_EQ(env.eval("typeof RInPlace == \"string\" && RInPlace == \"0\""), std::string("true"));
    CHECK_EQ(env.eval("DirOk"), std::string("0"));
    CHECK_EQ(env.eval("DirEsc < 0"), std::string("true"));
    CHECK(fs::is_directory(env.dir / "save" / "0001"));
    // file:/// URI prefix resolves inside saveRoot and rejects external paths.
    std::string uriInside = "file:///" + env.vm->saveRoot() + "0001/val.npf";
    CHECK(!env.vm->sandboxPath(uriInside).empty());
    CHECK(env.vm->sandboxPath("file:///etc/passwd").empty());
    // Overlapping clickable sprites at the same priority must both register hover/click.
    env.vm->setMouse(50, 30, true, false, 0);
    env.vm->tick(1.0 / 60);
    CHECK_EQ(env.eval("s1.isOver() && s2.isOver() && s1.isDown() && s2.isDown()"), std::string("true"));
    env.vm->setMouse(50, 30, false, false, 0);
    env.vm->tick(1.0 / 60);
    CHECK_EQ(env.eval("s1.isUp() && s2.isUp()"), std::string("true"));
}


namespace {

std::string sceneScript(const std::string &tag, int bias) {
    // Every scene redefines ::main (real Diesel Import semantics) and runs its story in a coroutine.
    return "function main(n) {\n"
           "  local total = n + " + std::to_string(bias) + ";\n"
           "  local label = \"" + tag + "\";\n"
           "  try {\n"
           "    while (true) { local add = ::suspend(total); total += add; }\n"
           "  } catch (e) { return -1; }\n"
           "}\n";
}

const char *kStreamSave =
    "function orderCb(o) { return 0; }\n"
    "function dummyCb(o = null) { return 0; }\n"
    "CreateReferenceTable(orderCb, []);\n"
    "local f = SQFile(\"::SAVEFILE::\");\n"
    "OpenW <- f.open(\"quick.sav\", 1);\n"
    "SerRc <- SerializeRootTable(\"::SAVEFILE::\", dummyCb, dummyCb);\n"
    "f.close();\n"
    "ClearReferenceTable();\n";

const char *kStreamLoad =
    "function orderCb(o) { return 0; }\n"
    "function dummyCb(o = null) { return 0; }\n"
    "local r = SQFile(\"::LOADFILE::\");\n"
    "OpenR <- r.open(\"quick.sav\", 0);\n"
    "DesRc <- DeserializeRootTable(\"::LOADFILE::\", dummyCb, dummyCb, dummyCb);\n"
    "r.close();\n";

void addScenes(SQPakWriter &w) {
    w.addText("setting.ini", kSetting, "config", "ini");
    w.addText("media/script/scene_a.nut", sceneScript("A", 0), "script", "nut");
    w.addText("media/script/scene_b.nut", "function main() { return 1; }\n", "script", "nut");
    w.add("media/script/scene_c.nut", scrp(sceneScript("C", 100), "media/script/scene_c.nut"), "script", "scrp");
}

}  // namespace

TEST(serializer_thread_survives_scene_switch_redefining_main) {
    SQPakWriter w;
    addScenes(w);
    Env env(w, "scene_switch");
    CHECK(env.run("Import(\"scene_a.nut\");\n"
                  "gStory <- ::newthread(::main);\n"
                  "First <- gStory.call(10);\n"));
    CHECK_EQ(env.eval("First"), std::string("10"));
    CHECK(env.run(kStreamSave));
    CHECK_EQ(env.eval("SerRc"), std::string("0"));
    // Another scene replaces ::main before the quick load.
    CHECK(env.run("Import(\"scene_b.nut\");\ngStory = null;\n"));
    CHECK(env.run(kStreamLoad));
    CHECK_EQ(env.eval("DesRc"), std::string("0"));
    CHECK_EQ(env.eval("gStory.getstatus()"), std::string("suspended"));
    CHECK_EQ(env.eval("gStory.wakeup(5)"), std::string("15"));
    CHECK_EQ(env.eval("gStory.wakeup(1)"), std::string("16"));
    // ::main is restored to the saved scene's function (main(n)), not the live one (main()).
    CHECK_EQ(env.eval("::main.getinfos().parameters.len()"), std::string("2"));
    CHECK_EQ(env.eval("::main.getinfos().src"), std::string("media/script/scene_a.nut"));
}

TEST(serializer_thread_loads_into_fresh_vm) {
    SQPakWriter w;
    addScenes(w);
    std::string saved;
    {
        Env env(w, "fresh_vm_save");
        CHECK(env.run("Import(\"scene_c.nut\");\n"
                      "gStory <- ::newthread(::main);\n"
                      "First <- gStory.call(1);\n"
                      "gStory.wakeup(2);\n"));
        CHECK(env.run(kStreamSave));
        CHECK_EQ(env.eval("SerRc"), std::string("0"));
        saved = readFile(env.dir / "save" / "quick.sav");
    }
    CHECK(saved.size() > 32);
    // The story's code is named by script file (FNCS), not copied as bytecode.
    CHECK(saved.find("FNCS") != std::string::npos);
    CHECK(saved.find("media/script/scene_c.nut") != std::string::npos);
    Env fresh(w, "fresh_vm_load");
    {
        FILE *f = std::fopen((fresh.dir / "save" / "quick.sav").string().c_str(), "wb");
        if (f) {
            std::fwrite(saved.data(), 1, saved.size(), f);
            std::fclose(f);
        }
    }
    // Boot state of a rebooted game: a different ::main, scene_c.nut never imported.
    CHECK(fresh.run("Import(\"scene_b.nut\");\n"));
    CHECK(fresh.run(kStreamLoad));
    CHECK_EQ(fresh.eval("DesRc"), std::string("0"));
    CHECK_EQ(fresh.eval("gStory.getstatus()"), std::string("suspended"));
    CHECK_EQ(fresh.eval("gStory.wakeup(4)"), std::string("107"));
}

TEST(disused_fade_completes_and_locked_buttons_remain_clickable) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.add("media/image/btn.png", bytes("\x89PNG"), "image", "png", 100, 50);
    w.addText("media/script/main.nut",
              "s <- SQSprite(); s.createScreen(); s.setDisused(true); s.fade(0, 300);\n"
              "b <- SQSprite(); b.create(\"media/image/btn.png\"); b.setPosition(Vector2D(10, 10));\n"
              "b.setClickable(true); b.setLock(true);\n"
              "while (true) Suspend();\n",
              "script", "nut");
    Env env(w, "disused_fade");
    CHECK(env.vm->start());
    env.vm->tick(0.05);  // 50 ms into 300 ms fade
    CHECK_EQ(env.eval("s.isFading()"), std::string("true"));
    CHECK_EQ(env.eval("s.getAlpha() > 0.1 && s.getAlpha() < 0.99"), std::string("true"));
    bool screenVisibleWhileFading = false;
    for (const auto &it : env.vm->drawItems()) {
        if (it.kind == DrawItem::Screen && it.a > 0.1f) screenVisibleWhileFading = true;
    }
    CHECK(screenVisibleWhileFading);
    for (int i = 0; i < 20; ++i) env.vm->tick(0.02);  // +400 ms -> fade finishes
    CHECK_EQ(env.eval("s.isFading()"), std::string("false"));
    CHECK_EQ(env.eval("s.getAlpha() == 0"), std::string("true"));
    // Locked clickable sprite still registers hover and click.
    env.vm->setMouse(50, 30, true, false, 0);
    env.vm->tick(1.0 / 60);
    CHECK_EQ(env.eval("b.isOver() && b.isDown()"), std::string("true"));
    env.vm->setMouse(50, 30, false, false, 0);
    env.vm->tick(1.0 / 60);
    CHECK_EQ(env.eval("b.isUp()"), std::string("true"));
}

TEST(touch_lifecycle_advances_per_tick_without_repeated_events) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.addText("media/script/main.nut",
              "States <- []; Counts <- [];\n"
              "local app = SQApp();\n"
              "while (true) {\n"
              "  Counts.append(app.getTouchContactNum());\n"
              "  States.append(app.getTouchState(0));\n"
              "  Suspend();\n"
              "}\n",
              "script", "nut");
    Env env(w, "touch_lifecycle");
    CHECK(env.vm->start());
    TouchPoint t;
    t.id = 1;
    t.x = 200;
    t.y = 200;
    t.phase = 0;
    env.vm->setTouches({t});
    env.vm->tick(1.0 / 60);  // DOWN (1)
    env.vm->tick(1.0 / 60);  // stationary without new setTouches -> HOLD (2)
    t.phase = 3;
    env.vm->setTouches({t});
    env.vm->tick(1.0 / 60);  // UP (3), contactNum == 1 so isTouchUp() can observe it
    env.vm->tick(1.0 / 60);  // expired -> FREE (0), contactNum == 0
    CHECK_EQ(env.eval("States[1]"), std::string("1"));
    CHECK_EQ(env.eval("States[2]"), std::string("2"));
    CHECK_EQ(env.eval("States[3]"), std::string("3"));
    CHECK_EQ(env.eval("Counts[3]"), std::string("1"));
    CHECK_EQ(env.eval("States[4]"), std::string("0"));
    CHECK_EQ(env.eval("Counts[4]"), std::string("0"));
    // Sub-frame quick tap (began + ended before tick) produces DOWN on tick 5, UP on tick 6, FREE on tick 7.
    TouchPoint q;
    q.id = 2;
    q.x = 300;
    q.y = 300;
    q.phase = 0;
    env.vm->setTouches({q});
    q.phase = 3;
    env.vm->setTouches({q});
    env.vm->tick(1.0 / 60);
    env.vm->tick(1.0 / 60);
    env.vm->tick(1.0 / 60);
    CHECK_EQ(env.eval("States[5]"), std::string("1"));
    CHECK_EQ(env.eval("States[6]"), std::string("3"));
    CHECK_EQ(env.eval("States[7]"), std::string("0"));
}

TEST(sprite_save_image_and_sandbox_thumbnail_load) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "save_thumb");
    int savedW = 0, savedH = 0, savedFmt = 0;
    uint32_t savedVer = 0;
    env.host.onSaveImage = [&](const std::string &realPath, uint32_t ver, const std::string &, int width, int height,
                               int fmt) {
        savedVer = ver;
        savedW = width;
        savedH = height;
        savedFmt = fmt;
        // Write a minimal 24-byte PNG header with the requested width/height.
        uint8_t png[24] = {0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n', 0, 0, 0, 13, 'I', 'H', 'D', 'R'};
        png[16] = static_cast<uint8_t>((width >> 24) & 0xFF);
        png[17] = static_cast<uint8_t>((width >> 16) & 0xFF);
        png[18] = static_cast<uint8_t>((width >> 8) & 0xFF);
        png[19] = static_cast<uint8_t>(width & 0xFF);
        png[20] = static_cast<uint8_t>((height >> 24) & 0xFF);
        png[21] = static_cast<uint8_t>((height >> 16) & 0xFF);
        png[22] = static_cast<uint8_t>((height >> 8) & 0xFF);
        png[23] = static_cast<uint8_t>(height & 0xFF);
        FILE *f = std::fopen(realPath.c_str(), "wb");
        if (!f) return false;
        std::fwrite(png, 1, sizeof(png), f);
        std::fclose(f);
        return true;
    };
    std::string uri = "file:///" + env.vm->saveRoot() + "0001/thum.npf";
    CHECK(env.run(
        "cap <- SQSprite(); cap.createScreen();\n"
        "SaveOk <- cap.saveImage(\"0001/thum.npf\", 140, 80, 2);\n"
        "SaveEsc <- cap.saveImage(\"../escape.npf\", 140, 80, 2);\n"
        "thumb <- SQSprite(); LoadOk <- thumb.create(\"" + uri + "\");\n"
        "TW <- thumb.getWidth(); TH <- thumb.getHeight(); TP <- thumb.getTexturePath();\n"));
    CHECK_EQ(env.eval("SaveOk"), std::string("0"));
    CHECK_EQ(env.eval("SaveEsc"), std::string("-1"));
    CHECK_EQ(savedW, 140);
    CHECK_EQ(savedH, 80);
    CHECK_EQ(savedFmt, 2);
    CHECK(savedVer > 0);
    CHECK_EQ(env.eval("LoadOk"), std::string("0"));
    CHECK_EQ(env.eval("TW"), std::string("140"));
    CHECK_EQ(env.eval("TH"), std::string("80"));
    CHECK(env.eval("TP").rfind("file://", 0) == 0);
    CHECK(!env.host.contains("imagen no encontrada"));
    env.vm->tick(1.0 / 60);
    bool foundThumbDraw = false;
    for (const auto &it : env.vm->drawItems()) {
        if (it.kind == DrawItem::Image && it.texture.rfind("file://", 0) == 0 && it.w == 140.0f && it.h == 80.0f) {
            foundThumbDraw = true;
        }
    }
    CHECK(foundThumbDraw);
}

TEST(snapshot_uses_presented_order_and_groups_emit_effects) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.add("map.png", bytes("test"), "image", "png", 16, 16);
    Env env(w, "layers");
    CHECK(env.run(R"(
        low <- SQSprite(); low.createColor(10,10); low.setPriority(2);
        high <- SQSprite(); high.createColor(10,10); high.setPriority(4); high.setZ(2);
        ui <- SQText(); ui.print("Label"); ui.setPriority(6);
    )"));
    env.vm->tick(1.0 / 60);
    CHECK(env.run(R"(
        low.clear(); high.clear(); ui.clear();
        snap <- SQSprite(); snap.createScreen(); snap.setPriority(4); snap.setZ(1);
        snap.saveImage("holder.png", 12, 12, 1);
        upper <- SQSprite(); upper.createScreen(); upper.setPriority(5);
        group <- SQSpriteRenderTarget(); group.create(80,60); group.setPriority(8);
        child <- SQSpriteRenderTarget(); child.create(32,32); child.setCaptureTarget(group);
        group.setCaptureTarget(child);
        ui.print("A"); ui.setCaptureTarget(child);
        pic <- SQSprite(); pic.create("map.png"); pic.setCaptureTarget(group);
        pic.setRadialBlur(0.5); pic.setDirectionalBlur(8,90); pic.setLens(-0.25);
        map <- SQDisplacementMap(); map.create("map.png", 3); pic.setDisplacementMap(map);
    )"));
    CHECK_EQ(env.host.lastCaptureIndex, 1u);
    env.vm->tick(1.0 / 60);
    uint32_t parent = 0, inner = 0, innerParent = 0, glyphParent = 0, imageParent = 0;
    int captures = 0;
    for (const auto &item : env.vm->drawItems()) {
        if (item.kind == DrawItem::Screen) {
            ++captures;
            CHECK_EQ(item.captureIndex, static_cast<uint32_t>(captures));
        } else if (item.kind == DrawItem::Group) {
            if (!item.parentId) {
                parent = item.objectId;
                CHECK(item.srcW == 80 && item.srcH == 60);
            } else {
                inner = item.objectId;
                innerParent = item.parentId;
            }
        } else if (item.kind == DrawItem::Glyph) glyphParent = item.parentId;
        else if (item.kind == DrawItem::Image) {
            imageParent = item.parentId;
            CHECK(item.fx[FX_RADIAL_BLUR] == 0.5f && item.fx[FX_LENS] == -0.25f);
            CHECK(item.fx[FX_DIR_BLUR] == 8 && item.fx[FX_DIR_ANGLE] == 90);
            CHECK(item.displacementMap == "map.png" && item.fx[FX_DISPLACEMENT] == 3);
        }
    }
    CHECK_EQ(captures, 2);
    CHECK(parent && inner && parent == imageParent && parent == innerParent && inner == glyphParent);
    CHECK(env.run(R"(
        saved <- { target = group, nested = child, piece = pic };
        restored <- {};
        ok <- SerializeRootTable("group.dat", saved, null, null)
              && DeserializeRootTable("group.dat", restored, null, null);
    )"));
    CHECK_EQ(env.eval("ok"), std::string("true"));
    CHECK_EQ(env.eval("restored.nested.serialize().captureTarget == restored.target.getObjectId()"), std::string("true"));
    CHECK_EQ(env.eval("restored.piece.serialize().captureTarget == restored.target.getObjectId()"), std::string("true"));
    CHECK(env.run("pic.setDisplacementMap(null); pic.setCaptureTarget(null);"));
    env.vm->tick(1.0 / 60);
    for (const auto &item : env.vm->drawItems()) {
        if (item.kind == DrawItem::Image && item.displacementMap.empty()) CHECK(!item.parentId && !item.fx[FX_DISPLACEMENT]);
    }
    CHECK_EQ(env.host.errors(), 0);
}

TEST(serializer_skips_argument_taking_serialize_hook) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "ser_arity");
    CHECK(env.run(
        "class NeedsArg { v = 7; function serialize(stream) { return stream; } }\n"
        "class ZeroArg { v = 1; function serialize() { return 99; } function deserialize(x) { v = x; } }\n"
        "data <- { a = NeedsArg(), b = ZeroArg() };\n"
        "Ok <- SerializeRootTable(\"arity.dat\", data, null, null);\n"
        "back <- {};\n"
        "Ok2 <- DeserializeRootTable(\"arity.dat\", back, null, null);\n"));
    CHECK_EQ(env.eval("Ok && Ok2"), std::string("true"));
    CHECK_EQ(env.eval("back.a.v"), std::string("7"));
    CHECK_EQ(env.eval("back.b.v"), std::string("99"));
    CHECK(!env.host.contains("falló"));
}

TEST(single_tap_triggers_dual_mouse_touch_wait_only_once) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.addText("media/script/main.nut", R"(
        local app = SQApp();
        Advances <- 0;
        while (true) {
            local mouseDown = app.getMouseButtonStateL() == 2;
            local touchUp = app.getTouchContactNum() > 0 && app.getTouchState(0) == 3;
            if (mouseDown || touchUp) Advances++;
            Suspend();
        }
    )", "script", "nut");
    Env env(w, "single_tap_once");
    CHECK(env.vm->start());
    auto &vm = *env.vm;
    DieselGestures input;
    double now = 1.0;
    auto tick = [&]() {
        now += 1.0 / 60;
        input.advance(vm, 1.0 / 60);
        vm.tick(1.0 / 60);
    };
    auto tap = [&](int holdFrames, bool jitter) {
        Contact c{{1, 400, 300, 0}, 200, 150};
        input.submit(vm, {c}, 390, now);
        for (int i = 0; i < holdFrames; ++i) {
            if (jitter && i == 1) {
                c.canvas.phase = 1;
                c.canvas.x += 2;
                c.x += 1;
                input.submit(vm, {c}, 390, now);
            }
            tick();
        }
        c.canvas.phase = 3;
        input.submit(vm, {c}, 390, now);
        for (int i = 0; i < 6; ++i) tick();
    };
    tap(0, false);   // sub-frame tap
    CHECK_EQ(env.eval("Advances"), std::string("1"));
    tap(4, false);   // normal tap
    CHECK_EQ(env.eval("Advances"), std::string("2"));
    tap(10, false);  // held tap
    CHECK_EQ(env.eval("Advances"), std::string("3"));
    tap(5, true);    // tap with micro-jitter
    CHECK_EQ(env.eval("Advances"), std::string("4"));

    // clearTouchInput must also clear UP (state 3) when direct touches are fed.
    TouchPoint t{9, 100, 100, 0};
    vm.setTouches({t});
    vm.tick(1.0 / 60);
    t.phase = 3;
    vm.setTouches({t});
    CHECK_EQ(env.eval("SQApp().getTouchState(0)"), std::string("3"));
    CHECK(env.run("SQApp().clearTouchInput();"));
    CHECK_EQ(env.eval("SQApp().getTouchContactNum()"), std::string("0"));
    CHECK_EQ(env.host.errors(), 0);
}

TEST(text_typing_matches_reference_timing) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "typing_timing");
    auto num = [&](const std::string &expr) { return std::atof(env.eval(expr).c_str()); };
    auto tick = [&](int frames) {
        for (int i = 0; i < frames; ++i) env.vm->tick(1.0 / 60);
    };
    // The framework hands SQText speed = text_speed * 0.001 and times in seconds (ms * 0.001).
    CHECK(env.run(R"(
        tx <- SQText(); tx.create("MAIN", 20);
        tx.setMaxTypingTime(1200 * 0.001); tx.setTypingSpeed(550 * 0.001);
        tx.print("abcdefghij"); tx.beginType(true);
    )"));
    // Alpha rate per frame: Rmax + (Rmin - Rmax) * (1 - speed)^4, Rmin/Rmax = 255 / (60 * time).
    double rmax = 255.0 / (60 * 1.2), rmin = 255.0 / (60 * 0.02);
    double rate = rmax + (rmin - rmax) * std::pow(1 - 0.55, 4);
    double range = 255 + 48 * 9;  // ten slots, each 48 alpha units behind the previous one
    double total = std::floor(16 * range / rate);
    CHECK(std::fabs(num("tx.getTotalTime()") - total) <= 1.0);
    CHECK(total > 850 && total < 950);  // ~16 characters per second at the default slider
    CHECK_EQ(env.eval("tx.getDurationTime() == tx.getTotalTime()"), std::string("true"));
    CHECK(std::fabs(num("tx.getTypingAlphaRange()") - range / 255) < 1e-3);
    CHECK(std::fabs(num("tx.getMinTypingTime()") - 0.02) < 1e-5);
    CHECK(std::fabs(num("tx.getMaxTypingTime()") - 1.2) < 1e-5);
    CHECK_EQ(env.eval("tx.isTyping() && tx.getBeginType()"), std::string("true"));
    CHECK_EQ(env.eval("tx.getVisibleLength()"), std::string("0"));
    tick(1);
    CHECK_EQ(env.eval("tx.getVisibleLength()"), std::string("1"));
    tick(18);  // ~317 ms: glyph k shows once the sweep passes 48 * k
    int shown = std::atoi(env.eval("tx.getVisibleLength()").c_str());
    CHECK(shown >= 4 && shown <= 6);
    CHECK(std::fabs(num("tx.getRemainTime()") - (num("tx.getTotalTime()") - num("tx.getTypingTimer()"))) < 0.5);
    CHECK(num("tx.getTypingTimer()") > 300 && num("tx.getTypingTimer()") < 330);
    // A speed change mid-sweep keeps the progress ratio.
    double ratio = num("tx.getTypingTimer()") / num("tx.getTotalTime()");
    CHECK(env.run("tx.setTypingSpeed(0.9);"));
    CHECK(std::fabs(num("tx.getTypingTimer()") / num("tx.getTotalTime()") - ratio) < 0.01);
    CHECK(env.run("tx.setTypingSpeed(0.55);"));
    // One pushAll shows the whole line; the sweep reports its end on the next frame.
    CHECK(env.run("tx.pushAll();"));
    CHECK_EQ(env.eval("tx.getVisibleLength()"), std::string("10"));
    tick(1);
    CHECK_EQ(env.eval("tx.isTyping()"), std::string("false"));
    CHECK_EQ(env.eval("tx.getVisibleLength()"), std::string("10"));
    // Speed 0 (text_speed 0) prints instantly.
    CHECK(env.run("tx.clear(); tx.setTypingSpeed(0); tx.print(\"xyz\"); tx.beginType(true);"));
    CHECK_EQ(env.eval("tx.getTotalTime() == 0"), std::string("true"));
    CHECK_EQ(env.eval("tx.isTyping()"), std::string("false"));
    CHECK_EQ(env.eval("tx.getVisibleLength()"), std::string("3"));
    // A threshold (ms * 0.001, stored as alpha * 255) makes whole glyphs pop in.
    CHECK(env.run("tx.clear(); tx.setTypingSpeed(0.55); tx.setTypingThreshold(900 * 0.001); tx.print(\"abcd\");"));
    CHECK_EQ(env.eval("tx.getVisibleLength()"), std::string("1"));
    tick(6);
    for (const auto &it : env.vm->drawItems()) {
        if (it.kind == DrawItem::Glyph) CHECK(std::fabs(it.a - 1.0f) < 1e-4);
    }
    // print() appends: already shown glyphs stay, the new ones type from slot 0.
    CHECK(env.run(R"(
        ty <- SQText(); ty.create("MAIN", 20); ty.setTypingSpeed(0.55); ty.print("ab");
    )"));
    tick(40);
    CHECK_EQ(env.eval("ty.isTyping()"), std::string("false"));
    CHECK(env.run("ty.print(\"cd\");"));
    CHECK_EQ(env.eval("ty.getString()"), std::string("abcd"));
    CHECK_EQ(env.eval("ty.getVisibleLength()"), std::string("2"));
    CHECK(std::fabs(num("ty.getTypingAlphaRange()") - (255.0 + 48) / 255) < 1e-3);
    tick(40);
    CHECK_EQ(env.eval("ty.getVisibleLength()"), std::string("4"));
    // resetType re-types the current text; clear() lowers the begin flag.
    CHECK(env.run("ty.resetType();"));
    CHECK_EQ(env.eval("ty.getString() == \"abcd\" && ty.isTyping() && ty.getVisibleLength() == 0"), std::string("true"));
    CHECK(env.run("ty.clear();"));
    CHECK_EQ(env.eval("ty.getBeginType() || ty.isTyping()"), std::string("false"));
    // Round trip keeps the sweep; saves from the old model come back fully shown.
    CHECK(env.run(R"(
        tz <- SQText(); tz.create("MAIN", 20); tz.setTypingSpeed(0.55); tz.print("hola mundo");
        tz.setTypingTimer(200);
        copy <- SQText(); copy.deserialize(tz.serialize());
        legacy <- SQText();
        legacy.deserialize({ markup = "hola", typingSpeed = 40.0, minTypingTime = 0.0,
                             maxTypingTime = 1.2, typeAll = true });
    )"));
    CHECK_EQ(env.eval("copy.getTypingTimer() == tz.getTypingTimer() && copy.getTotalTime() == tz.getTotalTime()"),
             std::string("true"));
    CHECK_EQ(env.eval("copy.getVisibleLength() == tz.getVisibleLength() && copy.isTyping()"), std::string("true"));
    CHECK_EQ(env.eval("legacy.getVisibleLength()"), std::string("4"));
    CHECK(std::fabs(num("legacy.getMinTypingTime()") - 0.02) < 1e-5);
    CHECK(std::fabs(num("legacy.getTypingSpeed()") - 0.2951) < 1e-3);
    CHECK_EQ(env.host.errors(), 0);
}

TEST(typing_tap_completes_line_then_next_tap_advances) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    // Mirrors the framework's wait-text / wait-read closures.
    w.addText("media/script/main.nut", R"(
        local app = SQApp();
        Lines <- 0; Pushes <- 0; Typed <- 0;
        tx <- SQText(); tx.create("MAIN", 20);
        while (true) {
            tx.clear(); tx.setTypingSpeed(550 * 0.001); tx.setMaxTypingTime(1200 * 0.001);
            tx.print("linea de prueba " + Lines); tx.beginType(true);
            while (true) {
                local click = app.getMouseButtonStateL() == MOUSE_PUSH;
                if (click && tx.isTyping()) { tx.pushAll(); Pushes++; Suspend(); continue; }
                if (!tx.isTyping()) break;
                Suspend();
            }
            Typed++;
            while (true) {
                local click = app.getMouseButtonStateL() == MOUSE_PUSH;
                if (click) {
                    if (tx.isTyping()) { tx.pushAll(); Suspend(); continue; }
                    break;
                }
                Suspend();
            }
            Lines++;
            Suspend();
        }
    )", "script", "nut");
    Env env(w, "typing_tap");
    CHECK(env.vm->start());
    auto &vm = *env.vm;
    DieselGestures input;
    double now = 1.0;
    auto tick = [&](int frames) {
        for (int i = 0; i < frames; ++i) {
            now += 1.0 / 60;
            input.advance(vm, 1.0 / 60);
            vm.tick(1.0 / 60);
        }
    };
    auto tap = [&]() {
        Contact c{{1, 400, 300, 0}, 200, 150};
        input.submit(vm, {c}, 390, now);
        tick(3);
        c.canvas.phase = 3;
        input.submit(vm, {c}, 390, now);
        tick(3);
    };
    tick(10);  // ~170 ms into a ~1.3 s line: still typing
    CHECK_EQ(env.eval("tx.isTyping() && tx.getVisibleLength() < tx.getLength()"), std::string("true"));
    tap();     // completes the line, does not advance
    CHECK_EQ(env.eval("Pushes == 1 && Lines == 0 && Typed == 1"), std::string("true"));
    CHECK_EQ(env.eval("tx.getVisibleLength() == tx.getLength()"), std::string("true"));
    tap();     // advances exactly one line, which starts typing again
    CHECK_EQ(env.eval("Lines == 1 && Pushes == 1 && tx.isTyping()"), std::string("true"));
    tick(120);  // let the line finish on its own
    CHECK_EQ(env.eval("Typed == 2 && !tx.isTyping()"), std::string("true"));
    tap();
    CHECK_EQ(env.eval("Lines == 2 && Pushes == 1"), std::string("true"));
    CHECK_EQ(env.host.errors(), 0);
}

TEST(touched_button_returns_to_free_after_hidden_toggle) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.add("media/image/btn.png", bytes("\x89PNG"), "image", "png", 100, 20);
    // A minimal button in the style of script UI frameworks: hovering asks for focus, and focus is
    // only kept on non-pointer platforms. The button hides while the mode it toggles is running.
    w.addText("media/script/main.nut", R"(
        App <- SQApp();
        Focus <- false; State <- "free"; Mode <- false; Toggles <- 0;
        function SetFocus(flag) { Focus = App.getPlatformName() == "Windows" ? false : flag; }
        b <- SQSprite(); b.create("media/image/btn.png"); b.setPosition(Vector2D(880, 520)); b.setClickable(true);
        while (true) {
            local push = App.getMouseButtonStateL() == MOUSE_PUSH;
            local release = App.getMouseButtonStateL() == MOUSE_RELEASE;
            if (Mode) {
                b.setErase(true);
                if (push) Mode = false;   // any tap stops the mode
            } else {
                b.setErase(false);
                local over = b.isOver();
                if (State == "free" || State == "up") {
                    if (Focus || over) { State = "over"; SetFocus(true); }
                    else if (State == "up") State = "free";
                } else if (State == "over") {
                    if (!over && !Focus) State = "free";
                    else if (over && push) State = "down";
                } else if (State == "down") {
                    if (!over && !Focus) State = "free";
                    else if (release) { State = "up"; Mode = true; Toggles++; }
                }
            }
            Suspend();
        }
    )", "script", "nut");
    Env env(w, "touched_button_free");
    CHECK(env.vm->start());
    CHECK_EQ(env.eval("SQApp().getPlatformName()"), std::string("Windows"));
    auto &vm = *env.vm;
    DieselGestures input;
    double now = 1.0;
    auto tick = [&](int frames) {
        for (int i = 0; i < frames; ++i) {
            now += 1.0 / 60;
            input.advance(vm, 1.0 / 60);
            vm.tick(1.0 / 60);
        }
    };
    auto tap = [&](float x, float y) {
        Contact c{{7, x, y, 0}, x / 2, y / 2};
        input.submit(vm, {c}, 390, now);
        tick(3);
        c.canvas.phase = 3;
        input.submit(vm, {c}, 390, now);
        tick(3);
    };
    tick(2);
    tap(920, 530);  // touch the button: the mode starts and the button hides
    CHECK_EQ(env.eval("Mode && Toggles == 1"), std::string("true"));
    tap(300, 300);  // tap the text area: the mode stops and the button shows again
    tick(4);
    CHECK_EQ(env.eval("Mode"), std::string("false"));
    CHECK_EQ(env.eval("State + \",\" + Focus"), std::string("free,false"));
    tap(300, 300);  // later taps elsewhere neither highlight nor trigger it
    CHECK_EQ(env.eval("State == \"free\" && Toggles == 1"), std::string("true"));
    CHECK_EQ(env.host.errors(), 0);
}

TEST(named_surface_setSurface_attaches_and_detaches_without_clobbering_texture) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.add("media/image/hero.png", bytes("\x89PNG"), "image", "png", 120, 200);
    Env env(w, "named_surfaces");
    CHECK(env.run(R"(
        surf <- SQSpriteRenderTarget("surf_main");
        surf.create(320, 240, 0);
        surf.setPriority(5);
        inner <- SQSpriteRenderTarget("surf_inner");
        inner.create(160, 120, 0);
        inner.setPriority(6);
        hero <- SQSprite("hero_sp");
        hero.create("media/image/hero.png");
        hero.setPriority(7);
        caption <- SQText("caption_tx");
        caption.setTypingSpeed(0);
        caption.print("Hi");
        caption.setPriority(8);
        spark <- SQParticle("spark_pt");
        spark.create("media/image/hero.png");
        spark.setSurface("surf_main");
        okInner <- inner.setSurface("surf_main");
        badCycle <- surf.setSurface("surf_inner");
        okHero <- hero.setSurface("surf_inner");
        okText <- caption.setSurface("surf_main");
    )"));
    CHECK_EQ(env.eval("surf.getName()"), std::string("surf_main"));
    CHECK_EQ(env.eval("okInner"), std::string("true"));
    CHECK_EQ(env.eval("badCycle"), std::string("false"));
    CHECK_EQ(env.eval("okHero && okText"), std::string("true"));
    CHECK_EQ(env.eval("hero.getTexturePath()"), std::string("media/image/hero.png"));
    env.vm->tick(1.0 / 60);
    uint32_t surfId = 0, innerId = 0, innerParent = 0, heroParent = 0, glyphParent = 0;
    std::string heroTex;
    for (const auto &item : env.vm->drawItems()) {
        if (item.kind == DrawItem::Group) {
            if (!item.parentId) surfId = item.objectId;
            else {
                innerId = item.objectId;
                innerParent = item.parentId;
            }
        } else if (item.kind == DrawItem::Image) {
            heroParent = item.parentId;
            heroTex = item.texture;
        } else if (item.kind == DrawItem::Glyph) {
            glyphParent = item.parentId;
        }
    }
    CHECK(surfId != 0 && innerId != 0);
    CHECK_EQ(innerParent, surfId);
    CHECK_EQ(heroParent, innerId);
    CHECK_EQ(glyphParent, surfId);
    CHECK_EQ(heroTex, std::string("media/image/hero.png"));

    // Detaching with "null" returns the sprite and text to root without touching hero's texture.
    CHECK(env.run(R"(
        okDetachHero <- hero.setSurface("null");
        okDetachText <- caption.setSurface("null");
        badMissing <- hero.setSurface("does_not_exist");
    )"));
    CHECK_EQ(env.eval("okDetachHero && okDetachText"), std::string("true"));
    CHECK_EQ(env.eval("badMissing"), std::string("false"));
    CHECK_EQ(env.eval("hero.getTexturePath()"), std::string("media/image/hero.png"));
    env.vm->tick(1.0 / 60);
    for (const auto &item : env.vm->drawItems()) {
        if (item.kind == DrawItem::Image) {
            CHECK_EQ(item.parentId, 0u);
            CHECK_EQ(item.texture, std::string("media/image/hero.png"));
        } else if (item.kind == DrawItem::Glyph) {
            CHECK_EQ(item.parentId, 0u);
        }
    }

    // Re-attach and destroy the surface: surviving child is unparented safely.
    CHECK(env.run(R"(
        hero.setSurface("surf_inner");
        inner = null;
    )"));
    env.vm->tick(1.0 / 60);
    for (const auto &item : env.vm->drawItems()) {
        if (item.kind == DrawItem::Image) CHECK_EQ(item.parentId, 0u);
    }
    CHECK_EQ(env.host.warnings(), 0);
    CHECK_EQ(env.host.errors(), 0);
}

TEST(sprite_created_from_a_surface_shares_its_picture) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.add("media/image/hero.png", bytes("\x89PNG"), "image", "png", 64, 64);
    Env env(w, "surface_scheme");
    CHECK(env.run(R"(
        shot <- SQSprite("shot"); shot.createScreen(); shot.setPriority(5);
        blur <- SQSprite("blur"); r1 <- blur.create("suf://shot", -1, -1, -1, -1); blur.setPriority(5);
        group <- SQSpriteRenderTarget("group"); group.create(128, 96, 0); group.setPriority(2);
        actor <- SQSprite("actor"); actor.create("media/image/hero.png"); actor.setSurface("group");
        twin <- SQSprite("twin"); r2 <- twin.create("suf://group"); twin.setPriority(3);
        size <- twin.getWidth() + "x" + twin.getHeight();
    )"));
    CHECK_EQ(env.eval("r1"), std::string("0"));
    CHECK_EQ(env.eval("r2"), std::string("0"));
    CHECK_EQ(env.eval("size"), std::string("128x96"));
    CHECK(!env.host.contains("imagen no encontrada"));

    auto look = [&](uint32_t &shots, uint32_t &live, std::set<uint32_t> &versions, uint32_t &groups, uint32_t &twinSource) {
        env.vm->tick(1.0 / 60);
        env.vm->tick(1.0 / 60);
        shots = live = groups = twinSource = 0;
        versions.clear();
        std::set<uint32_t> order;
        for (const auto &item : env.vm->drawItems()) {
            if (item.kind == DrawItem::Screen) {
                ++shots;
                live += item.liveCapture;
                versions.insert(item.mediaId);
                order.insert(item.captureIndex);
            } else if (item.kind == DrawItem::Group) {
                ++groups;
                if (item.mediaId) twinSource = item.mediaId;
            }
        }
        CHECK(order.size() <= 1);  // whichever is drawn first, the capture is the surface's own
    };
    uint32_t shots, live, groups, twinSource;
    std::set<uint32_t> versions;
    look(shots, live, versions, groups, twinSource);
    CHECK_EQ(shots, 2u);
    CHECK_EQ(live, 1u);  // one capture per frame, shared by both
    CHECK_EQ(versions.size(), size_t(1));
    CHECK_EQ(groups, 2u);
    CHECK_EQ(env.eval("group.getObjectId()"), std::to_string(twinSource));

    // The link survives a save, whatever ids the restored objects get.
    CHECK(env.run(R"(
        saved <- { a = blur, b = shot, c = twin, d = group };
        restored <- {};
        ok <- SerializeRootTable("surface.dat", saved, null, null)
              && DeserializeRootTable("surface.dat", restored, null, null);
        saved = null; shot = null; blur = null; twin = null; group = null; actor = null;
    )"));
    CHECK_EQ(env.eval("ok"), std::string("true"));
    look(shots, live, versions, groups, twinSource);
    CHECK_EQ(shots, 2u);
    CHECK_EQ(live, 1u);
    CHECK_EQ(versions.size(), size_t(1));
    CHECK_EQ(env.eval("restored.d.getObjectId()"), std::to_string(twinSource));

    // Losing the surface leaves its last picture; loading an image drops the link.
    CHECK(env.run("delete restored.b;"));
    look(shots, live, versions, groups, twinSource);
    CHECK_EQ(shots, 1u);
    CHECK_EQ(live, 0u);
    CHECK(env.run("restored.a.create(\"media/image/hero.png\"); missing <- SQSprite(\"m\").create(\"suf://nobody\");"));
    look(shots, live, versions, groups, twinSource);
    CHECK_EQ(shots, 0u);
    CHECK_EQ(env.eval("missing"), std::string("-1"));
    CHECK(env.host.contains("imagen no encontrada: suf://nobody"));
}

TEST(named_mask_displacement_and_copy_target_resolve_and_serialize) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.add("media/image/hero.png", bytes("\x89PNG"), "image", "png", 64, 64);
    w.add("media/image/mask.png", bytes("\x89PNG"), "image", "png", 64, 64);
    w.add("media/image/map.png", bytes("\x89PNG"), "image", "png", 64, 64);
    Env env(w, "named_links");
    CHECK(env.run(R"(
        srcRt <- SQSpriteRenderTarget("rt_src"); srcRt.create(128, 96, 0); srcRt.setPriority(2);
        dupRt <- SQSpriteRenderTarget("rt_dup"); dupRt.create(128, 96, 0); dupRt.setPriority(3);
        dupRt.setCopyTarget("rt_src");
        maskSp <- SQSpriteMask("mask_nut"); maskSp.create("media/image/mask.png");
        disp <- SQDisplacementMap("disp_nut"); disp.create("media/image/map.png", 4);
        disp.setSurface("rt_src");
        actor <- SQSprite("actor_nut"); actor.create("media/image/hero.png"); actor.setPriority(4);
        actor.setSurface("rt_src");
        actor.setMask("mask_nut");
        actor.setDisplacementMap("disp_nut");
    )"));
    env.vm->tick(1.0 / 60);
    uint32_t srcId = 0, dupCopy = 0, actorParent = 0;
    std::string actorMask, actorDisp;
    float dispPower = 0;
    for (const auto &item : env.vm->drawItems()) {
        if (item.kind == DrawItem::Group) {
            if (item.mediaId == 0) srcId = item.objectId;
            else dupCopy = item.mediaId;
        } else if (item.kind == DrawItem::Image) {
            actorParent = item.parentId;
            actorMask = item.mask;
            actorDisp = item.displacementMap;
            dispPower = item.fx[FX_DISPLACEMENT];
        }
    }
    CHECK(srcId != 0);
    CHECK_EQ(dupCopy, srcId);
    CHECK_EQ(actorParent, srcId);
    CHECK_EQ(actorMask, std::string("media/image/mask.png"));
    CHECK_EQ(actorDisp, std::string("media/image/map.png"));
    CHECK(dispPower == 4.0f);

    CHECK(env.run(R"(
        saved <- { src = srcRt, dup = dupRt, mask = maskSp, actor = actor };
        restored <- {};
        ok <- SerializeRootTable("links.dat", saved, null, null)
              && DeserializeRootTable("links.dat", restored, null, null);
    )"));
    CHECK_EQ(env.eval("ok"), std::string("true"));
    CHECK_EQ(env.eval("restored.src.getName()"), std::string("rt_src"));
    CHECK_EQ(env.eval("restored.actor.serialize().captureTarget == restored.src.getObjectId()"), std::string("true"));
    CHECK_EQ(env.eval("restored.dup.serialize().copyTarget == restored.src.getObjectId()"), std::string("true"));
    CHECK_EQ(env.eval("restored.actor.serialize().maskSprite == restored.mask.getObjectId()"), std::string("true"));

    CHECK(env.run(R"(
        actor.setMask("null");
        actor.setDisplacementMap("null");
        dupRt.setCopyTarget("null");
    )"));
    uint32_t origActorId = static_cast<uint32_t>(std::atoi(env.eval("actor.getObjectId()").c_str()));
    uint32_t origDupId = static_cast<uint32_t>(std::atoi(env.eval("dupRt.getObjectId()").c_str()));
    uint32_t restActorId = static_cast<uint32_t>(std::atoi(env.eval("restored.actor.getObjectId()").c_str()));
    uint32_t restSrcId = static_cast<uint32_t>(std::atoi(env.eval("restored.src.getObjectId()").c_str()));
    uint32_t restDupId = static_cast<uint32_t>(std::atoi(env.eval("restored.dup.getObjectId()").c_str()));
    env.vm->tick(1.0 / 60);
    bool checkedOrigActor = false, checkedOrigDup = false, checkedRestActor = false, checkedRestDup = false;
    for (const auto &item : env.vm->drawItems()) {
        if (item.kind == DrawItem::Image && item.objectId == origActorId) {
            checkedOrigActor = true;
            CHECK(item.mask.empty());
            CHECK(item.displacementMap.empty());
            CHECK(item.fx[FX_DISPLACEMENT] == 0.0f);
        } else if (item.kind == DrawItem::Image && item.objectId == restActorId) {
            checkedRestActor = true;
            CHECK_EQ(item.parentId, restSrcId);
            CHECK_EQ(item.mask, std::string("media/image/mask.png"));
            CHECK_EQ(item.displacementMap, std::string("media/image/map.png"));
            CHECK(item.fx[FX_DISPLACEMENT] == 4.0f);
        } else if (item.kind == DrawItem::Group && item.objectId == origDupId) {
            checkedOrigDup = true;
            CHECK_EQ(item.mediaId, 0u);
        } else if (item.kind == DrawItem::Group && item.objectId == restDupId) {
            checkedRestDup = true;
            CHECK_EQ(item.mediaId, restSrcId);
        }
    }
    CHECK(checkedOrigActor && checkedOrigDup && checkedRestActor && checkedRestDup);
    CHECK_EQ(env.host.warnings(), 0);
    CHECK_EQ(env.host.errors(), 0);
}

TEST(screen_capture_live_until_stopped_and_render_target_capture_mode) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "live_capture");
    CHECK(env.run(R"(
        grp <- SQSpriteRenderTarget("grp_surf"); grp.create(320, 180, 0); grp.setPriority(5);
        cap <- SQSpriteRenderTarget("cap_surf"); cap.create(320, 180, 1); cap.setPriority(2);
        cap.setSurface("grp_surf");
        snap <- SQSprite("bg_snap"); snap.createScreen(); snap.setPriority(3);
    )"));
    env.vm->tick(1.0 / 60);
    uint32_t grpId = 0, capParent = 0;
    int liveScreens = 0;
    for (const auto &item : env.vm->drawItems()) {
        if (item.kind == DrawItem::Group) grpId = item.objectId;
        if (item.kind == DrawItem::Screen) {
            if (item.liveCapture) ++liveScreens;
            if (item.parentId != 0) capParent = item.parentId;
        }
    }
    CHECK(grpId != 0);
    CHECK_EQ(capParent, grpId);
    CHECK_EQ(liveScreens, 2);

    // Passive / stop freezes a screen capture; play resumes live capture.
    CHECK(env.run("snap.stop();"));
    env.vm->tick(1.0 / 60);
    int liveAfterStop = 0, frozenAfterStop = 0;
    for (const auto &item : env.vm->drawItems()) {
        if (item.kind == DrawItem::Screen) {
            if (item.liveCapture) ++liveAfterStop;
            else ++frozenAfterStop;
        }
    }
    CHECK_EQ(liveAfterStop, 1);
    CHECK_EQ(frozenAfterStop, 1);

    CHECK(env.run("snap.play();"));
    env.vm->tick(1.0 / 60);
    int liveAfterPlay = 0;
    for (const auto &item : env.vm->drawItems()) {
        if (item.kind == DrawItem::Screen && item.liveCapture) ++liveAfterPlay;
    }
    CHECK_EQ(liveAfterPlay, 2);
    CHECK_EQ(env.host.warnings(), 0);
    CHECK_EQ(env.host.errors(), 0);
}

TEST(camera_projection_link_chain_and_serialization) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.add("media/image/actor.png", bytes("\x89PNG"), "image", "png", 200, 100);
    Env env(w, "camera_link");
    CHECK(env.run(R"(
        cam <- SQCamera("cam0");
        cam.create(32.13, 1024.0 / 576.0, 1.0, 100000.0);
        cam.move3D(0, 0, -1000, 0, 0);
        zoomRoot <- SQSprite("zoom_root");
        zoomRoot.createColor(0, 0, ColorF(1, 0, 0, 1));
        zoomRoot.setPivot(640, 360);
        zoomRoot.scale(2.0, 2.0, 0, 0);
        posRoot <- SQSprite("pos_root");
        posRoot.createColor(0, 0, ColorF(1, 0, 0, 1));
        posRoot.move(50, -20, 0, 0);
        posRoot.link("zoom_root");
        actor <- SQSprite("actor");
        actor.create("media/image/actor.png");
        actor.move(540, 310, 0, 0);  // center at (640, 360)
        actor.link("pos_root");
        actor.setCamera("cam0", 1000, 32.13);
        camFov <- cam.getFov();
        camScr <- cam.calcScreenSize(1000);
        camSc <- actor.getCameraScale();
        cam.move3D(80, 0, -500, 400, 0);
        cam.resetTimeline();  // must not cancel active move3D
        camMovingAfterReset <- cam.isMoving();
    )"));
    CHECK(std::fabs(std::atof(env.eval("camFov").c_str()) - 32.13) < 0.01);
    CHECK(std::fabs(std::atof(env.eval("camScr.y").c_str()) - 576.0) < 0.5);
    CHECK(std::fabs(std::atof(env.eval("camSc.x").c_str()) - 1.0) < 0.01);
    CHECK_EQ(env.eval("camMovingAfterReset"), std::string("true"));

    env.vm->tick(0.1);
    env.vm->tick(0.1);  // halfway through cam.move3D: cam=(40, 0, -750)
    CHECK(std::fabs(std::atof(env.eval("cam.getMove().x").c_str()) - 40.0) < 0.5);
    CHECK(std::fabs(std::atof(env.eval("cam.getMove().z").c_str()) - (-750.0)) < 0.5);
    CHECK(std::fabs(std::atof(env.eval("actor.getCameraScale().x").c_str()) - (1000.0 / 750.0)) < 0.02);

    // Serialize mid-move, then restore into a fresh table and mutate originals.
    CHECK(env.run(R"(
        pack <- { cam = cam, zoomRoot = zoomRoot, posRoot = posRoot, actor = actor };
        ok <- SerializeRootTable("cam.dat", pack, null, null);
        rest <- {};
        ok = ok && DeserializeRootTable("cam.dat", rest, null, null);
        cam.move3D(0, 0, -1000, 0, 0);
        posRoot.move(0, 0, 0, 0);
        zoomRoot.scale(1, 1, 0, 0);
        origId <- actor.getObjectId();
        restId <- rest.actor.getObjectId();
        restScale <- rest.actor.getCameraScale().x;
    )"));
    CHECK_EQ(env.eval("ok"), std::string("true"));
    uint32_t origId = static_cast<uint32_t>(std::strtoul(env.eval("origId").c_str(), nullptr, 10));
    uint32_t restId = static_cast<uint32_t>(std::strtoul(env.eval("restId").c_str(), nullptr, 10));
    CHECK(origId != restId);
    CHECK(std::fabs(std::atof(env.eval("restScale").c_str()) - (1000.0 / 750.0)) < 0.02);

    env.vm->tick(0.1);
    env.vm->tick(0.1);  // restored camera finishes at (80, 0, -500) => projection 2x * zoomRoot 2x = 4x
    bool foundOrig = false, foundRest = false;
    for (const auto &item : env.vm->drawItems()) {
        if (item.kind == DrawItem::Image && item.objectId == origId) {
            foundOrig = true;
            CHECK(std::fabs(item.scaleX - 1.0f) < 0.02f);
        } else if (item.kind == DrawItem::Image && item.objectId == restId) {
            foundRest = true;
            CHECK(std::fabs(item.scaleX - 4.0f) < 0.05f);
            // posRoot (+50) * zoomRoot (2) * cameraScale (0.8) = +80, minus cam.x (+80) = 0 -> pivotX = 640
            CHECK(std::fabs(item.pivotX - 640.0f) < 1.0f);
        }
    }
    CHECK(foundOrig && foundRest);
    CHECK_EQ(env.host.warnings(), 0);
    CHECK_EQ(env.host.errors(), 0);
}

TEST(sound_seek_loop_segments_ducking_and_movie_controls) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.addText("media/sound/bgm/track.ogg", "OggS", "audio", "ogg");
    w.addText("media/sound/voice/line.ogg", "OggS", "audio", "ogg");
    w.addText("media/dx/intro.mp4", "ftyp", "movie", "mp4");
    Env env(w, "sound_seek_mix");
    CHECK(env.run(R"(
        bgm <- SQSound("bgm");
        bgm.load("media/sound/bgm/track.ogg");
        bgm.setLoop(2, 1000, 3000);
        bgm.seek(1500);
        bgm.play();
        bgm.addSoundGroup("duck", 1, 0.25);
        bgm.setVolumeControlFadeTime(100, 0, 100, 0);
        bgm.setPan(-0.5, 200, 0);
        bgm.setFrequency(1.5, 200, 0);

        vo <- SQSound("vo");
        vo.load("media/sound/voice/line.ogg");
        vo.addSoundGroup("duck", 10, 1.0);
        vo.play();

        mv <- SQSprite("mv");
        mv.createMovie("media/dx/intro.mp4", 0);
        mv.play();
        mv.seek(2500);
        mv.setVolume(0.5, 200, 0);
        mv.addSoundGroup("duck", 1, 0.5);
        mvId <- mv.getObjectId();
        bgmId <- bgm.getObjectId();
    )"));
    uint32_t bgmId = static_cast<uint32_t>(std::strtoul(env.eval("bgmId").c_str(), nullptr, 10));
    uint32_t mvId = static_cast<uint32_t>(std::strtoul(env.eval("mvId").c_str(), nullptr, 10));

    // Verify Seek commands were queued for both sound (pre-play seek consumed on play) and movie.
    auto cmds = env.vm->takeMediaCommands();
    bool sawBgmSeek = false, sawMvSeek = false;
    for (const auto &c : cmds) {
        if (!c.movie && c.id == bgmId && c.op == MediaCommand::Seek && std::fabs(c.valueMs - 1500.0) < 1.0)
            sawBgmSeek = true;
        if (c.movie && c.id == mvId && c.op == MediaCommand::Seek && std::fabs(c.valueMs - 2500.0) < 1.0)
            sawMvSeek = true;
    }
    CHECK(sawBgmSeek);
    CHECK(sawMvSeek);

    // Tick 200ms: ducking fades bgm down to 0.25 while higher-priority voice plays; movie fades to 0.5 * 0.5 = 0.25.
    env.vm->tick(0.1);
    env.vm->tick(0.1);
    bool checkedBgm = false, checkedMv = false;
    for (const auto &m : env.vm->mediaStates()) {
        if (!m.movie && m.id == bgmId) {
            checkedBgm = true;
            CHECK_EQ(m.playCount, 2);
            CHECK_EQ(m.loopStartMs, 1000);
            CHECK_EQ(m.loopEndMs, 3000);
            CHECK(std::fabs(m.volume - 0.25f) < 0.05f);
            CHECK(std::fabs(m.pan - (-0.5f)) < 0.05f);
            CHECK(std::fabs(m.rate - 1.5f) < 0.05f);
        } else if (m.movie && m.id == mvId) {
            checkedMv = true;
            CHECK(std::fabs(m.volume - 0.25f) < 0.05f);
        }
    }
    CHECK(checkedBgm && checkedMv);

    // Fading a playing sound to volume 0 stops it cleanly (needed by WaitPlay after fade-out).
    CHECK(env.run("vo.setVolume(0, 100, 0);"));
    CHECK_EQ(env.eval("vo.isPlaying()"), std::string("true"));
    env.vm->tick(0.12);
    CHECK_EQ(env.eval("vo.isPlaying()"), std::string("false"));

    // Seeking a volume fade timer straight to the end also stops a fading-to-zero sound.
    CHECK(env.run("bgm.setVolume(0, 500, 0); bgm.setVolumeTimer(500);"));
    CHECK_EQ(env.eval("bgm.isPlaying()"), std::string("false"));

    // Movie serialization preserves position, volume fade, and pause state.
    CHECK(env.run(R"(
        mv.pause();
        snap <- { mv = mv };
        ok <- SerializeRootTable("mv.dat", snap, null, null);
        rest <- {};
        ok = ok && DeserializeRootTable("mv.dat", rest, null, null);
    )"));
    CHECK_EQ(env.eval("ok && rest.mv.isPaused()"), std::string("true"));
    CHECK_EQ(env.host.warnings(), 0);
    CHECK_EQ(env.host.errors(), 0);
}

TEST(diesel_tempo_curves_and_bezier_spline_3d_restore) {
    // Tempo curves: 1=Axl1 (ease-in < 0.5), 2=Dxl1 (ease-out > 0.5), 4=Dxl2 (ease-out > 0.5),
    // 5=Axl3 (ease-in < 0.5), 7=AxlDxl1 (S-curve: 0.5 at mid, < 0.25 at quarter).
    CHECK(std::fabs(easeAccel(0.5f, 0.0f) - 0.5f) < 0.001f);
    CHECK(easeAccel(0.5f, 1.0f) < 0.3f);
    CHECK(easeAccel(0.5f, 2.0f) > 0.7f);
    CHECK(easeAccel(0.5f, 4.0f) > 0.8f);
    CHECK(easeAccel(0.5f, 5.0f) < 0.1f);
    CHECK(easeAccel(0.5f, 6.0f) > 0.9f);
    CHECK(std::fabs(easeAccel(0.5f, 7.0f) - 0.5f) < 0.001f);
    CHECK(easeAccel(0.25f, 7.0f) < 0.2f);
    CHECK(easeAccel(0.75f, 7.0f) > 0.8f);
    // Negative legacy float accel remains ease-out.
    CHECK(easeAccel(0.5f, -1.0f) > 0.7f);

    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "paths_3d");
    CHECK(env.run(R"(
        sp <- SQSprite("path_sp");
        sp.createColor(10, 10, ColorF(1, 1, 1, 1));
        sp.move3D(0, 0, 0, 0, 0);
        sp.resetBezier();
        sp.setBezier(0, 0, 0);
        sp.setBezier(100, 200, 50);
        sp.setBezier(200, 0, 100);
        sp.beginBezier(400, 0);
    )"));
    env.vm->tick(0.1);
    env.vm->tick(0.1);  // t = 0.5 on quadratic Bezier (0,0,0)-(100,200,50)-(200,0,100) => (100, 100, 50)
    CHECK(std::fabs(std::atof(env.eval("sp.getMove().x").c_str()) - 100.0) < 1.0);
    CHECK(std::fabs(std::atof(env.eval("sp.getMove().y").c_str()) - 100.0) < 1.0);
    CHECK(std::fabs(std::atof(env.eval("sp.getMove().z").c_str()) - 50.0) < 1.0);

    // Serialize mid-path and finish on restored copy.
    CHECK(env.run(R"(
        s <- { sp = sp };
        ok <- SerializeRootTable("path.dat", s, null, null);
        r <- {};
        ok = ok && DeserializeRootTable("path.dat", r, null, null);
    )"));
    CHECK_EQ(env.eval("ok"), std::string("true"));
    env.vm->tick(0.1);
    env.vm->tick(0.1);
    env.vm->tick(0.05);
    CHECK(std::fabs(std::atof(env.eval("r.sp.getMove().x").c_str()) - 200.0) < 1.0);
    CHECK(std::fabs(std::atof(env.eval("r.sp.getMove().z").c_str()) - 100.0) < 1.0);
    CHECK_EQ(env.host.warnings(), 0);
    CHECK_EQ(env.host.errors(), 0);
}

TEST(extended_effects_monochrome_shading_lens_ripple_raster_blur_vertex) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.add("media/image/fx.png", bytes("\x89PNG"), "image", "png", 640, 360);
    Env env(w, "ext_fx");
    CHECK(env.run(R"(
        sp <- SQSprite("fx_sp");
        sp.create("media/image/fx.png");
        sp.setMonochromePower(1.0, -0.2, 0.3, 200, 0);
        sp.setShadingParameter(3, 0.25);
        sp.setShadingPower(0.8, 0, 0);
        sp.setLens(320, 180, 0.65, 400, 0, 0);
        sp.setRipple(100, 90, 0.2, 2.5, 1.5, 0, 0);
        sp.setRaster(45, 0.1, 0.8, 2.0, 0, 0);
        sp.setBlur(true, 4, 0.25, 100, 1);
        sp.moveVertex(0, 12, -8, 200, 0);
        sp.moveVertex(3, -15, 20, 0, 0);
        spId <- sp.getObjectId();
    )"));
    env.vm->tick(0.1);  // halfway through 200ms monochrome + vertex 0 tweens
    CHECK(std::fabs(std::atof(env.eval("sp.getMonochromePower()").c_str()) - 0.5) < 0.05);
    CHECK(std::fabs(std::atof(env.eval("sp.getMonochromeCb()").c_str()) - (-0.1)) < 0.05);
    CHECK(std::fabs(std::atof(env.eval("sp.getMonochromeCr()").c_str()) - 0.15) < 0.05);
    CHECK_EQ(env.eval("sp.getShadingLevel()"), std::string("3"));
    CHECK(std::fabs(std::atof(env.eval("sp.getShadingDensity()").c_str()) - 0.25) < 0.01);
    CHECK(std::fabs(std::atof(env.eval("sp.getLensCenter().x").c_str()) - 320.0) < 0.5);
    CHECK(std::fabs(std::atof(env.eval("sp.getLensRadius()").c_str()) - 400.0) < 0.5);
    CHECK(std::fabs(std::atof(env.eval("sp.getRasterRotate()").c_str()) - 45.0) < 0.5);
    CHECK(std::fabs(std::atof(env.eval("sp.getVertexMove(0).x").c_str()) - 6.0) < 0.5);
    CHECK(std::fabs(std::atof(env.eval("sp.getVertexMove(3).y").c_str()) - 20.0) < 0.5);

    // Serialize mid-effect and verify restored DrawItem retains every extended FX slot.
    CHECK(env.run(R"(
        s <- { sp = sp };
        ok <- SerializeRootTable("fx.dat", s, null, null);
        r <- {};
        ok = ok && DeserializeRootTable("fx.dat", r, null, null);
        rId <- r.sp.getObjectId();
    )"));
    CHECK_EQ(env.eval("ok"), std::string("true"));
    env.vm->tick(0.12);  // finish remaining 100ms of tweens
    uint32_t rId = static_cast<uint32_t>(std::strtoul(env.eval("rId").c_str(), nullptr, 10));
    bool found = false;
    for (const auto &item : env.vm->drawItems()) {
        if (item.kind == DrawItem::Image && item.objectId == rId) {
            found = true;
            CHECK(std::fabs(item.fx[FX_MONOCHROME] - 1.0f) < 0.02f);
            CHECK(std::fabs(item.fx[FX_MONO_CB] - (-0.2f)) < 0.02f);
            CHECK(std::fabs(item.fx[FX_MONO_CR] - 0.3f) < 0.02f);
            CHECK(std::fabs(item.fx[FX_SHADE_LEVEL] - 3.0f) < 0.02f);
            CHECK(std::fabs(item.fx[FX_SHADE_DENSITY] - 0.25f) < 0.02f);
            CHECK(std::fabs(item.fx[FX_LENS_X] - 320.0f) < 0.5f);
            CHECK(std::fabs(item.fx[FX_LENS_RADIUS] - 400.0f) < 0.5f);
            CHECK(std::fabs(item.fx[FX_TRAIL_COUNT] - 4.0f) < 0.02f);
            CHECK(std::fabs(item.fx[FX_VERTEX_X0] - 12.0f) < 0.5f);
            CHECK(std::fabs(item.fx[FX_VERTEX_Y0] - (-8.0f)) < 0.5f);
            CHECK(std::fabs(item.fx[FX_VERTEX_X3] - (-15.0f)) < 0.5f);
        }
    }
    CHECK(found);
    CHECK_EQ(env.host.warnings(), 0);
    CHECK_EQ(env.host.errors(), 0);
}

TEST(gc_reclaims_cyclic_native_object_wrappers_without_leak) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "gc_cycles");
    env.vm->tick(1.0 / 60);
    size_t baseline = env.vm->stats().objects;
    CHECK(env.run(R"(
        for (local i = 0; i < 200; ++i) {
            local a = { sp = SQSprite("tmp_" + i) };
            local b = { owner = a };
            a.child <- b;
        }
    )"));
    CHECK(env.vm->objects().size() >= baseline + 200);
    // Periodic GC in tick() triggers once objects grow by >= 128 after 30 frames.
    for (int f = 0; f < 35; ++f) env.vm->tick(1.0 / 60);
    CHECK(env.vm->stats().objects <= baseline + 4);
    CHECK_EQ(env.host.warnings(), 0);
    CHECK_EQ(env.host.errors(), 0);
}

TEST(vorbis_set_loop_and_app_particle_fullscreen_bindings) {
    dv_set_loop(nullptr, 2, 0, 1000);
    CHECK_EQ(dv_seek(nullptr, 0), 0);

    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "app_bindings");
    CHECK(env.run(R"(
        app <- SQApp();
        fsOk <- app.setFullScreen(1);
        lpOk <- app.loadParticle("fx");
        pl <- app.getParticleNameList();
        upOk <- app.unloadParticle("fx");
        pt <- SQParticle("p0");
        pOk <- pt.createFromTable({}, 0);
        pt.setDither(true);
    )"));
    CHECK_EQ(env.eval("fsOk == 0 && lpOk == 0 && upOk == 0 && pOk == 0 && pl.len() == 0"), std::string("true"));
    CHECK_EQ(env.host.warnings(), 0);
    CHECK_EQ(env.host.errors(), 0);
}

// ------------------------------------------------------------------ release 19 regressions

TEST(sqfile_readstring_returns_null_at_eof_in_every_mode) {
    // The framework's load loops (LoadDataVal and friends) read with readString(false) until null.
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "readstring_eof");
    CHECK(env.run(R"(
        local f = SQFile();
        f.open("data/vals.bin", "w");
        f.writeString("key", true); f.writeString("a\nb", true);
        f.close();
        local g = SQFile();
        g.open("data/vals.bin", "r");
        Nul <- [];
        local guard = 0;
        while (guard++ < 10) { local s = g.readString(false); if (s == null) break; Nul.append(s); }
        NulAgain <- g.readString(0);
        g.close();
        local h = SQFile();
        h.open("data/lines.txt", "w"); h.writeString("x,1\ny,2\n"); h.close();
        local k = SQFile(); k.open("data/lines.txt", "r");
        Lines <- [];
        guard = 0;
        while (guard++ < 10) { local s = k.readString(1); if (s == null) break; Lines.append(s); }
        LineEof <- k.readString(true);
        k.close();
    )"));
    CHECK_EQ(env.eval("Nul.len()"), std::string("2"));
    CHECK_EQ(env.eval("Nul[0] + \"|\" + Nul[1]"), std::string("key|a\nb"));
    CHECK_EQ(env.eval("NulAgain"), std::string("null"));
    CHECK_EQ(env.eval("Lines.len()"), std::string("2"));
    CHECK_EQ(env.eval("Lines[1]"), std::string("y,2"));
    CHECK_EQ(env.eval("LineEof"), std::string("null"));
    CHECK_EQ(env.host.errors(), 0);
}

TEST(two_finger_gestures_match_touches_by_id_not_order) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.addText("media/script/main.nut", R"(
        local app = SQApp();
        steps <- 0; right <- 0;
        while(true) {
            local w = app.getMouseWheelState();
            if (w != 4) steps += w == 6 ? 1 : -1;
            if (app.getMouseButtonStateR() == MOUSE_PUSH) right++;
            Suspend();
        }
    )", "script", "nut");
    Env env(w, "gesture_ids");
    CHECK(env.vm->start());
    auto &vm = *env.vm;
    DieselGestures input;
    auto tick = [&]() { input.advance(vm, 1.0 / 60); vm.tick(1.0 / 60); };
    auto touch = [](int id, float x, float y, int phase) { return Contact{{id, x, y, phase}, x, y}; };
    // Both fingers land in one event; UIKit then lists them in the opposite order.
    input.submit(vm, {touch(7, 10, 100, 0), touch(9, 60, 140, 0)}, 200, 1.0);
    input.submit(vm, {touch(9, 61, 141, 1), touch(7, 11, 100, 1)}, 200, 1.05);
    input.submit(vm, {touch(9, 61, 141, 3), touch(7, 11, 100, 3)}, 200, 1.1);
    for (int i = 0; i < 3; ++i) tick();
    CHECK_EQ(env.eval("right"), std::string("1"));
    CHECK_EQ(env.eval("steps"), std::string("0"));
    // A second finger joining a press, reported first, is still the same two-finger tap.
    input.submit(vm, {touch(5, 30, 30, 0)}, 200, 1.5);
    input.submit(vm, {touch(6, 80, 80, 0), touch(5, 30, 30, 2)}, 200, 1.55);
    input.submit(vm, {touch(6, 80, 80, 3), touch(5, 30, 30, 3)}, 200, 1.6);
    for (int i = 0; i < 3; ++i) tick();
    CHECK_EQ(env.eval("right"), std::string("2"));
    // A two-finger swipe up with swapped order scrolls by the shared motion.
    input.submit(vm, {touch(3, 10, 100, 0), touch(4, 60, 140, 0)}, 200, 2.0);
    input.submit(vm, {touch(4, 60, 74, 1), touch(3, 10, 34, 1)}, 200, 2.1);
    input.submit(vm, {touch(4, 60, 74, 3), touch(3, 10, 34, 3)}, 200, 2.2);
    for (int i = 0; i < 6; ++i) tick();
    CHECK_EQ(env.eval("steps"), std::string("3"));
    CHECK_EQ(env.eval("right"), std::string("2"));
    CHECK_EQ(env.host.errors(), 0);
}

TEST(vorbis_loop_wraps_on_early_end_of_stream_and_seeks_to_start) {
    std::string ogg = readFile(fs::path("Tests") / "DieselCoreTests" / "fixtures" / "tone_stereo.ogg");
    CHECK(ogg.size() > 1000);
    if (ogg.size() <= 1000) return;
    std::vector<unsigned char> data(ogg.begin(), ogg.end());
    DieselVorbis *clean = dv_open_memory(data.data(), static_cast<int>(data.size()));
    CHECK(clean != nullptr);
    if (!clean) return;
    const long long frames = dv_total_frames(clean);
    CHECK(frames > 6000 && frames < 7000);
    CHECK_EQ(dv_channels(clean), 2);
    std::vector<float> l(4096), r(4096);
    float *bufs[2] = {l.data(), r.data()};
    CHECK_EQ(dv_read(clean, bufs, 2, 1000), 1000);
    CHECK_EQ(dv_seek(clean, 0), 1);
    CHECK_EQ(dv_tell(clean), 0LL);
    // setLoop(count, start, 0) loops from `start` to the end of the file.
    dv_set_loop(clean, -1, 100, 0);
    long long readTotal = 0;
    for (int i = 0; i < 6; ++i) readTotal += dv_read_looped(clean, bufs, 2, 4096);
    CHECK_EQ(readTotal, 6LL * 4096);
    CHECK(dv_tell(clean) >= 2205 && dv_tell(clean) <= frames);
    dv_close(clean);

    // The last page claims more samples than the stream decodes: the loop wraps instead of stopping.
    const size_t lastPage = ogg.rfind("OggS");
    CHECK(lastPage != std::string::npos && lastPage + 14 <= data.size());
    if (lastPage == std::string::npos || lastPage + 14 > data.size()) return;
    long long granule = 0;
    std::memcpy(&granule, data.data() + lastPage + 6, 8);
    granule += 3000;
    std::memcpy(data.data() + lastPage + 6, &granule, 8);
    // Re-sign the page (Ogg CRC-32, polynomial 0x04c11db7, over the page with a zero CRC field).
    size_t pageLen = 27 + data[lastPage + 26];
    for (size_t k = 0; k < data[lastPage + 26]; ++k) pageLen += data[lastPage + 27 + k];
    CHECK(lastPage + pageLen <= data.size());
    std::memset(data.data() + lastPage + 22, 0, 4);
    uint32_t crc = 0;
    for (size_t k = 0; k < pageLen && lastPage + k < data.size(); ++k) {
        crc ^= static_cast<uint32_t>(data[lastPage + k]) << 24;
        for (int bit = 0; bit < 8; ++bit) crc = (crc & 0x80000000u) ? (crc << 1) ^ 0x04c11db7u : crc << 1;
    }
    std::memcpy(data.data() + lastPage + 22, &crc, 4);
    DieselVorbis *longer = dv_open_memory(data.data(), static_cast<int>(data.size()));
    CHECK(longer != nullptr);
    if (!longer) return;
    CHECK(dv_total_frames(longer) >= frames + 3000);
    dv_set_loop(longer, -1, 0, 0);
    readTotal = 0;
    for (int i = 0; i < 8; ++i) readTotal += dv_read_looped(longer, bufs, 2, 4096);
    CHECK_EQ(readTotal, 8LL * 4096);
    dv_close(longer);
}

TEST(bezier_move_uses_script_points_as_cubic_segments) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "bezier_cubic");
    auto num = [&](const std::string &e) { return std::atof(env.eval(e).c_str()); };
    CHECK(env.run(R"(
        sp <- SQSprite("bz"); sp.createColor(10, 10, ColorF(1, 1, 1, 1));
        sp.setPosition(500, 500);
        sp.resetBezier();
        sp.setBezier(0, 0); sp.setBezier(0, 100); sp.setBezier(100, 100); sp.setBezier(100, 0);
        sp.beginBezier(400, 0);
    )"));
    // The curve starts at the script's first point, never at the sprite's previous position.
    CHECK(std::fabs(num("sp.getPosition().x")) < 0.01 && std::fabs(num("sp.getPosition().y")) < 0.01);
    env.vm->tick(0.1);
    env.vm->tick(0.1);  // t = 0.5 on the cubic (0,0)-(0,100)-(100,100)-(100,0) => (50, 75)
    CHECK(std::fabs(num("sp.getPosition().x") - 50.0) < 0.5);
    CHECK(std::fabs(num("sp.getPosition().y") - 75.0) < 0.5);
    // setPosition ends the path where the script put the sprite.
    CHECK(env.run("sp.setPosition(7, 8);"));
    env.vm->tick(0.1);
    CHECK(std::fabs(num("sp.getPosition().x") - 7.0) < 0.01 && std::fabs(num("sp.getPosition().y") - 8.0) < 0.01);

    // Seven points as BezierMove sends them (the joint repeated): two cubic segments, equal time.
    CHECK(env.run(R"(
        sp.resetBezier();
        sp.setBezier(0, 0); sp.setBezier(0, 100); sp.setBezier(100, 100); sp.setBezier(100, 0);
        sp.setBezier(100, 0); sp.setBezier(100, -100); sp.setBezier(200, -100); sp.setBezier(200, 0);
        sp.beginBezier(400, 0);
    )"));
    env.vm->tick(0.1);  // t = 0.25: middle of the first segment
    CHECK(std::fabs(num("sp.getPosition().x") - 50.0) < 0.5 && std::fabs(num("sp.getPosition().y") - 75.0) < 0.5);
    env.vm->tick(0.1);  // t = 0.5: the joint
    CHECK(std::fabs(num("sp.getPosition().x") - 100.0) < 0.5 && std::fabs(num("sp.getPosition().y")) < 0.5);
    env.vm->tick(0.1);
    env.vm->tick(0.1);
    CHECK(std::fabs(num("sp.getPosition().x") - 200.0) < 0.5 && std::fabs(num("sp.getPosition().y")) < 0.5);
    CHECK_EQ(env.eval("sp.isMoving()"), std::string("false"));
    CHECK_EQ(env.host.warnings(), 0);
    CHECK_EQ(env.host.errors(), 0);
}

TEST(sprite_mask_exports_screen_rect_alpha_and_diffuse_only) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.add("media/image/hero.png", bytes("\x89PNG"), "image", "png", 64, 64);
    w.add("media/image/tint_mask.png", bytes("\x89PNG"), "image", "png", 32, 16);
    Env env(w, "mask_rect");
    CHECK(env.run(R"(
        m <- SQSpriteMask("tint_mask_nut"); m.create("media/image/tint_mask.png");
        m.setPosition(40, 30); m.setDiffuseOnly(true); m.setAlpha(0.5);
        actor <- SQSprite("actor_nut"); actor.create("media/image/hero.png"); actor.setPosition(5, 6);
        actor.setMask("tint_mask_nut");
    )"));
    const uint32_t maskId = static_cast<uint32_t>(std::atoi(env.eval("m.getObjectId()").c_str()));
    const uint32_t actorId = static_cast<uint32_t>(std::atoi(env.eval("actor.getObjectId()").c_str()));
    env.vm->tick(1.0 / 60);
    bool found = false, maskDrawn = false;
    for (const auto &item : env.vm->drawItems()) {
        if (item.objectId == maskId) maskDrawn = true;
        if (item.objectId != actorId) continue;
        found = true;
        CHECK_EQ(item.mask, std::string("media/image/tint_mask.png"));
        CHECK(item.maskHasTransform && item.maskDiffuseOnly);
        CHECK(item.maskX == 40.0f && item.maskY == 30.0f && item.maskW == 32.0f && item.maskH == 16.0f);
        CHECK(item.maskScaleX == 1.0f && item.maskScaleY == 1.0f && item.maskRotation == 0.0f);
        CHECK(std::fabs(item.maskAlpha - 0.5f) < 0.01f);
    }
    CHECK(found);
    CHECK(!maskDrawn);  // a mask only shapes others; it is never drawn as an image of its own
    CHECK(env.run("m.setVisible(false); m.setDiffuseOnly(false);"));
    env.vm->tick(1.0 / 60);
    found = false;
    for (const auto &item : env.vm->drawItems()) {
        if (item.objectId != actorId) continue;
        found = true;
        CHECK(item.maskHasTransform && !item.maskDiffuseOnly && item.maskAlpha == 0.0f);
    }
    CHECK(found);
    CHECK_EQ(env.host.warnings(), 0);
    CHECK_EQ(env.host.errors(), 0);
}

TEST(text_italic_and_center_tags) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "italic_center");
    TextObj text(env.vm.get());
    text.fontSize = 20;  // test host advances ASCII by 10
    text.fieldW = 100;
    text.print("a<I>b</I>c", false);
    text.layout();
    CHECK_EQ(text.glyphCount, 3);
    CHECK(!text.glyphs[0].italic && text.glyphs[1].italic && !text.glyphs[2].italic);
    CHECK(text.glyphs[0].x == 0);
    text.print("<center>ab</center><br>left", false);
    text.layout();
    const auto &g = text.glyphs;
    CHECK(g.size() == 6 && g[0].x == 40 && g[1].x == 50);  // 20 px of text centred in 100
    CHECK(g[2].x == 0 && g[2].y > g[0].y);                 // the next line is not centred
    CHECK(env.run(R"(
        tx <- SQText("it_nut"); tx.create("MAIN", 20, 300, 100);
        tx.print("x<I>y</I>"); tx.pushAll();
    )"));
    const uint32_t txId = static_cast<uint32_t>(std::atoi(env.eval("tx.getObjectId()").c_str()));
    env.vm->tick(1.0 / 60);
    int italics = 0, plain = 0;
    for (const auto &item : env.vm->drawItems()) {
        if (item.objectId != txId || item.kind != DrawItem::Glyph || item.shadow) continue;
        if (item.italic) ++italics; else ++plain;
    }
    CHECK_EQ(italics, 1);
    CHECK_EQ(plain, 1);
    CHECK_EQ(env.host.errors(), 0);
}

TEST(serializer_restores_text_effects_transition_timer_and_generic_props) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.add("media/image/hero.png", bytes("\x89PNG"), "image", "png", 64, 64);
    w.add("media/image/map.png", bytes("\x89PNG"), "image", "png", 64, 64);
    Env env(w, "roundtrip19");
    CHECK(env.run(R"(
        tx <- SQText("tx_nut"); tx.create("MAIN", 20, 300, 100);
        tx.fadeCharacter(250, 0); tx.moveCharacter(250, 4, -6);
        tx.setCharacterColor(2, -1, 1.0, 0.0, 0.0, 0, 0);
        tx.setCharacterBaseAlpha(0.5); tx.setRubyBaseAlpha(0.25); tx.setShadowShadingParameter(0.75);
        tx.print("abc");
        sp <- SQSprite("sp_nut"); sp.create("media/image/hero.png");
        sp.transition(0, 1, 0, "", 1000, 0);
        disp <- SQDisplacementMap("disp_nut"); disp.create("media/image/map.png", 4);
    )"));
    env.vm->tick(0.1);
    env.vm->tick(0.1);
    env.vm->tick(0.1);
    CHECK(env.run(R"(
        saved <- { tx = tx, sp = sp, disp = disp };
        restored <- {};
        ok <- SerializeRootTable("rt19.dat", saved, null, null)
              && DeserializeRootTable("rt19.dat", restored, null, null);
    )"));
    CHECK_EQ(env.eval("ok"), std::string("true"));
    auto idOf = [&](const std::string &e) { return static_cast<uint32_t>(std::atoi(env.eval(e + ".getObjectId()").c_str())); };
    CHECK(idOf("restored.tx") != idOf("tx"));
    auto *t = dynamic_cast<TextObj *>(env.vm->object(idOf("restored.tx")));
    auto *s = dynamic_cast<SpriteObj *>(env.vm->object(idOf("restored.sp")));
    auto *g = dynamic_cast<GenericObj *>(env.vm->object(idOf("restored.disp")));
    CHECK(t && s && g);
    if (!t || !s || !g) return;
    CHECK(t->charFx.enabled && t->charFx.timeMs == 250 && t->charFx.dx == 4 && t->charFx.dy == -6);
    CHECK(t->charFx.fromAlpha == 0);
    CHECK(t->charColors.count(2) == 1 && t->charColors[2].size() == 4);
    CHECK(t->charColors[2][0] == 1.0f && t->charColors[2][1] == 0.0f);
    CHECK(t->charBaseAlpha == 0.5f && t->rubyBaseAlpha == 0.25f && t->shadowShading == 0.75f);
    CHECK(s->transitionTw.active);
    CHECK(std::fabs(s->transitionProgress - 0.3f) < 0.02f);
    CHECK_EQ(g->props["texture"], std::string("media/image/map.png"));
    CHECK(std::fabs(std::atof(g->props["strength"].c_str()) - 4.0) < 1e-4);
    for (int i = 0; i < 8; ++i) env.vm->tick(0.1);
    CHECK(!s->transitionTw.active && s->transitionProgress == 1.0f);
    CHECK_EQ(env.host.warnings(), 0);
    CHECK_EQ(env.host.errors(), 0);
}

TEST(transition_fade_out_colour_stop_action_screen_fade_colour_and_blur_reset) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.add("media/image/hero.png", bytes("\x89PNG"), "image", "png", 64, 64);
    Env env(w, "transition19");
    CHECK(env.run(R"(
        sp <- SQSprite("fade_nut"); sp.create("media/image/hero.png");
        sp.transition(1, 0, 0, "", 1000, 0);
        app <- SQApp();
    )"));
    const uint32_t id = static_cast<uint32_t>(std::atoi(env.eval("sp.getObjectId()").c_str()));
    auto *s = dynamic_cast<SpriteObj *>(env.vm->object(id));
    CHECK(s != nullptr);
    if (!s) return;
    auto alphaOf = [&]() {
        for (const auto &item : env.vm->drawItems()) {
            if (item.objectId == id && item.kind == DrawItem::Image) return item.a;
        }
        return -1.0f;
    };
    env.vm->tick(0.1);
    env.vm->tick(0.1);
    env.vm->tick(0.05);
    // A fade-out without a rule image runs 1 -> 0 once: a quarter of the way it is at 0.75.
    CHECK(std::fabs(alphaOf() - 0.75f) < 0.03f);
    CHECK(env.run("sp.transition(1, 0, 0, \"\", 0, 0);"));
    env.vm->tick(1.0 / 60);
    CHECK(!s->transitionTw.active && s->transitionProgress == 0.0f && s->alpha == 1.0f);
    CHECK(env.run("sp.transition(0, 1, 0, \"\", 0, 0);"));
    env.vm->tick(1.0 / 60);
    CHECK(std::fabs(alphaOf() - 1.0f) < 0.001f);

    // setColor(r, g, b): three numbers are a colour, never a duration.
    CHECK(env.run("sp.setColor(0.5, 0.25, 1.0);"));
    CHECK(!s->colorTw.active && s->colorR == 0.5f && s->colorG == 0.25f && s->colorB == 1.0f);

    // stopAction lands every running action on its final value.
    CHECK(env.run("sp.setPosition(0, 0); sp.move(300, 200, 1000, 0); sp.fade(0, 1000);"));
    env.vm->tick(0.1);
    CHECK(env.run("sp.stopAction();"));
    CHECK(s->x == 300.0f && s->y == 200.0f && s->alpha == 0.0f);
    CHECK(!s->moveTw.active && !s->fadeTw.active);

    // setBlur(false) also ends the motion trail.
    CHECK(env.run("sp.setBlur(true, 4, 0.5, 2, 0); sp.setBlur(false);"));
    CHECK(s->fx[FX_TRAIL_COUNT] == 0.0f && s->fx[FX_BLUR] == 0.0f);

    // fadeinScreen keeps the colour of the fade it reverses.
    CHECK(env.run("app.fadeoutColor(0, 1.0, 1.0, 1.0); app.fadeinScreen(1000);"));
    env.vm->tick(0.1);
    env.vm->tick(0.1);
    env.vm->tick(0.1);
    bool fadeSeen = false;
    for (const auto &item : env.vm->drawItems()) {
        if (item.objectId != 0xFFFFFFFFu) continue;
        fadeSeen = true;
        CHECK(item.r == 1.0f && item.g == 1.0f && item.b == 1.0f && item.blend == 1);
        CHECK(item.a > 0.5f && item.a < 0.9f);
    }
    CHECK(fadeSeen);
    CHECK_EQ(env.host.warnings(), 0);
    CHECK_EQ(env.host.errors(), 0);
}

TEST(load_hands_restored_transition_timer_to_last_action_info) {
    // The framework replays a sprite's last transition after a load and seeks it with
    // m_LastActionInfo.transition.transition_timer; the loader fills it from the native timer.
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    w.add("media/image/hero.png", bytes("\x89PNG"), "image", "png", 64, 64);
    Env env(w, "transition_timer");
    CHECK(env.run(R"(
        class FakeNut {
            m_LastActionInfo = null; m_Sprite = null;
            constructor() { m_LastActionInfo = {}; }
        }
        n <- FakeNut();
        n.m_Sprite = SQSprite("tt_nut"); n.m_Sprite.create("media/image/hero.png");
        n.m_Sprite.transition(0, 255, 0, "", 1000, 0);
        n.m_LastActionInfo.transition <- { src = 0, dst = 255, rate = 0, filename = "", time = 1000, tempo = 0 };
        keep <- FakeNut();
        keep.m_LastActionInfo.transition <- { src = 0, dst = 255, rate = 0, filename = "", time = 1000, tempo = 0, transition_timer = 77 };
    )"));
    env.vm->tick(0.1);
    env.vm->tick(0.1);
    env.vm->tick(0.1);
    CHECK(env.run(R"(
        saved <- { n = n, keep = keep };
        restored <- {};
        ok <- SerializeRootTable("tt.dat", saved, null, null) && DeserializeRootTable("tt.dat", restored, null, null);
    )"));
    CHECK_EQ(env.eval("ok"), std::string("true"));
    CHECK_EQ(env.eval("\"transition_timer\" in n.m_LastActionInfo.transition"), std::string("false"));
    CHECK_EQ(env.eval("restored.n.m_LastActionInfo.transition.transition_timer"), std::string("300"));
    CHECK_EQ(env.eval("restored.keep.m_LastActionInfo.transition.transition_timer"), std::string("77"));
    CHECK_EQ(env.host.warnings(), 0);
    CHECK_EQ(env.host.errors(), 0);
}

// A draw item that skips the transform fill (a particle the 3D camera cannot project) must not
// fall back to "disable", which the iOS layer draws as a plain replace of the destination.
TEST(sqfile_failed_write_keeps_previous_contents) {
    // A folder in the place of the temporary file makes the write fail on every system.
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "safe_write");
    const fs::path saved = env.dir / "save" / "data" / "slot.bin";
    CHECK(env.run(R"(
        function put(text) { local f = SQFile(); local ok = f.open("data/slot.bin", "w"); f.writeString(text, true); f.close(); return ok; }
        First <- put("first version");
    )"));
    CHECK_EQ(env.eval("First"), std::string("0"));
    const std::string before = readFile(saved);
    CHECK(before.find("first version") == 0);
    CHECK(!fs::exists(saved.string() + ".tmp"));

    fs::create_directories(saved.string() + ".tmp");
    CHECK(env.run("put(\"second\");"));
    CHECK_EQ(readFile(saved), before);
    CHECK_EQ(env.host.errors(), 1);
    CHECK(env.host.contains("slot.bin"));
    CHECK(env.run("Table <- { a = 1 };\nSaved <- SerializeRootTable(\"data/slot.bin\", Table, null, null);"));
    CHECK_EQ(env.eval("Saved"), std::string("false"));
    CHECK_EQ(readFile(saved), before);

    // Opening for update and closing without writing leaves the file alone.
    const int errors = env.host.errors();
    CHECK(env.run("local f = SQFile(); Update <- f.open(\"data/slot.bin\", \"r+\"); Head <- f.readString(false); f.close();"));
    CHECK_EQ(env.eval("Update"), std::string("0"));
    CHECK_EQ(env.eval("Head"), std::string("first version"));
    CHECK_EQ(env.host.errors(), errors);

    fs::remove(saved.string() + ".tmp");
    CHECK(env.run("put(\"2\");"));
    CHECK_EQ(readFile(saved).size(), size_t(2));  // replaced, not written over the old one
    CHECK(!fs::exists(saved.string() + ".tmp"));
}

TEST(sqfile_does_not_open_folders) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "open_folder");
    fs::create_directories(env.dir / "save" / "data" / "folder");
    CHECK(env.run("local f = SQFile();\nRead <- f.open(\"data/folder\", \"r\");\nUpdate <- f.open(\"data/folder\", \"r+\");\nf.close();"));
    CHECK_EQ(env.eval("Read"), std::string("-1"));
    CHECK_EQ(env.eval("Update"), std::string("-1"));
    CHECK(fs::is_directory(env.dir / "save" / "data" / "folder"));
}

TEST(serializer_reference_table_of_a_subtable_uses_root_paths) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "serializer_subroot");
    CHECK(env.run(R"(
        gWorld <- { zone = { heroes = [{ hp = 1 }, { hp = 2 }] } };
        CreateReferenceTable(gWorld.zone);
        pack <- { hero = gWorld.zone.heroes[1], zone = gWorld.zone };
        ok <- SerializeRootTable("sub.dat", pack, null, null);
        ClearReferenceTable();
        back <- {};
        ok = ok && DeserializeRootTable("sub.dat", back, null, null);
    )"));
    CHECK_EQ(env.eval("ok"), std::string("true"));
    CHECK_EQ(env.eval("back.zone == gWorld.zone"), std::string("true"));
    CHECK_EQ(env.eval("back.hero == gWorld.zone.heroes[1]"), std::string("true"));
    CHECK_EQ(env.host.errors() + env.host.warnings(), 0);
}

TEST(serializer_same_state_gives_same_bytes) {
    SQPakWriter w;
    w.addText("setting.ini", kSetting, "config", "ini");
    Env env(w, "serializer_stable");
    CHECK(env.run(R"(
        class Node { name = null; next = null; constructor(n) { name = n; } function hello() { return name; } }
        function counter(n) { return function():(n) { return n; }; }
        local a = Node("a"), b = Node("b");
        a.next = b; b.next = a;
        many <- {};
        for (local i = 0; i < 300; i++) many["k" + i] <- { id = i, node = i % 2 ? a : b, text = "k" + (i % 7), f = 0.5 * i };
        pack <- { nodes = [a, b, a.weakref()], many = many, call = counter(5) };
        one <- SerializeRootTable("one.dat", pack, null, null);
        two <- SerializeRootTable("two.dat", pack, null, null);
        back <- {};
        read <- DeserializeRootTable("one.dat", back, null, null);
    )"));
    CHECK_EQ(env.eval("one && two && read"), std::string("true"));
    const std::string first = readFile(env.dir / "save" / "one.dat");
    CHECK(first.size() > 1000);
    CHECK(first == readFile(env.dir / "save" / "two.dat"));
    CHECK_EQ(env.eval("back.nodes[0].next.next == back.nodes[0] && back.nodes[2] == back.nodes[0]"), std::string("true"));
    CHECK_EQ(env.eval("back.many.len() + \",\" + back.many.k299.id + \",\" + back.many.k299.text + \",\" + (back.many.k299.node == back.nodes[0])"),
             std::string("300,299,k5,true"));
    CHECK_EQ(env.eval("back.call()"), std::string("5"));
    CHECK_EQ(env.host.errors() + env.host.warnings(), 0);
}

TEST(draw_items_default_to_normal_blend) {
    DrawItem item;
    CHECK(item.blend == 1);
}

// ------------------------------------------------------------------ runner

int main(int argc, char **argv) {
    std::string filter = argc > 1 ? argv[1] : "";
    int ran = 0;
    int failedTests = 0;
    for (const auto &t : registry()) {
        if (!filter.empty() && std::string(t.name).find(filter) == std::string::npos) continue;
        int before = gFailures;
        std::printf("[ RUN  ] %s\n", t.name);
        std::fflush(stdout);
        t.fn();
        ++ran;
        if (gFailures != before) {
            ++failedTests;
            std::printf("[ FAIL ] %s\n", t.name);
        } else {
            std::printf("[  OK  ] %s\n", t.name);
        }
        std::fflush(stdout);
    }
    std::printf("\nDieselCore: %d pruebas, %d comprobaciones, %d pruebas fallidas\n", ran, gChecks, failedTests);
    return failedTests == 0 && ran > 0 ? 0 : 1;
}
