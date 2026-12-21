// SerializeRootTable / DeserializeRootTable: full object-graph persistence for Squirrel 2.2.4.
//
// File = four sections, each `tag[5] + u32 length + payload` (little-endian):
//   ROOT\0  u32 magic 'DSV1', u32 version, u32 objectCount, Value root
//   INSC\0  u32 count, Path[count]                  classes used by instances (by path)
//   REFT\0  u32 count, {tag[4], u32 len, payload}[]  every referenced object, index = position
//   INSR\0  u32 count, {u32 object, Value}[]         results of the instances' serialize() hooks
// Value = u8 kind (0 null, 1 i32, 2 f32, 3 bool u8, 4 ref u32). Path = u32 n, {u32 len, bytes}[n].
// REFT tags: STRI string, TABL table, TABI table identified by path (restored in place), ARRY array,
// NTCI native closure by path, CLSI class (INSC index), INST instance, INSI instance identified by
// path (restored in place), INRE reference to a live instance, WEKI weak reference, FUNC function
// prototype bytecode, FNCI prototype identified through a live closure, FNCS prototype of a script
// file (archive key + nested function indices), CLOS closure, CLOI closure by path (version 1 only),
// CLOP closure by path with a full CLOS body, THRD thread/coroutine (idle or suspended, full call
// stack), THRI thread by path.
// CLOP: scenes redefine root functions (Import runs the script again, so ::main changes), and a
// rebooted VM has not imported every scene yet. The live function at the path is reused only when
// its code matches the saved one; otherwise the closure is rebuilt from its prototype (FNCS loads
// the script from the archive without running it).
// Object 0 is always the serialized root object and is restored into the object passed to
// DeserializeRootTable, so cycles back to it keep their identity.
#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <functional>
#include <limits>
#include <memory>
#include <set>
#include <unordered_map>

#include "DieselBind.h"
#include "DieselVM.h"
#include "FileUtil.h"

#include "sqpcheader.h"
#include "sqvm.h"
#include "sqstring.h"
#include "sqtable.h"
#include "sqarray.h"
#include "sqfuncproto.h"
#include "sqclosure.h"
#include "sqclass.h"

namespace diesel {

namespace {

typedef std::vector<std::string> Path;
typedef std::vector<uint8_t> Buf;

constexpr uint32_t kMagic = 0x31565344u;  // "DSV1"
constexpr uint32_t kVersion = 2;  // 2: CLOP and FNCS; version 1 files still load
constexpr size_t kMaxObjects = 4u << 20;

// ------------------------------------------------------------ bytes

void putU8(Buf &b, uint8_t v) { b.push_back(v); }
void putBytes(Buf &b, const void *p, size_t n) {
    const uint8_t *c = static_cast<const uint8_t *>(p);
    b.insert(b.end(), c, c + n);
}
void putU16(Buf &b, uint16_t v) {
    const uint8_t le[2] = {static_cast<uint8_t>(v), static_cast<uint8_t>(v >> 8)};
    putBytes(b, le, 2);
}
void putU32(Buf &b, uint32_t v) {
    const uint8_t le[4] = {static_cast<uint8_t>(v), static_cast<uint8_t>(v >> 8), static_cast<uint8_t>(v >> 16),
                           static_cast<uint8_t>(v >> 24)};
    putBytes(b, le, 4);
}
/// Overwrites the u32 reserved at `at` (counts and lengths known only after writing the contents).
void setU32(Buf &b, size_t at, uint32_t v) {
    for (int i = 0; i < 4; ++i) b[at + static_cast<size_t>(i)] = static_cast<uint8_t>(v >> (8 * i));
}
void putI32(Buf &b, int32_t v) { putU32(b, static_cast<uint32_t>(v)); }
void putF32(Buf &b, float f) {
    uint32_t u;
    std::memcpy(&u, &f, 4);
    putU32(b, u);
}
void putStr(Buf &b, const std::string &s) {
    putU32(b, static_cast<uint32_t>(s.size()));
    putBytes(b, s.data(), s.size());
}
void putPath(Buf &b, const Path &p) {
    putU32(b, static_cast<uint32_t>(p.size()));
    for (const auto &c : p) putStr(b, c);
}

struct Reader {
    const uint8_t *p;
    size_t n;
    size_t pos = 0;
    bool ok = true;
    Reader(const uint8_t *data, size_t size) : p(data), n(size) {}
    bool need(size_t k) {
        if (!ok || pos + k > n) {
            ok = false;
            return false;
        }
        return true;
    }
    uint8_t u8() {
        if (!need(1)) return 0;
        return p[pos++];
    }
    uint16_t u16() {
        if (!need(2)) return 0;
        uint16_t v = static_cast<uint16_t>(p[pos] | (p[pos + 1] << 8));
        pos += 2;
        return v;
    }
    uint32_t u32() {
        if (!need(4)) return 0;
        uint32_t v = static_cast<uint32_t>(p[pos]) | (static_cast<uint32_t>(p[pos + 1]) << 8) |
                     (static_cast<uint32_t>(p[pos + 2]) << 16) | (static_cast<uint32_t>(p[pos + 3]) << 24);
        pos += 4;
        return v;
    }
    int32_t i32() { return static_cast<int32_t>(u32()); }
    float f32() {
        uint32_t u = u32();
        float f;
        std::memcpy(&f, &u, 4);
        return f;
    }
    std::string str() {
        uint32_t len = u32();
        if (!need(len)) return std::string();
        std::string s(reinterpret_cast<const char *>(p + pos), len);
        pos += len;
        return s;
    }
    Path path() {
        Path out;
        uint32_t count = u32();
        if (count > 64) {
            ok = false;
            return out;
        }
        for (uint32_t i = 0; i < count && ok; ++i) out.push_back(str());
        return out;
    }
};

// ------------------------------------------------------------ pointer map

/// Open-addressing map keyed by object address (never null). A save looks up every reference of
/// the object graph; one allocation for the whole map keeps that cheap.
template <class T>
class PtrMap {
public:
    size_t size() const { return count_; }

    const T *find(const void *key) const {
        if (count_ == 0 || !key) return nullptr;
        const size_t mask = slots_.size() - 1;
        for (size_t i = hash(key) & mask; slots_[i].key; i = (i + 1) & mask) {
            if (slots_[i].key == key) return &slots_[i].value;
        }
        return nullptr;
    }

    bool contains(const void *key) const { return find(key) != nullptr; }

    /// Adds `key` unless it is already there. Returns whether it was added.
    bool insert(const void *key, const T &value) {
        if (!key) return false;
        if ((count_ + 1) * 4 > slots_.size() * 3) grow();
        const size_t mask = slots_.size() - 1;
        size_t i = hash(key) & mask;
        for (; slots_[i].key; i = (i + 1) & mask) {
            if (slots_[i].key == key) return false;
        }
        slots_[i].key = key;
        slots_[i].value = value;
        ++count_;
        return true;
    }

private:
    struct Slot {
        const void *key = nullptr;
        T value{};
    };

    static size_t hash(const void *key) {
        uint64_t h = static_cast<uint64_t>(reinterpret_cast<uintptr_t>(key)) * 0x9E3779B97F4A7C15ull;
        return static_cast<size_t>(h ^ (h >> 32));
    }

    void grow() {
        std::vector<Slot> old(slots_.empty() ? 64 : slots_.size() * 2);
        old.swap(slots_);
        const size_t mask = slots_.size() - 1;
        for (const Slot &s : old) {
            if (!s.key) continue;
            size_t i = hash(s.key) & mask;
            while (slots_[i].key) i = (i + 1) & mask;
            slots_[i] = s;
        }
    }

    std::vector<Slot> slots_;
    size_t count_ = 0;
};

// ------------------------------------------------------------ reference table / identity

/// One step of the path from the root table to an object. Paths share their beginnings, so a walk
/// over thousands of objects stores one small node each instead of a list of strings.
struct PathNode {
    const PathNode *parent = nullptr;  // null for the root itself (the empty path)
    SQObjectPtr key;                   // slot or member name; null for an array element
    SQInteger index = 0;               // array element
    int depth = 0;
};

std::string nodeText(const PathNode &n) {
    if (type(n.key) == OT_STRING) return _stringval(n.key);
    return "#" + std::to_string(n.index);
}

void putNodes(Buf &b, const PathNode *n) {
    if (!n->parent) return;
    putNodes(b, n->parent);
    putStr(b, nodeText(*n));
}

void putPath(Buf &b, const PathNode *path) {
    uint32_t count = 0;
    for (const PathNode *n = path; n->parent; n = n->parent) ++count;
    putU32(b, count);
    putNodes(b, path);
}

Path toPath(const PathNode *path) {
    Path out;
    for (const PathNode *n = path; n->parent; n = n->parent) out.push_back(nodeText(*n));
    std::reverse(out.begin(), out.end());
    return out;
}

const void *nativeKey(const SQObjectPtr &o) {
    SQNativeClosure *nc = _nativeclosure(o);
    if (nc->_outervalues.size() != 0) return nullptr;
    return reinterpret_cast<const void *>(nc->_function);
}

/// Paths of the objects a save names instead of copying.
struct Identity {
    struct Entry {
        const void *object;
        const PathNode *path;
        SQFunctionProto *proto;  // closures only
    };
    std::deque<PathNode> nodes;  // stable addresses
    std::vector<Entry> entries;  // nearest to the root first
    PtrMap<const PathNode *> paths;
    // Native closures are also identified by their C function: Squirrel 2.2.4 re-registers the base
    // library (print, suspend, ...) into the shared root table every time a thread is created, so a
    // value captured before the last sq_newthread is a different object with the same function.
    PtrMap<const PathNode *> natives;

    const PathNode *find(const void *object) const {
        const PathNode *const *p = paths.find(object);
        return p ? *p : nullptr;
    }
};

struct RefState {
    /// Snapshot of CreateReferenceTable(root); null while code is identified automatically. A save
    /// in progress shares it, so a script hook may clear the table meanwhile.
    std::shared_ptr<const Identity> snapshot;
    std::set<const void *> ignored;
    std::vector<HSQOBJECT> held;
};

RefState *refState(DieselVM *d, bool create) {
    if (!d->serializerState && create) {
        d->serializerState = new RefState();
        d->serializerCleanup = [](DieselVM *dvm) {
            RefState *s = static_cast<RefState *>(dvm->serializerState);
            if (!s) return;
            for (auto &h : s->held) sq_release(dvm->vm(), &h);
            delete s;
            dvm->serializerState = nullptr;
        };
    }
    return static_cast<RefState *>(d->serializerState);
}

void clearRefState(DieselVM *d) {
    RefState *s = refState(d, false);
    if (!s) return;
    for (auto &h : s->held) sq_release(d->vm(), &h);
    s->held.clear();
    s->snapshot.reset();
    s->ignored.clear();
}

bool isRefType(SQObjectType t) {
    return t == OT_TABLE || t == OT_ARRAY || t == OT_CLOSURE || t == OT_NATIVECLOSURE || t == OT_CLASS ||
           t == OT_INSTANCE || t == OT_THREAD || t == OT_WEAKREF;
}

/// Data members of each class, in the order Squirrel enumerates them. A class table mixes them with
/// its methods (hundreds in script frameworks); instances only need the former.
class ClassFields {
public:
    struct Field {
        SQObjectPtr name;
        SQInteger index;
    };
    const std::vector<Field> &of(SQClass *c) {
        auto it = cache_.find(c);
        if (it != cache_.end()) return it->second;
        std::vector<Field> &fields = cache_[c];
        SQObjectPtr refpos, k, idxv;
        SQInteger idx;
        while ((idx = c->_members->Next(false, refpos, k, idxv)) != -1) {
            refpos = idx;
            if (type(k) == OT_STRING && _isfield(idxv)) fields.push_back({k, static_cast<SQInteger>(_member_idx(idxv))});
        }
        return fields;
    }

private:
    std::unordered_map<SQClass *, std::vector<Field>> cache_;
};

struct IdentityWalk {
    /// False identifies only code: classes, native closures and the closures stored directly in the
    /// root table or in a class (functions and methods). Data tables are walked to find nested
    /// classes but serialized structurally.
    bool everything = false;
    bool natives = false;
    const void *exclude = nullptr;
    std::vector<HSQOBJECT> *hold = nullptr;          // keeps the identified objects alive
    const std::set<const void *> *only = nullptr;    // identify just these and stop once all are found
};

/// Breadth-first walk from `start` recording the first path of every object worth identifying.
void buildIdentity(HSQUIRRELVM v, const SQObjectPtr &start, const IdentityWalk &walk, Identity &out) {
    std::vector<std::pair<SQObjectPtr, const PathNode *>> queue;
    PtrMap<uint8_t> seen;
    ClassFields fields;
    out.nodes.emplace_back();
    const PathNode *origin = &out.nodes.back();
    queue.emplace_back(start, origin);
    seen.insert(_refcounted(start), 1);
    out.paths.insert(_refcounted(start), origin);
    out.entries.push_back({_refcounted(start), origin, nullptr});
    size_t missing = walk.only ? walk.only->size() : 0;
    if (walk.only && walk.only->count(_refcounted(start))) --missing;
    if (walk.only && missing == 0) return;

    auto consider = [&](const SQObjectPtr &val, const PathNode *parent, const SQObjectPtr *name, SQInteger index,
                        bool codeParent) {
        SQObjectType t = type(val);
        if (!isRefType(t) || t == OT_WEAKREF) return;
        const void *key = _refcounted(val);
        if (key == walk.exclude) return;
        const PathNode *path = nullptr;
        auto node = [&]() {
            if (path) return path;
            out.nodes.emplace_back();
            PathNode &n = out.nodes.back();
            n.parent = parent;
            if (name) n.key = *name;
            n.index = index;
            n.depth = parent->depth + 1;
            return path = &n;
        };
        if (walk.natives && t == OT_NATIVECLOSURE) {
            const void *fn = nativeKey(val);
            if (fn && !out.natives.contains(fn)) out.natives.insert(fn, node());
        }
        const bool wanted = walk.only ? walk.only->count(key) != 0
                                      : walk.everything || t == OT_CLASS || t == OT_NATIVECLOSURE ||
                                            (t == OT_CLOSURE && codeParent);
        if (wanted && !out.paths.contains(key)) {
            SQFunctionProto *proto = nullptr;
            if (t == OT_CLOSURE && type(_closure(val)->_function) == OT_FUNCPROTO) proto = _funcproto(_closure(val)->_function);
            out.paths.insert(key, node());
            out.entries.push_back({key, node(), proto});
            if (walk.only) --missing;
            if (walk.hold) {
                HSQOBJECT h;
                h._type = val._type;
                h._unVal = val._unVal;
                sq_addref(v, &h);
                walk.hold->push_back(h);
            }
        }
        const bool container = t == OT_TABLE || t == OT_CLASS || (walk.everything && (t == OT_ARRAY || t == OT_INSTANCE));
        if (container && seen.insert(key, 1) && parent->depth + 1 < 12) queue.emplace_back(val, node());
    };

    for (size_t head = 0; head < queue.size() && head < 200000; ++head) {
        if (walk.only && missing == 0) break;
        SQObjectPtr obj = queue[head].first;
        const PathNode *path = queue[head].second;
        switch (type(obj)) {
            case OT_TABLE: {
                bool isRoot = _refcounted(obj) == _refcounted(start);
                SQObjectPtr refpos, k, val;
                SQInteger idx;
                while ((idx = _table(obj)->Next(true, refpos, k, val)) != -1) {
                    refpos = idx;
                    if (type(k) == OT_STRING) consider(val, path, &k, 0, isRoot);
                }
                break;
            }
            case OT_CLASS: {
                SQClass *c = _class(obj);
                SQObjectPtr refpos, k, idxv;
                SQInteger idx;
                while ((idx = c->_members->Next(false, refpos, k, idxv)) != -1) {
                    refpos = idx;
                    SQObjectPtr val;
                    if (type(k) == OT_STRING && c->Get(k, val)) consider(val, path, &k, 0, true);
                }
                break;
            }
            case OT_ARRAY: {
                SQArray *a = _array(obj);
                for (SQInteger i = 0; i < a->Size(); ++i) consider(a->_values[i], path, nullptr, i, false);
                break;
            }
            case OT_INSTANCE: {
                SQInstance *inst = _instance(obj);
                for (const auto &f : fields.of(inst->_class)) consider(inst->_values[f.index], path, &f.name, 0, false);
                break;
            }
            default: break;
        }
    }
}

SQObjectPtr resolvePath(HSQUIRRELVM v, const Path &path) {
    SQObjectPtr cur = v->_roottable;
    for (const auto &comp : path) {
        SQObjectPtr next;
        bool ok = false;
        if (!comp.empty() && comp[0] == '#' && type(cur) == OT_ARRAY) {
            ok = _array(cur)->Get(std::atoi(comp.c_str() + 1), next);
        } else {
            SQObjectPtr key(SQString::Create(_ss(v), comp.c_str(), static_cast<SQInteger>(comp.size())));
            switch (type(cur)) {
                case OT_TABLE: ok = _table(cur)->Get(key, next); break;
                case OT_CLASS: ok = _class(cur)->Get(key, next); break;
                case OT_INSTANCE: ok = _instance(cur)->Get(key, next); break;
                default: break;
            }
        }
        if (!ok) return SQObjectPtr();
        if (type(next) == OT_WEAKREF) next = _weakref(next)->_obj;
        cur = next;
    }
    return cur;
}

std::string pathText(const Path &path) {
    std::string out;
    for (const auto &c : path) {
        if (!out.empty()) out += ".";
        out += c;
    }
    return out.empty() ? std::string("::") : out;
}

// ------------------------------------------------------------ script prototypes

struct ProtoId {
    std::string file;
    std::vector<uint32_t> path;  // nested function indices from the file's root prototype
};

struct ScriptProtos {
    std::unordered_map<const void *, ProtoId> ids;
    std::unordered_map<std::string, SQObjectPtr> roots;  // latest root prototype of each file (kept alive)
};

ScriptProtos *scriptProtos(DieselVM *d, bool create) {
    if (!d->scriptProtos && create) {
        d->scriptProtos = new ScriptProtos();
        d->scriptProtosCleanup = [](DieselVM *dvm) {
            delete static_cast<ScriptProtos *>(dvm->scriptProtos);
            dvm->scriptProtos = nullptr;
        };
    }
    return static_cast<ScriptProtos *>(d->scriptProtos);
}

void forEachProto(SQFunctionProto *root, const std::function<void(SQFunctionProto *, const std::vector<uint32_t> &)> &fn) {
    std::vector<std::pair<SQFunctionProto *, std::vector<uint32_t>>> stack;
    stack.push_back({root, {}});
    while (!stack.empty()) {
        auto item = std::move(stack.back());
        stack.pop_back();
        fn(item.first, item.second);
        if (item.second.size() >= 64) continue;
        for (SQInteger k = 0; k < item.first->_nfunctions; ++k) {
            if (type(item.first->_functions[k]) != OT_FUNCPROTO) continue;
            auto child = item.second;
            child.push_back(static_cast<uint32_t>(k));
            stack.push_back({_funcproto(item.first->_functions[k]), std::move(child)});
        }
    }
}

/// Same bytecode, literals and nested functions: a saved call frame can resume in either.
bool sameCode(SQFunctionProto *a, SQFunctionProto *b, int depth = 0) {
    if (a == b) return true;
    if (!a || !b || depth > 64) return false;
    if (a->_ninstructions != b->_ninstructions || a->_nliterals != b->_nliterals || a->_nfunctions != b->_nfunctions ||
        a->_nparameters != b->_nparameters || a->_noutervalues != b->_noutervalues || a->_stacksize != b->_stacksize) {
        return false;
    }
    if (std::memcmp(a->_instructions, b->_instructions, sizeof(SQInstruction) * static_cast<size_t>(a->_ninstructions)) != 0) {
        return false;
    }
    for (SQInteger k = 0; k < a->_nliterals; ++k) {
        const SQObjectPtr &x = a->_literals[k];
        const SQObjectPtr &y = b->_literals[k];
        if (type(x) != type(y)) return false;
        if (type(x) == OT_STRING) {
            if (_string(x)->_len != _string(y)->_len ||
                std::memcmp(_stringval(x), _stringval(y), static_cast<size_t>(_string(x)->_len) * sizeof(SQChar)) != 0) {
                return false;
            }
        } else if (type(x) == OT_INTEGER) {
            if (_integer(x) != _integer(y)) return false;
        } else if (type(x) == OT_FLOAT) {
            SQFloat fx = _float(x), fy = _float(y);
            if (std::memcmp(&fx, &fy, sizeof(SQFloat)) != 0) return false;
        }
    }
    for (SQInteger k = 0; k < a->_nfunctions; ++k) {
        if (type(a->_functions[k]) != OT_FUNCPROTO || type(b->_functions[k]) != OT_FUNCPROTO) return false;
        if (!sameCode(_funcproto(a->_functions[k]), _funcproto(b->_functions[k]), depth + 1)) return false;
    }
    return true;
}

// ------------------------------------------------------------ filters

struct Filter {
    int mode = 0;  // 0 none, 1 excluded names, 2 closure(key, value) -> keep?
    PtrMap<uint8_t> names;  // by string object: Squirrel keeps one per distinct text
    std::vector<SQObjectPtr> held;
    SQObjectPtr fn;

    void exclude(HSQUIRRELVM v, const SQChar *name) {
        mode = 1;
        SQObjectPtr s(SQString::Create(_ss(v), name, -1));
        if (names.insert(_string(s), 1)) held.push_back(s);
    }

    /// Slots that belong to the save in progress, not to the game.
    void excludeFileSlots(HSQUIRRELVM v) {
        for (const SQChar *name : {"::SAVEFILE::", "::LOADFILE::", "::FILE_REPLACE::"}) exclude(v, name);
    }

    void load(HSQUIRRELVM v, SQInteger idx) {
        if (idx > sq_gettop(v)) return;
        SQObjectPtr &o = stack_get(v, idx);
        switch (type(o)) {
            case OT_CLOSURE:
            case OT_NATIVECLOSURE:
                mode = 2;
                fn = o;
                break;
            case OT_ARRAY: {
                mode = 1;
                SQArray *a = _array(o);
                for (SQInteger i = 0; i < a->Size(); ++i) {
                    if (type(a->_values[i]) == OT_STRING) exclude(v, _stringval(a->_values[i]));
                }
                break;
            }
            case OT_TABLE: {
                mode = 1;
                SQObjectPtr refpos, k, val;
                SQInteger i;
                while ((i = _table(o)->Next(false, refpos, k, val)) != -1) {
                    refpos = i;
                    if (type(k) == OT_STRING) exclude(v, _stringval(k));
                }
                break;
            }
            case OT_STRING:
                exclude(v, _stringval(o));
                break;
            default: break;
        }
    }

    bool keep(HSQUIRRELVM v, const SQObjectPtr &key, const SQObjectPtr &val) const {
        if (mode == 0) return true;
        if (mode == 1) return !(type(key) == OT_STRING && names.contains(_string(key)));
        SQInteger top = sq_gettop(v);
        v->Push(fn);
        sq_pushroottable(v);
        v->Push(key);
        v->Push(val);
        bool result = true;
        if (SQ_SUCCEEDED(sq_call(v, 3, SQTrue, SQFalse))) {
            SQObjectPtr &r = stack_get(v, -1);
            if (type(r) == OT_BOOL) result = _integer(r) != 0;
            else if (type(r) == OT_INTEGER) result = _integer(r) != 0;
        } else {
            sq_reseterror(v);
        }
        sq_settop(v, top);
        return result;
    }
};

// ------------------------------------------------------------ writer

SQInteger writeToBuf(SQUserPointer up, SQUserPointer data, SQInteger size) {
    Buf *b = static_cast<Buf *>(up);
    putBytes(*b, data, static_cast<size_t>(size));
    return size;
}

struct Writer {
    HSQUIRRELVM v;
    DieselVM *d;
    std::shared_ptr<const Identity> ident;
    const void *rootKey = nullptr;  // object 0 is always written out, even when it has a path
    std::set<const void *> ignored;
    Identity ignoredPaths;
    struct ProtoPath {
        const PathNode *closure;
        std::vector<uint32_t> nested;
    };
    std::unordered_map<const void *, ProtoPath> protoIdent;
    Filter f1, f2;
    ClassFields fields;
    SQObjectPtr serializeKey;
    std::vector<SQObjectPtr> objs;  // by index; keeps every written object alive
    PtrMap<uint32_t> index;
    Buf reft;                       // records of objs, in order
    std::vector<Path> insc;
    PtrMap<uint32_t> inscIndex;
    Buf insr;
    uint32_t insrCount = 0;
    std::set<std::string> warned;
    bool failed = false;

    void warn(const std::string &w) {
        if (warned.insert(w).second) d->log(LogWarning, "SerializeRootTable: " + w);
    }

    const PathNode *pathOf(const void *object) const { return object == rootKey ? nullptr : ident->find(object); }

    uint32_t ref(const SQObjectPtr &o) {
        // Strings too: Squirrel keeps a single object per distinct text.
        const void *key = _refcounted(o);
        if (const uint32_t *known = index.find(key)) return *known;
        uint32_t i = static_cast<uint32_t>(objs.size());
        objs.push_back(o);
        index.insert(key, i);
        if (objs.size() > kMaxObjects) failed = true;
        return i;
    }

    void value(Buf &b, const SQObjectPtr &o) {
        switch (type(o)) {
            case OT_NULL: putU8(b, 0); break;
            case OT_INTEGER: putU8(b, 1); putI32(b, _integer(o)); break;
            case OT_FLOAT: putU8(b, 2); putF32(b, _float(o)); break;
            case OT_BOOL: putU8(b, 3); putU8(b, _integer(o) ? 1 : 0); break;
            case OT_STRING:
            case OT_TABLE:
            case OT_ARRAY:
            case OT_CLOSURE:
            case OT_NATIVECLOSURE:
            case OT_CLASS:
            case OT_INSTANCE:
            case OT_WEAKREF:
            case OT_THREAD:
            case OT_FUNCPROTO:
                putU8(b, 4);
                putU32(b, ref(o));
                break;
            case OT_GENERATOR: warn("los generadores no se pueden guardar (se guardan como null)"); putU8(b, 0); break;
            default: warn("valor no serializable (userdata/userpointer) guardado como null"); putU8(b, 0); break;
        }
    }

    uint32_t classIndex(SQClass *c) {
        if (const uint32_t *known = inscIndex.find(c)) return *known;
        const PathNode *path = pathOf(c);
        if (!path) warn("clase sin ruta en la tabla raíz; sus instancias se restaurarán como null");
        uint32_t i = static_cast<uint32_t>(insc.size());
        insc.push_back(path ? toPath(path) : Path{"\x01missing"});
        inscIndex.insert(c, i);
        return i;
    }

    void tableBody(Buf &b, SQTable *t, bool top) {
        value(b, t->_delegate ? SQObjectPtr(t->_delegate) : SQObjectPtr());
        size_t countAt = b.size();
        putU32(b, 0);
        uint32_t count = 0;
        SQObjectPtr refpos, k, val;
        SQInteger idx;
        while ((idx = t->Next(true, refpos, k, val)) != -1) {
            refpos = idx;
            const Filter &f = top ? f1 : f2;
            if (!f.keep(v, k, val)) continue;
            value(b, k);
            value(b, val);
            ++count;
        }
        setU32(b, countAt, count);
    }

    void instanceFields(Buf &b, SQInstance *inst) {
        size_t countAt = b.size();
        putU32(b, 0);
        uint32_t count = 0;
        for (const auto &f : fields.of(inst->_class)) {
            SQObjectPtr val = inst->_values[f.index];
            if (!f2.keep(v, f.name, val)) continue;
            value(b, f.name);
            value(b, val);
            ++count;
        }
        setU32(b, countAt, count);
    }

    void instanceHook(uint32_t selfIndex, const SQObjectPtr &o) {
        SQObjectPtr method;
        if (!_instance(o)->Get(serializeKey, method)) return;
        if (type(method) != OT_CLOSURE && type(method) != OT_NATIVECLOSURE) return;
        if (type(method) == OT_CLOSURE) {
            SQFunctionProto *fp = _funcproto(_closure(method)->_function);
            if (!fp->_varparams && (fp->_nparameters - fp->_ndefaultparams) > 1) return;
        }
        SQInteger top = sq_gettop(v);
        v->Push(method);
        v->Push(o);
        if (SQ_SUCCEEDED(sq_call(v, 1, SQTrue, SQFalse))) {
            SQObjectPtr result = stack_get(v, -1);
            sq_settop(v, top);
            putU32(insr, selfIndex);
            value(insr, result);
            ++insrCount;
        } else {
            sq_reseterror(v);
            sq_settop(v, top);
            warn("el método serialize() de una instancia falló");
        }
    }

    void closureBody(Buf &b, SQClosure *c) {
        value(b, c->_function);
        SQObjectPtr env;
        if (type(c->_env) == OT_WEAKREF) env = _weakref(c->_env)->_obj;
        value(b, env);
        putU32(b, static_cast<uint32_t>(c->_outervalues.size()));
        for (SQUnsignedInteger k = 0; k < c->_outervalues.size(); ++k) value(b, c->_outervalues[k]);
        putU32(b, static_cast<uint32_t>(c->_defaultparams.size()));
        for (SQUnsignedInteger k = 0; k < c->_defaultparams.size(); ++k) value(b, c->_defaultparams[k]);
    }

    void process(uint32_t i) {
        SQObjectPtr o = objs[i];
        Buf &b = reft;
        const size_t start = b.size();
        b.resize(start + 8);  // tag and length, known at the end
        const char *tag = "NULL";
        switch (type(o)) {
            case OT_STRING:
                tag = "STRI";
                putU32(b, static_cast<uint32_t>(_string(o)->_len));
                putBytes(b, _stringval(o), static_cast<size_t>(_string(o)->_len));
                break;
            case OT_TABLE: {
                const PathNode *path = i != 0 ? pathOf(_refcounted(o)) : nullptr;
                if (path) {
                    tag = "TABI";
                    putPath(b, path);
                    // The root table (empty path) is only referenced; other identified tables are
                    // restored in place so live references to them keep working.
                    bool body = path->parent != nullptr;
                    putU8(b, body ? 1 : 0);
                    if (body) tableBody(b, _table(o), false);
                } else {
                    tag = "TABL";
                    tableBody(b, _table(o), i == 0);
                }
                break;
            }
            case OT_ARRAY: {
                tag = "ARRY";
                SQArray *a = _array(o);
                putU32(b, static_cast<uint32_t>(a->Size()));
                for (SQInteger k = 0; k < a->Size(); ++k) value(b, a->_values[k]);
                break;
            }
            case OT_NATIVECLOSURE: {
                tag = "NTCI";
                const PathNode *path = pathOf(_refcounted(o));
                if (!path) {
                    const PathNode *const *byFunction = ident->natives.find(nativeKey(o));
                    if (byFunction) path = *byFunction;
                }
                if (path) {
                    putPath(b, path);
                } else {
                    warn("función nativa sin ruta: se restaurará como null");
                    putPath(b, Path{"\x01missing"});
                }
                break;
            }
            case OT_CLASS:
                tag = "CLSI";
                putU32(b, classIndex(_class(o)));
                break;
            case OT_INSTANCE: {
                SQInstance *inst = _instance(o);
                if (ignored.count(_refcounted(o))) {
                    const PathNode *path = ignoredPaths.find(_refcounted(o));
                    if (path && path->parent) {
                        tag = "INRE";
                        putPath(b, path);
                    } else {
                        tag = "NULL";
                    }
                    break;
                }
                const PathNode *path = i != 0 ? pathOf(_refcounted(o)) : nullptr;
                if (path) {
                    tag = "INSI";
                    putPath(b, path);
                } else {
                    tag = "INST";
                }
                putU32(b, classIndex(inst->_class));
                instanceFields(b, inst);
                instanceHook(i, o);
                break;
            }
            case OT_WEAKREF:
                tag = "WEKI";
                value(b, _weakref(o)->_obj);
                break;
            case OT_FUNCPROTO: {
                ScriptProtos *sp = scriptProtos(d, false);
                auto s = sp ? sp->ids.find(_refcounted(o)) : std::unordered_map<const void *, ProtoId>::iterator();
                if (sp && s != sp->ids.end()) {
                    // Code of a script file: named by file and position, loadable in a fresh VM.
                    tag = "FNCS";
                    putStr(b, s->second.file);
                    putU32(b, static_cast<uint32_t>(s->second.path.size()));
                    for (uint32_t c : s->second.path) putU32(b, c);
                    putU32(b, static_cast<uint32_t>(_funcproto(o)->_ninstructions));
                    putU32(b, static_cast<uint32_t>(_funcproto(o)->_nliterals));
                    break;
                }
                auto p = protoIdent.find(_refcounted(o));
                if (p != protoIdent.end()) {
                    tag = "FNCI";
                    putPath(b, p->second.closure);
                    putU32(b, static_cast<uint32_t>(p->second.nested.size()));
                    for (uint32_t c : p->second.nested) putU32(b, c);
                } else {
                    tag = "FUNC";
                    Buf code;
                    if (!_funcproto(o)->Save(v, &code, writeToBuf)) warn("no se pudo guardar el bytecode de una función");
                    putU32(b, static_cast<uint32_t>(code.size()));
                    putBytes(b, code.data(), code.size());
                }
                break;
            }
            case OT_CLOSURE: {
                SQClosure *clo = _closure(o);
                const PathNode *path = pathOf(_refcounted(o));
                const bool stateless = clo->_outervalues.size() == 0 && type(clo->_env) == OT_NULL;
                if (path && stateless) {
                    // The path alone is not enough: Import redefines root functions per scene.
                    tag = "CLOP";
                    putPath(b, path);
                } else {
                    tag = "CLOS";
                }
                closureBody(b, clo);
                break;
            }
            case OT_THREAD: {
                if (const PathNode *path = pathOf(_refcounted(o))) {
                    tag = "THRI";
                    putPath(b, path);
                    break;
                }
                tag = "THRD";
                writeThread(b, _thread(o));
                break;
            }
            default: break;
        }
        std::memcpy(&b[start], tag, 4);
        setU32(b, start + 4, static_cast<uint32_t>(b.size() - start - 8));
    }

    void writeThread(Buf &b, SQVM *t) {
        SQInteger state = sq_getvmstate(t);
        bool resumable = state == SQ_VMSTATE_SUSPENDED;
        if (resumable) {
            for (SQInteger k = 0; k < t->_callsstacksize; ++k) {
                const SQVM::CallInfo &ci = t->_callsstack[k];
                if (type(ci._closure) != OT_CLOSURE || ci._generator) resumable = false;
            }
        }
        if (state == SQ_VMSTATE_RUNNING || (state == SQ_VMSTATE_SUSPENDED && !resumable)) {
            warn("una corrutina en ejecución no se puede guardar; se restaurará terminada");
            putU8(b, 2);
            value(b, t->_top >= 1 ? t->_stack[0] : SQObjectPtr());
            return;
        }
        if (state == SQ_VMSTATE_IDLE) {
            putU8(b, 0);
            value(b, t->_top >= 1 ? t->_stack[0] : SQObjectPtr());
            return;
        }
        putU8(b, 1);
        value(b, t->_stack[0]);
        putU32(b, static_cast<uint32_t>(t->_top));
        putU32(b, static_cast<uint32_t>(t->_stackbase));
        for (SQInteger k = 0; k < t->_top; ++k) value(b, t->_stack[k]);
        putU32(b, static_cast<uint32_t>(t->_vargsstack.size()));
        for (SQUnsignedInteger k = 0; k < t->_vargsstack.size(); ++k) value(b, t->_vargsstack[k]);
        SQInteger frames = t->_callsstacksize;
        putU32(b, static_cast<uint32_t>(frames));
        for (SQInteger k = 0; k < frames; ++k) {
            const SQVM::CallInfo &ci = t->_callsstack[k];
            SQFunctionProto *proto = _funcproto(_closure(ci._closure)->_function);
            value(b, ci._closure);
            putU32(b, static_cast<uint32_t>(ci._ip - proto->_instructions));
            putI32(b, ci._etraps);
            putI32(b, ci._prevstkbase);
            putI32(b, ci._prevtop);
            putI32(b, ci._target);
            putI32(b, ci._ncalls);
            putU8(b, ci._root ? 1 : 0);
            putU16(b, ci._vargs.size);
            putU16(b, ci._vargs.base);
        }
        // Exception traps belong to frames from the top down, ci._etraps each.
        SQInteger ntraps = static_cast<SQInteger>(t->_etraps.size());
        std::vector<SQInteger> owner(static_cast<size_t>(ntraps), 0);
        SQInteger next = ntraps - 1;
        for (SQInteger f = frames - 1; f >= 0 && next >= 0; --f) {
            for (SQInt32 c = 0; c < t->_callsstack[f]._etraps && next >= 0; ++c) owner[static_cast<size_t>(next--)] = f;
        }
        putU32(b, static_cast<uint32_t>(ntraps));
        for (SQInteger k = 0; k < ntraps; ++k) {
            const SQExceptionTrap &et = t->_etraps[k];
            SQInteger f = owner[static_cast<size_t>(k)];
            SQFunctionProto *proto = _funcproto(_closure(t->_callsstack[f]._closure)->_function);
            putI32(b, et._stackbase);
            putI32(b, et._stacksize);
            putU32(b, static_cast<uint32_t>(f));
            putU32(b, static_cast<uint32_t>(et._ip - proto->_instructions));
            putI32(b, et._extarget);
        }
        putI32(b, t->_suspended_target);
        putU8(b, t->_suspended_root ? 1 : 0);
        putI32(b, t->_suspended_traps);
        putU16(b, t->_suspend_varargs.size);
        putU16(b, t->_suspend_varargs.base);
    }

    /// Prototypes reachable from identified closures are referenced instead of copied. Those of
    /// script files are left out: a save names them by file (FNCS).
    void collectProtos() {
        ScriptProtos *scripts = scriptProtos(d, false);
        const bool snapshot = refState(d, false) && refState(d, false)->snapshot;
        std::vector<std::pair<SQFunctionProto *, ProtoPath>> stack;
        for (const auto &e : ident->entries) {
            if (!e.proto || e.object == rootKey || (scripts && scripts->ids.count(e.proto))) continue;
            // An older snapshot can name a closure the scripts have replaced since.
            if (snapshot) {
                SQObjectPtr current = resolvePath(v, toPath(e.path));
                if (type(current) != OT_CLOSURE || _refcounted(current) != e.object) continue;
            }
            stack.push_back({e.proto, {e.path, {}}});
            while (!stack.empty()) {
                auto item = std::move(stack.back());
                stack.pop_back();
                SQFunctionProto *proto = item.first;
                if (protoIdent.count(proto)) continue;
                for (SQInteger k = 0; k < proto->_nfunctions; ++k) {
                    if (type(proto->_functions[k]) != OT_FUNCPROTO) continue;
                    ProtoPath child = item.second;
                    child.nested.push_back(static_cast<uint32_t>(k));
                    stack.push_back({_funcproto(proto->_functions[k]), std::move(child)});
                }
                protoIdent.emplace(proto, std::move(item.second));
            }
        }
    }
};

// ------------------------------------------------------------ reader

struct ParsedEntry {
    char tag[4];
    const uint8_t *data;
    size_t size;
};

struct Loader {
    HSQUIRRELVM v;
    DieselVM *d;
    std::vector<Path> insc;
    std::vector<ParsedEntry> entries;
    std::vector<std::pair<uint32_t, std::pair<const uint8_t *, size_t>>> insr;
    std::vector<SQObjectPtr> objs;
    std::vector<SQObjectPtr> classes;
    Filter f1, f2;
    SQObjectPtr target;  // object 0 is restored into it
    SQObjectPtr callback;
    const uint8_t *rootValue = nullptr;
    size_t rootValueSize = 0;
    std::set<std::string> warned;
    std::vector<SQObjectPtr> live;   // CLOP: the function currently at the saved path
    std::vector<uint8_t> rebuilt;     // CLOS / CLOP: closure created here, needs its body
    std::set<std::string> missingScripts;
    std::vector<std::string> excludedGone;  // INRE paths with no live object (restored as null)
    std::set<uint32_t> inreIds;             // native IDs of live objects preserved through INRE
    std::string why;                  // detail of the first invalid record

    void warn(const std::string &w) {
        if (warned.insert(w).second) d->log(LogWarning, "DeserializeRootTable: " + w);
    }

    bool tagIs(const ParsedEntry &e, const char *t) const { return std::memcmp(e.tag, t, 4) == 0; }

    SQObjectPtr readValue(Reader &r, uint32_t *refIndex = nullptr) {
        uint8_t k = r.u8();
        switch (k) {
            case 0: return SQObjectPtr();
            case 1: return SQObjectPtr(static_cast<SQInteger>(r.i32()));
            case 2: return SQObjectPtr(r.f32());
            case 3: return SQObjectPtr(r.u8() != 0);
            case 4: {
                uint32_t i = r.u32();
                if (i >= objs.size()) {
                    r.ok = false;
                    return SQObjectPtr();
                }
                if (refIndex) *refIndex = i;
                return objs[i];
            }
            default: r.ok = false; return SQObjectPtr();
        }
    }

    // The scheduler survives a stream load. Replacing a root controller leaves its active
    // methods waiting on the old 'this'. Bind before closures, weak refs and fields use objs.
    void bindTaskReceivers() {
        if (type(target) != OT_TABLE || _table(target) != _table(v->_roottable) ||
            entries.empty() || !tagIs(entries[0], "TABL")) return;
        std::set<SQInstance *> receivers;
        for (auto *t : d->activeTaskThreads()) {
            SQInteger base = t->_stackbase;
            for (SQInteger f = t->_callsstacksize - 1; f >= 0 && base >= 0 && base < t->_top; --f) {
                const auto &frame = t->_callsstack[f];
                const auto &self = t->_stack[base];
                if (type(frame._closure) == OT_CLOSURE && type(self) == OT_INSTANCE &&
                    !_instance(self)->_userpointer && !_instance(self)->_class->_typetag) {
                    receivers.insert(_instance(self));
                }
                base -= frame._prevstkbase;
            }
        }
        if (receivers.empty()) return;
        Reader r(entries[0].data, entries[0].size);
        readValue(r);  // delegate
        uint32_t count = r.u32();
        std::set<uint32_t> bound;
        for (uint32_t j = 0; j < count && r.ok && !receivers.empty(); ++j) {
            SQObjectPtr key = readValue(r), current;
            uint32_t index = 0;
            SQObjectPtr saved = readValue(r, &index);
            if (type(key) != OT_STRING || type(saved) != OT_INSTANCE || !tagIs(entries[index], "INST") ||
                !f1.keep(v, key, saved) || !_table(target)->Get(key, current) || type(current) != OT_INSTANCE ||
                _instance(current)->_class != _instance(saved)->_class || !receivers.count(_instance(current)) ||
                !bound.insert(index).second) continue;
            objs[index] = current;
            receivers.erase(_instance(current));
        }
    }

    bool parse(const uint8_t *fileData, size_t fileSize, size_t *consumed = nullptr) {
        Reader r(fileData, fileSize);
        const char *order[] = {"ROOT", "INSC", "REFT", "INSR"};
        for (int s = 0; s < 4; ++s) {
            if (!r.need(5) || std::memcmp(fileData + r.pos, order[s], 4) != 0 || fileData[r.pos + 4] != 0) return false;
            r.pos += 5;
            uint32_t len = r.u32();
            if (!r.need(len)) return false;
            Reader sec(fileData + r.pos, len);
            const uint8_t *base = fileData + r.pos;
            r.pos += len;
            if (s == 0) {
                if (sec.u32() != kMagic) return false;
                uint32_t version = sec.u32();
                if (version < 1 || version > kVersion) return false;
                uint32_t count = sec.u32();
                if (count > kMaxObjects) return false;
                objs.resize(count);
                rootValue = base + sec.pos;
                rootValueSize = len - sec.pos;
            } else if (s == 1) {
                uint32_t n = sec.u32();
                if (n > kMaxObjects) return false;
                for (uint32_t i = 0; i < n && sec.ok; ++i) insc.push_back(sec.path());
                if (!sec.ok) return false;
            } else if (s == 2) {
                uint32_t n = sec.u32();
                if (n != objs.size()) return false;
                live.assign(n, SQObjectPtr());
                rebuilt.assign(n, 0);
                for (uint32_t i = 0; i < n; ++i) {
                    if (!sec.need(8)) return false;
                    ParsedEntry e;
                    std::memcpy(e.tag, base + sec.pos, 4);
                    sec.pos += 4;
                    uint32_t elen = sec.u32();
                    if (!sec.need(elen)) return false;
                    e.data = base + sec.pos;
                    e.size = elen;
                    sec.pos += elen;
                    entries.push_back(e);
                }
            } else {
                uint32_t n = sec.u32();
                for (uint32_t i = 0; i < n && sec.ok; ++i) {
                    uint32_t obj = sec.u32();
                    size_t start = sec.pos;
                    // a Value is 1..5 bytes
                    uint8_t k = sec.u8();
                    if (k == 1 || k == 2 || k == 4) sec.u32();
                    else if (k == 3) sec.u8();
                    if (!sec.ok || obj >= objs.size()) return false;
                    insr.push_back({obj, {base + start, sec.pos - start}});
                }
                if (!sec.ok) return false;
            }
        }
        if (consumed) *consumed = r.pos;
        return true;
    }

    SQObjectPtr classAt(uint32_t i) {
        if (i >= classes.size()) return SQObjectPtr();
        return classes[i];
    }

    /// Prototype `idx` inside the script `file`, loading the script (without running it) if this VM
    /// has not loaded it yet.
    SQObjectPtr scriptProto(const std::string &file, const std::vector<uint32_t> &idx, uint32_t ninstr, uint32_t nlit) {
        ScriptProtos *sp = scriptProtos(d, true);
        std::string key = d->resolveScriptPath(file);
        auto it = sp->roots.find(key);
        if (it == sp->roots.end()) {
            if (missingScripts.count(key)) return SQObjectPtr();
            SQInteger top = sq_gettop(v);
            std::string err;
            bool ok = d->loadScript(v, key, &err);
            sq_settop(v, top);
            it = sp->roots.find(key);
            if (!ok || it == sp->roots.end()) {
                missingScripts.insert(key);
                warn("no se pudo cargar el script de una función guardada: " + key + (err.empty() ? "" : " (" + err + ")"));
                return SQObjectPtr();
            }
        }
        SQFunctionProto *f = _funcproto(it->second);
        for (uint32_t c : idx) {
            if (c >= static_cast<uint32_t>(f->_nfunctions) || type(f->_functions[c]) != OT_FUNCPROTO) {
                warn("función guardada no encontrada en " + key);
                return SQObjectPtr();
            }
            f = _funcproto(f->_functions[c]);
        }
        if (static_cast<uint32_t>(f->_ninstructions) != ninstr || static_cast<uint32_t>(f->_nliterals) != nlit) {
            warn("el script cambió desde que se guardó la partida: " + key);
            return SQObjectPtr();
        }
        return SQObjectPtr(f);
    }

    SQObjectPtr newInstance(const SQObjectPtr &cls) {
        if (type(cls) != OT_CLASS) return SQObjectPtr();
        return SQObjectPtr(_class(cls)->CreateInstance());
    }

    // Pass 1: everything that does not need other objects.
    void create(uint32_t i) {
        const ParsedEntry &e = entries[i];
        Reader r(e.data, e.size);
        if (tagIs(e, "STRI")) {
            uint32_t len = r.u32();
            if (r.need(len)) objs[i] = SQString::Create(_ss(v), reinterpret_cast<const SQChar *>(e.data + 4), static_cast<SQInteger>(len));
        } else if (tagIs(e, "TABL")) {
            objs[i] = (i == 0 && type(target) == OT_TABLE) ? target : SQObjectPtr(SQTable::Create(_ss(v), 0));
        } else if (tagIs(e, "TABI")) {
            SQObjectPtr live = resolvePath(v, r.path());
            objs[i] = type(live) == OT_TABLE ? live : SQObjectPtr(SQTable::Create(_ss(v), 0));
        } else if (tagIs(e, "ARRY")) {
            objs[i] = SQArray::Create(_ss(v), 0);
        } else if (tagIs(e, "INRE")) {
            // An instance the script excluded from the save (CreateReferenceTable's ignore list) is
            // linked again to the live object at the same path. Transient ones, such as the process
            // that performed the save, do not exist while loading: they come back as null, which is
            // what the save asked for, and the script framework purges those entries afterwards.
            Path path = r.path();
            objs[i] = resolvePath(v, path);
            if (type(objs[i]) == OT_NULL) {
                excludedGone.push_back(pathText(path));
            } else if (type(objs[i]) == OT_INSTANCE && _instance(objs[i])->_userpointer) {
                v->Push(objs[i]);
                if (DObject *o = objectAt(v, -1)) inreIds.insert(o->id);
                v->Pop(1);
            }
        } else if (tagIs(e, "NTCI") || tagIs(e, "CLOI") || tagIs(e, "THRI")) {
            Path path = r.path();
            objs[i] = resolvePath(v, path);
            if (type(objs[i]) == OT_NULL) warn("ruta no encontrada al restaurar una referencia: " + pathText(path));
        } else if (tagIs(e, "CLOP")) {
            live[i] = resolvePath(v, r.path());  // decided in pass 2, once prototypes exist
        } else if (tagIs(e, "FNCS")) {
            std::string file = r.str();
            uint32_t n = r.u32();
            std::vector<uint32_t> idx;
            for (uint32_t k = 0; k < n && k < 64 && r.ok; ++k) idx.push_back(r.u32());
            uint32_t ninstr = r.u32(), nlit = r.u32();
            if (r.ok && n < 64) objs[i] = scriptProto(file, idx, ninstr, nlit);
        } else if (tagIs(e, "CLSI")) {
            objs[i] = classAt(r.u32());
        } else if (tagIs(e, "INST")) {
            if (i == 0 && type(target) == OT_INSTANCE) objs[i] = target;
            else objs[i] = newInstance(classAt(r.u32()));
        } else if (tagIs(e, "INSI")) {
            SQObjectPtr live = resolvePath(v, r.path());
            uint32_t ci = r.u32();
            objs[i] = type(live) == OT_INSTANCE ? live : newInstance(classAt(ci));
        } else if (tagIs(e, "FUNC")) {
            uint32_t len = r.u32();
            if (r.need(len)) {
                struct Cursor {
                    const uint8_t *p;
                    size_t left;
                } cur{e.data + 4, len};
                SQObjectPtr proto;
                auto readFn = [](SQUserPointer up, SQUserPointer dest, SQInteger size) -> SQInteger {
                    Cursor *c = static_cast<Cursor *>(up);
                    if (size < 0 || static_cast<size_t>(size) > c->left) return -1;
                    std::memcpy(dest, c->p, static_cast<size_t>(size));
                    c->p += size;
                    c->left -= static_cast<size_t>(size);
                    return size;
                };
                if (SQFunctionProto::Load(v, &cur, readFn, proto)) objs[i] = proto;
                else warn("bytecode de función inválido");
            }
        } else if (tagIs(e, "THRD")) {
            uint8_t state = r.u8();
            if (state == 0 || state == 1) {
                sq_newthread(d->vm(), 64);
                objs[i] = stack_get(d->vm(), -1);
                sq_pop(d->vm(), 1);
            }
        } else if (tagIs(e, "FNCI")) {
            SQObjectPtr clo = resolvePath(v, r.path());
            uint32_t n = r.u32();
            if (type(clo) == OT_CLOSURE && n < 64) {
                SQFunctionProto *f = _funcproto(_closure(clo)->_function);
                bool ok = true;
                for (uint32_t k = 0; k < n && ok; ++k) {
                    uint32_t c = r.u32();
                    if (c < static_cast<uint32_t>(f->_nfunctions)) f = _funcproto(f->_functions[c]);
                    else ok = false;
                }
                if (ok && r.ok) objs[i] = SQObjectPtr(f);
            }
            if (type(objs[i]) == OT_NULL) warn("función identificada no encontrada");
        }
    }

    // Pass 2: closures (need their prototypes).
    void createClosure(uint32_t i) {
        const ParsedEntry &e = entries[i];
        bool byPath = tagIs(e, "CLOP");
        if (!byPath && !tagIs(e, "CLOS")) return;
        Reader r(e.data, e.size);
        Path path;
        if (byPath) path = r.path();
        SQObjectPtr proto = readValue(r);
        uint8_t envTag = r.u8();
        if (envTag == 1 || envTag == 2 || envTag == 4) r.u32();
        else if (envTag == 3) r.u8();
        uint32_t savedOuters = r.u32();
        if (byPath && type(live[i]) == OT_CLOSURE && envTag == 0 && savedOuters == 0) {
            SQClosure *lc = _closure(live[i]);
            // The function at the path is stateless and matches the saved code: keep its identity.
            if (lc->_outervalues.size() == 0 && type(lc->_env) == OT_NULL &&
                (type(proto) != OT_FUNCPROTO || sameCode(_funcproto(lc->_function), _funcproto(proto)))) {
                objs[i] = live[i];
                live[i].Null();
                return;
            }
        }
        live[i].Null();
        if (type(proto) != OT_FUNCPROTO) {
            warn(byPath ? "función no encontrada al restaurar: " + pathText(path) : std::string("closure sin prototipo"));
            return;
        }
        objs[i] = SQClosure::Create(_ss(v), _funcproto(proto));
        rebuilt[i] = 1;
    }

    // Pass 3: weak references (every target exists now).
    bool createLate(uint32_t i) {
        const ParsedEntry &e = entries[i];
        Reader r(e.data, e.size);
        if (tagIs(e, "WEKI")) {
            SQObjectPtr t = readValue(r);
            if (ISREFCOUNTED(type(t))) objs[i] = _refcounted(t)->GetWeakRef(type(t));
            return r.ok;
        }
        return true;
    }

    bool fillThread(uint32_t i, Reader &r) {
        uint8_t state = r.u8();
        SQObjectPtr func = readValue(r);
        if (!r.ok) return false;
        if (state == 2 || type(objs[i]) != OT_THREAD) return true;  // was running: restored as null
        SQVM *t = _thread(objs[i]);
        if (state == 0) {
            if (type(func) != OT_NULL) t->Push(func);
            return true;
        }
        uint32_t top = r.u32(), base = r.u32();
        if (!r.ok || top > (1u << 20) || base > top) {
            why = "pila inválida";
            return false;
        }
        if (t->_stack.size() < top + 64) t->_stack.resize(top + 64);
        for (uint32_t k = 0; k < top; ++k) t->_stack[k] = readValue(r);
        t->_top = static_cast<SQInteger>(top);
        t->_stackbase = static_cast<SQInteger>(base);
        uint32_t nv = r.u32();
        if (nv > (1u << 16)) {
            why = "argumentos variables inválidos";
            return false;
        }
        for (uint32_t k = 0; k < nv; ++k) t->_vargsstack.push_back(readValue(r));
        uint32_t frames = r.u32();
        if (!r.ok || frames == 0 || frames > 4096) {
            why = "pila de llamadas inválida";
            return false;
        }
        while (t->_alloccallsstacksize < static_cast<SQInteger>(frames)) t->GrowCallStack();
        std::vector<SQFunctionProto *> protos;
        for (uint32_t k = 0; k < frames; ++k) {
            SQObjectPtr clo = readValue(r);
            uint32_t ip = r.u32();
            SQVM::CallInfo &ci = t->_callsstack[k];
            ci._etraps = r.i32();
            ci._prevstkbase = r.i32();
            ci._prevtop = r.i32();
            ci._target = r.i32();
            ci._ncalls = r.i32();
            ci._root = r.u8() ? SQTrue : SQFalse;
            ci._vargs.size = r.u16();
            ci._vargs.base = r.u16();
            if (!r.ok || type(clo) != OT_CLOSURE) {
                why = "marco " + std::to_string(k) + " sin función (el script que la define no se encontró)";
                return false;
            }
            SQFunctionProto *proto = _funcproto(_closure(clo)->_function);
            if (ip >= static_cast<uint32_t>(proto->_ninstructions)) {
                why = "marco " + std::to_string(k) + ": la función ya no coincide con la guardada";
                return false;
            }
            ci._closure = clo;
            ci._ip = proto->_instructions + ip;
            ci._literals = proto->_literals;
            ci._generator = NULL;
            protos.push_back(proto);
        }
        t->_callsstacksize = static_cast<SQInteger>(frames);
        t->ci = &t->_callsstack[frames - 1];
        uint32_t ntraps = r.u32();
        if (ntraps > 4096) return false;
        for (uint32_t k = 0; k < ntraps; ++k) {
            SQInteger sb = r.i32(), ss = r.i32();
            uint32_t f = r.u32(), ip = r.u32();
            SQInteger ex = r.i32();
            if (!r.ok || f >= frames || ip >= static_cast<uint32_t>(protos[f]->_ninstructions)) {
                why = "bloque try/catch inválido";
                return false;
            }
            t->_etraps.push_back(SQExceptionTrap(ss, sb, protos[f]->_instructions + ip, ex));
        }
        t->_suspended_target = r.i32();
        t->_suspended_root = r.u8() ? SQTrue : SQFalse;
        t->_suspended_traps = r.i32();
        t->_suspend_varargs.size = r.u16();
        t->_suspend_varargs.base = r.u16();
        t->_suspended = SQTrue;
        if (!r.ok) why = "registro truncado";
        return r.ok;
    }

    bool keepTop(const SQObjectPtr &k, const SQObjectPtr &val) {
        if (!f1.keep(v, k, val)) return false;
        if (type(callback) == OT_CLOSURE || type(callback) == OT_NATIVECLOSURE) {
            SQInteger top = sq_gettop(v);
            v->Push(callback);
            sq_pushroottable(v);
            v->Push(k);
            v->Push(val);
            bool keep = true;
            if (SQ_SUCCEEDED(sq_call(v, 3, SQTrue, SQFalse))) {
                SQObjectPtr &res = stack_get(v, -1);
                if (type(res) == OT_BOOL && !_integer(res)) keep = false;
            } else {
                sq_reseterror(v);
            }
            sq_settop(v, top);
            return keep;
        }
        return true;
    }

    // Pass 4: contents.
    bool fill(uint32_t i) {
        const ParsedEntry &e = entries[i];
        Reader r(e.data, e.size);
        SQObjectPtr &o = objs[i];
        bool tabi = tagIs(e, "TABI");
        if (tagIs(e, "TABL") || tabi) {
            if (tabi) {
                r.path();
                if (r.u8() == 0) return r.ok;
            }
            SQObjectPtr del = readValue(r);
            uint32_t n = r.u32();
            if (!r.ok || type(o) != OT_TABLE) return r.ok;
            for (uint32_t k = 0; k < n && r.ok; ++k) {
                SQObjectPtr key = readValue(r);
                SQObjectPtr val = readValue(r);
                if (type(key) == OT_NULL) continue;
                if (i == 0 ? !keepTop(key, val) : !f2.keep(v, key, val)) continue;
                _table(o)->NewSlot(key, val);
            }
            if (type(del) == OT_TABLE) _table(o)->SetDelegate(_table(del));
            return r.ok;
        }
        if (tagIs(e, "ARRY")) {
            uint32_t n = r.u32();
            if (n > (16u << 20)) return false;
            if (type(o) != OT_ARRAY) return r.ok;
            for (uint32_t k = 0; k < n && r.ok; ++k) _array(o)->Append(readValue(r));
            return r.ok;
        }
        bool insi = tagIs(e, "INSI");
        if (tagIs(e, "INST") || insi) {
            if (insi) r.path();
            r.u32();
            uint32_t n = r.u32();
            for (uint32_t k = 0; k < n && r.ok; ++k) {
                SQObjectPtr key = readValue(r);
                SQObjectPtr val = readValue(r);
                if (type(o) != OT_INSTANCE || type(key) != OT_STRING) continue;
                if (i == 0 ? !keepTop(key, val) : !f2.keep(v, key, val)) continue;
                if (!_instance(o)->Set(key, val)) warn(std::string("campo desconocido al restaurar: ") + _stringval(key));
            }
            return r.ok;
        }
        if (tagIs(e, "THRD")) return fillThread(i, r);
        bool clop = tagIs(e, "CLOP");
        if (tagIs(e, "CLOS") || clop) {
            if (clop) {
                r.path();
                if (!rebuilt[i]) return r.ok;  // the live function was reused as is
            }
            readValue(r);  // prototype
            SQObjectPtr env = readValue(r);
            uint32_t no = r.u32();
            if (no > 4096) return false;
            std::vector<SQObjectPtr> outers;
            for (uint32_t k = 0; k < no && r.ok; ++k) outers.push_back(readValue(r));
            uint32_t nd = r.u32();
            if (nd > 4096) return false;
            std::vector<SQObjectPtr> defs;
            for (uint32_t k = 0; k < nd && r.ok; ++k) defs.push_back(readValue(r));
            if (type(o) != OT_CLOSURE) return r.ok;
            SQClosure *c = _closure(o);
            for (auto &x : outers) c->_outervalues.push_back(x);
            for (auto &x : defs) c->_defaultparams.push_back(x);
            if (ISREFCOUNTED(type(env))) c->_env = _refcounted(env)->GetWeakRef(type(env));
            return r.ok;
        }
        return true;
    }

    // After a load the framework replays every object's last transition and seeks it with
    // m_LastActionInfo.transition.transition_timer, a slot the reference engine's reset callback
    // writes while loading (this serializer restores native state instead of running that
    // callback). Without it the replay throws and stops the script that called the load. The
    // native timer is already restored here, so hand it to the script table.
    void restoreTransitionTimers() {
        SQObjectPtr infoKey(SQString::Create(_ss(v), "m_LastActionInfo", -1));
        SQObjectPtr transKey(SQString::Create(_ss(v), "transition", -1));
        SQObjectPtr timerKey(SQString::Create(_ss(v), "transition_timer", -1));
        SQObjectPtr spriteKey(SQString::Create(_ss(v), "m_Sprite", -1));
        for (const auto &o : objs) {
            if (type(o) != OT_INSTANCE) continue;
            SQObjectPtr info, trans, sprite, existing;
            if (!_instance(o)->Get(infoKey, info) || type(info) != OT_TABLE) continue;
            if (!_table(info)->Get(transKey, trans) || type(trans) != OT_TABLE) continue;
            if (_table(trans)->Get(timerKey, existing)) continue;
            double elapsed = 0;
            if (_instance(o)->Get(spriteKey, sprite) && type(sprite) == OT_INSTANCE) {
                v->Push(sprite);
                if (auto *sp = dynamic_cast<SpriteObj *>(objectAt(v, -1))) elapsed = sp->transitionTw.elapsed;
                v->Pop(1);
            }
            _table(trans)->NewSlot(timerKey, SQObjectPtr(static_cast<SQInteger>(elapsed)));
        }
    }

    void runHooks() {
        SQObjectPtr key(SQString::Create(_ss(v), "deserialize", -1));
        SQObjectPtr targetKey(SQString::Create(_ss(v), "renderTargetId", -1));
        SQObjectPtr spriteKey(SQString::Create(_ss(v), "savedSpriteId", -1));
        SQObjectPtr parentKey(SQString::Create(_ss(v), "captureTarget", -1));
        SQObjectPtr renderKey(SQString::Create(_ss(v), "savedRenderableId", -1));
        SQObjectPtr cameraKey(SQString::Create(_ss(v), "savedCameraId", -1));
        std::unordered_map<uint32_t, uint32_t> targets;
        std::unordered_map<uint32_t, uint32_t> sprites;
        std::unordered_map<uint32_t, uint32_t> transforms;
        std::unordered_map<uint32_t, uint32_t> cameras;
        struct TransformLink { uint32_t owner, parent, camera; };
        std::vector<TransformLink> transformLinks;
        std::vector<uint32_t> linked;
        for (auto &item : insr) {
            SQObjectPtr inst = objs[item.first];
            if (type(inst) != OT_INSTANCE) continue;
            Reader r(item.second.first, item.second.second);
            SQObjectPtr data = readValue(r);
            SQObjectPtr method;
            if (!_instance(inst)->Get(key, method)) continue;
            if (type(method) != OT_CLOSURE && type(method) != OT_NATIVECLOSURE) continue;
            SQInteger top = sq_gettop(v);
            v->Push(method);
            v->Push(inst);
            v->Push(data);
            if (SQ_FAILED(sq_call(v, 2, SQFalse, SQFalse))) {
                sq_reseterror(v);
                warn("el método deserialize() de una instancia falló");
            } else if (type(data) == OT_TABLE && _instance(inst)->_userpointer) {
                SQObjectPtr saved;
                if (_table(data)->Get(cameraKey, saved) && type(saved) == OT_INTEGER) {
                    v->Push(inst);
                    if (auto *cam = dynamic_cast<CameraObj *>(objectAt(v, -1))) {
                        cameras[static_cast<uint32_t>(_integer(saved))] = cam->id;
                    }
                } else if (_table(data)->Get(parentKey, saved)) {
                    v->Push(inst);
                    if (auto *r = dynamic_cast<Renderable *>(objectAt(v, -1))) {
                        if (_table(data)->Get(renderKey, saved) && type(saved) == OT_INTEGER) {
                            transforms[static_cast<uint32_t>(_integer(saved))] = r->id;
                        }
                        if (r->linkParent || r->cameraId) {
                            transformLinks.push_back({r->id, r->linkParent, r->cameraId});
                            r->linkParent = r->cameraId = 0;
                        }
                        auto *sp = dynamic_cast<SpriteObj *>(r);
                        if (r->captureTarget || (sp && (sp->copyTarget || sp->maskSprite || sp->surfaceSource))) linked.push_back(r->id);
                        if (_table(data)->Get(targetKey, saved) && type(saved) == OT_INTEGER) {
                            uint32_t oldId = static_cast<uint32_t>(_integer(saved));
                            targets[oldId] = r->id;
                            sprites[oldId] = r->id;
                        }
                        if (_table(data)->Get(spriteKey, saved) && type(saved) == OT_INTEGER) {
                            sprites[static_cast<uint32_t>(_integer(saved))] = r->id;
                        }
                    }
                }
            }
            sq_settop(v, top);
        }
        // Native IDs are allocated afresh. Resolve links only after both ends
        // have run their hooks, independently of the order in the saved table.
        for (const auto &link : transformLinks) {
            if (auto *r = dynamic_cast<Renderable *>(d->object(link.owner))) {
                if (link.parent) {
                    auto parent = transforms.find(link.parent);
                    if (parent != transforms.end()) {
                        r->link(dynamic_cast<Renderable *>(d->object(parent->second)));
                    } else if (inreIds.count(link.parent)) {
                        r->link(dynamic_cast<Renderable *>(d->object(link.parent)));
                    }
                }
                if (link.camera) {
                    auto camera = cameras.find(link.camera);
                    if (camera != cameras.end()) {
                        r->cameraId = camera->second;
                    } else if (inreIds.count(link.camera) && dynamic_cast<CameraObj *>(d->object(link.camera))) {
                        r->cameraId = link.camera;
                    } else {
                        r->cameraScale = 1;
                    }
                }
            }
        }
        for (uint32_t id : linked) {
            if (auto *r = dynamic_cast<Renderable *>(d->object(id))) {
                if (r->captureTarget) {
                    auto found = targets.find(r->captureTarget);
                    if (found != targets.end()) {
                        r->captureTarget = found->second;
                    } else {
                        auto *rt = inreIds.count(r->captureTarget)
                                       ? dynamic_cast<SpriteObj *>(d->object(r->captureTarget))
                                       : nullptr;
                        if (!rt || rt->kind != SpriteObj::RenderTarget) r->captureTarget = 0;
                    }
                }
                if (auto *sp = dynamic_cast<SpriteObj *>(r)) {
                    if (sp->copyTarget) {
                        auto found = sprites.find(sp->copyTarget);
                        if (found != sprites.end()) {
                            sp->copyTarget = found->second;
                        } else if (!inreIds.count(sp->copyTarget) ||
                                   !dynamic_cast<SpriteObj *>(d->object(sp->copyTarget))) {
                            sp->copyTarget = 0;
                        }
                    }
                    if (sp->maskSprite) {
                        auto found = sprites.find(sp->maskSprite);
                        if (found != sprites.end()) {
                            sp->maskSprite = found->second;
                        } else if (!inreIds.count(sp->maskSprite) ||
                                   !dynamic_cast<SpriteObj *>(d->object(sp->maskSprite))) {
                            sp->maskSprite = 0;
                        }
                    }
                    if (sp->surfaceSource) {
                        auto found = sprites.find(sp->surfaceSource);
                        auto *source = found != sprites.end() ? dynamic_cast<SpriteObj *>(d->object(found->second))
                                       : inreIds.count(sp->surfaceSource)
                                           ? dynamic_cast<SpriteObj *>(d->object(sp->surfaceSource))
                                           : nullptr;
                        sp->surfaceSource = source && source != sp ? source->id : 0;
                        if (sp->surfaceSource) sp->screenVersion = source->screenVersion;
                    }
                }
            }
        }
    }
};

void section(Buf &out, const char *tag, const Buf &payload) {
    putBytes(out, tag, 4);
    putU8(out, 0);
    putU32(out, static_cast<uint32_t>(payload.size()));
    putBytes(out, payload.data(), payload.size());
}

/// Section made of `count` records.
void section(Buf &out, const char *tag, const Buf &records, uint32_t count) {
    putBytes(out, tag, 4);
    putU8(out, 0);
    putU32(out, static_cast<uint32_t>(records.size() + 4));
    putU32(out, count);
    putBytes(out, records.data(), records.size());
}

FileObj *findOpenFileByName(DieselVM *d, const std::string &name) {
    if (!d || name.empty()) return nullptr;
    for (const auto &kv : d->objects()) {
        if (auto *f = dynamic_cast<FileObj *>(kv.second)) {
            if (f->opened && f->nutName == name) return f;
        }
    }
    return nullptr;
}

// SerializeRootTable(fileKey, rootObj, filter1, filter2) — standalone file mode (returns bool)
// SerializeRootTable(openFileNutName, recreateCb, resetCb) — Diesel stream mode (returns int 0 / -1)
SQInteger g_SerializeRootTable(HSQUIRRELVM v) {
    DieselVM *d = DieselVM::from(v);
    Args a(v);
    double began = d->realMs();
    std::string key = a.str(0);
    FileObj *stream = findOpenFileByName(d, key);
    bool streamMode = (stream != nullptr);
    SQObjectPtr root;
    if (streamMode) {
        if (!stream->writable) return retInt(v, -1);
        if (a.count() >= 2 && (type(stack_get(v, 3)) == OT_TABLE || type(stack_get(v, 3)) == OT_INSTANCE)) {
            root = stack_get(v, 3);
        } else {
            root = v->_roottable;
        }
    } else {
        std::string file = d->sandboxPath(key);
        if (file.empty() || a.count() < 2) return retBool(v, false);
        root = stack_get(v, 3);
        if (type(root) != OT_TABLE && type(root) != OT_INSTANCE) return retBool(v, false);
    }

    Writer w;
    w.v = v;
    w.d = d;
    w.rootKey = _refcounted(root);
    w.serializeKey = SQString::Create(_ss(v), "serialize", -1);
    w.objs.reserve(8192);
    RefState *rs = refState(d, false);
    if (rs && rs->snapshot) {
        w.ident = rs->snapshot;
    } else {
        auto ident = std::make_shared<Identity>();
        IdentityWalk walk;
        walk.natives = true;
        walk.exclude = w.rootKey == _refcounted(v->_roottable) ? nullptr : w.rootKey;
        buildIdentity(v, v->_roottable, walk, *ident);
        w.ident = ident;
    }
    if (rs && !rs->ignored.empty()) {
        w.ignored = rs->ignored;
        IdentityWalk walk;
        walk.everything = true;
        walk.only = &w.ignored;
        buildIdentity(v, v->_roottable, walk, w.ignoredPaths);
    }
    w.collectProtos();
    if (streamMode) {
        w.f1.excludeFileSlots(v);
        w.f2.excludeFileSlots(v);
    } else {
        w.f1.load(v, 4);
        w.f2.load(v, 5);
    }
    w.ref(root);  // object 0
    for (uint32_t i = 0; i < w.objs.size() && !w.failed; ++i) w.process(i);
    if (w.failed) {
        d->log(LogError, "SerializeRootTable: grafo demasiado grande");
        return streamMode ? retInt(v, -1) : retBool(v, false);
    }
    Buf rootSec, inscSec, out;
    putU32(rootSec, kMagic);
    putU32(rootSec, kVersion);
    putU32(rootSec, static_cast<uint32_t>(w.objs.size()));
    putU8(rootSec, 4);
    putU32(rootSec, 0);
    putU32(inscSec, static_cast<uint32_t>(w.insc.size()));
    for (const auto &p : w.insc) putPath(inscSec, p);
    out.reserve(w.reft.size() + w.insr.size() + inscSec.size() + 128);
    section(out, "ROOT", rootSec);
    section(out, "INSC", inscSec);
    section(out, "REFT", w.reft, static_cast<uint32_t>(w.objs.size()));
    section(out, "INSR", w.insr, w.insrCount);
    d->log(LogInfo, "SerializeRootTable(" + key + "): " + std::to_string(w.objs.size()) + " objetos, " +
                        std::to_string(out.size() / 1024) + " KB en " + std::to_string(static_cast<int>(d->realMs() - began)) +
                        " ms");

    if (streamMode) {
        if (stream->pos + out.size() > stream->data.size()) stream->data.resize(stream->pos + out.size());
        if (!out.empty()) std::memcpy(stream->data.data() + stream->pos, out.data(), out.size());
        stream->pos += out.size();
        stream->dirty = true;
        return retInt(v, 0);
    }

    std::string file = d->sandboxPath(key);
    size_t slash = file.find_last_of('/');
    if (slash != std::string::npos) d->ensureDirectory(file.substr(0, slash));
    return retBool(v, writeFileSafely(file, out.data(), out.size()));
}

// DeserializeRootTable(fileKey, rootObj, filter1, filter2 [, callback]) — standalone file mode (returns bool)
// DeserializeRootTable(openFileNutName, recreateCb, resetCb, errCb) — Diesel stream mode (returns int 0 / -2)
SQInteger g_DeserializeRootTable(HSQUIRRELVM v) {
    DieselVM *d = DieselVM::from(v);
    Args a(v);
    double began = d->realMs();
    std::string key = a.str(0);
    FileObj *stream = findOpenFileByName(d, key);
    bool streamMode = (stream != nullptr);

    std::vector<uint8_t> bytes;
    const uint8_t *bufPtr = nullptr;
    size_t bufSize = 0;
    Loader l;
    l.v = v;
    l.d = d;
    if (streamMode) {
        if (stream->pos >= stream->data.size()) return retInt(v, -2);
        bufPtr = stream->data.data() + stream->pos;
        bufSize = stream->data.size() - stream->pos;
        if (a.count() >= 2 && (type(stack_get(v, 3)) == OT_TABLE || type(stack_get(v, 3)) == OT_INSTANCE)) {
            l.target = stack_get(v, 3);
        } else {
            l.target = v->_roottable;
        }
        l.f1.excludeFileSlots(v);
        l.f2.excludeFileSlots(v);
    } else {
        std::string file = d->sandboxPath(key);
        if (file.empty() || a.count() < 2) return retBool(v, false);
        if (!readWholeFile(file, bytes)) return retBool(v, false);
        bufPtr = bytes.data();
        bufSize = bytes.size();
        l.target = stack_get(v, 3);
        l.f1.load(v, 4);
        l.f2.load(v, 5);
        if (a.count() >= 5) l.callback = stack_get(v, 6);
    }

    size_t consumed = 0;
    if (!l.parse(bufPtr, bufSize, &consumed)) {
        d->log(LogError, "DeserializeRootTable: archivo dañado o de otro formato: " + key);
        return streamMode ? retInt(v, -2) : retBool(v, false);
    }
    if (streamMode) stream->pos += consumed;
    if (l.objs.empty() || type(l.target) == OT_NULL) return streamMode ? retInt(v, -2) : retBool(v, false);
    for (const auto &p : l.insc) {
        SQObjectPtr c = resolvePath(v, p);
        l.classes.push_back(type(c) == OT_CLASS ? c : SQObjectPtr());
        if (type(c) != OT_CLASS) l.warn("clase no encontrada al restaurar instancias");
    }
    uint32_t n = static_cast<uint32_t>(l.objs.size());
    // Threads first: sq_newthread re-registers the base library in the root table, so references
    // by path (print, suspend, ...) must be resolved after every thread exists.
    for (uint32_t i = 0; i < n; ++i) {
        if (l.tagIs(l.entries[i], "THRD")) l.create(i);
    }
    for (uint32_t i = 0; i < n; ++i) {
        if (!l.tagIs(l.entries[i], "THRD")) l.create(i);
    }
    if (streamMode) l.bindTaskReceivers();
    for (uint32_t i = 0; i < n; ++i) l.createClosure(i);
    for (uint32_t i = 0; i < n; ++i) {
        if (!l.createLate(i)) {
            d->log(LogError, "DeserializeRootTable: referencia débil inválida");
            return streamMode ? retInt(v, -2) : retBool(v, false);
        }
    }
    for (uint32_t i = 0; i < n; ++i) {
        if (!l.fill(i)) {
            d->log(LogError, "DeserializeRootTable: datos inválidos (" + std::string(l.entries[i].tag, 4) +
                                 (l.why.empty() ? std::string() : ": " + l.why) + ")");
            return streamMode ? retInt(v, -2) : retBool(v, false);
        }
    }
    l.runHooks();
    l.restoreTransitionTimers();
    // The old graph can contain cycles. The loader and the calling script still
    // have live references here, so collect only after the scheduler returns.
    d->requestCollection();
    if (!l.excludedGone.empty()) {
        std::string list;
        for (size_t k = 0; k < l.excludedGone.size() && k < 4; ++k) list += (k ? ", " : "") + l.excludedGone[k];
        if (l.excludedGone.size() > 4) list += ", ...";
        d->log(LogInfo, "DeserializeRootTable: " + std::to_string(l.excludedGone.size()) +
                            " instancia(s) excluida(s) del guardado ya no existen y vuelven como null: " + list);
    }
    size_t rebuiltCount = 0;
    for (uint8_t r : l.rebuilt) rebuiltCount += r;
    d->log(LogInfo, "DeserializeRootTable(" + key + "): " + std::to_string(n) + " objetos, " + std::to_string(rebuiltCount) +
                        " funciones reconstruidas, " + std::to_string(static_cast<int>(d->realMs() - began)) + " ms");
    return streamMode ? retInt(v, 0) : retBool(v, true);
}

// CreateReferenceTable([root]) — snapshot of existing objects (explicit mode)
// CreateReferenceTable(orderCallback, ignoreInstances) — Diesel SaveVMState mode (keeps automatic
// code identification so live tables/instances/suspended coroutines serialize structurally).
SQInteger g_CreateReferenceTable(HSQUIRRELVM v) {
    DieselVM *d = DieselVM::from(v);
    clearRefState(d);
    RefState *s = refState(d, true);
    if (sq_gettop(v) >= 2 && (type(stack_get(v, 2)) == OT_CLOSURE || type(stack_get(v, 2)) == OT_NATIVECLOSURE)) {
        if (sq_gettop(v) >= 3) {
            auto holdIgnored = [&](const SQObjectPtr &obj) {
                if (!ISREFCOUNTED(type(obj))) return;
                if (s->ignored.insert(_refcounted(obj)).second) {
                    HSQOBJECT h = obj;
                    sq_addref(v, &h);
                    s->held.push_back(h);
                }
            };
            SQObjectPtr &ign = stack_get(v, 3);
            if (type(ign) == OT_ARRAY) {
                SQArray *arr = _array(ign);
                for (SQInteger i = 0; i < arr->Size(); ++i) holdIgnored(arr->_values[i]);
            } else if (type(ign) == OT_TABLE) {
                SQObjectPtr refpos, k, val;
                SQInteger idx;
                while ((idx = _table(ign)->Next(false, refpos, k, val)) != -1) {
                    refpos = idx;
                    holdIgnored(val);
                }
            }
        }
        return retInt(v, 0);
    }
    SQObjectPtr start = v->_roottable;
    if (sq_gettop(v) >= 2) {
        SQObjectPtr &o = stack_get(v, 2);
        if (type(o) == OT_TABLE) start = o;
    }
    auto snapshot = std::make_shared<Identity>();
    IdentityWalk walk;
    walk.everything = true;
    walk.natives = true;
    walk.hold = &s->held;
    buildIdentity(v, start, walk, *snapshot);
    // Paths are always relative to the real root table.
    if (_refcounted(start) != _refcounted(v->_roottable)) {
        Identity rel;
        const std::set<const void *> only{_refcounted(start)};
        IdentityWalk find;
        find.everything = true;
        find.only = &only;
        buildIdentity(v, v->_roottable, find, rel);
        std::vector<const PathNode *> steps;
        if (const PathNode *base = rel.find(_refcounted(start))) {
            for (const PathNode *n = base; n->parent; n = n->parent) steps.insert(steps.begin(), n);
        }
        if (!steps.empty()) {
            // Copy the steps that lead to `start`; the origin of the walk becomes the last one.
            snapshot->nodes.emplace_back();
            const PathNode *above = &snapshot->nodes.back();
            for (size_t k = 0; k + 1 < steps.size(); ++k) {
                snapshot->nodes.push_back(*steps[k]);
                snapshot->nodes.back().parent = above;
                above = &snapshot->nodes.back();
            }
            PathNode &origin = snapshot->nodes.front();
            origin.key = steps.back()->key;
            origin.index = steps.back()->index;
            origin.parent = above;
        }
    }
    const int count = static_cast<int>(snapshot->entries.size());
    s->snapshot = snapshot;
    return retInt(v, count);
}

SQInteger g_ClearReferenceTable(HSQUIRRELVM v) {
    clearRefState(DieselVM::from(v));
    return 0;
}

}  // namespace

void registerScriptPrototypes(DieselVM &vm, HSQUIRRELVM v, const std::string &file) {
    if (!v || sq_gettop(v) < 1) return;
    SQObjectPtr &top = stack_get(v, -1);
    if (type(top) != OT_CLOSURE || type(_closure(top)->_function) != OT_FUNCPROTO) return;
    ScriptProtos *s = scriptProtos(&vm, true);
    auto old = s->roots.find(file);
    if (old != s->roots.end()) {
        // Import ran the file again: closures of the old copy are saved as bytecode from now on.
        forEachProto(_funcproto(old->second), [&](SQFunctionProto *p, const std::vector<uint32_t> &) { s->ids.erase(p); });
    }
    SQObjectPtr proto = _closure(top)->_function;
    s->roots[file] = proto;
    forEachProto(_funcproto(proto), [&](SQFunctionProto *p, const std::vector<uint32_t> &path) {
        s->ids[p] = ProtoId{file, path};
    });
}

void registerSerializer(DieselVM &dvm) {
    HSQUIRRELVM v = dvm.vm();
    defineGlobal(v, "SerializeRootTable", g_SerializeRootTable);
    defineGlobal(v, "DeserializeRootTable", g_DeserializeRootTable);
    defineGlobal(v, "CreateReferenceTable", g_CreateReferenceTable);
    defineGlobal(v, "ClearReferenceTable", g_ClearReferenceTable);
}

}  // namespace diesel
