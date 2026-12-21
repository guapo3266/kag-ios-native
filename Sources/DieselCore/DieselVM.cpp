#include "DieselVM.h"

#include <sqstdaux.h>
#include <sqstdblob.h>
#include <sqstdmath.h>
#include <sqstdstring.h>
#include <sys/stat.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdarg>
#include <cstdlib>
#include <cstring>
#include <limits>

#if defined(_WIN32)
#include <direct.h>
#endif

#include "DieselBind.h"
#include "DieselObjects.h"
#include "FileUtil.h"

namespace diesel {

namespace {

double steadyMs() {
    using namespace std::chrono;
    return static_cast<double>(duration_cast<microseconds>(steady_clock::now().time_since_epoch()).count()) / 1000.0;
}

void printFunc(HSQUIRRELVM v, const SQChar *fmt, ...) {
    char buf[2048];
    va_list ap;
    va_start(ap, fmt);
    std::vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    DieselVM *dvm = DieselVM::from(v);
    if (!dvm) return;
    std::string line = buf;
    while (!line.empty() && (line.back() == '\n' || line.back() == '\r')) line.pop_back();
    if (line.empty()) return;
    bool error = line.find("ERROR") != std::string::npos;
    dvm->log(error ? LogError : LogInfo, line);
    if (error) dvm->scriptError(line);
}

void compileError(HSQUIRRELVM v, const SQChar *desc, const SQChar *source, SQInteger line, SQInteger column) {
    DieselVM *dvm = DieselVM::from(v);
    if (!dvm) return;
    std::string msg = std::string("error de compilación: ") + (desc ? desc : "") + " en " + (source ? source : "?") +
                      " línea " + std::to_string(line) + " columna " + std::to_string(column);
    dvm->log(LogError, msg);
    dvm->scriptError(msg);
}

// Runtime errors: message plus the innermost script frames, logged as errors.
SQInteger runtimeError(HSQUIRRELVM v) {
    DieselVM *dvm = DieselVM::from(v);
    if (!dvm) return 0;
    std::string msg = "error de script";
    const SQChar *text = nullptr;
    if (sq_gettop(v) >= 2) {
        if (SQ_SUCCEEDED(sq_getstring(v, 2, &text))) {
            msg = std::string("error de script: ") + text;
        } else {
            sq_tostring(v, 2);
            if (SQ_SUCCEEDED(sq_getstring(v, -1, &text))) msg = std::string("error de script: ") + text;
            sq_pop(v, 1);
        }
    }
    SQStackInfos si;
    for (SQInteger level = 1; level < 8 && SQ_SUCCEEDED(sq_stackinfos(v, level, &si)); ++level) {
        msg += std::string("\n  en ") + (si.funcname ? si.funcname : "?") + " (" + (si.source ? si.source : "?") + ":" +
               std::to_string(si.line) + ")";
    }
    dvm->log(LogError, msg);
    dvm->scriptError(msg);
    return 0;
}

struct ByteCursor {
    const uint8_t *p;
    size_t left;
};

SQInteger readBytes(SQUserPointer up, SQUserPointer dest, SQInteger size) {
    ByteCursor *c = static_cast<ByteCursor *>(up);
    if (size < 0) return -1;
    size_t n = std::min(static_cast<size_t>(size), c->left);
    std::memcpy(dest, c->p, n);
    c->p += n;
    c->left -= n;
    return static_cast<SQInteger>(n);
}

uint32_t le32(const uint8_t *p) {
    return static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8) | (static_cast<uint32_t>(p[2]) << 16) |
           (static_cast<uint32_t>(p[3]) << 24);
}

bool makeDir(const std::string &path) {
#if defined(_WIN32)
    return _mkdir(path.c_str()) == 0;
#else
    return mkdir(path.c_str(), 0755) == 0;
#endif
}

bool isDir(const std::string &path) {
    struct stat st;
    return stat(path.c_str(), &st) == 0 && (st.st_mode & S_IFDIR);
}

std::string withSlash(std::string p) {
    for (char &c : p) {
        if (c == '\\') c = '/';
    }
    if (!p.empty() && p.back() != '/') p.push_back('/');
    return p;
}

}  // namespace

float DieselHost::glyphAdvance(const std::string &font, float size, uint32_t cp) {
    (void)font;
    if (cp < 0x80) return size * 0.5f;
    if (cp >= 0xFF61 && cp <= 0xFF9F) return size * 0.5f;  // half-width katakana
    return size;
}

DieselVM::DieselVM(std::shared_ptr<SQPakArchive> archive, DieselHost *host)
    : archive_(std::move(archive)), host_(host ? host : &defaultHost_), rng_(0x5EED1234u) {
    sq_resetobject(&closeCallback_);
    realStart_ = steadyMs();
}

DieselVM::~DieselVM() {
    if (vm_) {
        if (serializerCleanup) serializerCleanup(this);
        if (scriptProtosCleanup) scriptProtosCleanup(this);
        for (auto &t : tasks_) {
            if (!t->done) sq_release(vm_, &t->thread);
        }
        tasks_.clear();
        if (hasCloseCallback_) sq_release(vm_, &closeCallback_);
        closing_ = true;
        sq_close(vm_);
        vm_ = nullptr;
    }
    // Objects still registered were owned by Squirrel instances released during sq_close.
    objects_.clear();
}

DieselVM *DieselVM::from(HSQUIRRELVM v) { return v ? static_cast<DieselVM *>(sq_getforeignptr(v)) : nullptr; }

std::string DieselVM::gameHash(const DieselSettings &settings, const std::string &fallbackName) {
    std::string key = lowerAscii(trimAscii(settings.windowName)) + "|" + lowerAscii(trimAscii(settings.savePath));
    if (key == "|") key = "file:" + lowerAscii(fallbackName);
    uint64_t h = 1469598103934665603ull;
    for (unsigned char c : key) {
        h ^= c;
        h *= 1099511628211ull;
    }
    char buf[17];
    std::snprintf(buf, sizeof(buf), "%016llx", static_cast<unsigned long long>(h));
    return buf;
}

static SQInteger appendBytes(SQUserPointer up, SQUserPointer data, SQInteger size) {
    std::vector<uint8_t> *out = static_cast<std::vector<uint8_t> *>(up);
    const uint8_t *p = static_cast<const uint8_t *>(data);
    out->insert(out->end(), p, p + size);
    return size;
}

static std::string *gCompileError = nullptr;

static void captureCompileError(HSQUIRRELVM, const SQChar *desc, const SQChar *source, SQInteger line, SQInteger column) {
    if (gCompileError) {
        *gCompileError = std::string(desc ? desc : "") + " (" + (source ? source : "?") + ":" + std::to_string(line) + ":" +
                         std::to_string(column) + ")";
    }
}

bool DieselVM::compileToScrp(const std::string &source, const std::string &sourceName, std::vector<uint8_t> &out,
                             std::string *error) {
    HSQUIRRELVM v = sq_open(256);
    if (!v) return false;
    std::string err;
    gCompileError = &err;
    sq_setcompilererrorhandler(v, captureCompileError);
    bool ok = SQ_SUCCEEDED(sq_compilebuffer(v, source.data(), static_cast<SQInteger>(source.size()), sourceName.c_str(), SQTrue));
    std::vector<uint8_t> body;
    if (ok) ok = SQ_SUCCEEDED(sq_writeclosure(v, appendBytes, &body));
    gCompileError = nullptr;
    sq_close(v);
    if (!ok) {
        if (error) *error = err.empty() ? "compile failed" : err;
        return false;
    }
    out.assign({'S', 'C', 'R', 'P'});
    uint32_t fields[3] = {16u, static_cast<uint32_t>(body.size()), static_cast<uint32_t>(16 + body.size())};
    for (uint32_t f : fields) {
        for (int i = 0; i < 4; ++i) out.push_back(static_cast<uint8_t>(f >> (8 * i)));
    }
    out.insert(out.end(), body.begin(), body.end());
    return true;
}

double DieselVM::realMs() const { return steadyMs() - realStart_; }

void DieselVM::log(int level, const std::string &text) {
    if (logs_.size() > 400) logs_.erase(logs_.begin(), logs_.begin() + 100);
    logs_.push_back(LogLine{level, text});
    host_->log(level, text);
}

void DieselVM::scriptError(const std::string &text) { lastError_ = text; }

std::vector<LogLine> DieselVM::takeLogs() {
    std::vector<LogLine> out;
    out.swap(logs_);
    return out;
}

bool DieselVM::boot(const std::string &saveRoot, const std::string &tempRoot, std::string *error) {
    if (booted_) return true;
    if (!archive_) {
        if (error) *error = "no archive";
        return false;
    }
    std::string ini;
    if (!archive_->readText("setting.ini", ini)) {
        for (const auto &e : archive_->entries()) {
            if (e.key.size() >= 11 && e.key.compare(e.key.size() - 11, 11, "setting.ini") == 0) {
                archive_->readText(e.key, ini);
                break;
            }
        }
    }
    settings_.load(ini);
    fonts_ = settings_.fonts;
    windowTitle_ = settings_.windowName;
    saveBase_ = withSlash(saveRoot);
    saveRoot_ = saveBase_;
    tempRoot_ = withSlash(tempRoot.empty() ? saveRoot + "/tmp" : tempRoot);
    ensureDirectory(saveRoot_);
    ensureDirectory(tempRoot_);

    vm_ = sq_open(1024);
    if (!vm_) {
        if (error) *error = "sq_open failed";
        return false;
    }
    sq_setforeignptr(vm_, this);
    sq_setprintfunc(vm_, printFunc);
    sqstd_seterrorhandlers(vm_);
    // After sqstd: DieselCore's own handlers report through the host log.
    sq_setcompilererrorhandler(vm_, compileError);
    sq_newclosure(vm_, runtimeError, 0);
    sq_seterrorhandler(vm_);
    sq_pushroottable(vm_);
    sqstd_register_mathlib(vm_);
    sqstd_register_stringlib(vm_);
    sqstd_register_bloblib(vm_);
    sq_pop(vm_, 1);
    if (!registerAll(error)) return false;
    loadConfig();
    booted_ = true;
    log(LogInfo, "DieselCore listo: " + std::to_string(settings_.screenWidth) + "x" +
                     std::to_string(settings_.screenHeight) + " " + settings_.windowName);
    return true;
}

bool DieselVM::registerAll(std::string *error) {
    const char *prelude = preludeSource();
    SQInteger top = sq_gettop(vm_);
    if (SQ_FAILED(sq_compilebuffer(vm_, prelude, static_cast<SQInteger>(std::strlen(prelude)), "diesel_prelude.nut", SQTrue))) {
        if (error) *error = "prelude compile failed: " + lastError_;
        return false;
    }
    sq_pushroottable(vm_);
    if (SQ_FAILED(sq_call(vm_, 1, SQFalse, SQTrue))) {
        if (error) *error = "prelude failed: " + lastError_;
        sq_settop(vm_, top);
        return false;
    }
    sq_settop(vm_, top);
    registerGlobals(*this);
    registerNativeClasses(*this);
    registerSerializer(*this);
    return true;
}

// ---------------------------------------------------------------- scripts

std::string DieselVM::resolveScriptPath(const std::string &path) const {
    std::string p = SQPakArchive::normalize(path);
    if (p.find("media") == std::string::npos) p = "media/script/" + p;
    if (!archive_->contains(p)) {
        size_t slash = p.find_last_of('/');
        size_t dot = p.find_last_of('.');
        if (dot == std::string::npos || (slash != std::string::npos && dot < slash)) {
            if (archive_->contains(p + ".nut")) return p + ".nut";
        }
    }
    return p;
}

bool DieselVM::loadScript(HSQUIRRELVM v, const std::string &path, std::string *error) {
    std::string key = resolveScriptPath(path);
    if (!loadScriptClosure(v, key, error)) return false;
    registerScriptPrototypes(*this, v, key);
    return true;
}

bool DieselVM::loadScriptClosure(HSQUIRRELVM v, const std::string &key, std::string *error) {
    std::vector<uint8_t> bytes;
    if (!archive_->readPath(key, bytes)) {
        if (error) *error = "script no encontrado: " + key;
        return false;
    }
    if (bytes.size() >= 16 && le32(bytes.data()) == kScrpMagic) {
        uint32_t offset = le32(bytes.data() + 4);
        uint32_t body = le32(bytes.data() + 8);
        uint32_t constOff = le32(bytes.data() + 12);
        if (offset < 16 || offset >= bytes.size()) {
            if (error) *error = "cabecera SCRP inválida: " + key;
            return false;
        }
        size_t available = bytes.size() - offset;
        size_t length = (body > 0 && body <= available) ? body : available;
        // SCRP files may append a serialized constant table at constOff (= offset + body):
        // u32 count, then count x (u16 nameLen, char[nameLen], u32 SQObjectType, value).
        // Populate both the compile-time const table and the root table so precompiled bytecode
        // and dynamically compiled scripts see every declared constant.
        if (constOff >= offset + length && constOff + 4 <= bytes.size()) {
            const uint8_t *p = bytes.data() + constOff;
            const uint8_t *end = bytes.data() + bytes.size();
            uint32_t count = le32(p);
            p += 4;
            auto putConst = [&](bool intoRoot, const std::string &cname, uint32_t tag, int32_t iv, float fv,
                                const std::string &sv) {
                if (intoRoot) sq_pushroottable(v);
                else sq_pushconsttable(v);
                sq_pushstring(v, cname.c_str(), static_cast<SQInteger>(cname.size()));
                if (tag == 0x01000001u) sq_pushnull(v);
                else if (tag == 0x05000002u) sq_pushinteger(v, iv);
                else if (tag == 0x05000004u) sq_pushfloat(v, fv);
                else if (tag == 0x08000010u) sq_pushstring(v, sv.c_str(), static_cast<SQInteger>(sv.size()));
                else {
                    sq_pop(v, 2);
                    return;
                }
                sq_newslot(v, -3, SQFalse);
                sq_pop(v, 1);
            };
            for (uint32_t ci = 0; ci < count && p + 2 <= end; ++ci) {
                uint16_t nlen = static_cast<uint16_t>(p[0] | (p[1] << 8));
                p += 2;
                if (p + nlen + 4 > end) break;
                size_t cleanNlen = nlen;
                while (cleanNlen > 0 && p[cleanNlen - 1] == 0) --cleanNlen;
                std::string cname(reinterpret_cast<const char *>(p), cleanNlen);
                p += nlen;
                uint32_t tag = le32(p);
                p += 4;
                int32_t iv = 0;
                float fv = 0.0f;
                std::string sv;
                if (tag == 0x01000001u) {
                    // OT_NULL
                } else if (tag == 0x05000002u) {
                    if (p + 4 > end) break;
                    std::memcpy(&iv, p, 4);
                    p += 4;
                } else if (tag == 0x05000004u) {
                    if (p + 4 > end) break;
                    std::memcpy(&fv, p, 4);
                    p += 4;
                } else if (tag == 0x08000010u) {
                    if (p + 4 > end) break;
                    uint32_t slen = le32(p);
                    p += 4;
                    if (p + slen > end) break;
                    size_t cleanSlen = slen;
                    while (cleanSlen > 0 && p[cleanSlen - 1] == 0) --cleanSlen;
                    sv.assign(reinterpret_cast<const char *>(p), cleanSlen);
                    p += slen;
                } else {
                    break;
                }
                if (!cname.empty()) {
                    // Squirrel's compile-time const table only supports int/float/string (OT_NULL in
                    // consttable crashes SQFuncState::GetConstant -> SQTable::NewSlot(OT_NULL)).
                    if (tag != 0x01000001u) putConst(false, cname, tag, iv, fv, sv);
                    putConst(true, cname, tag, iv, fv, sv);
                }
            }
        }
        ByteCursor cur{bytes.data() + offset, length};
        if (SQ_FAILED(sq_readclosure(v, readBytes, &cur))) {
            sq_getlasterror(v);
            const SQChar *msg = "";
            sq_getstring(v, -1, &msg);
            if (error) *error = std::string("bytecode inválido en ") + key + ": " + (msg ? msg : "");
            sq_pop(v, 1);
            return false;
        }
        return true;
    }
    if (bytes.size() >= 2 && bytes[0] == 0xFA && bytes[1] == 0xFA) {  // bare bytecode stream
        ByteCursor cur{bytes.data(), bytes.size()};
        if (SQ_FAILED(sq_readclosure(v, readBytes, &cur))) {
            if (error) *error = "bytecode inválido en " + key;
            return false;
        }
        return true;
    }
    size_t start = 0;
    if (bytes.size() >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) start = 3;
    const char *src = reinterpret_cast<const char *>(bytes.data()) + start;
    if (SQ_FAILED(sq_compilebuffer(v, src, static_cast<SQInteger>(bytes.size() - start), key.c_str(), SQTrue))) {
        if (error) *error = "error al compilar " + key + ": " + lastError_;
        return false;
    }
    return true;
}

bool DieselVM::runScript(HSQUIRRELVM v, const std::string &path, bool once, std::string *error) {
    std::string key = resolveScriptPath(path);
    if (once && imported_.count(key)) return true;
    if (once) imported_.insert(key);
    SQInteger top = sq_gettop(v);
    if (!loadScript(v, key, error)) {
        sq_settop(v, top);
        if (once) imported_.erase(key);
        return false;
    }
    scriptStack.push_back(key);
    sq_pushroottable(v);
    bool ok = SQ_SUCCEEDED(sq_call(v, 1, SQFalse, SQTrue));
    scriptStack.pop_back();
    if (!ok && error) *error = "error al ejecutar " + key + ": " + lastError_;
    sq_settop(v, top);
    return ok;
}

bool DieselVM::precompile(const std::string &path) {
    SQInteger top = sq_gettop(vm_);
    std::string err;
    bool ok = loadScript(vm_, path, &err);
    if (!ok) log(LogWarning, err);
    sq_settop(vm_, top);
    return ok;
}

// ---------------------------------------------------------------- tasks

bool DieselVM::start(const std::string &entry) {
    if (!booted_) return false;
    SQInteger top = sq_gettop(vm_);
    std::string err;
    if (!loadScript(vm_, entry, &err)) {
        log(LogError, err);
        scriptError(err);
        sq_settop(vm_, top);
        return false;
    }
    startTask(vm_, sq_gettop(vm_), 0, 0, "main");
    sq_settop(vm_, top);
    bool mainRunning = false;
    for (auto &t : tasks_) mainRunning |= !t->done;
    if (!mainRunning) {
        // main.nut only declared things: start its main() function if there is one.
        static const char *const names[] = {"main", "Main"};
        for (const char *name : names) {
            sq_pushroottable(vm_);
            sq_pushstring(vm_, name, -1);
            if (SQ_SUCCEEDED(sq_rawget(vm_, -2)) && sq_gettype(vm_, -1) == OT_CLOSURE) {
                startTask(vm_, sq_gettop(vm_), 0, 0, name);
                sq_settop(vm_, top);
                break;
            }
            sq_settop(vm_, top);
        }
    }
    return lastError_.empty();
}

uint32_t DieselVM::startTask(HSQUIRRELVM v, SQInteger closureIdx, SQInteger firstArg, SQInteger nargs,
                             const std::string &name) {
    if (closureIdx < 0) closureIdx = sq_gettop(v) + closureIdx + 1;
    if (firstArg < 0) firstArg = sq_gettop(v) + firstArg + 1;
    HSQUIRRELVM thread = sq_newthread(vm_, 1024);
    if (!thread) return 0;
    auto task = std::make_unique<Task>();
    task->id = nextTaskId_++;
    sq_resetobject(&task->thread);
    sq_getstackobj(vm_, -1, &task->thread);
    sq_addref(vm_, &task->thread);
    sq_pop(vm_, 1);
    task->vm = thread;
    task->name = name;
    sq_move(thread, v, closureIdx);
    sq_pushroottable(thread);
    for (SQInteger i = 0; i < nargs; ++i) sq_move(thread, v, firstArg + i);
    Task *raw = task.get();
    uint32_t id = raw->id;
    tasks_.push_back(std::move(task));
    if (SQ_FAILED(sq_call(thread, nargs + 1, SQFalse, SQTrue))) {
        log(LogError, "la tarea '" + name + "' falló: " + lastError_);
        finishTask(*raw);
        return id;
    }
    if (raw->kill || sq_getvmstate(thread) != SQ_VMSTATE_SUSPENDED) finishTask(*raw);
    return id;
}

void DieselVM::finishTask(Task &task) {
    if (task.done) return;
    task.done = true;
    sq_release(vm_, &task.thread);
    sq_resetobject(&task.thread);
    task.vm = nullptr;
}

DieselVM::Task *DieselVM::findTask(HSQUIRRELVM v) {
    for (auto &t : tasks_) {
        if (!t->done && t->vm == v) return t.get();
    }
    return nullptr;
}

bool DieselVM::isTaskThread(HSQUIRRELVM v) const {
    for (const auto &t : tasks_) {
        if (!t->done && t->vm == v) return true;
    }
    return false;
}

std::vector<HSQUIRRELVM> DieselVM::activeTaskThreads() const {
    std::vector<HSQUIRRELVM> result;
    for (const auto &t : tasks_) {
        if (!t->done && !t->kill && t->vm) result.push_back(t->vm);
    }
    return result;
}

bool DieselVM::taskAlive(uint32_t id) const {
    for (const auto &t : tasks_) {
        if (t->id == id && !t->done) return true;
    }
    return false;
}

void DieselVM::killTask(uint32_t id) {
    for (auto &t : tasks_) {
        if (t->id != id || t->done) continue;
        // A thread cannot be released while it is the one executing; it ends after this frame.
        if (t->vm && sq_getvmstate(t->vm) == SQ_VMSTATE_RUNNING) t->kill = true;
        else finishTask(*t);
    }
}

void DieselVM::setTaskWait(HSQUIRRELVM v, int frames) {
    if (Task *t = findTask(v)) t->waitFrames = std::max(0, frames - 1);
}

uint32_t DieselVM::requestMessageBox(HSQUIRRELVM v, const std::string &text, const std::string &title, int buttons,
                                     bool &suspended) {
    MessageBoxRequest req;
    req.token = nextDialogToken_++;
    req.text = host_->toUTF8(text, settings_.codePage);
    req.title = host_->toUTF8(title, settings_.codePage);
    req.buttons = buttons;
    messageBoxes_.push_back(req);
    suspended = false;
    Task *t = findTask(v);
    if (t) {
        SQRESULT r = sq_suspendvm(v);
        if (r == -666) {  // SQ_SUSPEND_FLAG
            t->dialogToken = req.token;
            t->dialogAnswered = false;
            suspended = true;
        } else {
            sq_reseterror(v);
        }
    }
    return req.token;
}

void DieselVM::answerMessageBox(uint32_t token, int result) {
    for (auto &t : tasks_) {
        if (!t->done && t->dialogToken == token) {
            t->dialogResult = result;
            t->dialogAnswered = true;
        }
    }
}

bool DieselVM::takeMessageBox(MessageBoxRequest &out) {
    if (messageBoxes_.empty()) return false;
    out = messageBoxes_.front();
    messageBoxes_.pop_front();
    return true;
}

void DieselVM::setCloseCallback(HSQUIRRELVM v, SQInteger idx) {
    if (hasCloseCallback_) sq_release(vm_, &closeCallback_);
    hasCloseCallback_ = false;
    sq_resetobject(&closeCallback_);
    if (idx < 1 || idx > sq_gettop(v)) return;
    SQObjectType t = sq_gettype(v, idx);
    if (t == OT_CLOSURE || t == OT_NATIVECLOSURE) {
        sq_getstackobj(v, idx, &closeCallback_);
        sq_addref(vm_, &closeCallback_);
        hasCloseCallback_ = true;
    }
}

bool DieselVM::invokeCloseCallback() {
    if (!hasCloseCallback_ || !vm_) return true;
    SQInteger top = sq_gettop(vm_);
    sq_pushobject(vm_, closeCallback_);
    sq_pushroottable(vm_);
    bool allow = true;
    if (SQ_SUCCEEDED(sq_call(vm_, 1, SQTrue, SQTrue))) {
        if (sq_gettype(vm_, -1) == OT_BOOL) {
            SQBool b = SQTrue;
            sq_getbool(vm_, -1, &b);
            allow = b != 0;
        }
    }
    sq_settop(vm_, top);
    return allow;
}

void DieselVM::wakeTask(Task &task) {
    HSQUIRRELVM t = task.vm;
    SQRESULT r;
    if (task.dialogToken) {
        sq_pushinteger(t, task.dialogResult);
        task.dialogToken = 0;
        task.dialogAnswered = false;
        r = sq_wakeupvm(t, SQTrue, SQFalse, SQTrue, SQFalse);
    } else {
        r = sq_wakeupvm(t, SQFalse, SQFalse, SQTrue, SQFalse);
    }
    if (SQ_FAILED(r)) {
        log(LogError, "la tarea '" + task.name + "' terminó con error: " + lastError_);
        finishTask(task);
        return;
    }
    if (task.kill || sq_getvmstate(t) != SQ_VMSTATE_SUSPENDED) finishTask(task);
}

void DieselVM::runTasks() {
    size_t count = tasks_.size();
    for (size_t i = 0; i < count && i < tasks_.size(); ++i) {
        Task &task = *tasks_[i];
        if (task.done) continue;
        if (task.kill) {
            finishTask(task);
            continue;
        }
        if (sq_getvmstate(task.vm) != SQ_VMSTATE_SUSPENDED) continue;
        if (task.dialogToken && !task.dialogAnswered) continue;
        if (task.waitFrames > 0) {
            --task.waitFrames;
            continue;
        }
        wakeTask(task);
    }
    tasks_.erase(std::remove_if(tasks_.begin(), tasks_.end(), [](const std::unique_ptr<Task> &t) { return t->done; }),
                 tasks_.end());
}

// ---------------------------------------------------------------- frame

void DieselVM::tick(double dtSeconds) {
    if (!booted_) return;
    double dt = std::max(0.0, dtSeconds * 1000.0);
    double cap = maxFrameMs;
    if (nextMaxFrameMs > 0) {
        cap = (cap > 0) ? std::min(cap, nextMaxFrameMs) : nextMaxFrameMs;
        nextMaxFrameMs = 0;
    }
    if (cap > 0) dt = std::min(dt, cap);
    frameMs_ = dt;
    nowMs_ += dt;
    if (rightClickFrames_ == 2) {
        input_.right = true;
        rightClickFrames_ = 1;
    } else if (rightClickFrames_ == 1) {
        input_.right = false;
        rightClickFrames_ = 0;
    }
    frameSpeed = static_cast<float>(dt / (1000.0 / std::max(1, frameRate)));
    updateInputEdges();
    updateObjects(dt);
    if (fadeDuration_ > 0) {
        fadeElapsed_ += dt;
        float p = static_cast<float>(std::min(1.0, fadeElapsed_ / fadeDuration_));
        fadeAlpha_ = fadeFrom_ + (fadeTo_ - fadeFrom_) * p;
        if (p >= 1) fadeDuration_ = 0;
    }
    hitTest();
    double begin = steadyMs();
    runTasks();
    // Squirrel's reference counting cannot release cycles (for example a tween
    // and its owner). Collect between script calls, before drawing or reporting
    // media, so release hooks can safely remove unreachable native instances.
    // Bound the frequency during bursts and sweep even when live counts are flat.
    ++framesSinceCollection_;
    if (collectionPending_ || framesSinceCollection_ >= 300 ||
        (framesSinceCollection_ >= 30 && objects_.size() >= objectsAfterCollection_ + 128)) {
        collecting_ = true;
        sq_collectgarbage(vm_);
        collecting_ = false;
        while (!deferredReleases_.empty()) {
            std::vector<HSQOBJECT> batch;
            batch.swap(deferredReleases_);
            for (auto &h : batch) sq_release(vm_, &h);
        }
        objectsAfterCollection_ = objects_.size();
        framesSinceCollection_ = 0;
        collectionPending_ = false;
    }
    double spent = steadyMs() - begin;
    stats_.scriptMs = spent;
    stats_.maxScriptMs = std::max(stats_.maxScriptMs, spent);
    buildDisplayList();
    buildMediaStates();
    input_.prevLeft = input_.left;
    input_.prevRight = input_.right;
    input_.prevCursorX = input_.cursorX;
    input_.prevCursorY = input_.cursorY;
    input_.prevKeys = input_.keys;
    input_.wheel = 0;
    leftLatched_ = false;
    if (leftReleaseAfterTick_) {
        input_.left = false;
        leftReleaseAfterTick_ = false;
    }
    // Advance touch states once per frame even when the platform sends no new touch events
    // (stationary holds transition DOWN -> DOWN_HOLD; ended touches expire after one UP tick).
    input_.touches.erase(std::remove_if(input_.touches.begin(), input_.touches.end(),
                                        [](const InputState::Touch &t) { return t.state == 3; }),
                         input_.touches.end());
    for (auto &t : input_.touches) {
        if (t.state == 1) {
            if (t.endedAfterTick) {
                t.state = 3;
                t.endedAfterTick = false;
            } else {
                t.state = 2;
            }
        }
        t.prevX = t.x;
        t.prevY = t.y;
        t.moving = false;
    }
    stats_.frames++;
    stats_.objects = objects_.size();
    stats_.drawItems = drawItems_.size();
    stats_.tasks = tasks_.size();
}

void DieselVM::setTouches(const std::vector<TouchPoint> &touches) {
    for (const auto &tp : touches) {
        auto it = std::find_if(input_.touches.begin(), input_.touches.end(),
                               [&](const InputState::Touch &t) { return t.id == tp.id; });
        if (it == input_.touches.end()) {
            if (tp.phase >= 3) continue;
            InputState::Touch t;
            t.id = tp.id;
            t.x = t.startX = t.prevX = tp.x;
            t.y = t.startY = t.prevY = tp.y;
            t.startMs = nowMs_;
            t.state = 1;
            t.endedAfterTick = false;
            input_.touches.push_back(t);
            continue;
        }
        if (it->state == 3 && tp.phase < 3) {
            it->x = it->startX = it->prevX = tp.x;
            it->y = it->startY = it->prevY = tp.y;
            it->startMs = nowMs_;
            it->state = 1;
            it->moving = false;
            it->endedAfterTick = false;
            continue;
        }
        // prevX/Y are the position at the last tick, even at higher input rates.
        it->x = tp.x;
        it->y = tp.y;
        it->moving = (it->x != it->prevX || it->y != it->prevY);
        if (tp.phase >= 3) {
            if (it->state == 1) it->endedAfterTick = true;  // let the next tick see DOWN, then UP
            else it->state = 3;
        } else if (it->state != 1) {
            it->state = 2;
        }
    }
    // Touches the platform no longer reports end now (unless latched for one DOWN tick).
    for (auto &t : input_.touches) {
        bool present = std::any_of(touches.begin(), touches.end(), [&](const TouchPoint &tp) { return tp.id == t.id; });
        if (!present && t.state != 3) {
            if (t.state == 1) t.endedAfterTick = true;
            else t.state = 3;
        }
    }
    if (!touchAsMouse) return;
    const InputState::Touch *primary = nullptr;
    for (const auto &t : input_.touches) {
        if ((t.state == 1 || t.state == 2) && !t.endedAfterTick) {
            primary = &t;
            break;
        }
    }
    if (primary) {
        input_.cursorX = primary->x;
        input_.cursorY = primary->y;
        if (!input_.left) leftLatched_ = true;
        input_.left = true;
        leftReleaseAfterTick_ = false;
    } else {
        for (const auto &t : input_.touches) {
            if (t.state == 3 || t.endedAfterTick) {
                input_.cursorX = t.x;
                input_.cursorY = t.y;
                break;
            }
        }
        // Preserve taps shorter than one frame so the next tick sees DOWN and the following sees UP.
        if (leftLatched_) {
            leftReleaseAfterTick_ = true;
        } else {
            input_.left = false;
            leftReleaseAfterTick_ = false;
        }
    }
}

void DieselVM::cancelPointer() {
    // Cancellation is silent for both the touch API and the emulated mouse.
    input_.touches.clear();
    input_.wheel = 0;
    rightClickFrames_ = 0;
    input_.right = input_.prevRight = false;
    leftLatched_ = false;
    leftReleaseAfterTick_ = false;
    input_.left = false;
    input_.prevLeft = false;
    for (auto &kv : objects_) {
        if (auto *r = dynamic_cast<Renderable *>(kv.second)) {
            r->pressedInside = false;
            r->down = false;
        }
    }
}

void DieselVM::rightClick(float x, float y) {
    input_.cursorX = x;
    input_.cursorY = y;
    rightClickFrames_ = 2;
}

void DieselVM::setMouse(float x, float y, bool left, bool right, float wheel) {
    input_.cursorX = x;
    input_.cursorY = y;
    input_.left = left;
    input_.right = right;
    input_.wheel += wheel;
}

void DieselVM::setKey(int code, bool down) { input_.keys[code] = down; }

void DieselVM::updateInputEdges() {
    double dt = std::max(1.0, frameMs_);
    for (auto &t : input_.touches) {
        t.vx = static_cast<float>((t.x - t.prevX) * 1000.0 / dt);
        t.vy = static_cast<float>((t.y - t.prevY) * 1000.0 / dt);
    }
}

void DieselVM::updateObjects(double dtMs) {
    for (auto &entry : typeFades) entry.second.step(dtMs);
    for (auto &entry : groupFades) entry.second.step(dtMs);
    std::vector<DObject *> list;
    list.reserve(objects_.size());
    for (auto &kv : objects_) list.push_back(kv.second);
    for (DObject *o : list) o->update(dtMs * o->timeScale);
}

static bool drawOrder(const Renderable *a, const Renderable *b) {
    if (a->priority != b->priority) return a->priority < b->priority;
    if (a->z != b->z) return a->z < b->z;
    return a->id < b->id;
}

void DieselVM::hitTest() {
    std::vector<Renderable *> list;
    for (auto &kv : objects_) {
        Renderable *r = dynamic_cast<Renderable *>(kv.second);
        if (!r) continue;
        r->up = false;
        if (!r->clickable || r->disused || r->erase || !r->visible) {
            r->over = r->down = false;
            r->pressedInside = false;
            continue;
        }
        list.push_back(r);
    }
    std::sort(list.begin(), list.end(), drawOrder);
    bool pushed = input_.left && !input_.prevLeft;
    bool released = !input_.left && input_.prevLeft;
    for (auto it = list.rbegin(); it != list.rend(); ++it) {
        Renderable *r = *it;
        bool hit = r->hitTest(input_.cursorX, input_.cursorY);
        r->over = hit;
        if (hit && pushed) r->pressedInside = true;
        r->down = hit && input_.left && r->pressedInside;
        if (released) {
            r->up = hit && r->pressedInside;
            r->pressedInside = false;
        }
    }
}

uint32_t DieselVM::captureIndex(const Renderable &screen) const {
    // Use the same stable order as drawOrder. A script can remove a whole menu or
    // insert hundreds of glyphs in the tick that requests the snapshot.
    Layer key{screen.priority, screen.z, screen.id};
    return static_cast<uint32_t>(std::lower_bound(presentedLayers_.begin(), presentedLayers_.end(), key)
                                 - presentedLayers_.begin());
}

void DieselVM::buildDisplayList() {
    drawItems_.clear();
    std::vector<Layer> layers;
    layers.reserve(presentedLayers_.size());
    std::vector<Renderable *> list;
    for (auto &kv : objects_) {
        Renderable *r = dynamic_cast<Renderable *>(kv.second);
        if (!r || r->erase || !r->visible) continue;
        list.push_back(r);
    }
    std::sort(list.begin(), list.end(), drawOrder);
    for (Renderable *r : list) {
        if (auto *s = dynamic_cast<SpriteObj *>(r)) {
            if (s->alpha <= 0 && s->kind != SpriteObj::RenderTarget && !s->transitionTw.active) continue;
            s->emit(drawItems_);
        } else if (auto *t = dynamic_cast<TextObj *>(r)) {
            if (t->alpha > 0) t->emit(drawItems_);
        } else if (auto *p = dynamic_cast<ParticleObj *>(r)) {
            p->emit(drawItems_);
        }
        layers.resize(drawItems_.size(), Layer{r->priority, r->z, r->id});
    }
    // Save one order key per draw index. The final global fade is always above captures.
    presentedLayers_.swap(layers);
    if (activeCamera) {
        if (auto *cam = dynamic_cast<CameraObj *>(object(activeCamera))) {
            const float cx = settings_.screenWidth / 2.0f, cy = settings_.screenHeight / 2.0f;
            const float rad = cam->rotation * 3.14159265358979323846f / 180.0f;
            const float cosR = std::cos(rad), sinR = std::sin(rad);
            auto applyCam = [&](float &x, float &y, float &w, float &h, float &pivX, float &pivY, float &rot) {
                const float offX = (x - pivX) * cam->zoom;
                const float offY = (y - pivY) * cam->zoom;
                const float rx = (pivX - cam->x - cx) * cam->zoom;
                const float ry = (pivY - cam->y - cy) * cam->zoom;
                pivX = cx + rx * cosR - ry * sinR;
                pivY = cy + rx * sinR + ry * cosR;
                x = pivX + offX;
                y = pivY + offY;
                w *= cam->zoom;
                h *= cam->zoom;
                rot += cam->rotation;
            };
            for (auto &it : drawItems_) {
                if (it.parentId) continue;
                if (auto *r = dynamic_cast<Renderable *>(object(it.objectId))) {
                    if (r->cameraId) continue;
                    if (sceneCamera) {
                        auto *sp = dynamic_cast<SpriteObj *>(r);
                        if (sp && sp->kind == SpriteObj::Scene) continue;
                    }
                }
                applyCam(it.x, it.y, it.w, it.h, it.pivotX, it.pivotY, it.rotation);
                if (it.kind == DrawItem::Glyph) it.fontSize *= cam->zoom;
                if (it.maskHasTransform) {
                    applyCam(it.maskX, it.maskY, it.maskW, it.maskH, it.maskPivotX, it.maskPivotY, it.maskRotation);
                }
            }
        }
    }
    if (fadeAlpha_ > 0) {
        DrawItem f;
        f.kind = DrawItem::Color;
        f.blend = 1;
        f.objectId = 0xFFFFFFFFu;
        f.w = static_cast<float>(settings_.screenWidth);
        f.h = static_cast<float>(settings_.screenHeight);
        f.r = fadeR_;
        f.g = fadeG_;
        f.b = fadeB_;
        f.a = fadeAlpha_;
        drawItems_.push_back(f);
    }
}

float DieselVM::typeVolume(int type) const {
    auto it = typeVolumes.find(type);
    if (it == typeVolumes.end()) return 1;
    auto fade = typeFades.find(type);
    return fade == typeFades.end() ? it->second : fade->second.current(it->second);
}

float DieselVM::groupVolume(const std::string &name) const {
    auto it = groupVolumes.find(name);
    if (it == groupVolumes.end()) return 1;
    auto fade = groupFades.find(name);
    return fade == groupFades.end() ? it->second : fade->second.current(it->second);
}

void DieselVM::buildMediaStates() {
    mediaStates_.clear();
    std::map<std::string, int> priorities;
    const float all = typeVolume(99);
    for (const auto &kv : objects_) {
        if (auto *s = dynamic_cast<SoundObj *>(kv.second)) {
            if (s->playing && !s->paused && s->volumeTw.current(s->volume) > 0.001f && typeVolume(s->type) > 0)
                s->groups.collect(priorities);
        } else if (auto *sp = dynamic_cast<SpriteObj *>(kv.second)) {
            if (sp->moviePlaying && !sp->moviePaused && sp->movieVolumeTw.current(sp->movieVolume) > 0.001f &&
                typeVolume(4) > 0)
                sp->movieGroups.collect(priorities);
        }
    }
    for (auto &kv : objects_) {
        if (auto *s = dynamic_cast<SoundObj *>(kv.second)) {
            if (s->path.empty()) continue;
            MediaState m;
            m.id = s->id;
            m.path = s->path;
            float vol = s->volumeTw.current(s->volume) * typeVolume(s->type);
            if (s->type != 99) vol *= all;
            vol *= s->groups.mix(*this, priorities, frameMs_);
            m.volume = std::max(0.0f, std::min(1.0f, vol * masterVolume));
            m.pan = s->panTw.current(s->pan);
            m.rate = s->frequencyTw.current(s->frequency);
            m.loop = s->loop;
            m.playCount = s->playCount;
            m.loopStartMs = s->loopStartMs;
            m.loopEndMs = s->loopEndMs;
            m.playing = s->playing;
            m.paused = s->paused;
            m.reverbPreset = s->reverbPreset;
            m.echoDelayMs = s->echoDelay;
            m.echoFeedback = s->echoFeedback;
            m.echoMix = s->echoMix;
            mediaStates_.push_back(m);
        } else if (auto *sp = dynamic_cast<SpriteObj *>(kv.second)) {
            if (sp->kind != SpriteObj::Movie) continue;
            MediaState m;
            m.id = sp->id;
            m.movie = true;
            m.path = sp->texture;
            float vol = sp->movieVolumeTw.current(sp->movieVolume) * typeVolume(4);
            vol *= sp->movieGroups.mix(*this, priorities, frameMs_);
            m.volume = std::clamp(vol * masterVolume * all, 0.0f, 1.0f);
            m.loop = sp->movieLoop;
            m.playing = sp->moviePlaying;
            m.paused = sp->moviePaused;
            mediaStates_.push_back(m);
        }
    }
}

void DieselVM::reportMedia(uint32_t id, bool movie, bool playing, bool finished, double posMs, double durMs,
                           float amplitude, float pulse) {
    DObject *o = object(id);
    if (!o) return;
    if (!movie) {
        if (auto *s = dynamic_cast<SoundObj *>(o)) {
            if (durMs > 0) s->durMs = durMs;
            if (s->playing && !s->seekPending) {
                s->posMs = posMs;
                s->amplitude = amplitude;
                s->pulse = pulse;
            }
            if (finished && s->playing) {
                s->playing = false;
                s->paused = false;
                s->finished = true;
                s->stopAfterFade = false;
                s->volumeTw.active = false;
            }
        }
    } else if (auto *sp = dynamic_cast<SpriteObj *>(o)) {
        if (durMs > 0) sp->movieDurMs = durMs;
        if (sp->moviePlaying) sp->moviePosMs = posMs;
        if (finished && !sp->movieLoop) {
            sp->moviePlaying = false;
            sp->moviePaused = false;
            sp->movieFinished = true;
            sp->movieVolumeTw.active = false;
        }
        (void)playing;
    }
}

std::vector<MediaCommand> DieselVM::takeMediaCommands() {
    std::vector<MediaCommand> out;
    out.swap(mediaCommands_);
    return out;
}

void DieselVM::startFade(float toAlpha, double timeMs, float r, float g, float b) {
    fadeFrom_ = fadeAlpha_;
    fadeTo_ = std::max(0.0f, std::min(1.0f, toAlpha));
    fadeR_ = r;
    fadeG_ = g;
    fadeB_ = b;
    fadeElapsed_ = 0;
    fadeDuration_ = timeMs;
    if (timeMs <= 0) {
        fadeAlpha_ = fadeTo_;
        fadeDuration_ = 0;
    }
}

void DieselVM::startFade(float toAlpha, double timeMs) {
    startFade(toAlpha, timeMs, fadeR_, fadeG_, fadeB_);
}

// ---------------------------------------------------------------- objects

uint32_t DieselVM::registerObject(DObject *o) {
    uint32_t id = nextObjectId_++;
    objects_[id] = o;
    return id;
}

void DieselVM::unregisterObject(DObject *o) {
    if (!o) return;
    uint32_t deadId = o->id;
    auto it = objects_.find(deadId);
    if (it != objects_.end() && it->second == o) objects_.erase(it);
    if (activeCamera == deadId) activeCamera = 0;
    if (sceneCamera == deadId) sceneCamera = 0;
    if (closing_) return;
    for (auto &kv : objects_) {
        if (auto *r = dynamic_cast<Renderable *>(kv.second)) {
            if (r->captureTarget == deadId) r->captureTarget = 0;
            if (r->linkParent == deadId) r->linkParent = 0;
            if (r->cameraId == deadId) {
                r->cameraId = 0;
                r->cameraScale = 1;
            }
        }
        if (auto *s = dynamic_cast<SpriteObj *>(kv.second)) {
            if (s->maskSprite == deadId) s->maskSprite = 0;
            if (s->copyTarget == deadId) s->copyTarget = 0;
            if (s->surfaceSource == deadId) s->surfaceSource = 0;
        }
    }
}

void DieselVM::releaseObject(HSQOBJECT &obj) {
    if (obj._type == OT_NULL) return;
    if (!vm_ || closing_) {
        sq_resetobject(&obj);
        return;
    }
    if (collecting_) {
        deferredReleases_.push_back(obj);
        sq_resetobject(&obj);
        return;
    }
    sq_release(vm_, &obj);
    sq_resetobject(&obj);
}

DObject *DieselVM::object(uint32_t id) const {
    auto it = objects_.find(id);
    return it == objects_.end() ? nullptr : it->second;
}

SpriteObj *DieselVM::findRenderTarget(const std::string &name) const {
    if (name.empty()) return nullptr;
    SpriteObj *best = nullptr;
    for (const auto &kv : objects_) {
        auto *s = dynamic_cast<SpriteObj *>(kv.second);
        if (!s || s->kind != SpriteObj::RenderTarget || s->surfaceSource || s->name != name) continue;
        if (!best || (best->disused && !s->disused) || (best->disused == s->disused && s->id > best->id)) best = s;
    }
    return best;
}

SpriteObj *DieselVM::findSurface(const std::string &name) const {
    if (SpriteObj *target = findRenderTarget(name)) return target;
    SpriteObj *best = nullptr;
    for (const auto &kv : objects_) {
        auto *s = dynamic_cast<SpriteObj *>(kv.second);
        if (!s || s->kind != SpriteObj::Screen || s->surfaceSource || name.empty() || s->name != name) continue;
        if (!best || (best->disused && !s->disused) || (best->disused == s->disused && s->id > best->id)) best = s;
    }
    return best;
}

SpriteObj *DieselVM::findNamedSprite(const std::string &name) const {
    if (name.empty()) return nullptr;
    SpriteObj *best = nullptr;
    auto rank = [](const SpriteObj *s) {
        return (s->kind == SpriteObj::Mask || s->kind == SpriteObj::RenderTarget) ? 1 : 0;
    };
    for (const auto &kv : objects_) {
        auto *s = dynamic_cast<SpriteObj *>(kv.second);
        if (!s || s->name != name) continue;
        if (!best) {
            best = s;
            continue;
        }
        if (best->disused != s->disused) {
            if (!s->disused) best = s;
        } else if (rank(s) != rank(best)) {
            if (rank(s) > rank(best)) best = s;
        } else if (s->id > best->id) {
            best = s;
        }
    }
    return best;
}

DObject *DieselVM::findNamedObject(const std::string &name, const char *cls) const {
    if (name.empty()) return nullptr;
    DObject *best = nullptr;
    for (const auto &kv : objects_) {
        DObject *o = kv.second;
        if (!o || o->name != name) continue;
        if (cls && o->className != cls) continue;
        if (!best || (best->disused && !o->disused) || (best->disused == o->disused && o->id > best->id)) best = o;
    }
    return best;
}

// ---------------------------------------------------------------- paths

bool DieselVM::ensureDirectory(const std::string &realPath) const {
    std::string p = realPath;
    for (char &c : p) {
        if (c == '\\') c = '/';
    }
    while (p.size() > 1 && p.back() == '/') p.pop_back();
    if (p.empty() || isDir(p)) return true;
    size_t pos = 0;
    while ((pos = p.find('/', pos + 1)) != std::string::npos) {
        std::string part = p.substr(0, pos);
        if (!part.empty() && !(part.size() == 2 && part[1] == ':') && !isDir(part)) makeDir(part);
    }
    makeDir(p);
    return isDir(p);
}

static std::string resolveRelative(const std::string &rel, bool &escaped) {
    std::vector<std::string> parts;
    size_t i = 0;
    escaped = false;
    while (i <= rel.size()) {
        size_t j = rel.find('/', i);
        if (j == std::string::npos) j = rel.size();
        std::string comp = rel.substr(i, j - i);
        if (comp == "..") {
            if (parts.empty()) escaped = true;
            else parts.pop_back();
        } else if (!comp.empty() && comp != ".") {
            parts.push_back(comp);
        }
        i = j + 1;
    }
    std::string out;
    for (size_t k = 0; k < parts.size(); ++k) {
        if (k) out.push_back('/');
        out += parts[k];
    }
    return out;
}

bool DieselVM::rebaseForeignPath(const std::string &path, std::string &root, std::string &rel) const {
    // The last two folders of a root ("<saves folder>/<game id>/") identify it; one alone could
    // be a common name.
    auto marker = [](const std::string &dir) -> std::string {
        std::string d = dir;
        while (!d.empty() && d.back() == '/') d.pop_back();
        size_t last = d.find_last_of('/');
        if (last == std::string::npos || last == 0) return std::string();
        size_t prev = d.find_last_of('/', last - 1);
        if (prev == std::string::npos) return std::string();
        std::string m = d.substr(prev) + "/";
        return m.size() > 4 ? m : std::string();
    };
    for (const std::string *base : {&tempRoot_, &saveBase_}) {
        std::string m = marker(*base);
        if (m.empty()) continue;
        size_t at = path.rfind(m);
        if (at == std::string::npos) continue;
        root = *base;
        rel = path.substr(at + m.size());
        return true;
    }
    return false;
}

std::string DieselVM::sandboxPath(const std::string &path) const {
    std::string p = path;
    for (char &c : p) {
        if (c == '\\') c = '/';
    }
    if (p.compare(0, 7, "file://") == 0) {
        p = p.substr(7);
        while (p.size() > 1 && p[0] == '/' && p[1] == '/') p.erase(0, 1);
        if (!p.empty() && p[0] == '/') {
            std::string tail = p.substr(1);
            if ((tail.size() > 1 && tail[1] == ':') ||
                (!saveRoot_.empty() && tail.compare(0, saveRoot_.size(), saveRoot_) == 0) ||
                (!tempRoot_.empty() && tail.compare(0, tempRoot_.size(), tempRoot_) == 0) ||
                (!saveBase_.empty() && tail.compare(0, saveBase_.size(), saveBase_) == 0)) {
                p = tail;
            }
        }
    }
    std::string root = saveRoot_;
    std::string rel;
    if (p.compare(0, tempRoot_.size(), tempRoot_) == 0) {
        root = tempRoot_;
        rel = p.substr(tempRoot_.size());
    } else if (p.compare(0, saveRoot_.size(), saveRoot_) == 0) {
        rel = p.substr(saveRoot_.size());
    } else if (p.compare(0, saveBase_.size(), saveBase_) == 0) {
        root = saveBase_;
        rel = p.substr(saveBase_.size());
    } else if (!p.empty() && (p[0] == '/' || (p.size() > 1 && p[1] == ':'))) {
        // An absolute path outside the sandbox. A save keeps the absolute save folder the
        // scripts stored in their globals, and iOS moves the app's data container (its path
        // carries a new identifier) when the app is reinstalled or updated: a path that still
        // runs through this game's own folders is rebased onto the current ones. Anything else
        // stays outside.
        if (!rebaseForeignPath(p, root, rel)) return std::string();
    } else {
        rel = p;
    }
    bool escaped = false;
    std::string clean = resolveRelative(rel, escaped);
    if (escaped || clean.empty()) return escaped ? std::string() : root;
    return root + clean;
}

void DieselVM::setSaveSubfolder(const std::string &requested) {
    std::string p = requested;
    for (char &c : p) {
        if (c == '\\') c = '/';
    }
    // Drop drive letters, environment variables and absolute prefixes: only the relative tail
    // is honoured, always inside this game's save folder.
    std::vector<std::string> keep;
    size_t i = 0;
    while (i <= p.size()) {
        size_t j = p.find('/', i);
        if (j == std::string::npos) j = p.size();
        std::string comp = p.substr(i, j - i);
        bool skip = comp.empty() || comp == "." || comp == ".." || comp.find(':') != std::string::npos ||
                    comp.find('%') != std::string::npos || comp.find('$') != std::string::npos;
        if (!skip) keep.push_back(comp);
        i = j + 1;
    }
    std::string sub;
    for (size_t k = 0; k < keep.size() && k < 4; ++k) sub += keep[k] + "/";
    saveRoot_ = saveBase_ + sub;
    ensureDirectory(saveRoot_);
}

std::string DieselVM::resolveFont(const std::string &name) const {
    if (name.empty()) {
        if (!fonts_.empty()) return fonts_.begin()->second;
        return std::string();
    }
    auto it = fonts_.find(name);
    if (it != fonts_.end()) return it->second;
    for (const auto &kv : fonts_) {
        if (lowerAscii(kv.first) == lowerAscii(name)) return kv.second;
    }
    std::string key = SQPakArchive::normalize(name);
    if (archive_->contains(key)) return key;
    return name;
}

float DieselVM::resolveFontSize(const std::string &name, float fallback) const {
    auto it = fontSizes_.find(name);
    if (it != fontSizes_.end() && it->second > 0) return it->second;
    for (const auto &kv : fontSizes_) {
        if (lowerAscii(kv.first) == lowerAscii(name) && kv.second > 0) return kv.second;
    }
    return fallback;
}

bool DieselVM::saveConfig() const {
    Json j = Json::makeObject();
    for (const auto &kv : config) j.set(kv.first, Json::makeString(kv.second));
    j.set("__masterVolume", Json::makeNumber(masterVolume));
    Json types = Json::makeObject();
    for (const auto &kv : typeVolumes) types.set(std::to_string(kv.first), Json::makeNumber(kv.second));
    j.set("__typeVolumes", types);
    std::string text = j.dump();
    return writeFileSafely(saveRoot_ + "system_config.json", text.data(), text.size());
}

bool DieselVM::loadConfig() {
    std::string path = saveRoot_ + "system_config.json";
    FILE *f = std::fopen(path.c_str(), "rb");
    if (!f) return false;
    std::string text;
    char buf[4096];
    size_t n;
    while ((n = std::fread(buf, 1, sizeof(buf), f)) > 0) text.append(buf, n);
    std::fclose(f);
    Json j;
    if (!Json::parse(text, j, nullptr) || !j.isObject()) return false;
    for (const auto &kv : j.members()) {
        if (kv.first == "__masterVolume") masterVolume = static_cast<float>(kv.second.asNumber(1));
        else if (kv.first == "__typeVolumes") {
            for (const auto &tv : kv.second.members()) typeVolumes[std::atoi(tv.first.c_str())] = static_cast<float>(tv.second.asNumber(1));
        } else {
            config[kv.first] = kv.second.isString() ? kv.second.asString() : kv.second.dump();
        }
    }
    return true;
}

}  // namespace diesel
