// Global functions of the Diesel script API (registered in the root table).
#include <algorithm>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <set>
#include <utility>

#include "DieselBind.h"
#include "DieselVM.h"

namespace diesel {

namespace {

DieselVM *D(HSQUIRRELVM v) { return DieselVM::from(v); }

SQInteger g_Import(HSQUIRRELVM v) {
    Args a(v);
    std::string err;
    // Real Diesel's Import always executes the target script so scene switches redefine ::main.
    bool ok = D(v)->runScript(v, a.str(0), false, &err);
    if (!ok) D(v)->log(LogError, err);
    return retInt(v, ok ? 0 : -1);
}

SQInteger g_IncludeFile(HSQUIRRELVM v) {
    Args a(v);
    std::string err;
    bool ok = D(v)->runScript(v, a.str(0), false, &err);
    if (!ok) D(v)->log(LogError, err);
    return retInt(v, ok ? 0 : -1);
}

SQInteger g_PreCompile(HSQUIRRELVM v) {
    Args a(v);
    return retInt(v, D(v)->precompile(a.str(0)) ? 0 : -1);
}

SQInteger g_Suspend(HSQUIRRELVM v) {
    Args a(v);
    DieselVM *d = D(v);
    if (d->isTaskThread(v)) d->setTaskWait(v, a.integer(0, 1));
    SQRESULT r = sq_suspendvm(v);
    if (r == -666) return r;  // SQ_SUSPEND_FLAG
    sq_reseterror(v);
    static bool warned = false;
    if (!warned) {
        warned = true;
        d->log(LogWarning, "Suspend() llamado fuera de una tarea suspendible; se ignora");
    }
    return 0;
}

SQInteger g_RandomI(HSQUIRRELVM v) {
    Args a(v);
    DieselVM *d = D(v);
    int lo = 0, hi = 0x7FFFFFFF;
    if (a.count() >= 2) {
        lo = a.integer(0);
        hi = a.integer(1);
    } else if (a.count() == 1) {
        int n = a.integer(0);
        if (n <= 0) return retInt(v, 0);
        hi = n - 1;
    }
    if (hi < lo) std::swap(lo, hi);
    std::uniform_int_distribution<int> dist(lo, hi);
    return retInt(v, dist(d->rng()));
}

SQInteger g_RandomF(HSQUIRRELVM v) {
    Args a(v);
    float lo = 0, hi = 1;
    if (a.count() >= 2) {
        lo = a.num(0);
        hi = a.num(1);
    } else if (a.count() == 1) {
        hi = a.num(0);
    }
    if (hi < lo) std::swap(lo, hi);
    std::uniform_real_distribution<float> dist(lo, hi);
    return retFloat(v, hi == lo ? lo : dist(D(v)->rng()));
}

SQInteger g_GetScreenWidth(HSQUIRRELVM v) { return retInt(v, D(v)->screenWidth()); }
SQInteger g_GetScreenHeight(HSQUIRRELVM v) { return retInt(v, D(v)->screenHeight()); }

SQInteger g_CountTextLength(HSQUIRRELVM v) {
    Args a(v);
    DieselVM *d = D(v);
    TextLength len = countTextLength(d->host()->toUTF8(a.str(0), d->settings().codePage));
    sq_newtable(v);
    setTableInt(v, "text", len.text);
    setTableInt(v, "ruby", len.ruby);
    return 1;
}

SQInteger g_TokenizeText(HSQUIRRELVM v) {
    Args a(v);
    DieselVM *d = D(v);
    std::vector<TextToken> tokens = tokenizeText(d->host()->toUTF8(a.str(0), d->settings().codePage));
    sq_newarray(v, 0);
    for (const auto &t : tokens) {
        std::string s = t.text;
        if (t.kind == TextToken::Ruby) s = "<RUBY text=\"" + t.ruby + "\">" + t.text + "</RUBY>";
        sq_pushstring(v, s.c_str(), static_cast<SQInteger>(s.size()));
        sq_arrayappend(v, -2);
    }
    return 1;
}

SQInteger g_ConvertToUTF16(HSQUIRRELVM v) {
    Args a(v);
    DieselVM *d = D(v);
    std::vector<uint16_t> units = utf8ToUtf16(d->host()->toUTF8(a.str(0), d->settings().codePage));
    sq_newarray(v, 0);
    for (uint16_t u : units) {
        sq_pushinteger(v, u);
        sq_arrayappend(v, -2);
    }
    return 1;
}

SQInteger g_ResetNGCode(HSQUIRRELVM v) {
    D(v)->kinsoku().reset();
    return 0;
}

SQInteger g_AddNGCode_HeadOfLine(HSQUIRRELVM v) {
    Args a(v);
    D(v)->kinsoku().addHeadOfLine(D(v)->host()->toUTF8(a.str(0), D(v)->settings().codePage));
    return 0;
}

SQInteger g_AddNGCode_EndOfLine(HSQUIRRELVM v) {
    Args a(v);
    D(v)->kinsoku().addEndOfLine(D(v)->host()->toUTF8(a.str(0), D(v)->settings().codePage));
    return 0;
}

SQInteger g_GetSavePathRoot(HSQUIRRELVM v) { return retString(v, D(v)->saveRoot()); }
SQInteger g_GetTempPathRoot(HSQUIRRELVM v) { return retString(v, D(v)->tempRoot()); }

SQInteger g_SetSavePathRoot(HSQUIRRELVM v) {
    Args a(v);
    D(v)->setSaveSubfolder(a.str(0));
    return retString(v, D(v)->saveRoot());
}

bool readAny(DieselVM *d, const std::string &path, std::vector<uint8_t> &out) {
    std::string real = d->sandboxPath(path);
    if (!real.empty()) {
        FILE *f = std::fopen(real.c_str(), "rb");
        if (f) {
            out.clear();
            uint8_t buf[65536];
            size_t n;
            while ((n = std::fread(buf, 1, sizeof(buf), f)) > 0) out.insert(out.end(), buf, buf + n);
            std::fclose(f);
            return true;
        }
    }
    return d->archive().readPath(path, out);
}

bool writeSandbox(DieselVM *d, const std::string &path, const std::vector<uint8_t> &data) {
    std::string real = d->sandboxPath(path);
    if (real.empty()) return false;
    size_t slash = real.find_last_of('/');
    if (slash != std::string::npos) d->ensureDirectory(real.substr(0, slash));
    std::string tmp = real + ".tmp";
    FILE *f = std::fopen(tmp.c_str(), "wb");
    if (!f) return false;
    bool ok = data.empty() || std::fwrite(data.data(), 1, data.size(), f) == data.size();
    std::fclose(f);
    if (!ok) {
        std::remove(tmp.c_str());
        return false;
    }
    std::remove(real.c_str());
    return std::rename(tmp.c_str(), real.c_str()) == 0;
}

SQInteger g_FileCopy(HSQUIRRELVM v) {
    Args a(v);
    DieselVM *d = D(v);
    std::vector<uint8_t> data;
    if (!readAny(d, a.str(0), data)) return retBool(v, false);
    std::string dst = d->sandboxPath(a.str(1));
    if (dst.empty()) return retBool(v, false);
    if (a.has(2) && !a.flag(2, true)) {
        FILE *f = std::fopen(dst.c_str(), "rb");
        if (f) {
            std::fclose(f);
            return retBool(v, false);
        }
    }
    return retBool(v, writeSandbox(d, a.str(1), data));
}

SQInteger g_FileDelete(HSQUIRRELVM v) {
    Args a(v);
    std::string real = D(v)->sandboxPath(a.str(0));
    if (real.empty()) return retBool(v, false);
    return retBool(v, std::remove(real.c_str()) == 0);
}

SQInteger g_FileMove(HSQUIRRELVM v) {
    Args a(v);
    DieselVM *d = D(v);
    std::string src = d->sandboxPath(a.str(0)), dst = d->sandboxPath(a.str(1));
    if (src.empty() || dst.empty()) return retBool(v, false);
    FILE *check = std::fopen(src.c_str(), "rb");
    if (!check) return retBool(v, false);
    std::fclose(check);
    if (src == dst) return retBool(v, true);
    size_t slash = dst.find_last_of('/');
    if (slash != std::string::npos) d->ensureDirectory(dst.substr(0, slash));
    std::remove(dst.c_str());
    return retBool(v, std::rename(src.c_str(), dst.c_str()) == 0);
}

bool deepEqual(HSQUIRRELVM v, SQInteger ia, SQInteger ib, std::set<std::pair<const void *, const void *>> &seen,
               int depth) {
    if (depth > 64) return false;
    SQObjectType ta = sq_gettype(v, ia), tb = sq_gettype(v, ib);
    bool na = ta == OT_INTEGER || ta == OT_FLOAT, nb = tb == OT_INTEGER || tb == OT_FLOAT;
    if (na && nb) return toNumber(v, ia) == toNumber(v, ib);
    if (ta != tb) return false;
    HSQOBJECT oa, ob;
    sq_getstackobj(v, ia, &oa);
    sq_getstackobj(v, ib, &ob);
    switch (ta) {
        case OT_NULL: return true;
        case OT_BOOL: {
            SQBool a = 0, b = 0;
            sq_getbool(v, ia, &a);
            sq_getbool(v, ib, &b);
            return (a != 0) == (b != 0);
        }
        case OT_STRING: {
            const SQChar *a = "", *b = "";
            sq_getstring(v, ia, &a);
            sq_getstring(v, ib, &b);
            return sq_getsize(v, ia) == sq_getsize(v, ib) && std::memcmp(a, b, static_cast<size_t>(sq_getsize(v, ia))) == 0;
        }
        case OT_TABLE:
        case OT_ARRAY: {
            if (oa._unVal.pTable == ob._unVal.pTable) return true;
            auto key = std::make_pair(static_cast<const void *>(oa._unVal.pTable), static_cast<const void *>(ob._unVal.pTable));
            if (seen.count(key)) return true;
            seen.insert(key);
            if (sq_getsize(v, ia) != sq_getsize(v, ib)) return false;
            SQInteger top = sq_gettop(v);
            sq_pushnull(v);
            while (SQ_SUCCEEDED(sq_next(v, ia))) {
                // stack: ..., iter, key, value
                sq_push(v, -2);
                if (SQ_FAILED(sq_get(v, ib))) {
                    sq_reseterror(v);
                    sq_settop(v, top);
                    return false;
                }
                SQInteger t = sq_gettop(v);
                bool eq = deepEqual(v, t - 1, t, seen, depth + 1);
                sq_pop(v, 3);
                if (!eq) {
                    sq_settop(v, top);
                    return false;
                }
            }
            sq_settop(v, top);
            return true;
        }
        default: return oa._unVal.pRefCounted == ob._unVal.pRefCounted;
    }
}

SQInteger g_CompareSqObject(HSQUIRRELVM v) {
    if (sq_gettop(v) < 3) return retBool(v, false);
    std::set<std::pair<const void *, const void *>> seen;
    return retBool(v, deepEqual(v, 2, 3, seen, 0));
}

SQInteger g_SystemCall(HSQUIRRELVM v) {
    Args a(v);
    D(v)->host()->systemCall(a.str(0));
    D(v)->log(LogInfo, "SystemCall(" + a.str(0) + ")");
    return retInt(v, 0);
}

SQInteger g_IsEcoMode(HSQUIRRELVM v) { return retInt(v, 0); }

SQInteger g_SetClearTrue(HSQUIRRELVM v) {
    Args a(v);
    DieselVM *d = D(v);
    d->clearFlag = a.count() == 0 ? true : a.flag(0, true);
    d->config["__clear"] = d->clearFlag ? "1" : "0";
    d->saveConfig();
    return 0;
}

SQInteger g_GetClearFlag(HSQUIRRELVM v) {
    DieselVM *d = D(v);
    auto it = d->config.find("__clear");
    return retBool(v, d->clearFlag || (it != d->config.end() && it->second == "1"));
}

SQInteger g_RebootRequest(HSQUIRRELVM v) {
    D(v)->requestReboot();
    return 0;
}

// Safe time/clock/date subset of Squirrel's sqstdsystem (without system/remove/rename/getenv).
SQInteger g_Time(HSQUIRRELVM v) {
    return retInt(v, static_cast<int>(std::time(nullptr)));
}

SQInteger g_Clock(HSQUIRRELVM v) {
    return retFloat(v, static_cast<float>(static_cast<double>(std::clock()) / static_cast<double>(CLOCKS_PER_SEC)));
}

SQInteger g_Date(HSQUIRRELVM v) {
    Args a(v);
    std::time_t t = a.has(0) ? static_cast<std::time_t>(a.integer(0)) : std::time(nullptr);
    int fmt = a.has(1) ? a.integer(1) : 'l';
    std::tm *tmPtr = (fmt == 'u') ? std::gmtime(&t) : std::localtime(&t);
    std::tm tmv;
    if (tmPtr) tmv = *tmPtr;
    else std::memset(&tmv, 0, sizeof(tmv));
    sq_newtable(v);
    setTableInt(v, "sec", tmv.tm_sec);
    setTableInt(v, "min", tmv.tm_min);
    setTableInt(v, "hour", tmv.tm_hour);
    setTableInt(v, "day", tmv.tm_mday);
    setTableInt(v, "month", tmv.tm_mon);
    setTableInt(v, "year", tmv.tm_year + 1900);
    setTableInt(v, "wday", tmv.tm_wday);
    setTableInt(v, "yday", tmv.tm_yday);
    return 1;
}

}  // namespace

void registerGlobals(DieselVM &dvm) {
    HSQUIRRELVM v = dvm.vm();
    defineGlobal(v, "Import", g_Import);
    defineGlobal(v, "PreCompile", g_PreCompile);
    defineGlobal(v, "IncludeFile", g_IncludeFile);
    defineGlobal(v, "Suspend", g_Suspend);
    defineGlobal(v, "RandomI", g_RandomI);
    defineGlobal(v, "RandomF", g_RandomF);
    defineGlobal(v, "GetScreenWidth", g_GetScreenWidth);
    defineGlobal(v, "GetScreenHeight", g_GetScreenHeight);
    defineGlobal(v, "CountTextLength", g_CountTextLength);
    defineGlobal(v, "TokenizeText", g_TokenizeText);
    defineGlobal(v, "ConvertToUTF16", g_ConvertToUTF16);
    defineGlobal(v, "ResetNGCode", g_ResetNGCode);
    defineGlobal(v, "AddNGCode_HeadOfLine", g_AddNGCode_HeadOfLine);
    defineGlobal(v, "AddNGCode_EndOfLine", g_AddNGCode_EndOfLine);
    defineGlobal(v, "GetSavePathRoot", g_GetSavePathRoot);
    defineGlobal(v, "SetSavePathRoot", g_SetSavePathRoot);
    defineGlobal(v, "GetTempPathRoot", g_GetTempPathRoot);
    defineGlobal(v, "FileCopy", g_FileCopy);
    defineGlobal(v, "FileDelete", g_FileDelete);
    defineGlobal(v, "FileMove", g_FileMove);
    defineGlobal(v, "CompareSqObject", g_CompareSqObject);
    defineGlobal(v, "SystemCall", g_SystemCall);
    defineGlobal(v, "IsEcoMode", g_IsEcoMode);
    defineGlobal(v, "SetClearTrue", g_SetClearTrue);
    defineGlobal(v, "GetClearFlag", g_GetClearFlag);
    defineGlobal(v, "RebootRequest", g_RebootRequest);
    defineGlobal(v, "time", g_Time);
    defineGlobal(v, "clock", g_Clock);
    defineGlobal(v, "date", g_Date);
    // CreateReferenceTable, ClearReferenceTable, SerializeRootTable and DeserializeRootTable are
    // registered by registerSerializer().
}

}  // namespace diesel
