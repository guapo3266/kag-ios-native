// Helpers to expose native objects to Squirrel 2.2.4 (argument access, value-type returns,
// class definition with lazy native instances, release hooks, unknown-method fallback).
#ifndef DIESEL_BIND_H
#define DIESEL_BIND_H

#include <squirrel.h>

#include <string>
#include <vector>

#include "DieselObjects.h"

namespace diesel {

class DieselVM;

struct Args {
    HSQUIRRELVM v;
    SQInteger base;  // stack index of the first argument (2 for methods, 2 for globals)
    SQInteger top;

    explicit Args(HSQUIRRELVM vm, SQInteger firstArg = 2);
    int count() const { return static_cast<int>(top - base + 1); }
    bool has(int i) const { return i >= 0 && i < count() && sq_gettype(v, base + i) != OT_NULL; }
    SQObjectType kind(int i) const { return (i >= 0 && i < count()) ? sq_gettype(v, base + i) : OT_NULL; }
    SQInteger idx(int i) const { return base + i; }
    float num(int i, float def = 0) const;
    int integer(int i, int def = 0) const;
    bool flag(int i, bool def = false) const;
    std::string str(int i, const std::string &def = "") const;
    bool vec2(int i, float &x, float &y) const;
    bool vec3(int i, float &x, float &y, float &z) const;
    /// ColorF instance, table {r,g,b,a}, array, or integer 0xAARRGGBB. Components 0..1.
    bool color(int i, float rgba[4]) const;
    bool rect(int i, float &x, float &y, float &w, float &h) const;
};

/// Reads numeric field `name` of the instance/table at `idx`.
bool getNumberField(HSQUIRRELVM v, SQInteger idx, const char *name, float &out);
float toNumber(HSQUIRRELVM v, SQInteger idx, float def = 0);

SQInteger retNull(HSQUIRRELVM v);
SQInteger retBool(HSQUIRRELVM v, bool b);
SQInteger retInt(HSQUIRRELVM v, int n);
SQInteger retFloat(HSQUIRRELVM v, float f);
SQInteger retString(HSQUIRRELVM v, const std::string &s);
/// Pushes an instance of a prelude value class (Vector2D, Vector3D, ColorF, Rect2DF).
bool pushValue(HSQUIRRELVM v, const char *className, const float *values, int n);
void setMathRet(HSQUIRRELVM v, const float *values, int n);
SQInteger retVec2(HSQUIRRELVM v, float x, float y);
SQInteger retVec3(HSQUIRRELVM v, float x, float y, float z);
SQInteger retColor(HSQUIRRELVM v, float r, float g, float b, float a);
SQInteger retColor4(HSQUIRRELVM v, float r, float g, float b, float a);
SQInteger retRect(HSQUIRRELVM v, float x, float y, float w, float h);
void setTableNumber(HSQUIRRELVM v, const char *key, float value);
void setTableInt(HSQUIRRELVM v, const char *key, int value);
void setTableString(HSQUIRRELVM v, const char *key, const std::string &value);

typedef SQInteger (*NativeFn)(HSQUIRRELVM);
typedef DObject *(*Factory)(DieselVM *);

struct MethodDef {
    const char *name;
    NativeFn fn;
};

/// Creates (or extends) root-table class `name` deriving from `base` (may be null). Every native
/// class gets a constructor, serialize/deserialize hooks and a `_get` fallback that turns unknown
/// methods into logged no-ops instead of script errors.
void defineClass(DieselVM &vm, const char *name, const char *base, Factory factory,
                 const std::vector<MethodDef> &methods);
void defineGlobal(HSQUIRRELVM v, const char *name, NativeFn fn);
void defineConstant(HSQUIRRELVM v, const char *name, int value);

/// Native object of the instance at stack index 1, created on first use when a script subclass
/// did not call the base constructor. Null when the value is not a native-backed instance.
DObject *selfObject(HSQUIRRELVM v);

template <class T>
T *self(HSQUIRRELVM v) {
    return dynamic_cast<T *>(selfObject(v));
}

/// Native object behind an instance argument (e.g. setCaptureTarget(sprite)).
DObject *objectAt(HSQUIRRELVM v, SQInteger idx);

/// Serialise / restore a native object's reflected state as a Squirrel table (used by the
/// serialize/deserialize hooks of every SQ* class).
void pushStateTable(HSQUIRRELVM v, DObject *o);
void readStateTable(HSQUIRRELVM v, SQInteger idx, DObject *o);

void registerNativeClasses(DieselVM &vm);
void registerGlobals(DieselVM &vm);
void registerSerializer(DieselVM &vm);
/// Records the prototypes of the script closure on top of `v` (just loaded from `file`).
void registerScriptPrototypes(DieselVM &vm, HSQUIRRELVM v, const std::string &file);
const char *preludeSource();

}  // namespace diesel

#endif
