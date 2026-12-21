// Native classes of the Diesel script API. Argument conventions (documented in
// docs/DIESEL_ENGINE_API.md): times are milliseconds, positions canvas pixels, angles degrees,
// colours ColorF (0..1) or 0xAARRGGBB, timed calls take the target first, then duration and tempo.
#include <sys/stat.h>

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <limits>
#include <map>

#include "DieselBind.h"
#include "DieselVM.h"

namespace diesel {

namespace {

#define METHOD(name, ...) \
    MethodDef { name, +[](HSQUIRRELVM v) -> SQInteger { __VA_ARGS__ } }
#define SELF(T)          \
    T *s = self<T>(v);   \
    if (!s) return 0;    \
    Args a(v);           \
    (void)a

DieselVM *D(HSQUIRRELVM v) { return DieselVM::from(v); }

float normVolume(float v) {
    if (v > 1.0f) v = v <= 100.0f ? v / 100.0f : v / 255.0f;
    return std::max(0.0f, std::min(1.0f, v));
}

float normAlpha(float v) {
    if (v > 1.0f) v /= 255.0f;
    return std::max(0.0f, std::min(1.0f, v));
}

// ------------------------------------------------------------ SQObjectBase

std::vector<MethodDef> objectBaseMethods() {
    return {
        METHOD("setLock", SELF(DObject); s->lock = a.flag(0, true); return 0;),
        METHOD("getLock", SELF(DObject); return retBool(v, s->lock);),
        METHOD("setDisused", SELF(DObject); s->disused = a.flag(0, true); return 0;),
        METHOD("getDisused", SELF(DObject); return retBool(v, s->disused);),
        METHOD("setPriority", SELF(DObject); s->priority = a.integer(0); return 0;),
        METHOD("getPriority", SELF(DObject); return retInt(v, s->priority);),
        METHOD("setErase", SELF(DObject); s->erase = a.flag(0, true); return 0;),
        METHOD("getErase", SELF(DObject); return retBool(v, s->erase);),
        METHOD("setHidable", SELF(DObject); s->hidable = a.flag(0, true); return 0;),
        METHOD("getHidable", SELF(DObject); return retBool(v, s->hidable);),
        METHOD("setTimeScale", SELF(DObject); s->timeScale = std::max(0.0f, a.num(0, 1)); return retInt(v, 0);),
        METHOD("getTimeScale", SELF(DObject); return retFloat(v, s->timeScale);),
        METHOD("getObjectId", SELF(DObject); return retInt(v, static_cast<int>(s->id));),
        METHOD("getName", SELF(DObject); return retString(v, s->name);),
    };
}

SpriteObj *spriteArg(HSQUIRRELVM v, SQInteger idx) { return dynamic_cast<SpriteObj *>(objectAt(v, idx)); }

bool attachSurface(DieselVM *dvm, Renderable *s, SpriteObj *target) {
    if (!dvm || !s || !target || target->kind != SpriteObj::RenderTarget) {
        if (s) s->captureTarget = 0;
        return false;
    }
    // A target may itself belong to a group. Reject cycles before changing the graph.
    size_t remaining = dvm->objects().size();
    for (auto *p = target; p; p = dynamic_cast<SpriteObj *>(dvm->object(p->captureTarget))) {
        if (p == s || remaining-- == 0) return false;
    }
    s->captureTarget = target->id;
    return true;
}

// ------------------------------------------------------------ SQRendererBase

// Timed call: real Diesel puts target coordinates first: (x, y, time, tempo) or (Vec2, time, tempo).
void timedPair(const Args &a, double &time, float &x, float &y, float &accel) {
    if (a.kind(0) == OT_INSTANCE || a.kind(0) == OT_TABLE || a.kind(0) == OT_ARRAY) {
        a.vec2(0, x, y);
        time = a.num(1);
        accel = a.num(2);
        return;
    }
    x = a.num(0, x);
    y = a.num(1, y);
    time = a.num(2);
    accel = a.num(3);
}

void parseVertexOrColor(const Args &a, int startIdx, float rgba[4], double &timeMs, float &accel) {
    // Real Diesel: (vertexIndex, r, g, b, time, tempo) where vertexIndex is -1 or 0..3.
    if (a.count() >= startIdx + 4 && a.kind(startIdx) == OT_INTEGER && a.integer(startIdx) <= 4 &&
        a.integer(startIdx) >= -1) {
        rgba[0] = a.num(startIdx + 1, rgba[0]);
        rgba[1] = a.num(startIdx + 2, rgba[1]);
        rgba[2] = a.num(startIdx + 3, rgba[2]);
        if (rgba[0] > 1.0f || rgba[1] > 1.0f || rgba[2] > 1.0f) {
            rgba[0] /= 255.0f;
            rgba[1] /= 255.0f;
            rgba[2] /= 255.0f;
        }
        timeMs = a.num(startIdx + 4);
        accel = a.num(startIdx + 5);
        return;
    }
    a.color(startIdx, rgba);
    if (a.kind(startIdx) == OT_FLOAT) {
        // Separate numbers: (r, g, b) or (r, g, b, a[, time[, accel]]). Three numbers carry no time.
        const int n = a.count() - startIdx;
        timeMs = n >= 5 ? a.num(startIdx + 4) : 0;
        accel = n >= 6 ? a.num(startIdx + 5) : 0;
        return;
    }
    timeMs = a.num(startIdx + 1);
    accel = a.num(startIdx + 2);
}

void effect(Renderable *s, const Args &a, int index, float scale = 1.0f) {
    s->setEffect(index, a.num(0) * scale, a.num(1), a.num(2));
}

void startShake(Renderable *s, const Args &a, bool random) {
    s->shakeRandom = random;
    s->shakeEndX = s->shakeEndY = s->shakeFrequency = s->shakeOffX = s->shakeOffY = 0;
    s->shakeInterpolation = s->shakeBeat = 0;
    double duration;
    float tempo = 0;
    int loop = 0;
    if (a.count() >= 6) {
        // Vector endpoints, frequency, interpolation, duration, tempo and beat tempo.
        if (a.kind(0) == OT_INSTANCE || a.kind(0) == OT_TABLE || a.kind(0) == OT_ARRAY) {
            a.vec2(0, s->shakeAmpX, s->shakeAmpY);
            a.vec2(1, s->shakeEndX, s->shakeEndY);
            s->shakeFrequency = a.num(2);
            s->shakeInterpolation = a.integer(3);
            duration = a.num(4);
            tempo = a.num(5);
            s->shakeBeat = a.integer(6);
        } else {
            s->shakeAmpX = a.num(0); s->shakeAmpY = a.num(1);
            s->shakeEndX = a.num(2); s->shakeEndY = a.num(3);
            s->shakeFrequency = a.num(4);
            duration = a.num(6, 500);
        }
    } else {
        s->shakeAmpX = a.num(1, 8); s->shakeAmpY = a.num(2, s->shakeAmpX);
        duration = a.num(0, 500);
        loop = a.flag(3) ? 1 : 0;
    }
    float z = 0, o = 1;
    s->shakeTw.start(1, &z, &o, duration, tempo, loop);
}

void setPathPoint(Renderable *s, const Args &a, int mode) {
    float x = 0, y = 0;
    bool vecArg = a.kind(0) == OT_INSTANCE || a.kind(0) == OT_TABLE || a.kind(0) == OT_ARRAY;
    float z = s->z;
    if (vecArg) {
        a.vec3(0, x, y, z);
        if (a.has(1)) z = a.num(1, z);
    } else {
        a.vec2(0, x, y);
        z = a.num(2, z);
    }
    s->pathPoints.insert(s->pathPoints.end(), {x, y, z});
    s->pathMode = mode;
}

std::vector<MethodDef> rendererMethods() {
    return {
        METHOD("link", SELF(Renderable);
               DObject *parent = a.kind(0) == OT_STRING ? D(v)->findNamedObject(a.str(0)) : objectAt(v, 2);
               s->link(dynamic_cast<Renderable *>(parent)); return 0;),
        METHOD("setPosition", SELF(Renderable); float x = s->x, y = s->y; a.vec2(0, x, y); s->moveTw.active = false;
               s->pathTw.active = false; s->x = x; s->y = y; return 0;),
        METHOD("getPosition", SELF(Renderable); return retVec2(v, s->x, s->y);),
        METHOD("setX", SELF(Renderable); s->x = a.num(0); return 0;),
        METHOD("setY", SELF(Renderable); s->y = a.num(0); return 0;),
        METHOD("getX", SELF(Renderable); return retFloat(v, s->x);),
        METHOD("getY", SELF(Renderable); return retFloat(v, s->y);),
        METHOD("setZ", SELF(Renderable); s->z = a.num(0); return 0;),
        METHOD("getZ", SELF(Renderable); return retFloat(v, s->z);),
        METHOD("move", SELF(Renderable); double t; float x = s->x, y = s->y, acc; timedPair(a, t, x, y, acc);
               float from[2] = {s->x, s->y}, to[2] = {x, y}; s->pathTw.active = false;
               if (t <= 0) { s->moveTw.active = false; s->x = x; s->y = y; } else s->moveTw.start(2, from, to, t, acc);
               return 0;),
        METHOD("move3D", SELF(Renderable); float to[3] = {a.num(0, s->x), a.num(1, s->y), a.num(2, s->z)};
               float from[3] = {s->x, s->y, s->z}; s->pathTw.active = false;
               int tempo = a.integer(4);
               s->moveTw.start(3, from, to, a.num(3), tempo >= 0 && tempo <= 60 ? tempo : 0);
               if (!s->moveTw.active) { s->x = to[0]; s->y = to[1]; s->z = to[2]; } return 0;),
        METHOD("moveVertex", SELF(Renderable);
               for (int i = 0; i < 4; ++i) if (a.integer(0) < 0 || a.integer(0) == i) {
                   s->setEffect(FX_VERTEX_X0 + i * 2, a.num(1), a.num(3), a.num(4));
                   s->setEffect(FX_VERTEX_Y0 + i * 2, a.num(2), a.num(3), a.num(4));
               }
               return 0;),
        METHOD("fade", SELF(Renderable); float to = normAlpha(a.num(0, 1)); double t = a.num(1); float from = s->alpha;
               if (t <= 0) { s->fadeTw.active = false; s->alpha = to; } else s->fadeTw.start(1, &from, &to, t, a.num(2));
               return 0;),
        METHOD("setAlpha", SELF(Renderable); s->fadeTw.active = false; s->alpha = normAlpha(a.num(0, 1)); return 0;),
        METHOD("getAlpha", SELF(Renderable); return retFloat(v, s->alpha);),
        METHOD("scale", SELF(Renderable); float sx = a.num(0, 1); float sy = a.has(1) ? a.num(1, sx) : sx; double t = a.num(2);
               float from[2] = {s->scaleX, s->scaleY}, to[2] = {sx, sy};
               if (t <= 0) { s->scaleTw.active = false; s->scaleX = sx; s->scaleY = sy; } else s->scaleTw.start(2, from, to, t, a.num(3));
               return 0;),
        METHOD("setScale", SELF(Renderable); float sx = a.num(0, 1); float sy = a.has(1) ? a.num(1) : sx;
               if (a.kind(0) == OT_INSTANCE || a.kind(0) == OT_TABLE) a.vec2(0, sx, sy);
               s->scaleTw.active = false; s->scaleX = sx; s->scaleY = sy; return 0;),
        METHOD("getScale", SELF(Renderable); return retVec2(v, s->scaleX, s->scaleY);),
        METHOD("rotate", SELF(Renderable); float to = a.count() >= 4 ? a.num(2) : a.num(0);
               double t = a.count() >= 4 ? a.num(3) : a.num(1);
               float acc = a.count() >= 4 ? a.num(4) : a.num(2);
               float from = s->rotation;
               if (t <= 0) { s->rotateTw.active = false; s->rotation = to; } else s->rotateTw.start(1, &from, &to, t, acc);
               return 0;),
        METHOD("setRotation", SELF(Renderable); s->rotateTw.active = false; s->rotation = a.num(0); return 0;),
        METHOD("getRotation", SELF(Renderable); return retFloat(v, s->rotation);),
        METHOD("shake", SELF(Renderable); startShake(s, a, false); return 0;),
        METHOD("randomShake", SELF(Renderable); startShake(s, a, true); return 0;),
        METHOD("stopShake", SELF(Renderable); s->shakeTw.active = false; s->shakeOffX = s->shakeOffY = 0; return 0;),
        METHOD("scroll", SELF(Renderable); double t; float u = s->uvX, w = s->uvY, acc; timedPair(a, t, u, w, acc);
               float from[2] = {s->uvX, s->uvY}, to[2] = {u, w};
               if (t <= 0) { s->uvX = u; s->uvY = w; } else s->scrollTw.start(2, from, to, t, acc, a.flag(4) ? 1 : 0); return 0;),
        METHOD("setUVOffset", SELF(Renderable); float u = s->uvX, w = s->uvY; a.vec2(0, u, w); s->scrollTw.active = false;
               s->uvX = u; s->uvY = w; return 0;),
        METHOD("getUVOffset", SELF(Renderable); return retVec2(v, s->uvX, s->uvY);),
        METHOD("setCenter", SELF(Renderable); a.vec2(0, s->centerU, s->centerV); return 0;),
        METHOD("getCenter", SELF(Renderable); return retVec2(v, s->centerU, s->centerV);),
        METHOD("setPivot", SELF(Renderable); float x = s->centerX, y = s->centerY; a.vec2(0, x, y); s->centerX = x; s->centerY = y; return 0;),
        METHOD("getPivot", SELF(Renderable); return retVec2(v, s->centerX, s->centerY);),
        METHOD("getSize", SELF(Renderable); if (auto *t = dynamic_cast<TextObj *>(s)) { if (t->dirty) t->layout(); }
               return retVec2(v, s->width, s->height);),
        METHOD("getWidth", SELF(Renderable); return retFloat(v, s->width);),
        METHOD("getHeight", SELF(Renderable); return retFloat(v, s->height);),
        METHOD("setSize", SELF(Renderable); float w = s->width, h = s->height; a.vec2(0, w, h); s->width = w; s->height = h; return 0;),
        METHOD("setBlendMode", SELF(Renderable); s->blend = std::max(0, std::min(20, a.integer(0, 1))); return 0;),
        METHOD("getBlendMode", SELF(Renderable); return retInt(v, s->blend);),
        METHOD("getFade", SELF(Renderable); return retFloat(v, s->alpha);),
        METHOD("getMove", SELF(Renderable); return retVec3(v, s->x, s->y, s->z);),
        METHOD("getVertexMove", SELF(Renderable); int i = a.integer(0);
               if (i < 0 || i >= 4) return retVec2(v, 0, 0);
               return retVec2(v, s->fx[FX_VERTEX_X0 + i * 2], s->fx[FX_VERTEX_Y0 + i * 2]);),
        METHOD("getRotate", SELF(Renderable); return retVec3(v, 0.0f, 0.0f, s->rotation);),
        METHOD("getScroll", SELF(Renderable); return retVec2(v, s->uvX, s->uvY);),
        METHOD("setColor", SELF(Renderable); float c[4] = {s->colorR, s->colorG, s->colorB, s->alpha};
               double t = 0; float acc = 0;
               parseVertexOrColor(a, 0, c, t, acc);
               if (t > 0) { float from[3] = {s->colorR, s->colorG, s->colorB}; s->colorTw.start(3, from, c, t, acc); }
               else { s->colorTw.active = false; s->colorR = c[0]; s->colorG = c[1]; s->colorB = c[2]; }
               if (!(a.count() >= 4 && a.kind(0) == OT_INTEGER && a.integer(0) <= 4 && a.integer(0) >= -1) &&
                   (a.kind(0) != OT_INTEGER || static_cast<unsigned>(a.integer(0)) > 0xFFFFFFu)) {
                   s->alpha = c[3];
               }
               return 0;),
        METHOD("getColor", SELF(Renderable);
               if (a.has(0) && a.integer(0) < 0) return retColor4(v, s->colorR, s->colorG, s->colorB, s->alpha);
               return retColor(v, s->colorR, s->colorG, s->colorB, s->alpha);),
        METHOD("setVisible", SELF(Renderable); s->visible = a.flag(0, true); return 0;),
        METHOD("getVisible", SELF(Renderable); return retBool(v, s->visible);),
        METHOD("isVisible", SELF(Renderable); return retBool(v, s->visible);),
        METHOD("resetBezier", SELF(Renderable); s->pathPoints.clear(); s->pathMode = 0; s->pathTw = {}; return 0;),
        METHOD("setBezier", SELF(Renderable); setPathPoint(s, a, 0); return 0;),
        METHOD("beginBezier", SELF(Renderable); s->beginPath(0, a.num(0, 1000), a.num(1)); return 0;),
        METHOD("resetSpline", SELF(Renderable); s->pathPoints.clear(); s->pathMode = 1; s->pathTw = {}; return 0;),
        METHOD("setSpline", SELF(Renderable); setPathPoint(s, a, 1); return 0;),
        METHOD("beginSpline", SELF(Renderable); s->beginPath(1, a.num(0, 1000), a.num(1)); return 0;),
        METHOD("setActionCompatibleMode", SELF(Renderable); s->actionCompatible = a.flag(0, true); return 0;),
        METHOD("setDither", SELF(Renderable); (void)s; return 0;),
        // 2D effects: value first, optional time and acceleration.
        METHOD("setBlur", SELF(Renderable);
               if (a.count() < 5) {
                   effect(s, a, FX_BLUR);
                   // setBlur(false) / setBlur(0) also ends the motion trail started by the long form.
                   if (a.num(0) == 0) s->fx[FX_TRAIL_COUNT] = 0;
               }
               else {
                   s->fx[FX_TRAIL_COUNT] = a.flag(0) ? static_cast<float>(std::clamp(a.integer(1), 0, 32)) : 0;
                   s->fx[FX_TRAIL_ALPHA] = std::clamp(a.num(2), 0.0f, 1.0f);
                   s->fx[FX_TRAIL_INTERVAL] = std::max(1.0f, a.num(3));
                   s->fx[FX_TRAIL_BACK] = a.num(4);
               }
               return 0;),
        METHOD("setBlurMode", SELF(Renderable); (void)s; return 0;),
        METHOD("setRadialBlur", SELF(Renderable); effect(s, a, FX_RADIAL_BLUR); return 0;),
        METHOD("setDirectionalBlur", SELF(Renderable); s->setEffect(FX_DIR_BLUR, a.num(0), a.num(2), a.num(3));
               s->fx[FX_DIR_ANGLE] = a.num(1); return 0;),
        METHOD("setColorBalance", SELF(Renderable); float c[4] = {0, 0, 0, 1};
               if (a.kind(0) == OT_INSTANCE || a.kind(0) == OT_TABLE) { a.color(0, c); double t = a.num(1);
                   s->setEffect(FX_BALANCE_R, c[0], t); s->setEffect(FX_BALANCE_G, c[1], t); s->setEffect(FX_BALANCE_B, c[2], t); }
               else { double t = a.num(3); s->setEffect(FX_BALANCE_R, a.num(0), t); s->setEffect(FX_BALANCE_G, a.num(1), t);
                   s->setEffect(FX_BALANCE_B, a.num(2), t); }
               return 0;),
        METHOD("getColorBalance", SELF(Renderable); return retColor(v, s->fx[FX_BALANCE_R], s->fx[FX_BALANCE_G], s->fx[FX_BALANCE_B], 1.0f);),
        METHOD("setHue", SELF(Renderable); effect(s, a, FX_HUE); return 0;),
        METHOD("setColorHue", SELF(Renderable); effect(s, a, FX_HUE); return 0;),
        METHOD("getColorHue", SELF(Renderable); return retFloat(v, s->fx[FX_HUE]);),
        METHOD("setSaturation", SELF(Renderable); effect(s, a, FX_SATURATION); return 0;),
        METHOD("setColorSaturation", SELF(Renderable); effect(s, a, FX_SATURATION); return 0;),
        METHOD("getColorSaturation", SELF(Renderable); return retFloat(v, s->fx[FX_SATURATION]);),
        METHOD("setBrightness", SELF(Renderable); effect(s, a, FX_BRIGHTNESS); return 0;),
        METHOD("setColorBrightness", SELF(Renderable); effect(s, a, FX_BRIGHTNESS); return 0;),
        METHOD("getColorBrightness", SELF(Renderable); return retFloat(v, s->fx[FX_BRIGHTNESS]);),
        METHOD("setGlow", SELF(Renderable); effect(s, a, FX_GLOW); return 0;),
        METHOD("setColorGlow", SELF(Renderable); effect(s, a, FX_GLOW); return 0;),
        METHOD("getColorGlow", SELF(Renderable); return retFloat(v, s->fx[FX_GLOW]);),
        METHOD("setLevel", SELF(Renderable); double t = a.num(3); s->setEffect(FX_LEVEL_LOW, a.num(0), t);
               s->setEffect(FX_LEVEL_HIGH, a.num(1, 1), t); s->setEffect(FX_LEVEL_GAMMA, a.num(2, 1), t); return 0;),
        METHOD("setColorLevel", SELF(Renderable); double t = a.num(3); s->setEffect(FX_LEVEL_LOW, a.num(0), t);
               s->setEffect(FX_LEVEL_HIGH, a.num(1, 1), t); s->setEffect(FX_LEVEL_GAMMA, a.num(2, 1), t); return 0;),
        METHOD("getColorLevelMin", SELF(Renderable); return retFloat(v, s->fx[FX_LEVEL_LOW]);),
        METHOD("getColorLevelMax", SELF(Renderable); return retFloat(v, s->fx[FX_LEVEL_HIGH] > 0 ? s->fx[FX_LEVEL_HIGH] : 1.0f);),
        METHOD("getColorLevelPower", SELF(Renderable); return retFloat(v, s->fx[FX_LEVEL_GAMMA] > 0 ? s->fx[FX_LEVEL_GAMMA] : 1.0f);),
        METHOD("setNegaposiPower", SELF(Renderable); effect(s, a, FX_NEGAPOSI); return 0;),
        METHOD("getNegaposiPower", SELF(Renderable); return retFloat(v, s->fx[FX_NEGAPOSI]);),
        METHOD("setMonochromePower", SELF(Renderable);
               if (a.count() < 4) effect(s, a, FX_MONOCHROME);
               else {
                   s->setEffect(FX_MONOCHROME, a.num(0), a.num(3), a.num(4));
                   s->setEffect(FX_MONO_CB, a.num(1), a.num(3), a.num(4));
                   s->setEffect(FX_MONO_CR, a.num(2), a.num(3), a.num(4));
               }
               return 0;),
        METHOD("getMonochromeCb", SELF(Renderable); return retFloat(v, s->fx[FX_MONO_CB]);),
        METHOD("getMonochromeCr", SELF(Renderable); return retFloat(v, s->fx[FX_MONO_CR]);),
        METHOD("getMonochromePower", SELF(Renderable); return retFloat(v, s->fx[FX_MONOCHROME]);),
        METHOD("setSepiaPower", SELF(Renderable); effect(s, a, FX_SEPIA); return 0;),
        METHOD("getSepiaPower", SELF(Renderable); return retFloat(v, s->fx[FX_SEPIA]);),
        METHOD("setShadingParameter", SELF(Renderable);
               if (a.count() == 2) {
                   s->fx[FX_SHADE_LEVEL] = a.num(0); s->fx[FX_SHADE_DENSITY] = a.num(1);
                   return 0;
               }
               float c[4] = {0, 0, 0, 1}; a.color(0, c);
               s->fx[FX_SHADE_R] = c[0]; s->fx[FX_SHADE_G] = c[1]; s->fx[FX_SHADE_B] = c[2]; return 0;),
        METHOD("setShadingPower", SELF(Renderable); effect(s, a, FX_SHADING); return 0;),
        METHOD("getShadingPower", SELF(Renderable); return retFloat(v, s->fx[FX_SHADING]);),
        METHOD("getShadingLevel", SELF(Renderable); return retInt(v, static_cast<int>(s->fx[FX_SHADE_LEVEL]));),
        METHOD("getShadingDensity", SELF(Renderable); return retFloat(v, s->fx[FX_SHADE_DENSITY]);),
        METHOD("getRadialBlurPower", SELF(Renderable); return retFloat(v, s->fx[FX_RADIAL_BLUR]);),
        METHOD("getRadialBlurCenter", SELF(Renderable); return retVec2(v, 0.5f, 0.5f);),
        METHOD("getDirectionalBlurPower", SELF(Renderable); return retFloat(v, s->fx[FX_DIR_BLUR]);),
        METHOD("getDirectionalBlurDirection", SELF(Renderable);
               return retVec2(v, std::cos(s->fx[FX_DIR_ANGLE]), std::sin(s->fx[FX_DIR_ANGLE]));),
        METHOD("getRippleCenter", SELF(Renderable); return retVec2(v, s->fx[FX_RIPPLE_X], s->fx[FX_RIPPLE_Y]);),
        METHOD("getRipplePower", SELF(Renderable); return retFloat(v, s->fx[FX_RIPPLE_AMP]);),
        METHOD("getRippleFrequency", SELF(Renderable); return retFloat(v, s->fx[FX_RIPPLE_FREQ]);),
        METHOD("getRippleSpeed", SELF(Renderable); return retFloat(v, s->fx[FX_RIPPLE_SPEED]);),
        METHOD("getRipplePhase", SELF(Renderable); return retFloat(v, s->fx[FX_RIPPLE_PHASE]);),
        METHOD("setRipplePhase", SELF(Renderable); s->fx[FX_RIPPLE_PHASE] = a.num(0); return 0;),
        METHOD("getRasterPower", SELF(Renderable); return retFloat(v, s->fx[FX_RASTER_AMP]);),
        METHOD("getRasterFrequency", SELF(Renderable); return retFloat(v, s->fx[FX_RASTER_FREQ]);),
        METHOD("getRasterSpeed", SELF(Renderable); return retFloat(v, s->fx[FX_RASTER_SPEED]);),
        METHOD("getRasterPhase", SELF(Renderable); return retFloat(v, s->fx[FX_RASTER_PHASE]);),
        METHOD("setRasterPhase", SELF(Renderable); s->fx[FX_RASTER_PHASE] = a.num(0); return 0;),
        METHOD("getRasterRotate", SELF(Renderable); return retFloat(v, s->fx[FX_RASTER_ROTATE]);),
        METHOD("getLensCenter", SELF(Renderable); return retVec2(v, s->fx[FX_LENS_X], s->fx[FX_LENS_Y]);),
        METHOD("getLensPower", SELF(Renderable); return retFloat(v, s->fx[FX_LENS]);),
        METHOD("getLensRadius", SELF(Renderable); return retFloat(v, s->fx[FX_LENS_RADIUS]);),
        METHOD("setRipple", SELF(Renderable);
               bool centered = a.count() >= 5;
               int k = centered ? 2 : 0;
               s->setEffect(FX_RIPPLE_X, centered ? a.num(0) : s->width / 2, a.num(5), a.num(6));
               s->setEffect(FX_RIPPLE_Y, centered ? a.num(1) : s->height / 2, a.num(5), a.num(6));
               s->setEffect(FX_RIPPLE_AMP, a.num(k), a.num(5), a.num(6));
               s->setEffect(FX_RIPPLE_FREQ, a.num(k + 1, 4), a.num(5), a.num(6));
               s->setEffect(FX_RIPPLE_SPEED, a.num(k + 2, 3), a.num(5), a.num(6)); return 0;),
        METHOD("setRaster", SELF(Renderable); int k = a.count() >= 4 ? 1 : 0;
               s->setEffect(FX_RASTER_ROTATE, k ? a.num(0) : 90, a.num(4), a.num(5));
               s->setEffect(FX_RASTER_AMP, a.num(k), a.num(4), a.num(5));
               s->setEffect(FX_RASTER_FREQ, a.num(k + 1, 4), a.num(4), a.num(5));
               s->setEffect(FX_RASTER_SPEED, a.num(k + 2, 3), a.num(4), a.num(5)); return 0;),
        METHOD("setLens", SELF(Renderable);
               if (a.count() < 4) {
                   s->fx[FX_LENS_RADIUS] = 0;
                   effect(s, a, FX_LENS);
               } else {
                   s->setEffect(FX_LENS_X, a.num(0), a.num(4), a.num(5));
                   s->setEffect(FX_LENS_Y, a.num(1), a.num(4), a.num(5));
                   s->setEffect(FX_LENS, a.num(2), a.num(4), a.num(5));
                   s->setEffect(FX_LENS_RADIUS, a.num(3), a.num(4), a.num(5));
               }
               return 0;),
        METHOD("setSurface", SELF(Renderable);
               if (!a.has(0)) { s->captureTarget = 0; return retBool(v, true); }
               if (a.kind(0) == OT_STRING) {
                   std::string name = a.str(0);
                   if (name.empty() || name == "null") { s->captureTarget = 0; return retBool(v, true); }
                   if (SpriteObj *rt = D(v)->findRenderTarget(name)) return retBool(v, attachSurface(D(v), s, rt));
                   if (D(v)->findNamedObject(name)) { s->captureTarget = 0; return retBool(v, true); }
                   if (auto *sp = dynamic_cast<SpriteObj *>(s)) {
                       if (D(v)->archive().find(name)) return retBool(v, sp->loadImage(name));
                   }
                   s->captureTarget = 0;
                   return retBool(v, false);
               }
               if (auto *o = spriteArg(v, 2)) {
                   if (o->kind == SpriteObj::RenderTarget) return retBool(v, attachSurface(D(v), s, o));
                   if (auto *sp = dynamic_cast<SpriteObj *>(s)) {
                       sp->texture = o->texture; sp->kind = o->kind; sp->srcX = o->srcX; sp->srcY = o->srcY;
                       sp->srcW = o->srcW; sp->srcH = o->srcH; sp->width = o->width; sp->height = o->height;
                       sp->screenVersion = o->screenVersion; sp->surfaceSource = o->surfaceSource;
                   }
                   return retBool(v, true);
               }
               s->captureTarget = 0;
               return retBool(v, false);),
        METHOD("setCaptureTarget", SELF(Renderable);
               if (!a.has(0)) {
                   if (auto *sp = dynamic_cast<SpriteObj *>(s); sp && sp->kind == SpriteObj::Screen) sp->copyTarget = 0;
                   else s->captureTarget = 0;
                   return 0;
               }
               if (a.kind(0) == OT_STRING) {
                   std::string name = a.str(0);
                   if (auto *sp = dynamic_cast<SpriteObj *>(s); sp && sp->kind == SpriteObj::Screen) {
                       if (name.empty() || name == "null") { sp->copyTarget = 0; return 0; }
                       SpriteObj *target = D(v)->findNamedSprite(name);
                       sp->copyTarget = (target && target != sp) ? target->id : 0;
                       return 0;
                   }
                   if (name.empty() || name == "null") { s->captureTarget = 0; return 0; }
                   attachSurface(D(v), s, D(v)->findRenderTarget(name));
                   return 0;
               }
               attachSurface(D(v), s, dynamic_cast<SpriteObj *>(objectAt(v, 2)));
               return 0;),
        METHOD("setTextureFiltering", SELF(Renderable); s->filtering = a.integer(0, 1) ? 1 : 0; return 0;),
        // Interaction
        METHOD("setClickable", SELF(Renderable); s->clickable = a.flag(0, true); return 0;),
        METHOD("getClickable", SELF(Renderable); return retBool(v, s->clickable);),
        METHOD("setChangeCursor", SELF(Renderable); s->changeCursor = a.flag(0, true); return 0;),
        METHOD("isOver", SELF(Renderable); return retBool(v, s->over);),
        METHOD("isDown", SELF(Renderable); return retBool(v, s->down);),
        METHOD("isUp", SELF(Renderable); return retBool(v, s->up);),
        METHOD("hitTest", SELF(Renderable); float x = 0, y = 0; a.vec2(0, x, y); return retBool(v, s->hitTest(x, y));),
        METHOD("isMoving", SELF(Renderable); return retBool(v, s->moveTw.active || s->pathTw.active);),
        METHOD("isFading", SELF(Renderable); return retBool(v, s->fadeTw.active);),
        METHOD("isScaling", SELF(Renderable); return retBool(v, s->scaleTw.active);),
        METHOD("isRotating", SELF(Renderable); return retBool(v, s->rotateTw.active);),
        METHOD("isShaking", SELF(Renderable); return retBool(v, s->shakeTw.active);),
        METHOD("isScrolling", SELF(Renderable); return retBool(v, s->scrollTw.active);),
        METHOD("isAction", SELF(Renderable); return retBool(v, s->moveTw.active || s->fadeTw.active || s->scaleTw.active ||
                                                                 s->rotateTw.active || s->shakeTw.active || s->pathTw.active ||
                                                                 s->colorTw.active || s->scrollTw.active);),
        // Stopping an action lands it on its final value (a finished timer alone would freeze mid-way).
        METHOD("stopAction", SELF(Renderable); for (Tween *t : {&s->moveTw, &s->fadeTw, &s->scaleTw, &s->rotateTw, &s->colorTw,
                                                                 &s->scrollTw, &s->pathTw}) { if (t->active) { s->seekTween(*t, t->duration);
                                                                 t->finish(); } } s->shakeTw.active = false; s->shakeOffX = s->shakeOffY = 0;
               return 0;),
    };
}

// ------------------------------------------------------------ SQSprite

void addGroup(SoundGroups &mix, const Args &a) {
    mix.members[a.str(0)] = {a.integer(1), std::clamp(a.num(2, 1), 0.0f, 1.0f)};
}

void setGroupFade(SoundGroups &mix, const Args &a) {
    mix.fadeIn = a.num(0, 100);
    mix.tempoIn = a.integer(1);
    mix.fadeOut = a.num(2, 100);
    mix.tempoOut = a.integer(3);
}

void seekMedia(DObject &obj, bool movie, int ms, double &position, double duration) {
    position = std::max(0, ms);
    if (duration > 0) position = std::min(position, duration);
    MediaCommand c;
    c.op = MediaCommand::Seek;
    c.id = obj.id;
    c.movie = movie;
    c.valueMs = position;
    obj.vm->queueMedia(c);
}

std::vector<MethodDef> spriteMethods() {
    return {
        METHOD("setCamera", SELF(SpriteObj);
               DObject *o = a.kind(0) == OT_STRING ? D(v)->findNamedObject(a.str(0), "SQCamera") : objectAt(v, 2);
               auto *cam = dynamic_cast<CameraObj *>(o);
               s->cameraId = cam ? cam->id : 0; s->cameraScale = 1;
               float distance = a.num(1, -1);
               if (cam && distance > 0) {
                   float h = static_cast<float>(D(v)->screenHeight());
                   if (auto *rt = dynamic_cast<SpriteObj *>(D(v)->object(s->captureTarget))) {
                       if (rt->height > 0) h = rt->height;
                   }
                   if (h > 0) s->cameraScale = cam->screenHeightAt(distance, a.num(2, -1)) / h;
               }
               return 0;),
        METHOD("create", SELF(SpriteObj); if (a.kind(0) != OT_STRING) { s->unloadMovie(); s->kind = SpriteObj::Empty; float w = a.num(0), h = a.num(1);
                   s->width = w; s->height = h; return retInt(v, 0); }
               bool ok = s->loadImage(a.str(0));
               if (ok && a.count() >= 5) {
                   float x = a.num(1), y = a.num(2), w = a.num(3), h = a.num(4);
                   if (w > 0 && h > 0) { s->srcX = x; s->srcY = y; s->srcW = w; s->srcH = h; s->width = w; s->height = h; }
               }
               return retInt(v, ok ? 0 : -1);),
        METHOD("createSubresource", SELF(SpriteObj); bool ok = s->loadImage(a.str(0)); float x = 0, y = 0, w = s->width, h = s->height;
               a.rect(1, x, y, w, h); s->srcX = x; s->srcY = y; s->srcW = w; s->srcH = h; s->width = w; s->height = h;
               return retInt(v, ok ? 0 : -1);),
        METHOD("createColor", SELF(SpriteObj); s->unloadMovie(); s->kind = SpriteObj::ColorFill; float w = static_cast<float>(D(v)->screenWidth()),
               h = static_cast<float>(D(v)->screenHeight()); int ci = 2;
               if (a.kind(0) == OT_INSTANCE || a.kind(0) == OT_TABLE) { a.vec2(0, w, h); ci = 1; } else if (a.has(0)) { w = a.num(0); h = a.num(1, h); }
               float c[4] = {1, 1, 1, 1};
               if (a.count() >= ci + 3 && (a.kind(ci) == OT_FLOAT || a.kind(ci) == OT_INTEGER)) {
                   c[0] = a.num(ci, 1); c[1] = a.num(ci + 1, 1); c[2] = a.num(ci + 2, 1);
                   if (c[0] > 1.0f || c[1] > 1.0f || c[2] > 1.0f) { c[0] /= 255.0f; c[1] /= 255.0f; c[2] /= 255.0f; }
               } else {
                   a.color(ci, c);
               }
               s->fillR = c[0]; s->fillG = c[1]; s->fillB = c[2]; s->fillA = c[3];
               s->width = w; s->height = h; return retInt(v, 0);),
        METHOD("createScreen", SELF(SpriteObj); s->unloadMovie(); s->kind = SpriteObj::Screen; s->capture = true;
               s->width = static_cast<float>(D(v)->screenWidth());
               s->texture.clear(); s->srcX = s->srcY = 0;
               s->height = static_cast<float>(D(v)->screenHeight()); s->srcW = s->width; s->srcH = s->height;
               s->screenVersion = D(v)->nextScreenVersion(); return retInt(v, 0);),
        METHOD("createScene", SELF(SpriteObj); s->unloadMovie(); s->kind = SpriteObj::Scene; s->width = a.num(1, static_cast<float>(D(v)->screenWidth()));
               s->height = a.num(2, static_cast<float>(D(v)->screenHeight())); if (DObject *o = objectAt(v, 2)) s->sceneId = o->id;
               return retInt(v, 0);),
        METHOD("createMovie", SELF(SpriteObj); const SQPakEntry *e = D(v)->archive().find(a.str(0));
               s->unloadMovie(); s->kind = SpriteObj::Movie;
               // The optional second argument describes alpha, not playback looping.
               s->texture = e ? e->key : SQPakArchive::normalize(a.str(0));
               s->srcX = s->srcY = 0;
               s->width = static_cast<float>(D(v)->screenWidth()); s->height = static_cast<float>(D(v)->screenHeight());
               s->srcW = s->width; s->srcH = s->height;
               MediaCommand c; c.op = MediaCommand::Load; c.movie = true; c.id = s->id; c.path = s->texture; D(v)->queueMedia(c);
               if (!e) D(v)->log(LogWarning, "vídeo no encontrado: " + a.str(0));
               return retInt(v, e != nullptr ? 0 : -1);),
        METHOD("setMask", SELF(SpriteObj); s->maskTexture.clear(); s->maskSprite = 0;
               if (!a.has(0)) return 0;
               if (a.kind(0) == OT_STRING) {
                   std::string name = a.str(0);
                   if (name.empty() || name == "null") return 0;
                   if (SpriteObj *m = D(v)->findNamedSprite(name)) {
                       if (m != s) s->maskSprite = m->id;
                   } else {
                       s->maskTexture = SQPakArchive::normalize(name);
                   }
               } else if (DObject *o = objectAt(v, 2)) {
                   if (auto *g = dynamic_cast<GenericObj *>(o)) s->maskTexture = g->props["texture"];
                   else if (o != s) s->maskSprite = o->id;
               }
               return 0;),
        METHOD("setDisplacementMap", SELF(SpriteObj); s->displacementMap.clear(); s->fx[FX_DISPLACEMENT] = 0;
               if (!a.has(0)) return 0;
               if (a.kind(0) == OT_STRING) {
                   std::string name = a.str(0);
                   if (name.empty() || name == "null") return 0;
                   if (auto *g = dynamic_cast<GenericObj *>(D(v)->findNamedObject(name, "SQDisplacementMap"))) {
                       s->displacementMap = g->props["texture"];
                       float strength = static_cast<float>(std::atof(g->props["strength"].c_str()));
                       s->fx[FX_DISPLACEMENT] = a.has(1) ? a.num(1) : (strength != 0 ? strength : 8.0f);
                   } else {
                       s->displacementMap = SQPakArchive::normalize(name);
                       s->fx[FX_DISPLACEMENT] = a.num(1, 8);
                   }
               } else if (auto *g = dynamic_cast<GenericObj *>(objectAt(v, 2))) {
                   s->displacementMap = g->props["texture"];
                   s->fx[FX_DISPLACEMENT] = static_cast<float>(std::atof(g->props["strength"].c_str()));
                   if (a.has(1)) s->fx[FX_DISPLACEMENT] = a.num(1);
               }
               return 0;),
        METHOD("setDiffuseOnly", SELF(SpriteObj); s->diffuseOnly = a.flag(0, true); return 0;),
        METHOD("setCapture", SELF(SpriteObj); s->capture = a.flag(0, true); return 0;),
        METHOD("setCopyTarget", SELF(SpriteObj);
               if (!a.has(0)) { s->copyTarget = 0; return 0; }
               if (a.kind(0) == OT_STRING) {
                   std::string name = a.str(0);
                   if (name.empty() || name == "null") { s->copyTarget = 0; return 0; }
                   SpriteObj *target = D(v)->findRenderTarget(name);
                   if (!target) target = D(v)->findNamedSprite(name);
                   s->copyTarget = (target && target != s) ? target->id : 0;
                   return 0;
               }
               DObject *o = objectAt(v, 2);
               s->copyTarget = (o && o != s) ? o->id : 0;
               return 0;),
        METHOD("setDelayRendering", SELF(SpriteObj); s->delayRendering = a.flag(0, true); return 0;),
        METHOD("isDelayedRendering", SELF(SpriteObj); return retBool(v, s->delayRendering);),
        METHOD("clear", SELF(SpriteObj); s->unloadMovie();
               s->kind = SpriteObj::Empty; s->texture.clear(); s->width = s->height = 0; s->maskTexture.clear(); s->rule.clear();
               s->splitCols = s->splitRows = 0; s->splitActions.clear(); return 0;),
        METHOD("transition", SELF(SpriteObj);
               if (a.count() >= 5 && a.kind(3) == OT_STRING) {
                   // Real Diesel: transition(src, dst, rate, filename, time, tempo)
                   float srcA = normAlpha(a.num(0, 0)), dstA = normAlpha(a.num(1, 1));
                   s->ruleVague = std::max(0.0f, std::min(1.0f, a.num(2) > 1 ? a.num(2) / 255.0f : a.num(2)));
                   s->rule = SQPakArchive::normalize(a.str(3));
                   if (!s->rule.empty() && !D(v)->archive().contains(s->rule)) { const SQPakEntry *e = nullptr;
                       for (const char *ext : {".png", ".webp", ".bmp", ".jpg"}) { e = D(v)->archive().find(s->rule + ext); if (e) break; }
                       if (e) s->rule = e->key; }
                   double time = a.num(4, 500);
                   // The progress already runs src -> dst. A rule image is swept backwards when the
                   // coverage falls; without a rule the progress is the alpha itself, never inverted.
                   s->ruleReverse = !s->rule.empty() && dstA < srcA;
                   s->transitionProgress = srcA;
                   if (time <= 0) { s->transitionTw = {}; s->transitionProgress = dstA; }
                   else { s->transitionTw.start(1, &srcA, &dstA, time, a.num(5)); }
                   return 0;
               }
               int t0 = a.kind(0) == OT_STRING ? 1 : 0; int r0 = t0 ? 0 : 1;
               s->rule = a.kind(r0) == OT_STRING ? SQPakArchive::normalize(a.str(r0)) : std::string();
               if (!s->rule.empty() && !D(v)->archive().contains(s->rule)) { const SQPakEntry *e = nullptr;
                   for (const char *ext : {".png", ".webp", ".bmp", ".jpg"}) { e = D(v)->archive().find(s->rule + ext); if (e) break; }
                   if (e) s->rule = e->key; }
               s->ruleVague = std::max(0.0f, std::min(1.0f, a.num(2) > 1 ? a.num(2) / 255.0f : a.num(2)));
               s->ruleReverse = a.flag(3, false); float z = 0, o = 1; double time = a.num(t0, 500);
               if (time <= 0) { s->transitionTw = {}; s->transitionProgress = 1; return 0; }
               s->transitionProgress = 0; s->transitionTw.start(1, &z, &o, time, a.num(4)); return 0;),
        METHOD("isTransition", SELF(SpriteObj); return retBool(v, s->transitionTw.active);),
        METHOD("isTransitioning", SELF(SpriteObj); return retBool(v, s->transitionTw.active);),
        METHOD("isCaptureEnabled", SELF(SpriteObj); return retBool(v, s->capture);),
        METHOD("splitFace", SELF(SpriteObj); s->splitCols = std::max(0, a.integer(0)); s->splitRows = std::max(0, a.integer(1, s->splitCols));
               s->splitActions.clear(); s->splitElapsed = -1; return 0;),
        METHOD("clearSplitAction", SELF(SpriteObj); s->splitActions.clear(); s->splitElapsed = -1; return 0;),
        METHOD("pushSplitAction", SELF(SpriteObj); SpriteObj::SplitAction act; act.delayMs = a.num(0); act.timeMs = a.num(1, 500);
               act.dx = a.num(2); act.dy = a.num(3); act.alpha = normAlpha(a.num(4, 0)); act.scale = a.num(5, 1);
               act.rotation = a.num(6); act.accel = a.num(7); s->splitActions.push_back(act); return 0;),
        METHOD("beginSplitAction", SELF(SpriteObj); s->splitElapsed = 0; return 0;),
        METHOD("isSplitAction", SELF(SpriteObj); if (s->splitElapsed < 0) return retBool(v, false);
               double end = 0; size_t n = static_cast<size_t>(std::max(1, s->splitCols * s->splitRows));
               for (auto &act : s->splitActions) end = std::max(end, act.delayMs * (s->splitActions.size() == 1 ? n : 1) + act.timeMs);
               return retBool(v, s->splitElapsed < end);),
        // Movie playback (createMovie) and live screen capture (createScreen / capture sprite)
        METHOD("play", SELF(SpriteObj);
               if (s->kind == SpriteObj::Screen) { s->capture = true; return 0; }
               if (s->kind != SpriteObj::Movie) return 0; if (a.has(0)) s->movieLoop = a.flag(0);
               if (s->movieFinished) s->moviePosMs = 0;
               s->moviePlaying = true; s->moviePaused = false; s->movieFinished = false;
               MediaCommand c; c.op = MediaCommand::Play; c.movie = true; c.id = s->id; c.path = s->texture; D(v)->queueMedia(c); return 0;),
        METHOD("stop", SELF(SpriteObj);
               if (s->kind == SpriteObj::Screen) { s->capture = false; return 0; }
               if (s->kind != SpriteObj::Movie) return 0; s->moviePlaying = false; s->moviePaused = false; s->moviePosMs = 0;
               MediaCommand c; c.op = MediaCommand::Stop; c.movie = true; c.id = s->id; D(v)->queueMedia(c); return 0;),
        METHOD("pause", SELF(SpriteObj); if (s->kind != SpriteObj::Movie || !s->moviePlaying) return 0; s->moviePaused = true;
               MediaCommand c; c.op = MediaCommand::Pause; c.movie = true; c.id = s->id; D(v)->queueMedia(c); return 0;),
        METHOD("onResume", SELF(SpriteObj); if (s->kind != SpriteObj::Movie || !s->moviePaused) return 0; s->moviePaused = false;
               MediaCommand c; c.op = MediaCommand::Resume; c.movie = true; c.id = s->id; D(v)->queueMedia(c); return 0;),
        METHOD("seek", SELF(SpriteObj); if (s->kind == SpriteObj::Movie) {
                   seekMedia(*s, true, a.integer(0), s->moviePosMs, s->movieDurMs);
                   s->movieFinished = false;
               } return 0;),
        METHOD("setVolume", SELF(SpriteObj); s->movieVolumeTw.setScalar(s->movieVolume, normVolume(a.num(0, 1)), a.num(1), a.integer(2)); return 0;),
        METHOD("getVolume", SELF(SpriteObj); return retFloat(v, s->movieVolumeTw.current(s->movieVolume));),
        METHOD("getVolumeTimer", SELF(SpriteObj); return retFloat(v, static_cast<float>(s->movieVolumeTw.elapsed));),
        METHOD("setVolumeTimer", SELF(SpriteObj); s->movieVolumeTw.seekScalar(a.num(0)); return 0;),
        METHOD("setLoop", SELF(SpriteObj); s->movieLoop = a.flag(0, true); return 0;),
        METHOD("isPlaying", SELF(SpriteObj); return retBool(v, s->moviePlaying && !s->moviePaused);),
        METHOD("isPaused", SELF(SpriteObj); return retBool(v, s->moviePaused);),
        METHOD("getDurationTime", SELF(SpriteObj); return retInt(v, static_cast<int>(s->movieDurMs));),
        METHOD("getRemainTime", SELF(SpriteObj); return retInt(v, static_cast<int>(std::max(0.0, s->movieDurMs - s->moviePosMs)));),
        METHOD("getTotalTime", SELF(SpriteObj); return retInt(v, static_cast<int>(s->movieDurMs));),
        METHOD("addSoundGroup", SELF(SpriteObj); addGroup(s->movieGroups, a); return 0;),
        METHOD("setVolumeControlFadeTime", SELF(SpriteObj); setGroupFade(s->movieGroups, a); return 0;),
        METHOD("getCameraScale", SELF(SpriteObj); float sc = s->projectedCameraScale(); return retVec2(v, sc, sc);),
        METHOD("getTexturePath", SELF(SpriteObj); return retString(v, s->texture);),
        METHOD("saveImage", SELF(SpriteObj);
               std::string real = D(v)->sandboxPath(a.str(0));
               if (real.empty()) return retInt(v, -1);
               size_t slash = real.find_last_of('/');
               if (slash != std::string::npos && slash > 0) D(v)->ensureDirectory(real.substr(0, slash));
               int w = a.integer(1, static_cast<int>(s->width));
               int h = a.integer(2, static_cast<int>(s->height));
               int fmt = a.integer(3, 1);
               if (w <= 0) w = D(v)->screenWidth();
               if (h <= 0) h = D(v)->screenHeight();
               uint32_t sv = (s->kind == SpriteObj::Screen) ? s->screenVersion : 0;
               bool ok = D(v)->host()->saveSpriteImage(real, sv, s->texture, w, h, fmt, sv ? D(v)->captureIndex(*s) : 0);
               return retInt(v, ok ? 0 : -1);),
    };
}

std::vector<MethodDef> renderTargetMethods() {
    return {
        METHOD("create", SELF(SpriteObj);
               float w = static_cast<float>(D(v)->screenWidth()), h = static_cast<float>(D(v)->screenHeight());
               if (a.has(0)) a.vec2(0, w, h);
               bool captureMode = a.count() >= 3 && a.flag(2);
               s->width = w; s->height = h;
               s->srcX = s->srcY = 0; s->srcW = w; s->srcH = h;
               if (captureMode) {
                   s->kind = SpriteObj::Screen;
                   s->capture = true;
                   s->texture.clear();
                   s->screenVersion = D(v)->nextScreenVersion();
               } else {
                   s->kind = SpriteObj::RenderTarget;
               }
               return retInt(v, 0);),
    };
}

// ------------------------------------------------------------ SQText

int glyphIndexByOrder(TextObj *t, int index, bool ruby) {
    if (t->dirty) t->layout();
    int n = 0;
    for (size_t i = 0; i < t->glyphs.size(); ++i) {
        if (t->glyphs[i].ruby != ruby) continue;
        if (n == index) return static_cast<int>(i);
        ++n;
    }
    return -1;
}

void charEffect(CharEffect &fx, const Args &a, int kindOf) {
    fx.enabled = true;
    fx.timeMs = a.num(0, 300);
    switch (kindOf) {
        case 0: fx.fromAlpha = normAlpha(a.num(1, 0)); fx.accel = a.num(2); break;
        case 1: fx.dx = a.num(1); fx.dy = a.num(2); fx.accel = a.num(3); break;
        case 2: fx.fromScale = a.num(1, 0); fx.accel = a.num(2); break;
        case 3: fx.fromRotation = a.num(1); fx.accel = a.num(2); break;
        case 4: fx.shake = a.num(1, 4); fx.random = false; break;
        case 5: fx.shake = a.num(1, 4); fx.random = true; break;
    }
}

std::vector<MethodDef> textMethods() {
    return {
        METHOD("create", SELF(TextObj);
               if (a.count() == 1 && a.kind(0) == OT_STRING) {
                   s->clear(); s->print(a.str(0), false);
                   return retInt(v, 0);
               }
               if (a.kind(0) == OT_STRING) { s->fontName = a.str(0); s->fontSize = D(v)->resolveFontSize(s->fontName, s->fontSize); }
               if (a.has(1)) s->fontSize = a.num(1);
               if (a.has(2)) s->fieldW = a.num(2); if (a.has(3)) s->fieldH = a.num(3); s->dirty = true; return retInt(v, 0);),
        METHOD("initialize", SELF(TextObj); s->clear(); if (a.kind(0) == OT_STRING) s->fontName = a.str(0); if (a.has(1)) s->fontSize = a.num(1);
               return retInt(v, 0);),
        // Like the reference engine, print() appends to the current text (clear() empties it)
        // and starts typing the new characters at the current speed.
        METHOD("print", SELF(TextObj); std::string t = a.str(0); if (t.empty()) return retInt(v, -1);
               s->print(t, !s->markup.empty()); return retInt(v, 0);),
        METHOD("clear", SELF(TextObj); s->clear(); return 0;),
        METHOD("setField", SELF(TextObj); float w = s->fieldW, h = s->fieldH; a.vec2(0, w, h); s->fieldW = w; s->fieldH = h;
               if (a.count() >= 3) s->fieldType = a.integer(2); s->dirty = true; return 0;),
        METHOD("getFieldSize", SELF(TextObj); return retVec2(v, s->fieldW, s->fieldH);),
        METHOD("getFieldType", SELF(TextObj); return retInt(v, s->fieldType);),
        METHOD("setPitchSpace", SELF(TextObj); s->pitch = a.num(0); s->dirty = true; return 0;),
        METHOD("setRowSpace", SELF(TextObj); s->rowSpace = a.num(0); s->dirty = true; return 0;),
        METHOD("setRubyOffset", SELF(TextObj); s->rubyOffset = a.num(0); s->dirty = true; return 0;),
        METHOD("setRubyMarginRate", SELF(TextObj); s->rubyMarginRate = a.num(0); s->dirty = true; return 0;),
        METHOD("setFont", SELF(TextObj); s->fontName = a.str(0);
               s->fontSize = a.has(1) ? a.num(1) : D(v)->resolveFontSize(s->fontName, s->fontSize); s->dirty = true; return 0;),
        METHOD("setFontSize", SELF(TextObj); s->fontSize = a.num(0, s->fontSize); s->dirty = true; return 0;),
        METHOD("setRubyFont", SELF(TextObj); s->rubyFontName = a.str(0);
               s->rubyFontSize = a.has(1) ? a.num(1) : D(v)->resolveFontSize(s->rubyFontName, s->rubyFontSize); s->dirty = true; return 0;),
        METHOD("setShadow", SELF(TextObj); s->shadow = a.flag(0, true); if (a.has(1)) s->shadowDX = a.num(1); if (a.has(2)) s->shadowDY = a.num(2);
               return 0;),
        METHOD("setShadowShadingParameter", SELF(TextObj); s->shadowShading = a.num(0); return 0;),
        METHOD("setFontColor", SELF(TextObj); float c[4] = {s->fontR, s->fontG, s->fontB, s->fontA}; double t = 0; float acc = 0;
               parseVertexOrColor(a, 0, c, t, acc);
               s->fontR = c[0]; s->fontG = c[1]; s->fontB = c[2]; s->fontA = c[3]; s->dirty = true; return 0;),
        METHOD("setCharacterColor", SELF(TextObj); float c[4] = {s->fontR, s->fontG, s->fontB, s->fontA}; double t = 0; float acc = 0;
               parseVertexOrColor(a, 1, c, t, acc);
               s->charColors[a.integer(0)] = std::vector<float>(c, c + 4); s->dirty = true; return 0;),
        METHOD("setRubyColor", SELF(TextObj); float c[4] = {s->rubyR, s->rubyG, s->rubyB, s->rubyA}; double t = 0; float acc = 0;
               // Framework form: (index, vertex, r, g, b, time, tempo). Without the leading index the
               // colour starts at 0; reading it from 1 would take a duration as the alpha.
               parseVertexOrColor(a, (a.count() >= 7 || (a.count() >= 5 && a.kind(1) == OT_INTEGER &&
                                                          a.integer(1) >= -1 && a.integer(1) <= 4)) ? 1 : 0, c, t, acc);
               s->rubyR = c[0]; s->rubyG = c[1]; s->rubyB = c[2]; s->rubyA = c[3]; s->dirty = true; return 0;),
        METHOD("setShadowColor", SELF(TextObj); float c[4] = {s->shadowR, s->shadowG, s->shadowB, s->shadowA}; double t = 0; float acc = 0;
               parseVertexOrColor(a, 0, c, t, acc);
               s->shadowR = c[0]; s->shadowG = c[1]; s->shadowB = c[2]; s->shadowA = c[3]; return 0;),
        METHOD("getFontColor", SELF(TextObj);
               if (a.has(0) && a.integer(0) < 0) return retColor4(v, s->fontR, s->fontG, s->fontB, s->fontA);
               return retColor(v, s->fontR, s->fontG, s->fontB, s->fontA);),
        METHOD("getShadowColor", SELF(TextObj);
               if (a.has(0) && a.integer(0) < 0) return retColor4(v, s->shadowR, s->shadowG, s->shadowB, s->shadowA);
               return retColor(v, s->shadowR, s->shadowG, s->shadowB, s->shadowA);),
        METHOD("setCharacterBaseAlpha", SELF(TextObj); s->charBaseAlpha = normAlpha(a.num(a.count() >= 2 ? 1 : 0, 1)); return 0;),
        METHOD("getCharacterBaseAlpha", SELF(TextObj); return retFloat(v, s->charBaseAlpha);),
        METHOD("setRubyBaseAlpha", SELF(TextObj); s->rubyBaseAlpha = normAlpha(a.num(a.count() >= 2 ? 1 : 0, 1)); return 0;),
        METHOD("getRubyBaseAlpha", SELF(TextObj); return retFloat(v, s->rubyBaseAlpha);),
        // beginType only gates the sweep that print() started; it never restarts it.
        METHOD("beginType", SELF(TextObj); s->typeBegin = a.has(0) ? a.flag(0) : true; return 0;),
        METHOD("resetType", SELF(TextObj); s->resetType(); return 0;),
        METHOD("pushAll", SELF(TextObj); s->pushAll(); return 0;),
        METHOD("isTyping", SELF(TextObj); return retBool(v, s->isTyping());),
        METHOD("getBeginType", SELF(TextObj); return retBool(v, s->typeBegin);),
        // Native units: speed 0..1 (the framework passes text_speed * 0.001, 0 = instant),
        // typing times and threshold in seconds (the framework passes ms * 0.001).
        METHOD("setTypingSpeed", SELF(TextObj); s->setTypingSpeed(a.num(0, s->typingSpeed)); return 0;),
        METHOD("getTypingSpeed", SELF(TextObj); return retFloat(v, s->typingSpeed);),
        METHOD("setMinTypingTime", SELF(TextObj); s->minTypingTime = a.num(0); return 0;),
        METHOD("getMinTypingTime", SELF(TextObj); return retFloat(v, 0.016666668f / TextObj::typingRateFor(s->minTypingTime) * 255.0f);),
        METHOD("setMaxTypingTime", SELF(TextObj); s->maxTypingTime = a.num(0); return 0;),
        METHOD("getMaxTypingTime", SELF(TextObj); return retFloat(v, 0.016666668f / TextObj::typingRateFor(s->maxTypingTime) * 255.0f);),
        // Stored as an alpha: whole glyphs appear once they reach it (no fade-in).
        METHOD("setTypingThreshold", SELF(TextObj); s->typingThreshold = static_cast<int>(static_cast<double>(a.num(0)) * 255.0);
               return 0;),
        METHOD("getTypingAlphaRange", SELF(TextObj); return retFloat(v, s->typeRange * 0.003921569f);),
        // Timers in ms. The reference engine answers getDurationTime with the total time.
        METHOD("getTotalTime", SELF(TextObj); return retFloat(v, s->typeDuration);),
        METHOD("getDurationTime", SELF(TextObj); return retFloat(v, s->typeDuration);),
        METHOD("getRemainTime", SELF(TextObj); return retFloat(v, static_cast<float>(s->typeDuration - s->typeElapsed));),
        METHOD("getTypingTimer", SELF(TextObj); return retFloat(v, static_cast<float>(s->typeElapsed));),
        METHOD("setTypingTimer", SELF(TextObj); s->setTypingTimer(a.num(0)); return 0;),
        METHOD("getString", SELF(TextObj); return retString(v, s->plainString());),
        METHOD("getLength", SELF(TextObj); if (s->dirty) s->layout(); return retInt(v, s->glyphCount);),
        METHOD("getVisibleLength", SELF(TextObj); if (s->dirty) s->layout(); return retInt(v, s->visibleCount());),
        METHOD("getCharacterRect", SELF(TextObj); int i = glyphIndexByOrder(s, a.integer(0), false);
               if (i < 0) return retRect(v, 0, 0, 0, 0); const Glyph &g = s->glyphs[static_cast<size_t>(i)];
               return retRect(v, s->x + g.x, s->y + g.y, g.w, g.h);),
        METHOD("getRubyRect", SELF(TextObj); int i = glyphIndexByOrder(s, a.integer(0), true);
               if (i < 0) return retRect(v, 0, 0, 0, 0); const Glyph &g = s->glyphs[static_cast<size_t>(i)];
               return retRect(v, s->x + g.x, s->y + g.y, g.w, g.h);),
        METHOD("fadeCharacter", SELF(TextObj); charEffect(s->charFx, a, 0); return 0;),
        METHOD("moveCharacter", SELF(TextObj); charEffect(s->charFx, a, 1); return 0;),
        METHOD("scaleCharacter", SELF(TextObj); charEffect(s->charFx, a, 2); return 0;),
        METHOD("rotateCharacter", SELF(TextObj); charEffect(s->charFx, a, 3); return 0;),
        METHOD("shakeCharacter", SELF(TextObj); charEffect(s->charFx, a, 4); return 0;),
        METHOD("randomShakeCharacter", SELF(TextObj); charEffect(s->charFx, a, 5); return 0;),
        METHOD("fadeRuby", SELF(TextObj); charEffect(s->rubyFx, a, 0); return 0;),
        METHOD("moveRuby", SELF(TextObj); charEffect(s->rubyFx, a, 1); return 0;),
        METHOD("scaleRuby", SELF(TextObj); charEffect(s->rubyFx, a, 2); return 0;),
        METHOD("rotateRuby", SELF(TextObj); charEffect(s->rubyFx, a, 3); return 0;),
        METHOD("shakeRuby", SELF(TextObj); charEffect(s->rubyFx, a, 4); return 0;),
        METHOD("randomShakeRuby", SELF(TextObj); charEffect(s->rubyFx, a, 5); return 0;),
        METHOD("resetCharacterAction", SELF(TextObj); s->charFx = CharEffect(); s->rubyFx = CharEffect(); return 0;),
        METHOD("getCharacterTimer", SELF(TextObj); double total = s->typeDuration + (s->charFx.enabled ? s->charFx.timeMs : 0.0);
               return retInt(v, static_cast<int>(std::max(0.0, total - s->typeElapsed)));),
        METHOD("setCharacterTimer", SELF(TextObj); s->setTypingTimer(a.num(0)); return 0;),
    };
}

// ------------------------------------------------------------ SQSound / SQSound3D / SQSoundDevice

void setPlayCount(SoundObj &sound, int count) {
    sound.playCount = count;
    sound.loop = count < 0 || count > 1;
}

template <class Key>
void setMixVolume(std::map<Key, float> &values, std::map<Key, Tween> &fades, const Key &key, const Args &a) {
    float &target = values.emplace(key, 1.0f).first->second;
    fades[key].setScalar(target, normVolume(a.num(1, 1)), a.num(2), a.integer(3));
}

std::vector<MethodDef> soundMethods() {
    return {
        METHOD("create", SELF(SoundObj); if (a.kind(0) == OT_STRING) return retInt(v, s->load(a.str(0)) ? 0 : -1); return retInt(v, 0);),
        METHOD("load", SELF(SoundObj); return retInt(v, s->load(a.str(0)) ? 0 : -1);),
        METHOD("play", SELF(SoundObj); if (a.kind(0) == OT_BOOL) { setPlayCount(*s, a.flag(0) ? -1 : 0); s->play(a.num(1)); }
               else { if (a.has(1)) setPlayCount(*s, a.flag(1) ? -1 : 0); s->play(a.num(0)); } return 0;),
        METHOD("seek", SELF(SoundObj); if (s->path.empty()) return 0;
               seekMedia(*s, false, a.integer(0), s->posMs, s->durMs);
               s->seekPending = !s->playing; s->finished = false; s->pulse = s->amplitude = 0; return 0;),
        METHOD("stop", SELF(SoundObj); s->stop(a.num(0)); return 0;),
        METHOD("pause", SELF(SoundObj); if (!s->playing) return 0; s->paused = true; MediaCommand c; c.op = MediaCommand::Pause; c.id = s->id;
               D(v)->queueMedia(c); return 0;),
        METHOD("onResume", SELF(SoundObj); if (!s->paused) return 0; s->paused = false; MediaCommand c; c.op = MediaCommand::Resume; c.id = s->id;
               D(v)->queueMedia(c); return 0;),
        METHOD("setVolume", SELF(SoundObj); s->volumeTw.setScalar(s->volume, normVolume(a.num(0, 1)), a.num(1), a.integer(2));
               s->stopAfterFade = s->volume == 0 && s->playing;
               if (s->stopAfterFade && !s->volumeTw.active) s->stop(0);
               return 0;),
        METHOD("getVolume", SELF(SoundObj); return retFloat(v, s->volumeTw.current(s->volume));),
        METHOD("setPan", SELF(SoundObj); float p = a.num(0); if (p > 1 || p < -1) p /= 100.0f;
               s->panTw.setScalar(s->pan, std::clamp(p, -1.0f, 1.0f), a.num(1), a.integer(2)); return 0;),
        METHOD("getPan", SELF(SoundObj); return retFloat(v, s->panTw.current(s->pan));),
        METHOD("setFrequency", SELF(SoundObj); float f = a.num(0, 1); if (f > 8.0f) f /= 44100.0f;
               s->frequencyTw.setScalar(s->frequency, std::clamp(f, 0.0f, 8.0f), a.num(1), a.integer(2));
               return 0;),
        METHOD("getFrequency", SELF(SoundObj); return retFloat(v, s->frequencyTw.current(s->frequency));),
        METHOD("setType", SELF(SoundObj); s->type = a.integer(0); return 0;),
        METHOD("getType", SELF(SoundObj); return retInt(v, s->type);),
        METHOD("setLoop", SELF(SoundObj); int start = a.integer(1), end = a.integer(2);
               if (start < 0 || end < start) return 0;
               setPlayCount(*s, a.kind(0) == OT_BOOL ? (a.flag(0) ? -1 : 0) : a.integer(0));
               s->loopStartMs = start; s->loopEndMs = end;
               return 0;),
        METHOD("isPlaying", SELF(SoundObj); return retBool(v, s->playing && !s->paused);),
        METHOD("isPaused", SELF(SoundObj); return retBool(v, s->paused);),
        METHOD("getDurationTime", SELF(SoundObj); return retInt(v, static_cast<int>(s->durMs));),
        METHOD("getRemainTime", SELF(SoundObj); return retInt(v, static_cast<int>(std::max(0.0, s->durMs - s->posMs)));),
        METHOD("getTotalTime", SELF(SoundObj); return retInt(v, static_cast<int>(s->durMs));),
        METHOD("getPulse", SELF(SoundObj); return retFloat(v, s->pulse);),
        METHOD("getAmplitude", SELF(SoundObj); return retFloat(v, s->amplitude);),
        METHOD("setEcho", SELF(SoundObj); if (a.kind(0) == OT_BOOL && !a.flag(0)) { s->echoDelay = s->echoFeedback = s->echoMix = 0; return 0; }
               if (a.count() >= 5) {
                   // The host has a single delay line. The framework sends equal L/R delays.
                   s->echoMix = std::clamp(a.num(0) * 0.01f, 0.0f, 1.0f);
                   s->echoFeedback = std::clamp(a.num(1) * 0.01f, 0.0f, 1.0f);
                   s->echoDelay = std::clamp(a.num(2), 1.0f, 2000.0f); return 0;
               }
               s->echoDelay = a.num(0, 250); s->echoFeedback = a.num(1, 0.3f); s->echoMix = a.num(2, 0.3f); return 0;),
        METHOD("setPresetReverb", SELF(SoundObj); s->reverbPreset = a.integer(0, -1); return 0;),
        METHOD("addSoundGroup", SELF(SoundObj); addGroup(s->groups, a); return 0;),
        METHOD("removeSoundGroup", SELF(SoundObj); s->groups.members.erase(a.str(0)); return 0;),
        METHOD("setVolumeControlFadeTime", SELF(SoundObj); setGroupFade(s->groups, a); return 0;),
        METHOD("getVolumeTimer", SELF(SoundObj); return retFloat(v, static_cast<float>(s->volumeTw.elapsed));),
        METHOD("setVolumeTimer", SELF(SoundObj); s->volumeTw.seekScalar(a.num(0));
               if (!s->volumeTw.active && s->stopAfterFade) s->stop(0); return 0;),
        METHOD("getPanTimer", SELF(SoundObj); return retFloat(v, static_cast<float>(s->panTw.elapsed));),
        METHOD("setPanTimer", SELF(SoundObj); s->panTw.seekScalar(a.num(0)); return 0;),
        METHOD("getFrequencyTimer", SELF(SoundObj); return retFloat(v, static_cast<float>(s->frequencyTw.elapsed));),
        METHOD("setFrequencyTimer", SELF(SoundObj); s->frequencyTw.seekScalar(a.num(0)); return 0;),
        METHOD("isFading", SELF(SoundObj); return retBool(v, s->volumeTw.active);),
    };
}

std::vector<MethodDef> sound3DMethods() {
    return {
        METHOD("setPosition", SELF(SoundObj); a.vec3(0, s->x3, s->y3, s->z3); s->pan = std::max(-1.0f, std::min(1.0f, s->x3 / 100.0f)); return 0;),
        METHOD("getPosition", SELF(SoundObj); return retVec3(v, s->x3, s->y3, s->z3);),
        METHOD("setListener", SELF(SoundObj); (void)s; return 0;),
    };
}

std::vector<MethodDef> soundDeviceMethods() {
    return {
        METHOD("setMasterVolume", Args a(v); D(v)->masterVolume = normVolume(a.num(0, 1)); return 0;),
        METHOD("getMasterVolume", return retFloat(v, D(v)->masterVolume);),
        METHOD("setTypeVolume", Args a(v); setMixVolume(D(v)->typeVolumes, D(v)->typeFades, a.integer(0), a); return 0;),
        METHOD("getTypeVolume", Args a(v); return retFloat(v, D(v)->typeVolume(a.integer(0)));),
        METHOD("setGroupVolume", Args a(v); setMixVolume(D(v)->groupVolumes, D(v)->groupFades, a.str(0), a); return 0;),
        METHOD("getGroupVolume", Args a(v); return retFloat(v, D(v)->groupVolume(a.str(0)));),
        METHOD("isAvailable", return retBool(v, true);),
        METHOD("stopAll", for (auto &kv : D(v)->objects()) { if (auto *s = dynamic_cast<SoundObj *>(kv.second)) { if (s->playing) s->stop(0); } }
               return 0;),
    };
}

// ------------------------------------------------------------ SQFile

std::vector<MethodDef> fileMethods() {
    return {
        METHOD("open", SELF(FileObj); std::string mode = "r";
               if (a.kind(1) == OT_INTEGER || a.kind(1) == OT_FLOAT) {
                   int m = a.integer(1, 0);
                   mode = (m == 1) ? "w" : (m == 2 ? "r+" : "r");
               } else if (a.has(1)) {
                   mode = a.str(1, "r");
               }
               return retInt(v, s->open(a.str(0), mode) ? 0 : -1);),
        METHOD("close", SELF(FileObj); s->close(); return 0;),
        METHOD("isOpened", SELF(FileObj); return retBool(v, s->opened);),
        METHOD("setStringCodePage", SELF(FileObj); s->codePage = a.integer(0, 65001); return 0;),
        METHOD("readString", SELF(FileObj); if (!s->opened) return retNull(v); std::string out;
               // The argument is the framework's `line` flag: false / 0 reads a NUL-terminated string
               // (newlines preserved), true / 1 or no argument reads one line. Every mode returns null at
               // end of file: the framework's load loops read until null.
               const bool hasMode = a.has(0) && a.kind(0) != OT_NULL;
               if (hasMode && a.integer(0) == 0) {
                   if (s->pos >= s->data.size()) return retNull(v);
                   while (s->pos < s->data.size() && s->data[s->pos] != 0) out.push_back(static_cast<char>(s->data[s->pos++]));
                   if (s->pos < s->data.size() && s->data[s->pos] == 0) ++s->pos;
               } else if (hasMode && a.kind(0) == OT_INTEGER && a.integer(0) > 1) {
                   // Fixed byte count (no framework caller; kept for scripts that pass a length).
                   if (s->pos >= s->data.size()) return retNull(v);
                   size_t n = static_cast<size_t>(a.integer(0));
                   n = std::min(n, s->data.size() - s->pos);
                   out.assign(reinterpret_cast<const char *>(s->data.data()) + s->pos, n);
                   s->pos += n;
               } else {
                   // Line mode: readString(), readString(null) or readString(1 / true)
                   if (s->pos >= s->data.size()) return retNull(v);
                   while (s->pos < s->data.size() && s->data[s->pos] != '\n' && s->data[s->pos] != 0) out.push_back(static_cast<char>(s->data[s->pos++]));
                   if (s->pos < s->data.size()) ++s->pos;
                   if (!out.empty() && out.back() == '\r') out.pop_back();
               }
               if (s->codePage != 65001) out = D(v)->host()->toUTF8(out, s->codePage);
               return retString(v, out);),
        METHOD("readInteger", SELF(FileObj); if (!s->opened || s->pos + 4 > s->data.size()) return retInt(v, 0);
               int32_t n; std::memcpy(&n, s->data.data() + s->pos, 4); s->pos += 4; return retInt(v, n);),
        METHOD("readFloat", SELF(FileObj); if (!s->opened || s->pos + 4 > s->data.size()) return retFloat(v, 0);
               float f; std::memcpy(&f, s->data.data() + s->pos, 4); s->pos += 4; return retFloat(v, f);),
        METHOD("writeString", SELF(FileObj); if (!s->opened || !s->writable) return retInt(v, -1); std::string str = a.str(0);
               bool writeNull = a.has(1) && a.flag(1);
               size_t total = str.size() + (writeNull ? 1 : 0);
               if (s->pos + total > s->data.size()) s->data.resize(s->pos + total);
               if (!str.empty()) std::memcpy(s->data.data() + s->pos, str.data(), str.size());
               if (writeNull) s->data[s->pos + str.size()] = 0;
               s->pos += total; s->dirty = true;
               return retInt(v, 0);),
        METHOD("writeInteger", SELF(FileObj); if (!s->opened || !s->writable) return retInt(v, -1); int32_t n = a.integer(0);
               if (s->pos + 4 > s->data.size()) s->data.resize(s->pos + 4); std::memcpy(s->data.data() + s->pos, &n, 4); s->pos += 4;
               s->dirty = true; return retInt(v, 0);),
        METHOD("writeFloat", SELF(FileObj); if (!s->opened || !s->writable) return retInt(v, -1); float f = a.num(0);
               if (s->pos + 4 > s->data.size()) s->data.resize(s->pos + 4); std::memcpy(s->data.data() + s->pos, &f, 4); s->pos += 4;
               s->dirty = true; return retInt(v, 0);),
        METHOD("getFileSize", SELF(FileObj); return retInt(v, static_cast<int>(s->data.size()));),
        METHOD("seekStart", SELF(FileObj); s->pos = std::min(s->data.size(), static_cast<size_t>(std::max(0, a.integer(0)))); return 0;),
        METHOD("seekEnd", SELF(FileObj); long p = static_cast<long>(s->data.size()) - std::max(0, a.integer(0));
               s->pos = static_cast<size_t>(std::max(0L, p)); return 0;),
        METHOD("seek", SELF(FileObj); long base = static_cast<long>(s->pos); int origin = a.integer(1, 1);
               if (origin == 0) base = 0; else if (origin == 2) base = static_cast<long>(s->data.size());
               long p = base + a.integer(0); p = std::max(0L, std::min(static_cast<long>(s->data.size()), p));
               s->pos = static_cast<size_t>(p); return 0;),
        METHOD("getFilePosition", SELF(FileObj); return retInt(v, static_cast<int>(s->pos));),
        METHOD("isEOF", SELF(FileObj); return retBool(v, s->pos >= s->data.size());),
    };
}

// ------------------------------------------------------------ SQAction1D

std::vector<MethodDef> actionMethods() {
    return {
        // Real Diesel SQAction1D API
        METHOD("setAction", SELF(ActionObj); s->setAction(a.num(0), a.num(1), a.num(2), a.integer(3, 0)); return 0;),
        METHOD("resetNow", SELF(ActionObj); s->recompute(); return 0;),
        METHOD("resetTimer", SELF(ActionObj); s->elapsed = 0; s->recompute(); return 0;),
        METHOD("setTimer", SELF(ActionObj); double tot = s->totalTime();
               s->elapsed = std::max(0.0, std::min(static_cast<double>(a.num(0)), tot));
               if (tot > 0) s->running = true;
               s->recompute(); return 0;),
        METHOD("getTimer", SELF(ActionObj); return retInt(v, static_cast<int>(s->elapsed));),
        METHOD("setActionTime", SELF(ActionObj); double t = std::max(0.0, static_cast<double>(a.num(0)));
               if (s->keys.size() >= 2) s->keys.back().timeMs = t;
               else { float cur = s->nowNoPower; s->keys = {ActionObj::Key{0, cur, 0}, ActionObj::Key{t, cur, 0}}; }
               s->recompute(); return 0;),
        METHOD("getActionTime", SELF(ActionObj); return retInt(v, static_cast<int>(s->totalTime()));),
        METHOD("setSrc", SELF(ActionObj); float val = a.num(0);
               if (s->keys.empty()) s->keys = {ActionObj::Key{0, val, 0}, ActionObj::Key{0, val, 0}};
               else s->keys.front().value = val;
               s->recompute(); return 0;),
        METHOD("setDst", SELF(ActionObj); float val = a.num(0);
               if (s->keys.size() < 2) s->keys = {ActionObj::Key{0, s->nowNoPower, 0}, ActionObj::Key{0, val, 0}};
               else s->keys.back().value = val;
               s->recompute(); return 0;),
        METHOD("setNow", SELF(ActionObj); s->nowNoPower = a.num(0); s->current = s->nowNoPower * s->power; return 0;),
        METHOD("getSrc", SELF(ActionObj); return retFloat(v, s->keys.empty() ? s->nowNoPower : s->keys.front().value);),
        METHOD("getDst", SELF(ActionObj); return retFloat(v, s->keys.empty() ? s->nowNoPower : s->keys.back().value);),
        METHOD("getNow", SELF(ActionObj); return retFloat(v, s->current);),
        METHOD("getNowNoPower", SELF(ActionObj); return retFloat(v, s->nowNoPower);),
        METHOD("getRate", SELF(ActionObj); double tot = s->totalTime();
               return retFloat(v, tot > 0 ? static_cast<float>(std::max(0.0, std::min(1.0, s->elapsed / tot))) : 1.0f);),
        METHOD("setPower", SELF(ActionObj); s->power = a.num(0, 1.0f); s->current = s->nowNoPower * s->power; return 0;),
        METHOD("getPower", SELF(ActionObj); return retFloat(v, s->power);),
        METHOD("setTempo", SELF(ActionObj); s->tempo = std::max(0, std::min(60, a.integer(0, 0))); s->recompute(); return 0;),
        METHOD("getTempo", SELF(ActionObj); return retInt(v, s->tempo);),
        METHOD("isAction", SELF(ActionObj); return retBool(v, s->running);),
        // Keyframe / convenience aliases
        METHOD("set", SELF(ActionObj); s->setRange(a.num(0), a.num(1), a.num(2), a.num(3)); return 0;),
        METHOD("setRange", SELF(ActionObj); s->setRange(a.num(0), a.num(1), a.num(2), a.num(3)); return 0;),
        METHOD("clear", SELF(ActionObj); s->keys.clear(); s->elapsed = 0; s->running = false; return 0;),
        METHOD("push", SELF(ActionObj); s->keys.push_back(ActionObj::Key{a.num(0), a.num(1), a.num(2)});
               std::stable_sort(s->keys.begin(), s->keys.end(), [](const ActionObj::Key &x, const ActionObj::Key &y) { return x.timeMs < y.timeMs; });
               return 0;),
        METHOD("addKey", SELF(ActionObj); s->keys.push_back(ActionObj::Key{a.num(0), a.num(1), a.num(2)});
               std::stable_sort(s->keys.begin(), s->keys.end(), [](const ActionObj::Key &x, const ActionObj::Key &y) { return x.timeMs < y.timeMs; });
               return 0;),
        METHOD("begin", SELF(ActionObj); if (a.has(0)) s->loop = a.flag(0); s->elapsed = 0; s->running = true; s->paused = false;
               s->recompute(); return 0;),
        METHOD("start", SELF(ActionObj); if (a.has(0)) s->loop = a.flag(0); s->elapsed = 0; s->running = true; s->paused = false;
               s->recompute(); return 0;),
        METHOD("stop", SELF(ActionObj); s->running = false; return 0;),
        METHOD("pause", SELF(ActionObj); s->paused = true; return 0;),
        METHOD("onResume", SELF(ActionObj); s->paused = false; return 0;),
        METHOD("reset", SELF(ActionObj); s->elapsed = 0; s->recompute(); return 0;),
        METHOD("finish", SELF(ActionObj); s->elapsed = s->totalTime(); s->recompute(); s->running = false; return 0;),
        METHOD("update", SELF(ActionObj); bool wasRunning = s->running; s->running = true; s->update(a.num(0)); if (!wasRunning && s->elapsed >= s->totalTime()) s->running = false;
               return retFloat(v, s->current);),
        METHOD("isActive", SELF(ActionObj); return retBool(v, s->running);),
        METHOD("isRunning", SELF(ActionObj); return retBool(v, s->running);),
        METHOD("isMoving", SELF(ActionObj); return retBool(v, s->running);),
        METHOD("isPaused", SELF(ActionObj); return retBool(v, s->paused);),
        METHOD("getValue", SELF(ActionObj); return retFloat(v, s->current);),
        METHOD("setValue", SELF(ActionObj); s->nowNoPower = a.num(0); s->current = s->nowNoPower * s->power; return 0;),
        METHOD("getValueAt", SELF(ActionObj); return retFloat(v, s->evaluate(a.num(0)) * s->power);),
        METHOD("getTime", SELF(ActionObj); return retInt(v, static_cast<int>(s->elapsed));),
        METHOD("setTime", SELF(ActionObj); s->elapsed = std::max(0.0, std::min(static_cast<double>(a.num(0)), s->totalTime()));
               s->recompute(); return 0;),
        METHOD("getTotalTime", SELF(ActionObj); return retInt(v, static_cast<int>(s->totalTime()));),
        METHOD("getRemainTime", SELF(ActionObj); return retInt(v, static_cast<int>(std::max(0.0, s->totalTime() - s->elapsed)));),
        METHOD("setLoop", SELF(ActionObj); s->loop = a.flag(0, true); return 0;),
        METHOD("setBezier", SELF(ActionObj); s->bezier = a.flag(0, true) ? 1 : 0; return 0;),
        METHOD("getKeyCount", SELF(ActionObj); return retInt(v, static_cast<int>(s->keys.size()));),
    };
}

// ------------------------------------------------------------ SQApp

int buttonState(bool now, bool before) {
    if (now && !before) return 2;  // MOUSE_INPUT_STATE_CLICK_DOWN
    if (now) return 3;             // MOUSE_INPUT_STATE_CLICK_DOWN_HOLD
    if (before) return 1;          // MOUSE_INPUT_STATE_CLICK_UP
    return 0;                      // MOUSE_INPUT_STATE_CLICK_FREE
}

int keyState(bool now, bool before) {
    if (now && !before) return 1;  // KEY_INPUT_STATE_DOWN
    if (now) return 2;             // KEY_INPUT_STATE_DOWN_HOLD
    if (before) return 3;          // KEY_INPUT_STATE_UP
    return 0;                      // KEY_INPUT_STATE_FREE
}

const InputState::Touch *touchAt(HSQUIRRELVM v, int index) {
    auto &t = D(v)->input().touches;
    if (index < 0 || index >= static_cast<int>(t.size())) return nullptr;
    return &t[static_cast<size_t>(index)];
}

std::vector<MethodDef> appMethods() {
    return {
        // Time
        METHOD("getFrameSpeed", return retFloat(v, D(v)->frameSpeed);),
        METHOD("getMilliTime", return retInt(v, static_cast<int>(D(v)->nowMs()));),
        METHOD("getRealMilliTime", return retInt(v, static_cast<int>(D(v)->realMs()));),
        METHOD("getSystemTime", std::time_t now = std::time(nullptr); std::tm tmv; std::tm *lt = std::localtime(&now);
               if (lt) tmv = *lt; else std::memset(&tmv, 0, sizeof(tmv)); sq_newtable(v);
               setTableInt(v, "year", tmv.tm_year + 1900); setTableInt(v, "month", tmv.tm_mon + 1); setTableInt(v, "day", tmv.tm_mday);
               setTableInt(v, "hour", tmv.tm_hour); setTableInt(v, "minute", tmv.tm_min); setTableInt(v, "second", tmv.tm_sec);
               setTableInt(v, "dayOfWeek", tmv.tm_wday); setTableInt(v, "milliseconds", static_cast<int>(static_cast<long long>(D(v)->realMs()) % 1000));
               setTableInt(v, "time", static_cast<int>(now)); return 1;),
        METHOD("setFrameRate", Args a(v); D(v)->frameRate = std::max(1, std::min(240, a.integer(0, 60))); return retInt(v, 0);),
        METHOD("getFrameRate", return retInt(v, D(v)->frameRate);),
        METHOD("setMaxFrameTime", Args a(v); double t = a.num(0, 100);
               if (t > 0) {
                   // Never cap below one nominal frame (1000/frameRate ms): CCommandWait feeds
                   // (1000/60)*frameSpeed back into setMaxFrameTime each tick, so sub-frame caps
                   // would collapse frameSpeed to 0 permanently.
                   double floorMs = 1000.0 / std::max(1, D(v)->frameRate);
                   double capped = std::max(floorMs, t);
                   double cur = D(v)->nextMaxFrameMs;
                   D(v)->nextMaxFrameMs = (cur > 0) ? std::min(cur, capped) : capped;
               }
               return 0;),
        // Touch
        METHOD("getTouchContactNum", return retInt(v, static_cast<int>(D(v)->input().touches.size()));),
        METHOD("getTouchState", Args a(v); const auto *t = touchAt(v, a.integer(0)); return retInt(v, t ? t->state : 0);),
        METHOD("isTouchMoving", Args a(v); const auto *t = touchAt(v, a.integer(0)); return retBool(v, t && t->moving);),
        METHOD("getTouchMove", Args a(v); const auto *t = touchAt(v, a.integer(0)); return t ? retVec2(v, t->x - t->prevX, t->y - t->prevY) : retVec2(v, 0, 0);),
        METHOD("getTouchPosition", Args a(v); const auto *t = touchAt(v, a.integer(0)); return t ? retVec2(v, t->x, t->y) : retVec2(v, 0, 0);),
        METHOD("getTouchStartPosition", Args a(v); const auto *t = touchAt(v, a.integer(0)); return t ? retVec2(v, t->startX, t->startY) : retVec2(v, 0, 0);),
        METHOD("getTouchTime", Args a(v); const auto *t = touchAt(v, a.integer(0)); return retInt(v, t ? static_cast<int>(D(v)->nowMs() - t->startMs) : 0);),
        METHOD("getTouchVelocity", Args a(v); const auto *t = touchAt(v, a.integer(0)); return t ? retVec2(v, t->vx, t->vy) : retVec2(v, 0, 0);),
        METHOD("clearTouchInput", auto &ts = D(v)->input().touches;
               ts.erase(std::remove_if(ts.begin(), ts.end(), [](const InputState::Touch &t) { return t.state == 3; }), ts.end());
               for (auto &t : ts) { if (t.state == 1) t.state = 2; t.prevX = t.x; t.prevY = t.y; t.moving = false; }
               return 0;),
        // Mouse / keyboard / gamepad
        METHOD("getCursorPosition", auto &in = D(v)->input(); return retVec2(v, in.cursorX, in.cursorY);),
        METHOD("setCursorPosition", Args a(v); auto &in = D(v)->input(); a.vec2(0, in.cursorX, in.cursorY); return 0;),
        METHOD("getMouseButtonStateL", auto &in = D(v)->input(); return retInt(v, buttonState(in.left, in.prevLeft));),
        METHOD("getMouseButtonStateR", auto &in = D(v)->input(); return retInt(v, buttonState(in.right, in.prevRight));),
        METHOD("getMouseWheelState", float w = D(v)->input().wheel;
               if (w < 0) return retInt(v, 5);
               if (w > 0) return retInt(v, 6);
               return retInt(v, 4);),
        METHOD("getMouseMove", auto &in = D(v)->input(); return retVec2(v, in.cursorX - in.prevCursorX, in.cursorY - in.prevCursorY);),
        METHOD("clearMouseInput", auto &in = D(v)->input(); in.prevLeft = in.left; in.prevRight = in.right; in.wheel = 0;
               in.prevCursorX = in.cursorX; in.prevCursorY = in.cursorY; return 0;),
        METHOD("isKeyDown", Args a(v); auto &in = D(v)->input(); int k = a.integer(0); return retBool(v, in.keys[k] && !in.prevKeys[k]);),
        METHOD("isKeyUp", Args a(v); auto &in = D(v)->input(); int k = a.integer(0); return retBool(v, !in.keys[k] && in.prevKeys[k]);),
        METHOD("getKeyState", Args a(v); auto &in = D(v)->input(); int k = a.integer(0); return retInt(v, keyState(in.keys[k], in.prevKeys[k]));),
        METHOD("isButtonDown", return retBool(v, false);),
        METHOD("getGamepadButtonState", return retInt(v, 0);),
        METHOD("getGamepadThumbValue", return retVec2(v, 0.0f, 0.0f);),
        METHOD("getGamepadNum", return retInt(v, 0);),
        METHOD("isFullScreen", return retBool(v, true);),
        METHOD("setFullScreen", return retInt(v, 0);),
        METHOD("loadParticle", return retInt(v, 0);),
        METHOD("unloadParticle", return retInt(v, 0);),
        METHOD("getParticleNameList", sq_newarray(v, 0); return 1;),
        METHOD("getConfig_ScreenSize", return retVec2(v, static_cast<float>(D(v)->screenWidth()), static_cast<float>(D(v)->screenHeight()));),
        METHOD("getConfig_FullScreen", return retBool(v, true);),
        METHOD("getConfig_FixedAspect", return retBool(v, true);),
        METHOD("getConfig_FrameRate", return retInt(v, D(v)->frameRate);),
        // Resources
        METHOD("loadTexture", Args a(v); return retBool(v, D(v)->archive().contains(a.str(0)));),
        METHOD("unloadTexture", return 0;),
        METHOD("loadFont", Args a(v); std::string name = a.str(0), path = a.has(1) ? a.str(1) : a.str(0);
               D(v)->fonts()[name] = D(v)->archive().contains(path) ? SQPakArchive::normalize(path) : path; return retBool(v, true);),
        METHOD("loadSystemFont", Args a(v); std::string name = a.str(0), face = a.has(1) ? a.str(1) : name;
               D(v)->fonts()[name] = face;
               if (a.has(2) && a.num(2) > 0) D(v)->fontSizes()[name] = a.num(2);
               return retBool(v, true);),
        METHOD("clearFontCache", return 0;),
        METHOD("unloadFont", Args a(v); D(v)->fonts().erase(a.str(0)); D(v)->fontSizes().erase(a.str(0)); return 0;),
        METHOD("mountFile", Args a(v); return retInt(v, (D(v)->archive().hasPrefix(a.str(0)) || true) ? 0 : -1);),
        METHOD("unmountFile", return retInt(v, 0);),
        METHOD("isMounted", Args a(v); return retBool(v, D(v)->archive().hasPrefix(a.str(0)));),
        METHOD("injectSoundFile", Args a(v); MediaCommand c; c.op = MediaCommand::Preload; c.path = SQPakArchive::normalize(a.str(0));
               D(v)->queueMedia(c); return retInt(v, D(v)->archive().contains(a.str(0)) ? 0 : -1);),
        METHOD("ejectSoundFile", return retInt(v, 0);),
        METHOD("defineSoundGroup", Args a(v); std::string g = a.str(0); if (!D(v)->groupVolumes.count(g)) D(v)->groupVolumes[g] = 1; return 0;),
        METHOD("setSoundTypeVolume", Args a(v); setMixVolume(D(v)->typeVolumes, D(v)->typeFades, a.integer(0), a); return 0;),
        METHOD("setSoundGroupVolume", Args a(v); setMixVolume(D(v)->groupVolumes, D(v)->groupFades, a.str(0), a); return 0;),
        METHOD("getSoundTypeVolume", Args a(v); return retFloat(v, D(v)->typeVolume(a.integer(0)));),
        METHOD("createDirectory", Args a(v); std::string real = D(v)->sandboxPath(a.str(0)); return retInt(v, (!real.empty() && D(v)->ensureDirectory(real)) ? 0 : -1);),
        METHOD("getFileTime", Args a(v); std::string real = D(v)->sandboxPath(a.str(0)); struct stat st;
               if (real.empty() || stat(real.c_str(), &st) != 0) return retInt(v, 0); return retInt(v, static_cast<int>(st.st_mtime));),
        METHOD("isExistFile", Args a(v); std::string real = D(v)->sandboxPath(a.str(0)); struct stat st;
               return retBool(v, (!real.empty() && stat(real.c_str(), &st) == 0) || D(v)->archive().contains(a.str(0)));),
        METHOD("setWindowTitle", Args a(v); D(v)->windowTitle_ = a.str(0); return retInt(v, 0);),
        METHOD("showCursor", Args a(v); D(v)->input().cursorVisible = a.flag(0, true); return 0;),
        METHOD("setCursor", Args a(v); D(v)->cursorShape = a.integer(0); return 0;),
        METHOD("getCursor", return retInt(v, D(v)->cursorShape);),
        METHOD("fadeoutScreen", Args a(v); D(v)->startFade(a.has(1) ? normAlpha(a.num(1)) : 1.0f, a.num(0, 500), 0, 0, 0); return 0;),
        METHOD("fadeinScreen", Args a(v); D(v)->startFade(0, a.num(0, 500)); return 0;),  // keeps the fade colour
        METHOD("fadeoutColor", Args a(v);
               if (a.count() >= 4 && (a.kind(0) == OT_INTEGER || a.kind(0) == OT_FLOAT)) {
                   float r = a.num(1), g = a.num(2), b = a.num(3);
                   if (r > 1.0f || g > 1.0f || b > 1.0f) { r /= 255.0f; g /= 255.0f; b /= 255.0f; }
                   D(v)->startFade(1.0f, a.num(0, 500), r, g, b);
                   return 0;
               }
               float c[4] = {0, 0, 0, 1}; int ti = 1; if (!a.color(0, c)) ti = 0;
               D(v)->startFade(c[3], a.num(ti, 500), c[0], c[1], c[2]); return 0;),
        METHOD("callTask", Args a(v); if (a.count() < 1) return retInt(v, 0); SQObjectType t = a.kind(0);
               if (t != OT_CLOSURE && t != OT_NATIVECLOSURE) return retInt(v, 0);
               uint32_t id = D(v)->startTask(v, a.idx(0), a.idx(1), a.count() - 1, "callTask"); return retInt(v, static_cast<int>(id));),
        METHOD("isTaskAlive", Args a(v); return retBool(v, D(v)->taskAlive(static_cast<uint32_t>(a.integer(0))));),
        METHOD("killTask", Args a(v); D(v)->killTask(static_cast<uint32_t>(a.integer(0))); return 0;),
        METHOD("setCloseCallback", Args a(v); D(v)->setCloseCallback(v, a.idx(0)); return 0;),
        METHOD("exit", D(v)->requestExit(); return 0;),
        METHOD("showMessageBox", Args a(v); bool suspended = false;
               D(v)->requestMessageBox(v, a.str(0), a.str(1), a.integer(2), suspended);
               if (suspended) return -666; return retInt(v, 1);),
        // The reference runtime reports its desktop platform. Script frameworks key pointer semantics on it:
        // under any other name, buttons keep gamepad focus once hovered, so a button the player touched stays
        // in its hover image after the finger leaves. Touch input here is a pointer, so report the same name.
        METHOD("getPlatformName", return retString(v, "Windows");),
        METHOD("getProductName", return retString(v, D(v)->settings().windowName);),
        METHOD("getVersion", return retString(v, D(v)->settings().version);),
        METHOD("saveSystemConfig", return retBool(v, D(v)->saveConfig());),
        METHOD("loadSystemConfig", return retBool(v, D(v)->loadConfig());),
        METHOD("applySystemConfig", return retBool(v, true);),
        METHOD("applyPresetConfig", return retBool(v, true);),
        METHOD("isExistUserSetting", std::string path = D(v)->saveRoot() + "system_config.json"; struct stat st;
               return retBool(v, stat(path.c_str(), &st) == 0);),
        METHOD("getScreenWidth", return retInt(v, D(v)->screenWidth());),
        METHOD("getScreenHeight", return retInt(v, D(v)->screenHeight());),
    };
}

// ------------------------------------------------------------ small classes

DObject *makeObjectBase(DieselVM *vm) { return new GenericObj(vm, "SQObjectBase"); }
DObject *makeRenderer(DieselVM *vm) { return new SpriteObj(vm, "SQRendererBase"); }
DObject *makeSprite(DieselVM *vm) { return new SpriteObj(vm, "SQSprite"); }
DObject *makeSpriteMask(DieselVM *vm) { return new SpriteObj(vm, "SQSpriteMask"); }
DObject *makeRenderTarget(DieselVM *vm) { return new SpriteObj(vm, "SQSpriteRenderTarget"); }
DObject *makeText(DieselVM *vm) { return new TextObj(vm); }
DObject *makeSound(DieselVM *vm) { return new SoundObj(vm, "SQSound"); }
DObject *makeSound3D(DieselVM *vm) { return new SoundObj(vm, "SQSound3D"); }
DObject *makeSoundDevice(DieselVM *vm) { return new GenericObj(vm, "SQSoundDevice"); }
DObject *makeFile(DieselVM *vm) { return new FileObj(vm); }
DObject *makeAction(DieselVM *vm) { return new ActionObj(vm); }
DObject *makeApp(DieselVM *vm) { return new GenericObj(vm, "SQApp"); }
DObject *makeProcess(DieselVM *vm) { return new GenericObj(vm, "SQProcess"); }
DObject *makeDisplacement(DieselVM *vm) { return new GenericObj(vm, "SQDisplacementMap"); }
DObject *makeShadeMask(DieselVM *vm) { return new GenericObj(vm, "SQShadeMask"); }
DObject *makeParticle(DieselVM *vm) { return new ParticleObj(vm); }
DObject *makeCamera(DieselVM *vm) { return new CameraObj(vm); }
DObject *makeScene(DieselVM *vm) { return new GenericObj(vm, "SQScene"); }
DObject *makeDes(DieselVM *vm) { return new GenericObj(vm, "SQDes"); }
// 3D / physics classes are not used by 2D games: safe no-op stubs (unknown methods are logged
// once and return null / 0 instead of raising script errors).
constexpr const char *kStubs[] = {"SQSprite3D", "SQModel", "SQModelCharacter", "SQBone", "SQPhysics",
                                  "SQRigidBody", "SQJoint", "SQPointLight", "SQNull3D", "SQLine"};
template <int N>
DObject *makeStub(DieselVM *vm) {
    return new GenericObj(vm, kStubs[N]);
}

std::vector<MethodDef> processMethods() {
    return {
        METHOD("start", SELF(GenericObj); int fi = -1; for (int i = 0; i < a.count(); ++i) {
                   SQObjectType t = a.kind(i); if (t == OT_CLOSURE || t == OT_NATIVECLOSURE) { fi = i; break; } }
               if (fi < 0 && s->callback._type != OT_NULL) { sq_pushobject(v, s->callback); uint32_t id = D(v)->startTask(v, sq_gettop(v), 0, 0, "SQProcess");
                   sq_pop(v, 1); s->props["task"] = std::to_string(id); return retBool(v, true); }
               if (fi < 0) return retBool(v, false);
               uint32_t id = D(v)->startTask(v, a.idx(fi), a.idx(fi + 1), a.count() - fi - 1, "SQProcess");
               s->props["task"] = std::to_string(id); return retBool(v, true);),
        METHOD("setFunction", SELF(GenericObj); D(v)->releaseObject(s->callback); if (a.kind(0) == OT_CLOSURE || a.kind(0) == OT_NATIVECLOSURE) { sq_getstackobj(v, a.idx(0), &s->callback);
                   sq_addref(v, &s->callback); } return 0;),
        METHOD("stop", SELF(GenericObj); D(v)->killTask(static_cast<uint32_t>(std::atoi(s->props["task"].c_str()))); return 0;),
        METHOD("isRunning", SELF(GenericObj); return retBool(v, D(v)->taskAlive(static_cast<uint32_t>(std::atoi(s->props["task"].c_str()))));),
    };
}

std::vector<MethodDef> textureHolderMethods() {
    return {
        METHOD("create", SELF(GenericObj); s->props["texture"] = SQPakArchive::normalize(a.str(0));
               if (a.has(1)) s->props["strength"] = std::to_string(a.num(1)); return retInt(v, D(v)->archive().contains(a.str(0)) ? 0 : -1);),
        METHOD("setStrength", SELF(GenericObj); s->props["strength"] = std::to_string(a.num(0)); return 0;),
        METHOD("getStrength", SELF(GenericObj); return retFloat(v, static_cast<float>(std::atof(s->props["strength"].c_str())));),
        METHOD("setThreshold", SELF(GenericObj); s->props["threshold"] = std::to_string(a.num(0)); return 0;),
        METHOD("setSurface", return retBool(v, true);),
    };
}

std::vector<MethodDef> particleMethods() {
    return {
        METHOD("create", SELF(ParticleObj); if (a.kind(0) == OT_STRING) s->texture = SQPakArchive::normalize(a.str(0)); return retInt(v, 0);),
        METHOD("createFromTable", SELF(ParticleObj); (void)s; return retInt(v, 0);),
        METHOD("start", SELF(ParticleObj); s->active = true; return 0;),
        METHOD("stop", SELF(ParticleObj); s->active = false; if (a.flag(0)) s->parts.clear(); return 0;),
        METHOD("isActivle", SELF(ParticleObj); return retBool(v, s->active || !s->parts.empty());),
        METHOD("isActive", SELF(ParticleObj); return retBool(v, s->active || !s->parts.empty());),
        METHOD("setEmitRate", SELF(ParticleObj); s->emitRate = a.num(0, 30); return 0;),
        METHOD("setLife", SELF(ParticleObj); s->life = a.num(0, 1000); return 0;),
        METHOD("setSpeed", SELF(ParticleObj); s->speed = a.num(0, 60); return 0;),
        METHOD("setSpread", SELF(ParticleObj); s->spread = a.num(0, 360); return 0;),
        METHOD("setGravity", SELF(ParticleObj); s->gravity = a.num(0); return 0;),
        METHOD("setAngle", SELF(ParticleObj); s->angle = a.num(0, 270); return 0;),
        METHOD("setParticleScale", SELF(ParticleObj); s->startScale = a.num(0, 1); s->endScale = a.num(1, s->startScale); return 0;),
        METHOD("getParticleCount", SELF(ParticleObj); return retInt(v, static_cast<int>(s->parts.size()));),
    };
}

std::vector<MethodDef> cameraMethods() {
    return {
        METHOD("create", SELF(CameraObj);
               s->fov = a.num(0, 45); s->aspect = a.num(1, 1);
               s->nearZ = a.num(2, 1); s->farZ = a.num(3, 10000); return retInt(v, 0);),
        METHOD("getFov", SELF(CameraObj); return retFloat(v, s->fov);),
        METHOD("calcScreenSize", SELF(CameraObj); float h = s->screenHeightAt(a.num(0)); return retVec2(v, h * s->aspect, h);),
        METHOD("setSceneCamera", SELF(CameraObj); D(v)->sceneCamera = s->id; return 0;),
        METHOD("move3D", SELF(CameraObj);
               float from[3] = {s->x, s->y, s->z}, to[3] = {a.num(0), a.num(1), a.num(2)};
               int tempo = a.integer(4);
               s->timelineMs = 0;
               s->moveTw.start(3, from, to, a.num(3), tempo >= 0 && tempo <= 60 ? tempo : 0);
               s->setMoveTimer(0); return 0;),
        METHOD("getMove", SELF(CameraObj); return retVec3(v, s->x, s->y, s->z);),
        METHOD("isMoving", SELF(CameraObj); return retBool(v, s->moveTw.active);),
        METHOD("getMoveTimer", SELF(CameraObj); return retFloat(v, static_cast<float>(s->moveTw.elapsed));),
        METHOD("setMoveTimer", SELF(CameraObj); s->setMoveTimer(a.num(0)); return 0;),
        // The framework resets the timeline *before* direct motion. It must not stop a move in progress.
        METHOD("resetTimeline", SELF(CameraObj); s->timelineMs = 0; return 0;),
        METHOD("getTimelineTimer", SELF(CameraObj); return retFloat(v, s->timelineMs);),
        METHOD("setTimelineTimer", SELF(CameraObj); s->timelineMs = std::max(0.0f, a.num(0)); return 0;),
        METHOD("setPosition", SELF(CameraObj); a.vec2(0, s->x, s->y); s->moveTw.active = false; return 0;),
        METHOD("getPosition", SELF(CameraObj); return retVec2(v, s->x, s->y);),
        METHOD("move", SELF(CameraObj); double t; float x = s->x, y = s->y, acc; timedPair(a, t, x, y, acc);
               float from[2] = {s->x, s->y}, to[2] = {x, y}; s->moveTw.start(2, from, to, t, acc); s->setMoveTimer(0); return 0;),
        METHOD("setZoom", SELF(CameraObj); float to = a.num(0, 1), from = s->zoom; double t = a.num(1);
               if (t <= 0) { s->zoom = to; s->zoomTw.active = false; } else s->zoomTw.start(1, &from, &to, t, a.num(2)); return 0;),
        METHOD("getZoom", SELF(CameraObj); return retFloat(v, s->zoom);),
        METHOD("setRotation", SELF(CameraObj); s->rotation = a.num(0); return 0;),
        METHOD("activate", SELF(CameraObj); D(v)->activeCamera = a.flag(0, true) ? s->id : 0; return 0;),
    };
}

std::vector<MethodDef> sceneMethods() {
    return {
        METHOD("create", return retInt(v, 0);),
        METHOD("setCamera", Args a(v); DObject *o = objectAt(v, 2); D(v)->activeCamera = o ? o->id : 0; return 0;),
        METHOD("getCamera", return retInt(v, static_cast<int>(D(v)->activeCamera));),
        METHOD("setLightTimeScale", return 0;),
        METHOD("setEffectTimeScale", return 0;),
    };
}

std::vector<MethodDef> desMethods() {
    // The framework's development helper (run state, files dropped on the window, script log); it
    // holds no cipher. A packaged game never has a dropped file and always runs.
    return {
        METHOD("reset", return 0;),
        METHOD("setRunFileName", return 0;),
        METHOD("setLatestDroppedFileName", return 0;),
        METHOD("getLatestDroppedFileName", return retString(v, "");),
        METHOD("getDroppedFileName", return retString(v, "");),
        METHOD("isDroppedFile", return retBool(v, false);),
        METHOD("clearLog", return 0;),
        METHOD("getRunStates", return retInt(v, 1);),  // SYSTEM_STATES_RUN
        METHOD("printLogWarning", Args a(v); D(v)->log(LogWarning, "script: " + a.str(0)); return 0;),
        METHOD("printLogError", Args a(v); D(v)->log(LogError, "script: " + a.str(0)); return 0;),
    };
}

}  // namespace

void registerNativeClasses(DieselVM &dvm) {
    defineClass(dvm, "SQObjectBase", nullptr, makeObjectBase, objectBaseMethods());
    defineClass(dvm, "SQRendererBase", "SQObjectBase", makeRenderer, rendererMethods());
    defineClass(dvm, "SQSprite", "SQRendererBase", makeSprite, spriteMethods());
    defineClass(dvm, "SQSpriteMask", "SQSprite", makeSpriteMask, {});
    defineClass(dvm, "SQSpriteRenderTarget", "SQSprite", makeRenderTarget, renderTargetMethods());
    defineClass(dvm, "SQText", "SQRendererBase", makeText, textMethods());
    defineClass(dvm, "SQSound", "SQObjectBase", makeSound, soundMethods());
    defineClass(dvm, "SQSound3D", "SQSound", makeSound3D, sound3DMethods());
    defineClass(dvm, "SQSoundDevice", "SQObjectBase", makeSoundDevice, soundDeviceMethods());
    defineClass(dvm, "SQFile", "SQObjectBase", makeFile, fileMethods());
    defineClass(dvm, "SQAction1D", "SQObjectBase", makeAction, actionMethods());
    defineClass(dvm, "SQApp", "SQObjectBase", makeApp, appMethods());
    defineClass(dvm, "SQProcess", "SQObjectBase", makeProcess, processMethods());
    defineClass(dvm, "SQDisplacementMap", "SQObjectBase", makeDisplacement, textureHolderMethods());
    defineClass(dvm, "SQShadeMask", "SQObjectBase", makeShadeMask, textureHolderMethods());
    defineClass(dvm, "SQParticle", "SQRendererBase", makeParticle, particleMethods());
    defineClass(dvm, "SQCamera", "SQObjectBase", makeCamera, cameraMethods());
    defineClass(dvm, "SQScene", "SQObjectBase", makeScene, sceneMethods());
    defineClass(dvm, "SQDes", "SQObjectBase", makeDes, desMethods());
    static DObject *(*const stubFactories[])(DieselVM *) = {makeStub<0>, makeStub<1>, makeStub<2>, makeStub<3>,
                                                             makeStub<4>, makeStub<5>, makeStub<6>, makeStub<7>,
                                                             makeStub<8>, makeStub<9>};
    static_assert(sizeof(stubFactories) / sizeof(stubFactories[0]) == sizeof(kStubs) / sizeof(kStubs[0]), "stub table");
    for (size_t i = 0; i < sizeof(kStubs) / sizeof(kStubs[0]); ++i) {
        defineClass(dvm, kStubs[i], "SQObjectBase", stubFactories[i], {});
    }
}

}  // namespace diesel
