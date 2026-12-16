#include "DieselBind.h"

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <map>
#include <set>

#include "DieselVM.h"

// Squirrel internals (instance user pointers, class chain).
#include "sqpcheader.h"
#include "sqvm.h"
#include "sqstring.h"
#include "sqtable.h"
#include "sqclass.h"

namespace diesel {

namespace {

constexpr uint32_t kTagMagic = 0x4C534544u;  // "DESL"

struct NativeClassTag {
    uint32_t magic;
    Factory factory;
    std::string name;
};

std::map<std::string, NativeClassTag> &tagStore() {
    static std::map<std::string, NativeClassTag> store;
    return store;
}

SQInteger releaseHook(SQUserPointer p, SQInteger) {
    delete static_cast<DObject *>(p);
    return 1;
}

const NativeClassTag *tagOf(SQClass *c) {
    for (; c; c = c->_base) {
        const NativeClassTag *tag = static_cast<const NativeClassTag *>(c->_typetag);
        if (tag && tag->magic == kTagMagic) return tag;
    }
    return nullptr;
}

DObject *instanceObject(HSQUIRRELVM v, SQInteger idx, bool create) {
    SQObjectPtr &o = stack_get(v, idx);
    if (type(o) != OT_INSTANCE) return nullptr;
    SQInstance *inst = _instance(o);
    if (inst->_userpointer) {
        const NativeClassTag *tag = tagOf(inst->_class);
        return tag ? static_cast<DObject *>(inst->_userpointer) : nullptr;
    }
    if (!create) return nullptr;
    const NativeClassTag *tag = tagOf(inst->_class);
    DieselVM *dvm = DieselVM::from(v);
    if (!tag || !tag->factory || !dvm || dvm->closing()) return nullptr;
    DObject *obj = tag->factory(dvm);
    inst->_userpointer = obj;
    inst->_hook = releaseHook;
    return obj;
}

SQInteger nativeConstructor(HSQUIRRELVM v) {
    DObject *o = instanceObject(v, 1, true);
    if (o) o->construct(v, 2, sq_gettop(v));
    return 0;
}

SQInteger nativeSerialize(HSQUIRRELVM v) {
    DObject *o = instanceObject(v, 1, true);
    if (!o) return retNull(v);
    pushStateTable(v, o);
    return 1;
}

SQInteger nativeDeserialize(HSQUIRRELVM v) {
    DObject *o = instanceObject(v, 1, true);
    if (!o || sq_gettop(v) < 2) return retBool(v, false);
    SQObjectType t = sq_gettype(v, 2);
    if (t != OT_TABLE) return retBool(v, false);
    readStateTable(v, 2, o);
    o->afterDeserialize();
    return retBool(v, true);
}

// Free variables of the generated closures. sq_newclosure pops them from the top of the stack, so
// pushing [name, className] stores them reversed: the stack ends with className, name.
SQInteger fallbackCall(HSQUIRRELVM v) {
    SQInteger top = sq_gettop(v);
    const SQChar *name = "", *cls = "";
    sq_getstring(v, top, &name);
    sq_getstring(v, top - 1, &cls);
    DieselVM *dvm = DieselVM::from(v);
    std::string n = name;
    DObject *o = instanceObject(v, 1, true);
    Renderable *r = dynamic_cast<Renderable *>(o);
    auto channel = [&](const std::string &ch) -> Tween * {
        if (!r) return nullptr;
        std::string c = lowerAscii(ch);
        if (c == "move" || c == "position") return &r->moveTw;
        if (c == "movevertex") {
            int i = top >= 4 ? static_cast<int>(toNumber(v, 2)) : 0;
            return i >= 0 && i < 4 ? &r->fxTw[FX_VERTEX_X0 + i * 2] : nullptr;
        }
        static const std::map<std::string, int> effects = {
            {"lens", FX_LENS}, {"raster", FX_RASTER_AMP}, {"ripple", FX_RIPPLE_AMP},
            {"monochromepower", FX_MONOCHROME}, {"sepiapower", FX_SEPIA}, {"negaposipower", FX_NEGAPOSI},
            {"shadingpower", FX_SHADING}, {"colorbrightness", FX_BRIGHTNESS}, {"colorbalance", FX_BALANCE_R},
            {"colorhue", FX_HUE}, {"colorsaturation", FX_SATURATION}, {"colorglow", FX_GLOW},
            {"colorlevel", FX_LEVEL_LOW}, {"radialblur", FX_RADIAL_BLUR}, {"directionalblur", FX_DIR_BLUR}
        };
        auto fx = effects.find(c);
        if (fx != effects.end()) return &r->fxTw[fx->second];
        if (c == "fade" || c == "alpha") return &r->fadeTw;
        if (c == "scale") return &r->scaleTw;
        if (c == "rotate" || c == "rotation") return &r->rotateTw;
        if (c == "color") return &r->colorTw;
        if (c == "scroll" || c == "uv") return &r->scrollTw;
        if (c == "shake" || c == "randomshake") return &r->shakeTw;
        if (c == "bezier" || c == "spline" || c == "path") return &r->pathTw;
        if (auto *s = dynamic_cast<SpriteObj *>(r)) {
            if (c == "transition") return &s->transitionTw;
        }
        return nullptr;
    };
    if (n.size() > 8 && n.compare(0, 3, "get") == 0 && n.compare(n.size() - 5, 5, "Timer") == 0) {
        Tween *t = channel(n.substr(3, n.size() - 8));
        return retFloat(v, t ? static_cast<float>(t->elapsed) : 0);
    }
    if (n.size() > 8 && n.compare(0, 3, "set") == 0 && n.compare(n.size() - 5, 5, "Timer") == 0) {
        Tween *t = channel(n.substr(3, n.size() - 8));
        if (t && top >= 4) {
            double ms = toNumber(v, top - 2);
            r->seekTween(*t, ms);
            auto seek = [&](int index) { r->seekTween(r->fxTw[index], ms); };
            if (t == &r->fxTw[FX_LENS]) { seek(FX_LENS_X); seek(FX_LENS_Y); seek(FX_LENS_RADIUS); }
            if (t == &r->fxTw[FX_RIPPLE_AMP]) {
                seek(FX_RIPPLE_X); seek(FX_RIPPLE_Y); seek(FX_RIPPLE_FREQ); seek(FX_RIPPLE_SPEED);
            }
            if (t == &r->fxTw[FX_RASTER_AMP]) { seek(FX_RASTER_ROTATE); seek(FX_RASTER_FREQ); seek(FX_RASTER_SPEED); }
            if (t == &r->fxTw[FX_MONOCHROME]) { seek(FX_MONO_CB); seek(FX_MONO_CR); }
            if (t == &r->fxTw[FX_LEVEL_LOW]) { seek(FX_LEVEL_HIGH); seek(FX_LEVEL_GAMMA); }
            if (t == &r->fxTw[FX_BALANCE_R]) { seek(FX_BALANCE_G); seek(FX_BALANCE_B); }
            for (int i = FX_VERTEX_X0; i <= FX_VERTEX_X3; i += 2)
                if (t == &r->fxTw[i]) seek(i + 1);
        }
        return 0;
    }
    if (n.size() > 2 && n.compare(0, 2, "is") == 0) {
        std::string rest = n.substr(2);
        std::string base = rest;
        if (base.size() > 3 && base.compare(base.size() - 3, 3, "ing") == 0) base = base.substr(0, base.size() - 3);
        Tween *t = channel(base);
        if (!t && base.size() > 1) t = channel(base + "e");  // isMoving -> move, isScaling -> scale
        return retBool(v, t ? t->active : false);
    }
    if (n.compare(0, 10, "getConfig_") == 0 && dvm) {
        auto it = dvm->config.find(n.substr(10));
        if (it == dvm->config.end()) return retNull(v);
        const std::string &val = it->second;
        if (val == "true") return retBool(v, true);
        if (val == "false") return retBool(v, false);
        char *end = nullptr;
        double d = std::strtod(val.c_str(), &end);
        if (!val.empty() && end && *end == '\0') {
            if (d == static_cast<double>(static_cast<int>(d))) return retInt(v, static_cast<int>(d));
            return retFloat(v, static_cast<float>(d));
        }
        return retString(v, val);
    }
    if (n.compare(0, 10, "setConfig_") == 0 && dvm) {
        if (top - 2 >= 2) {
            std::string key = n.substr(10);
            sq_tostring(v, 2);
            const SQChar *s = "";
            sq_getstring(v, -1, &s);
            dvm->config[key] = s;
            if (key == "FrameRate") {
                int fps = std::atoi(s);
                if (fps > 0) dvm->frameRate = std::clamp(fps, 1, 240);
            }
            sq_pop(v, 1);
        }
        return 0;
    }
    if (dvm) {
        static std::set<std::string> warned;
        std::string key = std::string(cls) + "." + n;
        if (warned.insert(key).second) dvm->log(LogWarning, "método nativo no implementado (sin efecto): " + key);
    }
    if (n.compare(0, 3, "get") == 0 || n.compare(0, 6, "create") == 0 || n.compare(0, 4, "load") == 0 ||
        n.compare(0, 6, "unload") == 0 || n.compare(0, 5, "erase") == 0 || n.compare(0, 4, "bind") == 0 ||
        n.compare(0, 4, "play") == 0 || n.compare(0, 4, "wait") == 0 || n.compare(0, 3, "end") == 0) {
        return retInt(v, 0);
    }
    return 0;
}

SQInteger nativeGetFallback(HSQUIRRELVM v) {
    if (sq_gettype(v, 2) != OT_STRING) return sq_throwerror(v, "the index does not exist");
    const SQChar *key = "";
    sq_getstring(v, 2, &key);
    // Field-like names never become methods: keeps `obj.x` errors visible for typos.
    if (!key[0] || key[0] == '_') return sq_throwerror(v, "the index does not exist");
    std::string cls = "SQObject";
    DObject *o = instanceObject(v, 1, false);
    if (o) cls = o->className;
    sq_pushstring(v, key, -1);
    sq_pushstring(v, cls.c_str(), -1);
    sq_newclosure(v, fallbackCall, 2);
    return 1;
}

void addMethod(HSQUIRRELVM v, const char *name, NativeFn fn) {
    sq_pushstring(v, name, -1);
    sq_newclosure(v, fn, 0);
    sq_setnativeclosurename(v, -1, name);
    sq_newslot(v, -3, SQFalse);
}

class TableWriter : public Reflector {
public:
    explicit TableWriter(HSQUIRRELVM vm) : v(vm) {}
    void num(const char *name, float &val) override { setTableNumber(v, name, val); }
    void integer(const char *name, int &val) override { setTableInt(v, name, val); }
    void flag(const char *name, bool &val) override {
        sq_pushstring(v, name, -1);
        sq_pushbool(v, val ? SQTrue : SQFalse);
        sq_newslot(v, -3, SQFalse);
    }
    void str(const char *name, std::string &val) override { setTableString(v, name, val); }
    void strings(const char *name, std::vector<std::string> &values) override {
        sq_pushstring(v, name, -1);
        sq_newarray(v, 0);
        for (const auto &value : values) {
            sq_pushstring(v, value.c_str(), static_cast<SQInteger>(value.size()));
            sq_arrayappend(v, -2);
        }
        sq_newslot(v, -3, SQFalse);
    }

private:
    HSQUIRRELVM v;
};

class TableReader : public Reflector {
public:
    TableReader(HSQUIRRELVM vm, SQInteger index) : v(vm), idx(index) {}
    bool reading() const override { return true; }
    bool fetch(const char *name) {
        sq_pushstring(v, name, -1);
        if (SQ_FAILED(sq_rawget(v, idx))) return false;
        return true;
    }
    void num(const char *name, float &val) override {
        if (fetch(name)) {
            val = toNumber(v, -1, val);
            sq_pop(v, 1);
        }
    }
    void integer(const char *name, int &val) override {
        if (fetch(name)) {
            if (sq_gettype(v, -1) == OT_INTEGER) {
                SQInteger n = 0;
                sq_getinteger(v, -1, &n);
                val = static_cast<int>(n);
            } else {
                val = static_cast<int>(toNumber(v, -1, static_cast<float>(val)));
            }
            sq_pop(v, 1);
        }
    }
    void flag(const char *name, bool &val) override {
        if (fetch(name)) {
            SQBool b = val;
            sq_tobool(v, -1, &b);
            val = b != 0;
            sq_pop(v, 1);
        }
    }
    void strings(const char *name, std::vector<std::string> &values) override {
        if (!fetch(name)) return;
        if (sq_gettype(v, -1) == OT_ARRAY) {
            values.clear();
            SQInteger count = sq_getsize(v, -1);
            for (SQInteger i = 0; i < count; ++i) {
                sq_pushinteger(v, i);
                if (SQ_FAILED(sq_rawget(v, -2))) continue;
                const SQChar *s = nullptr;
                if (SQ_SUCCEEDED(sq_getstring(v, -1, &s)) && s) values.emplace_back(s, sq_getsize(v, -1));
                sq_pop(v, 1);
            }
        }
        sq_pop(v, 1);
    }
    void str(const char *name, std::string &val) override {
        if (fetch(name)) {
            const SQChar *s = nullptr;
            if (SQ_SUCCEEDED(sq_getstring(v, -1, &s)) && s) val = s;
            sq_pop(v, 1);
        }
    }

private:
    HSQUIRRELVM v;
    SQInteger idx;
};

}  // namespace

Args::Args(HSQUIRRELVM vm, SQInteger firstArg) : v(vm), base(firstArg), top(sq_gettop(vm)) {}

float toNumber(HSQUIRRELVM v, SQInteger idx, float def) {
    switch (sq_gettype(v, idx)) {
        case OT_INTEGER: {
            SQInteger i = 0;
            sq_getinteger(v, idx, &i);
            return static_cast<float>(i);
        }
        case OT_FLOAT: {
            SQFloat f = 0;
            sq_getfloat(v, idx, &f);
            return f;
        }
        case OT_BOOL: {
            SQBool b = SQFalse;
            sq_getbool(v, idx, &b);
            return b ? 1.0f : 0.0f;
        }
        case OT_STRING: {
            const SQChar *s = "";
            sq_getstring(v, idx, &s);
            char *end = nullptr;
            double d = std::strtod(s, &end);
            return end != s ? static_cast<float>(d) : def;
        }
        default: return def;
    }
}

float Args::num(int i, float def) const { return has(i) ? toNumber(v, idx(i), def) : def; }

int Args::integer(int i, int def) const {
    if (!has(i)) return def;
    if (kind(i) == OT_INTEGER) {
        SQInteger n = 0;
        sq_getinteger(v, idx(i), &n);
        return n;
    }
    return static_cast<int>(toNumber(v, idx(i), static_cast<float>(def)));
}

bool Args::flag(int i, bool def) const {
    if (!has(i)) return def;
    SQBool b = def;
    sq_tobool(v, idx(i), &b);
    return b != 0;
}

std::string Args::str(int i, const std::string &def) const {
    if (!has(i)) return def;
    if (kind(i) == OT_STRING) {
        const SQChar *s = "";
        sq_getstring(v, idx(i), &s);
        return s;
    }
    sq_tostring(v, idx(i));
    const SQChar *s = "";
    sq_getstring(v, -1, &s);
    std::string out = s;
    sq_pop(v, 1);
    return out;
}

bool getNumberField(HSQUIRRELVM v, SQInteger idx, const char *name, float &out) {
    if (idx < 0) idx = sq_gettop(v) + idx + 1;
    sq_pushstring(v, name, -1);
    if (SQ_FAILED(sq_get(v, idx))) {
        sq_reseterror(v);
        return false;
    }
    out = toNumber(v, -1, out);
    sq_pop(v, 1);
    return true;
}

static bool readComponents(HSQUIRRELVM v, SQInteger at, const char *const *names, int n, float *out) {
    SQObjectType t = sq_gettype(v, at);
    if (t == OT_INSTANCE || t == OT_TABLE) {
        bool any = false;
        for (int k = 0; k < n; ++k) any |= getNumberField(v, at, names[k], out[k]);
        return any;
    }
    if (t == OT_ARRAY) {
        SQInteger size = sq_getsize(v, at);
        for (int k = 0; k < n && k < size; ++k) {
            sq_pushinteger(v, k);
            if (SQ_SUCCEEDED(sq_get(v, at))) {
                out[k] = toNumber(v, -1, out[k]);
                sq_pop(v, 1);
            }
        }
        return size > 0;
    }
    return false;
}

bool Args::vec2(int i, float &x, float &y) const {
    if (!has(i)) return false;
    static const char *const names[] = {"x", "y"};
    float out[2] = {x, y};
    if (readComponents(v, idx(i), names, 2, out)) {
        x = out[0];
        y = out[1];
        return true;
    }
    if (kind(i) == OT_INTEGER || kind(i) == OT_FLOAT) {
        x = num(i);
        y = num(i + 1, y);
        return true;
    }
    return false;
}

bool Args::vec3(int i, float &x, float &y, float &z) const {
    if (!has(i)) return false;
    static const char *const names[] = {"x", "y", "z"};
    float out[3] = {x, y, z};
    if (readComponents(v, idx(i), names, 3, out)) {
        x = out[0];
        y = out[1];
        z = out[2];
        return true;
    }
    if (kind(i) == OT_INTEGER || kind(i) == OT_FLOAT) {
        x = num(i);
        y = num(i + 1, y);
        z = num(i + 2, z);
        return true;
    }
    return false;
}

bool Args::color(int i, float rgba[4]) const {
    if (!has(i)) return false;
    static const char *const names[] = {"r", "g", "b", "a"};
    if (kind(i) == OT_INTEGER) {
        unsigned int c = static_cast<unsigned int>(integer(i));
        rgba[0] = ((c >> 16) & 0xFF) / 255.0f;
        rgba[1] = ((c >> 8) & 0xFF) / 255.0f;
        rgba[2] = (c & 0xFF) / 255.0f;
        unsigned int a = (c >> 24) & 0xFF;
        rgba[3] = (a == 0 && c <= 0xFFFFFF) ? 1.0f : a / 255.0f;
        return true;
    }
    if (kind(i) == OT_FLOAT) {  // r, g, b[, a] as separate numbers
        rgba[0] = num(i, rgba[0]);
        rgba[1] = num(i + 1, rgba[1]);
        rgba[2] = num(i + 2, rgba[2]);
        rgba[3] = num(i + 3, rgba[3]);
        return true;
    }
    if (readComponents(v, idx(i), names, 4, rgba)) {
        bool bytes = rgba[0] > 1.0f || rgba[1] > 1.0f || rgba[2] > 1.0f || rgba[3] > 1.0f;
        if (bytes) {
            for (int k = 0; k < 4; ++k) rgba[k] /= 255.0f;
        }
        return true;
    }
    return false;
}

bool Args::rect(int i, float &x, float &y, float &w, float &h) const {
    if (!has(i)) return false;
    static const char *const names[] = {"x", "y", "w", "h"};
    float out[4] = {x, y, w, h};
    if (readComponents(v, idx(i), names, 4, out)) {
        float alt[2] = {out[2], out[3]};
        static const char *const wide[] = {"width", "height"};
        if (sq_gettype(v, idx(i)) != OT_ARRAY) readComponents(v, idx(i), wide, 2, alt);
        x = out[0];
        y = out[1];
        w = out[2] ? out[2] : alt[0];
        h = out[3] ? out[3] : alt[1];
        return true;
    }
    if (kind(i) == OT_INTEGER || kind(i) == OT_FLOAT) {
        x = num(i);
        y = num(i + 1);
        w = num(i + 2);
        h = num(i + 3);
        return true;
    }
    return false;
}

SQInteger retNull(HSQUIRRELVM v) {
    sq_pushnull(v);
    return 1;
}
SQInteger retBool(HSQUIRRELVM v, bool b) {
    sq_pushbool(v, b ? SQTrue : SQFalse);
    return 1;
}
SQInteger retInt(HSQUIRRELVM v, int n) {
    sq_pushinteger(v, n);
    return 1;
}
SQInteger retFloat(HSQUIRRELVM v, float f) {
    sq_pushfloat(v, f);
    return 1;
}
SQInteger retString(HSQUIRRELVM v, const std::string &s) {
    sq_pushstring(v, s.c_str(), static_cast<SQInteger>(s.size()));
    return 1;
}

bool pushValue(HSQUIRRELVM v, const char *className, const float *values, int n) {
    SQInteger top = sq_gettop(v);
    sq_pushroottable(v);
    sq_pushstring(v, className, -1);
    if (SQ_SUCCEEDED(sq_get(v, -2)) && sq_gettype(v, -1) == OT_CLASS) {
        sq_pushroottable(v);
        for (int k = 0; k < n; ++k) sq_pushfloat(v, values[k]);
        if (SQ_SUCCEEDED(sq_call(v, n + 1, SQTrue, SQFalse))) {
            // stack: root, class, result
            sq_remove(v, -2);
            sq_remove(v, -2);
            return true;
        }
    }
    sq_settop(v, top);
    sq_reseterror(v);
    // Fallback: plain table with the usual field names.
    static const char *const names[] = {"x", "y", "z", "w"};
    static const char *const colorNames[] = {"r", "g", "b", "a"};
    static const char *const rectNames[] = {"x", "y", "w", "h"};
    const char *const *keys = names;
    if (std::strcmp(className, "ColorF") == 0) keys = colorNames;
    if (std::strcmp(className, "Rect2DF") == 0) keys = rectNames;
    sq_newtable(v);
    for (int k = 0; k < n && k < 4; ++k) setTableNumber(v, keys[k], values[k]);
    return false;
}

void setMathRet(HSQUIRRELVM v, const float *values, int n) {
    static const char *const kRetNames[16] = {
        "SQMATH_RET_1",  "SQMATH_RET_2",  "SQMATH_RET_3",  "SQMATH_RET_4",
        "SQMATH_RET_5",  "SQMATH_RET_6",  "SQMATH_RET_7",  "SQMATH_RET_8",
        "SQMATH_RET_9",  "SQMATH_RET_10", "SQMATH_RET_11", "SQMATH_RET_12",
        "SQMATH_RET_13", "SQMATH_RET_14", "SQMATH_RET_15", "SQMATH_RET_16",
    };
    SQInteger top = sq_gettop(v);
    sq_pushroottable(v);
    for (int i = 0; i < n && i < 16; ++i) {
        sq_pushstring(v, kRetNames[i], -1);
        sq_pushfloat(v, values[i]);
        sq_newslot(v, -3, SQFalse);
    }
    sq_settop(v, top);
}

SQInteger retVec2(HSQUIRRELVM v, float x, float y) {
    float vals[2] = {x, y};
    setMathRet(v, vals, 2);
    pushValue(v, "Vector2D", vals, 2);
    return 1;
}
SQInteger retVec3(HSQUIRRELVM v, float x, float y, float z) {
    float vals[3] = {x, y, z};
    setMathRet(v, vals, 3);
    pushValue(v, "Vector3D", vals, 3);
    return 1;
}
SQInteger retColor(HSQUIRRELVM v, float r, float g, float b, float a) {
    float vals[4] = {r, g, b, a};
    setMathRet(v, vals, 4);
    pushValue(v, "ColorF", vals, 4);
    return 1;
}
SQInteger retColor4(HSQUIRRELVM v, float r, float g, float b, float a) {
    float vals[16] = {r, g, b, a, r, g, b, a, r, g, b, a, r, g, b, a};
    setMathRet(v, vals, 16);
    pushValue(v, "ColorF", vals, 4);
    return 1;
}
SQInteger retRect(HSQUIRRELVM v, float x, float y, float w, float h) {
    float vals[4] = {x, y, w, h};
    setMathRet(v, vals, 4);
    pushValue(v, "Rect2DF", vals, 4);
    return 1;
}

void setTableNumber(HSQUIRRELVM v, const char *key, float value) {
    sq_pushstring(v, key, -1);
    sq_pushfloat(v, value);
    sq_newslot(v, -3, SQFalse);
}
void setTableInt(HSQUIRRELVM v, const char *key, int value) {
    sq_pushstring(v, key, -1);
    sq_pushinteger(v, value);
    sq_newslot(v, -3, SQFalse);
}
void setTableString(HSQUIRRELVM v, const char *key, const std::string &value) {
    sq_pushstring(v, key, -1);
    sq_pushstring(v, value.c_str(), static_cast<SQInteger>(value.size()));
    sq_newslot(v, -3, SQFalse);
}

void defineGlobal(HSQUIRRELVM v, const char *name, NativeFn fn) {
    sq_pushroottable(v);
    sq_pushstring(v, name, -1);
    sq_newclosure(v, fn, 0);
    sq_setnativeclosurename(v, -1, name);
    sq_newslot(v, -3, SQFalse);
    sq_pop(v, 1);
}

void defineConstant(HSQUIRRELVM v, const char *name, int value) {
    sq_pushroottable(v);
    sq_pushstring(v, name, -1);
    sq_pushinteger(v, value);
    sq_newslot(v, -3, SQFalse);
    sq_pop(v, 1);
}

void defineClass(DieselVM &dvm, const char *name, const char *base, Factory factory,
                 const std::vector<MethodDef> &methods) {
    HSQUIRRELVM v = dvm.vm();
    SQInteger top = sq_gettop(v);
    sq_pushroottable(v);
    sq_pushstring(v, name, -1);
    bool hasBase = false;
    if (base) {
        sq_pushroottable(v);
        sq_pushstring(v, base, -1);
        if (SQ_SUCCEEDED(sq_get(v, -2)) && sq_gettype(v, -1) == OT_CLASS) {
            sq_remove(v, -2);
            hasBase = true;
        } else {
            sq_settop(v, top + 2);
        }
    }
    sq_newclass(v, hasBase ? SQTrue : SQFalse);
    if (factory) {
        NativeClassTag &tag = tagStore()[name];
        tag.magic = kTagMagic;
        tag.factory = factory;
        tag.name = name;
        sq_settypetag(v, -1, &tag);
    }
    addMethod(v, "constructor", nativeConstructor);
    if (!hasBase) {
        addMethod(v, "_get", nativeGetFallback);
        addMethod(v, "serialize", nativeSerialize);
        addMethod(v, "deserialize", nativeDeserialize);
    }
    for (const auto &m : methods) addMethod(v, m.name, m.fn);
    sq_newslot(v, -3, SQFalse);
    sq_settop(v, top);
}

DObject *selfObject(HSQUIRRELVM v) { return instanceObject(v, 1, true); }

DObject *objectAt(HSQUIRRELVM v, SQInteger idx) {
    if (idx < 0) idx = sq_gettop(v) + idx + 1;
    if (idx < 1 || idx > sq_gettop(v)) return nullptr;
    return instanceObject(v, idx, true);
}

void pushStateTable(HSQUIRRELVM v, DObject *o) {
    sq_newtable(v);
    setTableString(v, "__class", o->className);
    TableWriter w(v);
    o->reflect(w);
}

void readStateTable(HSQUIRRELVM v, SQInteger idx, DObject *o) {
    if (idx < 0) idx = sq_gettop(v) + idx + 1;
    TableReader r(v, idx);
    o->reflect(r);
}

}  // namespace diesel
