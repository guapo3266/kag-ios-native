#include "DieselObjects.h"

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <limits>

#include "DieselBind.h"
#include "DieselVM.h"
#include "FileUtil.h"

namespace diesel {

namespace {
constexpr float kPi = 3.14159265358979323846f;

float lerp(float a, float b, float t) { return a + (b - a) * t; }

uint32_t xorshift(uint32_t &s) {
    s ^= s << 13;
    s ^= s >> 17;
    s ^= s << 5;
    return s;
}
}  // namespace

float easeAccel(float t, float accel) {
    if (t <= 0) return 0;
    if (t >= 1) return 1;
    if (accel < 0) return 1.0f - std::pow(1.0f - t, 1.0f - accel);
    if (accel >= 1.0f && accel <= 60.0f && std::floor(accel) == accel) {
        // Diesel tempo table (1..60): 5 banks of 12 curves:
        // slot 0,2,4 = ease-in (Axl1..3), 1,3,5 = ease-out (Dxl1..3),
        // 6,8,10 = ease-in-out (AxlDxl1..3), 7,9,11 = ease-out-in (DxlAxl1..3).
        int slot = (static_cast<int>(accel) - 1) % 12;
        float k = 2.0f + static_cast<float>((slot / 2) % 3);
        if (slot < 6) {
            return (slot % 2 == 0) ? std::pow(t, k) : 1.0f - std::pow(1.0f - t, k);
        }
        if (slot % 2 == 0) {
            return t < 0.5f ? 0.5f * std::pow(2.0f * t, k) : 1.0f - 0.5f * std::pow(2.0f * (1.0f - t), k);
        }
        return t < 0.5f ? 0.5f * (1.0f - std::pow(1.0f - 2.0f * t, k))
                        : 0.5f * (1.0f + std::pow(2.0f * t - 1.0f, k));
    }
    if (accel > 0) return std::pow(t, 1.0f + accel);
    return t;
}

// ---------------------------------------------------------------- Tween

void Tween::start(int n, const float *a, const float *b, double durationMs, float acceleration, int loopMode) {
    dims = std::max(1, std::min(4, n));
    for (int i = 0; i < 4; ++i) {
        from[i] = i < dims ? a[i] : 0;
        to[i] = i < dims ? b[i] : 0;
    }
    duration = std::max(0.0, durationMs);
    elapsed = 0;
    accel = acceleration;
    loop = loopMode;
    active = duration > 0;
}

bool Tween::step(double dtMs) {
    if (!active) return false;
    elapsed += dtMs;
    if (elapsed >= duration) {
        if (loop == 1 && duration > 0) {
            elapsed = std::fmod(elapsed, duration);
        } else if (loop == 2 && duration > 0) {
            elapsed = std::fmod(elapsed, duration);
            for (int i = 0; i < 4; ++i) std::swap(from[i], to[i]);
        } else {
            elapsed = duration;
            active = false;
        }
    }
    return active;
}

float Tween::progress() const {
    if (duration <= 0) return 1;
    return easeAccel(static_cast<float>(elapsed / duration), accel);
}

float Tween::current(float target) const {
    return active ? lerp(from[0], to[0], progress()) : target;
}

void Tween::setScalar(float &target, float value, double ms, int tempo) {
    float src = current(target);
    float curve = (tempo >= 0 && tempo <= 60) ? static_cast<float>(tempo) : 0.0f;
    start(1, &src, &value, ms, curve);
    target = value;
}

void Tween::seekScalar(double ms) {
    setElapsed(ms);
    active = elapsed < duration;
}

void Tween::value(float *out) const {
    float t = progress();
    for (int i = 0; i < dims; ++i) out[i] = lerp(from[i], to[i], t);
}

double Tween::remaining() const { return active ? std::max(0.0, duration - elapsed) : 0.0; }

void Tween::setElapsed(double ms) {
    elapsed = std::max(0.0, std::min(ms, duration));
    if (elapsed >= duration && loop == 0) active = false;
}

void Tween::finish() {
    elapsed = duration;
    active = false;
}

void Reflector::dbl(const char *name, double &v) {
    float f = static_cast<float>(v);
    num(name, f);
    v = f;
}

void Reflector::tween(const char *name, Tween &t) {
    std::string n = name;
    flag((n + ".on").c_str(), t.active);
    dbl((n + ".t").c_str(), t.elapsed);
    dbl((n + ".d").c_str(), t.duration);
    num((n + ".a").c_str(), t.accel);
    integer((n + ".l").c_str(), t.loop);
    integer((n + ".n").c_str(), t.dims);
    for (int i = 0; i < 4; ++i) {
        num((n + ".f" + std::to_string(i)).c_str(), t.from[i]);
        num((n + ".v" + std::to_string(i)).c_str(), t.to[i]);
    }
}

// ---------------------------------------------------------------- DObject

DObject::DObject(DieselVM *owner, const char *cls) : vm(owner), id(0), className(cls ? cls : "SQObjectBase") {
    if (vm) id = vm->registerObject(this);
}

DObject::~DObject() {
    if (vm) vm->unregisterObject(this);
}

void DObject::construct(HSQUIRRELVM v, SQInteger firstArg, SQInteger top) {
    if (firstArg <= top && sq_gettype(v, firstArg) == OT_STRING) {
        const SQChar *s = "";
        sq_getstring(v, firstArg, &s);
        if (s) name = s;
    }
}

void DObject::reflect(Reflector &r) {
    r.str("objectName", name);
    r.flag("lock", lock);
    r.flag("disused", disused);
    r.flag("erase", erase);
    r.flag("hidable", hidable);
    r.integer("priority", priority);
    r.num("timeScale", timeScale);
}

// ---------------------------------------------------------------- Renderable

Renderable::Renderable(DieselVM *owner, const char *cls) : DObject(owner, cls) {}

void Renderable::setEffect(int index, float value, double timeMs, float accel) {
    if (index < 0 || index >= FX_COUNT) return;
    if (timeMs > 0) {
        float a = fx[index], b = value;
        fxTw[index].start(1, &a, &b, timeMs, accel);
    } else {
        fxTw[index] = {};
        fx[index] = value;
    }
}

void Renderable::beginPath(int mode, double ms, float tempo) {
    // The script pushes every control point itself, the start point included (BezierMove passes
    // P0 first), so the current position is never prepended.
    pathMode = mode;
    moveTw.active = false;
    if (pathPoints.empty()) {
        pathTw.active = false;
        return;
    }
    float start = 0, end = 1;
    pathTw.start(1, &start, &end, ms, tempo);
    samplePath();
}

void Renderable::samplePath() {
    const size_t n = pathPoints.size() / 3;
    if (!n) return;
    float t = pathTw.progress();
    float *axis[] = {&x, &y, &z};
    if (pathMode == 0 || n == 1) {
        // Up to four points form one Bezier curve. Longer paths are cubic segments of four points
        // each (the framework repeats the shared end point before every new segment), sharing the
        // time equally; a short last group is a lower-degree curve from its own points.
        size_t first = 0, count = n;
        float u = t;
        if (pathMode == 0 && n > 4) {
            const size_t segments = (n + 3) / 4;
            const float f = t * static_cast<float>(segments);
            const size_t seg = std::min(static_cast<size_t>(std::max(0.0f, f)), segments - 1);
            u = std::min(1.0f, std::max(0.0f, f - static_cast<float>(seg)));
            first = seg * 4;
            count = std::min<size_t>(4, n - first);
            if (count == 1) {
                first -= 1;
                count = 2;
            }
        }
        std::vector<float> tmp(pathPoints.begin() + static_cast<std::ptrdiff_t>(first * 3),
                               pathPoints.begin() + static_cast<std::ptrdiff_t>((first + count) * 3));
        for (size_t level = count - 1; level > 0; --level)
            for (size_t k = 0; k < level * 3; ++k) tmp[k] = lerp(tmp[k], tmp[k + 3], u);
        for (int c = 0; c < 3; ++c) *axis[c] = tmp[c];
        return;
    }
    float f = t * static_cast<float>(n - 1);
    int seg = std::min(static_cast<int>(f), static_cast<int>(n) - 2);
    float u = f - static_cast<float>(seg);
    for (int c = 0; c < 3; ++c) {
        auto point = [&](int i) { return pathPoints[std::clamp(i, 0, static_cast<int>(n) - 1) * 3 + c]; };
        float a = point(seg - 1), b = point(seg), p = point(seg + 1), q = point(seg + 2);
        *axis[c] = b + 0.5f * u * (p - a + u * (2*a - 5*b + 4*p - q + u * (3*(b - p) + q - a)));
    }
}

void Renderable::seekTween(Tween &t, double ms) {
    if (t.duration <= 0) return;
    t.setElapsed(ms);
    t.active = (t.loop != 0) || (t.elapsed < t.duration);
    float v[4] = {};
    t.value(v);
    if (&t == &pathTw) samplePath();
    else if (&t == &moveTw) { x = v[0]; y = v[1]; if (t.dims == 3) z = v[2]; }
    else if (&t == &scaleTw) { scaleX = v[0]; scaleY = v[1]; }
    else if (&t == &rotateTw) rotation = v[0];
    else if (&t == &fadeTw) alpha = v[0];
    else if (&t == &colorTw) { colorR = v[0]; colorG = v[1]; colorB = v[2]; }
    else if (&t == &scrollTw) { uvX = v[0]; uvY = v[1]; }
    else if (&t == &shakeTw) {
        if (!t.active) {
            shakeOffX = shakeOffY = 0;
        } else {
            float amountX = lerp(shakeAmpX, shakeEndX, t.progress());
            float amountY = lerp(shakeAmpY, shakeEndY, t.progress());
            float phase = static_cast<float>(t.elapsed) *
                          (shakeFrequency > 0 ? 2 * kPi * shakeFrequency / 1000 : 0.05f);
            shakeOffX = amountX * std::sin(phase);
            shakeOffY = amountY * std::cos(phase);
        }
    } else if (auto *sp = dynamic_cast<SpriteObj *>(this); sp && &t == &sp->transitionTw)
        sp->transitionProgress = v[0];
    else for (int i = 0; i < FX_COUNT; ++i) if (&t == &fxTw[i]) fx[i] = v[0];
}

void Renderable::update(double dtMs) {
    float v[4];
    if (moveTw.active) {
        moveTw.step(dtMs);
        moveTw.value(v);
        x = v[0];
        y = v[1];
        if (moveTw.dims == 3) z = v[2];
    }
    if (pathTw.active) {
        pathTw.step(dtMs);
        samplePath();
    }
    if (fadeTw.active) {
        fadeTw.step(dtMs);
        fadeTw.value(v);
        alpha = v[0];
    }
    if (scaleTw.active) {
        scaleTw.step(dtMs);
        scaleTw.value(v);
        scaleX = v[0];
        scaleY = v[1];
    }
    if (rotateTw.active) {
        rotateTw.step(dtMs);
        rotateTw.value(v);
        rotation = v[0];
    }
    if (colorTw.active) {
        colorTw.step(dtMs);
        colorTw.value(v);
        colorR = v[0];
        colorG = v[1];
        colorB = v[2];
    }
    if (scrollTw.active) {
        scrollTw.step(dtMs);
        scrollTw.value(v);
        uvX = v[0];
        uvY = v[1];
    }
    if (shakeTw.active) {
        shakeTw.step(dtMs);
        float amountX = lerp(shakeAmpX, shakeEndX, shakeTw.progress());
        float amountY = lerp(shakeAmpY, shakeEndY, shakeTw.progress());
        if (shakeRandom && vm) {
            std::uniform_real_distribution<float> d(-1.0f, 1.0f);
            shakeOffX = amountX * d(vm->rng());
            shakeOffY = amountY * d(vm->rng());
        } else {
            float phase = static_cast<float>(shakeTw.elapsed) *
                          (shakeFrequency > 0 ? 2 * kPi * shakeFrequency / 1000 : 0.05f);
            shakeOffX = amountX * std::sin(phase);
            shakeOffY = amountY * std::cos(phase);
        }
        if (!shakeTw.active) shakeOffX = shakeOffY = 0;
    }
    for (int i = 0; i < FX_COUNT; ++i) {
        if (fxTw[i].active) {
            fxTw[i].step(dtMs);
            fxTw[i].value(v);
            fx[i] = v[0];
        }
    }
    const float rippleSpeed = fx[FX_RIPPLE_SPEED], rasterSpeed = fx[FX_RASTER_SPEED];
    if (rippleSpeed != 0) fx[FX_RIPPLE_PHASE] += rippleSpeed * static_cast<float>(dtMs) / 1000.0f;
    if (rasterSpeed != 0) fx[FX_RASTER_PHASE] += rasterSpeed * static_cast<float>(dtMs) / 1000.0f;
}

void Renderable::reflect(Reflector &r) {
    DObject::reflect(r);
    r.num("x", x);
    r.num("y", y);
    r.num("z", z);
    r.num("width", width);
    r.num("height", height);
    r.num("centerX", centerX);
    r.num("centerY", centerY);
    if (r.reading()) centerU = centerV = 0;  // legacy pivot was entirely in pixels
    r.num("centerU", centerU);
    r.num("centerV", centerV);
    r.num("scaleX", scaleX);
    r.num("scaleY", scaleY);
    r.num("rotation", rotation);
    r.num("alpha", alpha);
    r.num("colorR", colorR);
    r.num("colorG", colorG);
    r.num("colorB", colorB);
    r.integer("blend", blend);
    r.integer("filtering", filtering);
    r.flag("visible", visible);
    r.num("uvX", uvX);
    r.num("uvY", uvY);
    r.tween("moveTw", moveTw);
    r.tween("fadeTw", fadeTw);
    r.tween("scaleTw", scaleTw);
    r.tween("rotateTw", rotateTw);
    r.tween("colorTw", colorTw);
    r.tween("scrollTw", scrollTw);
    r.tween("shakeTw", shakeTw);
    r.num("shakeAmpX", shakeAmpX);
    r.num("shakeAmpY", shakeAmpY);
    r.num("shakeEndX", shakeEndX);
    r.num("shakeEndY", shakeEndY);
    r.num("shakeFrequency", shakeFrequency);
    r.integer("shakeInterpolation", shakeInterpolation);
    r.integer("shakeBeat", shakeBeat);
    r.num("shakeOffX", shakeOffX);
    r.num("shakeOffY", shakeOffY);
    r.tween("pathTw", pathTw);
    r.integer("pathMode", pathMode);
    r.flag("actionCompatible", actionCompatible);
    int points = static_cast<int>(pathPoints.size() / 3);
    r.integer("pathCount", points);
    if (r.reading()) pathPoints.resize(3 * std::clamp(points, 0, 4096));
    for (size_t i = 0; i < pathPoints.size(); ++i)
        r.num(("path." + std::to_string(i)).c_str(), pathPoints[i]);
    r.flag("shakeRandom", shakeRandom);
    r.flag("clickable", clickable);
    r.flag("changeCursor", changeCursor);
    for (int i = 0; i < FX_COUNT; ++i) {
        if (r.reading()) {
            fx[i] = 0;
            fxTw[i] = {};
        }
        std::string n = "fx" + std::to_string(i);
        r.num(n.c_str(), fx[i]);
        // A missing timer in an older save is stationary. Skip unused timers on write.
        if (r.reading() || fxTw[i].duration > 0) r.tween(n.c_str(), fxTw[i]);
    }
    if (r.reading()) {
        r.num("rippleSpeed", fx[FX_RIPPLE_SPEED]);
        r.num("rasterSpeed", fx[FX_RASTER_SPEED]);
    }
    int target = static_cast<int>(captureTarget);
    r.integer("captureTarget", target);
    captureTarget = static_cast<uint32_t>(target);
    int savedId = static_cast<int>(id);
    int parent = static_cast<int>(linkParent), camera = static_cast<int>(cameraId);
    r.integer("savedRenderableId", savedId);
    r.integer("linkParent", parent);
    r.integer("cameraId", camera);
    r.num("cameraScale", cameraScale);
    linkParent = static_cast<uint32_t>(parent);
    cameraId = static_cast<uint32_t>(camera);
    if (r.reading() && (!(cameraScale > 0) || !std::isfinite(cameraScale))) cameraScale = 1;
}

void Renderable::link(Renderable *parent) {
    if (!vm) return;
    size_t remaining = vm->objects().size();
    for (auto *p = parent; p; p = dynamic_cast<Renderable *>(vm->object(p->linkParent))) {
        if (p == this || remaining-- == 0) return;
    }
    linkParent = parent ? parent->id : 0;
}

bool Renderable::hitTest(float px, float py) const {
    if (width <= 0 || height <= 0) return false;
    auto invertItem = [](const DrawItem &it, float xIn, float yIn, float &lx, float &ly) -> bool {
        if (it.scaleX == 0 || it.scaleY == 0) return false;
        float dx = xIn - it.pivotX, dy = yIn - it.pivotY;
        float rad = -it.rotation * kPi / 180.0f;
        float c = std::cos(rad), s = std::sin(rad);
        lx = (dx * c - dy * s) / it.scaleX + (it.pivotX - it.x);
        ly = (dx * s + dy * c) / it.scaleY + (it.pivotY - it.y);
        return true;
    };
    std::vector<const SpriteObj *> ancestors;
    if (vm && captureTarget) {
        size_t remaining = vm->objects().size();
        for (uint32_t next = captureTarget; next && remaining--;) {
            auto *rt = dynamic_cast<const SpriteObj *>(vm->object(next));
            if (!rt || rt == this) break;
            ancestors.push_back(rt);
            next = rt->captureTarget;
        }
    }
    const Renderable *rootObj = ancestors.empty() ? this : static_cast<const Renderable *>(ancestors.back());
    if (vm && vm->activeCamera) {
        bool rootUsesOwnCamera = rootObj->cameraId != 0;
        if (!rootUsesOwnCamera && vm->sceneCamera) {
            auto *sp = dynamic_cast<const SpriteObj *>(rootObj);
            if (sp && sp->kind == SpriteObj::Scene) rootUsesOwnCamera = true;
        }
        if (!rootUsesOwnCamera) {
            if (auto *cam = dynamic_cast<CameraObj *>(vm->object(vm->activeCamera))) {
                if (cam->zoom == 0) return false;
                float cx = vm->screenWidth() / 2.0f, cy = vm->screenHeight() / 2.0f;
                float dx = px - cx, dy = py - cy;
                float rad = -cam->rotation * kPi / 180.0f;
                float c = std::cos(rad), s = std::sin(rad);
                float rx = dx * c - dy * s;
                float ry = dx * s + dy * c;
                px = rx / cam->zoom + cx + cam->x;
                py = ry / cam->zoom + cy + cam->y;
            }
        }
    }
    for (auto it = ancestors.rbegin(); it != ancestors.rend(); ++it) {
        const SpriteObj *rt = *it;
        if (!rt->visible || rt->erase || rt->width <= 0 || rt->height <= 0) return false;
        DrawItem rtItem;
        float lx = 0, ly = 0;
        if (!rt->fillTransform(rtItem) || !invertItem(rtItem, px, py, lx, ly)) return false;
        if (lx < 0 || ly < 0 || lx >= rt->width || ly >= rt->height) return false;
        if (rt->srcW > 0) lx *= rt->srcW / rt->width;
        if (rt->srcH > 0) ly *= rt->srcH / rt->height;
        px = lx;
        py = ly;
    }
    DrawItem item;
    float lx = 0, ly = 0;
    if (!fillTransform(item) || !invertItem(item, px, py, lx, ly)) return false;
    return lx >= 0 && ly >= 0 && lx < width && ly < height;
}

bool Renderable::fillTransform(DrawItem &item) const {
    item.objectId = id;
    item.parentId = captureTarget;
    item.w = width;
    item.h = height;
    const float ox = centerX + centerU * width, oy = centerY + centerV * height;
    float px = x + shakeOffX + ox, py = y + shakeOffY + oy, pz = z;
    item.scaleX = scaleX;
    item.scaleY = scaleY;
    item.rotation = rotation;
    // Transform parents can be invisible or zero-sized. They never redirect the
    // draw into a surface, nor do they contribute their opacity or texture.
    if (vm && linkParent) {
        size_t remaining = vm->objects().size();
        for (uint32_t next = linkParent; next && remaining--; ) {
            auto *p = dynamic_cast<Renderable *>(vm->object(next));
            if (!p || p == this) break;
            const float cx = p->centerX + p->width * p->centerU;
            const float cy = p->centerY + p->height * p->centerV;
            const float dx = (px - cx) * p->scaleX, dy = (py - cy) * p->scaleY;
            const float rad = p->rotation * kPi / 180.0f;
            const float c = std::cos(rad), s = std::sin(rad);
            px = p->x + p->shakeOffX + cx + dx * c - dy * s;
            py = p->y + p->shakeOffY + cy + dx * s + dy * c;
            pz += p->z;
            item.scaleX *= p->scaleX;
            item.scaleY *= p->scaleY;
            item.rotation += p->rotation;
            next = p->linkParent;
        }
    }
    uint32_t camera = cameraId;
    if (!camera && vm && vm->sceneCamera) {
        auto *sp = dynamic_cast<const SpriteObj *>(this);
        if (sp && sp->kind == SpriteObj::Scene) camera = vm->sceneCamera;
    }
    if (vm && camera) {
        if (auto *cam = dynamic_cast<CameraObj *>(vm->object(camera))) {
            const float depth = pz - cam->z;
            if (!(depth >= cam->nearZ && depth <= cam->farZ && depth > 0)) return false;
            float w = static_cast<float>(vm->screenWidth()), h = static_cast<float>(vm->screenHeight());
            if (auto *target = dynamic_cast<SpriteObj *>(vm->object(captureTarget))) {
                if (target->width > 0 && target->height > 0) {
                    w = target->width;
                    h = target->height;
                }
            }
            // Camera space looks down +Z with +Y up. Sprites use top-left pixels.
            const float projection = h / cam->screenHeightAt(depth);
            if (!(projection > 0) || !std::isfinite(projection)) return false;
            px = w * 0.5f + ((px - w * 0.5f) * cameraScale - cam->x) * projection;
            py = h * 0.5f + ((py - h * 0.5f) * cameraScale + cam->y) * projection;
            item.scaleX *= projection * cameraScale;
            item.scaleY *= projection * cameraScale;
        }
    }
    item.pivotX = px;
    item.pivotY = py;
    item.x = px - ox;
    item.y = py - oy;
    item.r = colorR;
    item.g = colorG;
    item.b = colorB;
    item.a = std::max(0.0f, std::min(1.0f, alpha));
    item.blend = static_cast<uint8_t>(blend);
    item.filtering = static_cast<uint8_t>(filtering);
    item.uvOffsetX = uvX;
    item.uvOffsetY = uvY;
    std::memcpy(item.fx, fx, sizeof(fx));
    return true;
}

float Renderable::projectedCameraScale() const {
    if (!vm) return cameraScale;
    uint32_t camera = cameraId;
    if (!camera && vm->sceneCamera) {
        auto *sp = dynamic_cast<const SpriteObj *>(this);
        if (sp && sp->kind == SpriteObj::Scene) camera = vm->sceneCamera;
    }
    if (!camera) return 1.0f;
    auto *cam = dynamic_cast<CameraObj *>(vm->object(camera));
    if (!cam) return cameraScale;
    float pz = z;
    if (linkParent) {
        size_t remaining = vm->objects().size();
        for (uint32_t next = linkParent; next && remaining--;) {
            auto *p = dynamic_cast<Renderable *>(vm->object(next));
            if (!p || p == this) break;
            pz += p->z;
            next = p->linkParent;
        }
    }
    float depth = pz - cam->z;
    if (!(depth >= cam->nearZ && depth <= cam->farZ && depth > 0)) return 0.0f;
    float h = static_cast<float>(vm->screenHeight());
    if (auto *target = dynamic_cast<SpriteObj *>(vm->object(captureTarget))) {
        if (target->height > 0) h = target->height;
    }
    float sh = cam->screenHeightAt(depth);
    float proj = (sh > 0) ? (h / sh) : 0.0f;
    return std::isfinite(proj) && proj > 0 ? proj * cameraScale : 0.0f;
}

// ---------------------------------------------------------------- SpriteObj

SpriteObj::SpriteObj(DieselVM *owner, const char *cls) : Renderable(owner, cls) {
    centerU = centerV = 0.5f;
    if (std::strcmp(cls, "SQSpriteRenderTarget") == 0) kind = RenderTarget;
    if (std::strcmp(cls, "SQSpriteMask") == 0) kind = Mask;
}

static uint32_t readBE32(const uint8_t *p) {
    return (uint32_t(p[0]) << 24) | (uint32_t(p[1]) << 16) | (uint32_t(p[2]) << 8) | uint32_t(p[3]);
}
static uint16_t readBE16(const uint8_t *p) { return static_cast<uint16_t>((uint16_t(p[0]) << 8) | uint16_t(p[1])); }
static uint32_t readLE32(const uint8_t *p) {
    return uint32_t(p[0]) | (uint32_t(p[1]) << 8) | (uint32_t(p[2]) << 16) | (uint32_t(p[3]) << 24);
}
static uint16_t readLE16(const uint8_t *p) { return static_cast<uint16_t>(uint16_t(p[0]) | (uint16_t(p[1]) << 8)); }

static bool sniffImageSize(const std::string &realPath, float &outW, float &outH) {
    FILE *f = std::fopen(realPath.c_str(), "rb");
    if (!f) return false;
    uint8_t buf[65536];
    size_t n = std::fread(buf, 1, sizeof(buf), f);
    std::fclose(f);
    if (n < 12) return false;
    // PNG
    static const uint8_t kPng[8] = {0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n'};
    if (n >= 24 && std::memcmp(buf, kPng, 8) == 0) {
        uint32_t w = readBE32(buf + 16), h = readBE32(buf + 20);
        if (w > 0 && h > 0) {
            outW = static_cast<float>(w);
            outH = static_cast<float>(h);
            return true;
        }
    }
    // JPEG
    if (buf[0] == 0xFF && buf[1] == 0xD8) {
        size_t i = 2;
        while (i + 4 <= n) {
            if (buf[i] != 0xFF) { ++i; continue; }
            while (i < n && buf[i] == 0xFF) ++i;
            if (i >= n) break;
            uint8_t marker = buf[i++];
            if (marker == 0xD8 || marker == 0xD9 || marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) continue;
            if (i + 2 > n) break;
            uint16_t segLen = readBE16(buf + i);
            if (segLen < 2 || i + segLen > n) break;
            bool isSof = (marker >= 0xC0 && marker <= 0xCF && marker != 0xC4 && marker != 0xC8 && marker != 0xCC);
            if (isSof && segLen >= 7) {
                uint16_t h = readBE16(buf + i + 3), w = readBE16(buf + i + 5);
                if (w > 0 && h > 0) {
                    outW = static_cast<float>(w);
                    outH = static_cast<float>(h);
                    return true;
                }
            }
            i += segLen;
        }
    }
    // BMP
    if (n >= 26 && buf[0] == 'B' && buf[1] == 'M') {
        int32_t w = static_cast<int32_t>(readLE32(buf + 18));
        int32_t h = static_cast<int32_t>(readLE32(buf + 22));
        if (w > 0 && h != 0) {
            outW = static_cast<float>(w);
            outH = static_cast<float>(h < 0 ? -h : h);
            return true;
        }
    }
    // WebP
    if (n >= 30 && std::memcmp(buf, "RIFF", 4) == 0 && std::memcmp(buf + 8, "WEBP", 4) == 0) {
        if (std::memcmp(buf + 12, "VP8X", 4) == 0) {
            uint32_t w = 1 + (uint32_t(buf[24]) | (uint32_t(buf[25]) << 8) | (uint32_t(buf[26]) << 16));
            uint32_t h = 1 + (uint32_t(buf[27]) | (uint32_t(buf[28]) << 8) | (uint32_t(buf[29]) << 16));
            outW = static_cast<float>(w);
            outH = static_cast<float>(h);
            return true;
        }
        if (std::memcmp(buf + 12, "VP8L", 4) == 0 && n >= 25 && buf[20] == 0x2F) {
            uint32_t b = readLE32(buf + 21);
            outW = static_cast<float>((b & 0x3FFFu) + 1);
            outH = static_cast<float>(((b >> 14) & 0x3FFFu) + 1);
            return true;
        }
        if (std::memcmp(buf + 12, "VP8 ", 4) == 0 && n >= 30 && buf[23] == 0x9D && buf[24] == 0x01 && buf[25] == 0x2A) {
            outW = static_cast<float>(readLE16(buf + 26) & 0x3FFFu);
            outH = static_cast<float>(readLE16(buf + 28) & 0x3FFFu);
            return outW > 0 && outH > 0;
        }
    }
    return false;
}

SpriteObj::~SpriteObj() { unloadMovie(); }

void SpriteObj::unloadMovie() {
    surfaceSource = 0;
    if (kind != Movie) return;
    if (vm && !vm->closing()) {
        MediaCommand c;
        c.op = MediaCommand::Unload;
        c.movie = true;
        c.id = id;
        vm->queueMedia(c);
    }
    moviePlaying = moviePaused = movieFinished = movieLoop = false;
    moviePosMs = movieDurMs = 0;
    movieVolumeTw = {};
    movieVolume = 1;
    movieGroups = {};
    kind = Empty;
}

bool SpriteObj::showSurface(const std::string &name) {
    SpriteObj *source = vm->findSurface(name);
    if (!source || source == this) return false;
    // The picture is shared, not copied: it keeps following the surface.
    surfaceSource = source->id;
    kind = source->kind;
    screenVersion = source->screenVersion;
    capture = false;
    texture.clear();
    srcX = srcY = 0;
    srcW = width = source->srcW > 0 ? source->srcW : source->width;
    srcH = height = source->srcH > 0 ? source->srcH : source->height;
    return true;
}

bool SpriteObj::loadImage(const std::string &path) {
    if (!vm) return false;
    unloadMovie();
    static const std::string kSurface = "suf://";
    if (kind != Mask && path.compare(0, kSurface.size(), kSurface) == 0 && showSurface(path.substr(kSurface.size()))) {
        return true;
    }
    const SQPakEntry *e = vm->archive().find(path);
    if (!e) {
        // Scripts often omit the extension or use a different one than the packed file.
        static const char *const exts[] = {".png", ".webp", ".jpg", ".jpeg", ".bmp"};
        std::string base = path;
        size_t dot = base.find_last_of('.');
        size_t slash = base.find_last_of('/');
        if (dot != std::string::npos && (slash == std::string::npos || dot > slash)) base = base.substr(0, dot);
        for (const char *ext : exts) {
            e = vm->archive().find(base + ext);
            if (e) break;
        }
    }
    if (!e) {
        // Also check saved files inside the game's sandbox (e.g. save slot thumbnails).
        std::string real = vm->sandboxPath(path);
        float w = 0, h = 0;
        if (!real.empty() && sniffImageSize(real, w, h)) {
            texture = "file://" + real;
            if (kind != Mask) kind = Image;
            srcX = srcY = 0;
            srcW = width = w;
            srcH = height = h;
            return true;
        }
        vm->log(LogWarning, "imagen no encontrada: " + path);
        texture = SQPakArchive::normalize(path);
        if (kind != Mask) kind = Image;
        return false;
    }
    texture = e->key;
    if (kind != Mask) kind = Image;
    float w = static_cast<float>(e->origW > 0 ? e->origW : e->cropW);
    float h = static_cast<float>(e->origH > 0 ? e->origH : e->cropH);
    srcX = srcY = 0;
    srcW = w;
    srcH = h;
    width = w;
    height = h;
    return true;
}

void SpriteObj::construct(HSQUIRRELVM v, SQInteger firstArg, SQInteger top) {
    DObject::construct(v, firstArg, top);
    if (firstArg <= top && sq_gettype(v, firstArg) == OT_STRING && vm) {
        const SQChar *s = "";
        sq_getstring(v, firstArg, &s);
        // Real Diesel passes the logical nut name to SQSprite(name); only load if it's an actual archive path.
        if (vm->archive().contains(s)) loadImage(s);
    }
}

void SpriteObj::update(double dtMs) {
    Renderable::update(dtMs);
    movieVolumeTw.step(dtMs);
    if (transitionTw.active) {
        transitionTw.step(dtMs);
        float v[1];
        transitionTw.value(v);
        transitionProgress = v[0];
    }
    if (splitElapsed >= 0) splitElapsed += dtMs;
}

void SpriteObj::reflect(Reflector &r) {
    if (r.reading()) unloadMovie();
    Renderable::reflect(r);
    r.integer("kind", kind);
    int spriteId = static_cast<int>(id);
    r.integer("savedSpriteId", spriteId);
    if (kind == RenderTarget) {
        int targetId = static_cast<int>(id);
        r.integer("renderTargetId", targetId);
    }
    r.str("texture", texture);
    r.num("srcX", srcX);
    r.num("srcY", srcY);
    r.num("srcW", srcW);
    r.num("srcH", srcH);
    r.num("fillR", fillR);
    r.num("fillG", fillG);
    r.num("fillB", fillB);
    r.num("fillA", fillA);
    r.str("maskTexture", maskTexture);
    int maskId = static_cast<int>(maskSprite);
    r.integer("maskSprite", maskId);
    maskSprite = static_cast<uint32_t>(maskId);
    r.str("displacementMap", displacementMap);
    r.flag("diffuseOnly", diffuseOnly);
    r.flag("capture", capture);
    int copyId = static_cast<int>(copyTarget);
    r.integer("copyTarget", copyId);
    copyTarget = static_cast<uint32_t>(copyId);
    if (surfaceSource || r.reading()) {
        int sourceId = static_cast<int>(surfaceSource);
        r.integer("surfaceSource", sourceId);
        surfaceSource = static_cast<uint32_t>(sourceId);
    }
    r.flag("delayRendering", delayRendering);
    r.str("rule", rule);
    r.num("ruleVague", ruleVague);
    r.flag("ruleReverse", ruleReverse);
    if (r.reading()) transitionTw = {};
    r.tween("transitionTw", transitionTw);
    transitionTw.dims = 1;
    r.num("transitionProgress", transitionProgress);
    r.integer("splitCols", splitCols);
    r.integer("splitRows", splitRows);
    r.flag("movieLoop", movieLoop);
    r.num("movieVolume", movieVolume);
    r.flag("moviePlaying", moviePlaying);
    if (kind == Movie) {
        r.flag("moviePaused", moviePaused);
        r.flag("movieFinished", movieFinished);
        r.dbl("moviePosMs", moviePosMs);
        r.dbl("movieDurMs", movieDurMs);
        r.tween("movieVolumeTw", movieVolumeTw);
        movieGroups.reflect(r);
    }
}

void SpriteObj::afterDeserialize() {
    if (kind == Screen && vm) screenVersion = vm->nextScreenVersion();
    if (kind == Movie && vm && !texture.empty()) {
        movieVolumeTw.dims = 1;
        if (!std::isfinite(moviePosMs) || moviePosMs < 0) moviePosMs = 0;
        if (!std::isfinite(movieDurMs) || movieDurMs < 0) movieDurMs = 0;
        if (movieFinished) moviePlaying = false;
        if (!moviePlaying) moviePaused = false;
        MediaCommand load;
        load.op = MediaCommand::Load;
        load.movie = true;
        load.id = id;
        load.path = texture;
        vm->queueMedia(load);
        if (moviePlaying) {
            load.op = MediaCommand::Play;
            vm->queueMedia(load);
        }
        if (moviePosMs > 0) {
            load.op = MediaCommand::Seek;
            load.valueMs = moviePosMs;
            vm->queueMedia(load);
        }
        if (moviePaused) {
            load.op = MediaCommand::Pause;
            load.valueMs = 0;
            vm->queueMedia(load);
        }
    }
}

void SpriteObj::emit(std::vector<DrawItem> &out) const {
    if (kind == Empty || kind == Mask) return;
    DrawItem item;
    if (!fillTransform(item)) return;
    item.texture = texture;
    item.srcX = srcX;
    item.srcY = srcY;
    item.srcW = srcW > 0 ? srcW : width;
    item.srcH = srcH > 0 ? srcH : height;
    item.mask = maskTexture;
    if (maskSprite && vm) {
        if (auto *m = dynamic_cast<SpriteObj *>(vm->object(maskSprite))) {
            item.mask = m->texture;
            item.maskHasTransform = true;
            item.maskDiffuseOnly = m->diffuseOnly;
            DrawItem maskItem;
            if (!m->erase && m->visible && m->fillTransform(maskItem)) {
                item.maskX = maskItem.x;
                item.maskY = maskItem.y;
                item.maskW = maskItem.w;
                item.maskH = maskItem.h;
                item.maskPivotX = maskItem.pivotX;
                item.maskPivotY = maskItem.pivotY;
                item.maskScaleX = maskItem.scaleX;
                item.maskScaleY = maskItem.scaleY;
                item.maskRotation = maskItem.rotation;
                item.maskAlpha = maskItem.a;
            } else {
                item.maskW = m->width;
                item.maskH = m->height;
                item.maskAlpha = 0;
            }
        }
    }
    item.displacementMap = displacementMap;
    item.rule = rule;
    item.ruleVague = ruleVague;
    item.ruleReverse = ruleReverse;
    item.ruleProgress = transitionProgress;
    switch (kind) {
        case ColorFill:
            item.kind = DrawItem::Color;
            item.r *= fillR;
            item.g *= fillG;
            item.b *= fillB;
            item.a *= fillA;
            break;
        case Screen:
            item.kind = DrawItem::Screen;
            item.mediaId = screenVersion;
            // Only the surface itself takes captures; sprites showing it reuse the last one.
            item.liveCapture = capture && !surfaceSource;
            if (vm) {
                auto *source = dynamic_cast<SpriteObj *>(vm->object(surfaceSource));
                item.captureIndex = vm->captureIndex(source ? *source : *this);
            }
            break;
        case Movie:
            item.kind = DrawItem::Movie;
            item.mediaId = id;
            break;
        case RenderTarget:
            item.kind = DrawItem::Group;
            item.mediaId = surfaceSource ? surfaceSource : copyTarget;
            break;
        default:
            item.kind = DrawItem::Image;
    }
    if (!rule.empty() || transitionProgress < 1) {
        if (rule.empty()) item.a *= ruleReverse ? (1 - transitionProgress) : transitionProgress;
    }
    if (splitCols > 0 && splitRows > 0 && kind == Image && item.srcW > 0 && item.srcH > 0) {
        float pw = item.srcW / splitCols, ph = item.srcH / splitRows;
        float dw = width / splitCols, dh = height / splitRows;
        for (int row = 0; row < splitRows; ++row) {
            for (int col = 0; col < splitCols; ++col) {
                int index = row * splitCols + col;
                DrawItem piece = item;
                piece.subId = static_cast<uint32_t>(index + 1);
                piece.srcX = item.srcX + pw * col;
                piece.srcY = item.srcY + ph * row;
                piece.srcW = pw;
                piece.srcH = ph;
                piece.x = item.x + dw * col;
                piece.y = item.y + dh * row;
                piece.w = dw;
                piece.h = dh;
                piece.pivotX = piece.x + dw / 2;
                piece.pivotY = piece.y + dh / 2;
                if (!splitActions.empty() && splitElapsed >= 0) {
                    const SplitAction &a = splitActions.size() == 1 ? splitActions[0]
                                                                    : splitActions[static_cast<size_t>(index) % splitActions.size()];
                    double t = splitElapsed - a.delayMs * (splitActions.size() == 1 ? index : 0);
                    float p = a.timeMs > 0 ? easeAccel(static_cast<float>(std::max(0.0, std::min(1.0, t / a.timeMs))), a.accel)
                                           : 1.0f;
                    piece.x += a.dx * p;
                    piece.y += a.dy * p;
                    piece.pivotX += a.dx * p;
                    piece.pivotY += a.dy * p;
                    piece.a *= lerp(1.0f, a.alpha, p);
                    piece.scaleX *= lerp(1.0f, a.scale, p);
                    piece.scaleY *= lerp(1.0f, a.scale, p);
                    piece.rotation += a.rotation * p;
                }
                out.push_back(piece);
            }
        }
        return;
    }
    out.push_back(item);
}

// ---------------------------------------------------------------- TextObj

TextObj::TextObj(DieselVM *owner) : Renderable(owner, "SQText") {}

void TextObj::construct(HSQUIRRELVM v, SQInteger firstArg, SQInteger top) {
    DObject::construct(v, firstArg, top);
    if (firstArg + 1 <= top && sq_gettype(v, firstArg) == OT_STRING) {
        const SQChar *s = "";
        sq_getstring(v, firstArg, &s);
        fontName = s;
        fontSize = toNumber(v, firstArg + 1, fontSize);
    }
}

void TextObj::print(const std::string &text, bool append) {
    // print("") changes nothing, like the reference engine.
    if (text.empty()) return;
    if (append && !markup.empty()) {
        // Glyphs already printed keep their current alpha as their start, so the new
        // sweep finishes them and types the appended text from slot 0 again.
        if (dirty) layout();
        std::vector<float> carry(static_cast<size_t>(glyphCount), 255.0f);
        for (const auto &g : glyphs) {
            if (g.ruby || g.order < 0 || g.order >= glyphCount) continue;
            float a = 255.0f;
            if (!typePushed) {
                float v = typeValue();
                if (typingThreshold >= 0 && typeRange != 0) {
                    float th = static_cast<float>(typingThreshold);
                    v = (typeRange - th) * v / typeRange + th;
                }
                a = std::min(g.typeStart + v, 255.0f);
            }
            carry[static_cast<size_t>(g.order)] = a;
        }
        typeCarry = std::move(carry);
        typeBase = typeSlots;
        markup += text;
    } else {
        markup = text;
        typeCarry.clear();
        typeBase = 0;
    }
    dirty = true;
    layout();
    startTyping();
}

void TextObj::clear() {
    markup.clear();
    glyphs.clear();
    glyphCount = 0;
    typeBegin = false;
    typePushed = false;
    typeActive = false;
    typeElapsed = 0;
    typeDuration = 0;
    typeRange = 0;
    typeClock = 0;
    typeBase = 0;
    typeSlots = 0;
    typeCarry.clear();
    dirty = true;
}

float TextObj::typingRateFor(float seconds) {
    // Alpha units per frame for a 0..255 fade lasting `seconds` (setMin/MaxTypingTime).
    if (!(seconds > 0)) return 0.0f;
    return (0.016666668f / seconds) * 255.0f;
}

float TextObj::typingRate() const {
    if (!(typingSpeed > 0)) return 0;
    float rmin = typingRateFor(minTypingTime), rmax = typingRateFor(maxTypingTime);
    float k = 1.0f - typingSpeed;
    k *= k;
    k *= k;
    float rate = (rmin - rmax) * k + rmax;
    return (std::isfinite(rate) && rate > 0) ? rate : 0.0f;
}

void TextObj::startTyping() {
    typeBegin = true;
    typePushed = false;
    typeElapsed = 0;
    typeClock = 0;
    float range = 0;
    for (const auto &g : glyphs) range = std::max(range, 255.0f - g.typeStart);
    typeRange = range;
    float rate = typingRate();
    float t = rate != 0 ? 16.0f / rate * range : 0.0f;
    // The engine truncates the duration to whole milliseconds here.
    typeDuration = std::isfinite(t) && t >= 1.0f ? static_cast<float>(static_cast<uint32_t>(t)) : 0.0f;
    typeActive = typeDuration != 0 && range != 0;
}

float TextObj::typeValue() const {
    if (!(typeDuration > 0)) return typeRange;
    double p = std::max(0.0, std::min(1.0, typeElapsed / typeDuration));
    return static_cast<float>(typeRange * p);
}

float TextObj::glyphTypeAlpha(const Glyph &g) const {
    float a = 255.0f;
    float th = static_cast<float>(typingThreshold);
    if (!typePushed) {
        float v = typeValue();
        if (typingThreshold >= 0 && typeRange != 0) v = (typeRange - th) * v / typeRange + th;
        a = std::min(g.typeStart + v, 255.0f);
    }
    if (typingThreshold >= 0) return a >= th ? 1.0f : 0.0f;
    return std::max(0.0f, std::min(1.0f, a / 255.0f));
}

double TextObj::glyphAppearMs(const Glyph &g) const {
    if (typePushed || !(typeDuration > 0) || !(typeRange > 0)) return 0;
    double need = -g.typeStart;
    if (typingThreshold >= 0) {
        double th = typingThreshold;
        need = typeRange != th ? (th - g.typeStart - th) * typeRange / (typeRange - th) : 0.0;
    }
    need = std::max(0.0, std::min<double>(typeRange, need));
    return need / typeRange * typeDuration;
}

void TextObj::pushAll() {
    typePushed = true;
    typeElapsed = std::max(0.0f, typeDuration);
    // Like the engine, the sweep stays "running" until the next update notices the end.
    if (typeDuration > 0) typeActive = true;
}

void TextObj::resetType() {
    std::string text = markup;
    clear();
    if (!text.empty()) print(text, false);
}

void TextObj::setTypingSpeed(float speed) {
    typingSpeed = speed;
    float rate = typingRate();
    float t = rate != 0 ? 16.0f / rate * typeRange : 0.0f;
    if (!std::isfinite(t) || t < 1.0f) {
        typeDuration = 0.0f;
        typeElapsed = 0.0;
        typeActive = false;
        return;
    }
    double ratio = typeDuration > 0 ? std::max(0.0, std::min(1.0, typeElapsed / typeDuration)) : 1.0;
    bool wasActive = typeActive;
    typeDuration = static_cast<float>(static_cast<uint32_t>(t));
    double e = typeDuration * ratio;
    typeElapsed = e < 0 ? 0.0 : std::min<double>(typeDuration, e);
    if (wasActive && typeElapsed < typeDuration) typeActive = true;
}

void TextObj::setTypingTimer(double ms) {
    double d = std::max(0.0f, typeDuration);
    typeElapsed = ms < 0 ? 0.0 : std::min(d, ms);
    if (typeDuration > 0) typeActive = true;
}

static bool parseColorValue(const std::string &v, float rgba[4]) {
    std::string s = v;
    if (s.empty()) return false;
    if (s[0] == '#') s = s.substr(1);
    else if (s.size() > 2 && s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) s = s.substr(2);
    char *end = nullptr;
    unsigned long c = std::strtoul(s.c_str(), &end, 16);
    if (end == s.c_str()) return false;
    if (s.size() > 6) {
        rgba[3] = ((c >> 24) & 0xFF) / 255.0f;
    } else {
        rgba[3] = 1;
    }
    rgba[0] = ((c >> 16) & 0xFF) / 255.0f;
    rgba[1] = ((c >> 8) & 0xFF) / 255.0f;
    rgba[2] = (c & 0xFF) / 255.0f;
    return true;
}

// Space-delimited scripts can wrap between words. Keep CJK on the existing kinsoku
// path, and keep annotated ruby groups atomic.
static bool wordCharacter(uint32_t cp) {
    return (cp >= 0x21 && cp <= 0x7e) || (cp >= 0xa0 && cp <= 0x052f) ||
           (cp >= 0x1e00 && cp <= 0x1eff) || (cp >= 0x2010 && cp <= 0x2027);
}

void TextObj::layout() {
    dirty = false;
    glyphs.clear();
    glyphCount = 0;
    if (!vm) return;
    DieselHost *host = vm->host();
    std::string font = vm->resolveFont(fontName);
    std::string rfont = vm->resolveFont(rubyFontName.empty() ? fontName : rubyFontName);
    float lineAdvance = host->lineHeight(font, fontSize) + rowSpace;
    std::string text = host->toUTF8(markup, vm->settings().codePage);
    std::vector<TextToken> tokens = tokenizeText(text);
    // Measure once. Inline style tags do not create break opportunities.
    struct Measure {
        uint32_t cp = 0;
        float advance = 0, wordWidth = 0;
    };
    std::vector<Measure> metrics(tokens.size());
    size_t word = tokens.size();
    for (size_t i = 0; i < tokens.size(); ++i) {
        const auto &token = tokens[i];
        if (token.kind == TextToken::Tag) continue;
        if (token.kind != TextToken::Char) {
            word = tokens.size();
            continue;
        }
        auto &m = metrics[i];
        auto cps = utf8Decode(token.text);
        m.cp = cps.empty() ? 0x20 : cps.front();
        m.advance = host->glyphAdvance(font, fontSize, m.cp);
        if (!wordCharacter(m.cp)) {
            word = tokens.size();
        } else {
            if (word == tokens.size()) word = i;
            metrics[word].wordWidth += m.advance + (i == word ? 0 : pitch);
        }
    }
    float cx = 0, cy = 0;
    float color[4] = {fontR, fontG, fontB, fontA};
    bool custom = false;
    bool italic = false;
    int centerDepth = 0;
    size_t lineStart = 0;
    bool lineCentered = false;
    int slot = 0;
    KinsokuRules &kin = vm->kinsoku();
    auto finishLine = [&](size_t lineEnd) {
        if (lineCentered && fieldW > 0 && lineStart < lineEnd) {
            float minX = glyphs[lineStart].x;
            float maxX = 0;
            bool anyBase = false;
            for (size_t k = lineStart; k < lineEnd; ++k) {
                if (!glyphs[k].ruby) {
                    if (!anyBase) {
                        minX = glyphs[k].x;
                        anyBase = true;
                    } else {
                        minX = std::min(minX, glyphs[k].x);
                    }
                    maxX = std::max(maxX, glyphs[k].x + glyphs[k].w);
                }
            }
            float lineW = anyBase ? (maxX - minX) : 0.0f;
            if (lineW > 0 && lineW < fieldW) {
                float shift = (fieldW - lineW) * 0.5f - minX;
                for (size_t k = lineStart; k < lineEnd; ++k) glyphs[k].x += shift;
            }
        }
        lineStart = lineEnd;
        lineCentered = false;
    };
    auto newline = [&]() {
        finishLine(glyphs.size());
        cx = 0;
        cy += lineAdvance;
    };
    for (size_t i = 0; i < tokens.size(); ++i) {
        const auto &t = tokens[i];
        switch (t.kind) {
            case TextToken::NewLine:
                newline();
                ++slot;
                break;
            case TextToken::Tag:
                if (t.tagName == "COLOR" || t.tagName == "FONTCOLOR") {
                    custom = parseColorValue(t.tagValue, color);
                } else if (t.tagName == "/COLOR" || t.tagName == "/FONTCOLOR") {
                    color[0] = fontR;
                    color[1] = fontG;
                    color[2] = fontB;
                    color[3] = fontA;
                    custom = false;
                } else if (t.tagName == "I") {
                    italic = true;
                } else if (t.tagName == "/I") {
                    italic = false;
                } else if (t.tagName == "CENTER") {
                    ++centerDepth;
                } else if (t.tagName == "/CENTER") {
                    centerDepth = std::max(0, centerDepth - 1);
                }
                break;
            case TextToken::Char: {
                const auto &m = metrics[i];
                uint32_t cp = m.cp;
                float adv = m.advance;
                if (fieldW > 0 && cx > 0) {
                    // Keep the separator's typing index without starting a row with it.
                    if ((cp == ' ' || cp == '\t') && cx + adv > fieldW) adv = 0;
                    if (m.wordWidth > 0 && m.wordWidth <= fieldW + 0.01f &&
                        cx + m.wordWidth > fieldW + 0.01f && !kin.forbiddenAtHead(cp)) newline();
                }
                if (fieldW > 0 && cx > 0 && adv > 0 && cx + adv > fieldW + 0.01f && !kin.forbiddenAtHead(cp)) {
                    // Keep a character that may not end a line together with this one.
                    if (!glyphs.empty()) {
                        Glyph &prev = glyphs.back();
                        std::vector<uint32_t> pc = utf8Decode(prev.ch);
                        if (!prev.ruby && !pc.empty() && kin.forbiddenAtEnd(pc[0]) && prev.x > 0) {
                            bool prevCentered = lineCentered;
                            finishLine(glyphs.size() - 1);
                            lineCentered = prevCentered || centerDepth > 0;
                            prev.x = 0;
                            prev.y += lineAdvance;
                            cx = prev.w + pitch;
                            cy += lineAdvance;
                        } else {
                            newline();
                        }
                    } else {
                        newline();
                    }
                }
                Glyph g;
                g.ch = t.text;
                g.x = cx;
                g.y = cy;
                g.w = adv;
                g.h = fontSize;
                g.italic = italic;
                g.order = glyphCount++;
                g.slot = slot++;
                g.r = color[0];
                g.g = color[1];
                g.b = color[2];
                g.a = color[3];
                g.customColor = custom;
                if (centerDepth > 0) lineCentered = true;
                glyphs.push_back(g);
                cx += adv + pitch;
                break;
            }
            case TextToken::Ruby: {
                std::vector<uint32_t> base = utf8Decode(t.text);
                float width = 0;
                std::vector<float> adv;
                for (uint32_t cp : base) {
                    float a = host->glyphAdvance(font, fontSize, cp);
                    adv.push_back(a);
                    width += a + pitch;
                }
                if (fieldW > 0 && cx > 0 && cx + width > fieldW + 0.01f) newline();
                float startX = cx;
                int firstOrder = glyphCount;
                int firstSlot = slot;
                if (centerDepth > 0) lineCentered = true;
                for (size_t k = 0; k < base.size(); ++k) {
                    Glyph g;
                    g.ch = utf8Encode(base[k]);
                    g.x = cx;
                    g.y = cy;
                    g.w = adv[k];
                    g.h = fontSize;
                    g.italic = italic;
                    g.order = glyphCount++;
                    g.slot = slot++;
                    g.r = color[0];
                    g.g = color[1];
                    g.b = color[2];
                    g.a = color[3];
                    g.customColor = custom;
                    glyphs.push_back(g);
                    cx += adv[k] + pitch;
                }
                std::vector<uint32_t> ruby = utf8Decode(t.ruby);
                if (!ruby.empty()) {
                    float rubyWidth = 0;
                    std::vector<float> radv;
                    for (uint32_t cp : ruby) {
                        float a = host->glyphAdvance(rfont, rubyFontSize, cp);
                        radv.push_back(a);
                        rubyWidth += a;
                    }
                    float baseWidth = std::max(0.0f, width - pitch);
                    float margin = rubyFontSize * rubyMarginRate;
                    float spacing = ruby.size() > 1 ? std::max(margin, (baseWidth - rubyWidth) / (ruby.size())) : 0;
                    float total = rubyWidth + spacing * (ruby.size() > 1 ? ruby.size() - 1 : 0);
                    float rx = startX + (baseWidth - total) / 2;
                    for (size_t k = 0; k < ruby.size(); ++k) {
                        Glyph g;
                        g.ch = utf8Encode(ruby[k]);
                        g.x = rx;
                        g.y = cy - rubyFontSize - rubyOffset;
                        g.w = radv[k];
                        g.h = rubyFontSize;
                        g.ruby = true;
                        g.italic = italic;
                        g.order = firstOrder;
                        g.slot = firstSlot;
                        g.r = rubyR;
                        g.g = rubyG;
                        g.b = rubyB;
                        g.a = rubyA;
                        glyphs.push_back(g);
                        rx += radv[k] + spacing;
                    }
                }
                break;
            }
        }
    }
    finishLine(glyphs.size());
    for (const auto &kv : charColors) {
        int idx = kv.first;
        for (auto &g : glyphs) {
            if (!g.ruby && g.order == idx && kv.second.size() >= 4) {
                g.r = kv.second[0];
                g.g = kv.second[1];
                g.b = kv.second[2];
                g.a = kv.second[3];
                g.customColor = true;
            }
        }
    }
    typeSlots = slot;
    for (auto &g : glyphs) {
        if (g.order >= 0 && static_cast<size_t>(g.order) < typeCarry.size()) {
            g.typeStart = typeCarry[static_cast<size_t>(g.order)];
        } else {
            g.typeStart = kTypingSlotAlpha * static_cast<float>(g.slot - typeBase);
        }
    }
    // Content size (used by hit tests and getSize)
    float w = 0, h = 0;
    for (const auto &g : glyphs) {
        w = std::max(w, g.x + g.w);
        h = std::max(h, g.y + g.h);
    }
    width = fieldW > 0 ? fieldW : w;
    height = fieldH > 0 ? fieldH : h;
}

std::string TextObj::plainString() const {
    std::string out;
    std::string text = vm ? vm->host()->toUTF8(markup, vm->settings().codePage) : markup;
    for (const auto &t : tokenizeText(text)) {
        if (t.kind == TextToken::Char || t.kind == TextToken::Ruby) out += t.text;
        else if (t.kind == TextToken::NewLine) out += "\n";
    }
    return out;
}

int TextObj::visibleCount() const {
    int n = 0;
    for (const auto &g : glyphs) {
        if (!g.ruby && glyphTypeAlpha(g) > 0) ++n;
    }
    return n;
}

bool TextObj::isTyping() const { return typeBegin && typeActive; }

void TextObj::update(double dtMs) {
    Renderable::update(dtMs);
    if (dirty) layout();
    if (typeBegin) {
        typeClock += dtMs;
        if (typeActive) {
            typeElapsed += dtMs;
            if (typeElapsed >= typeDuration) {
                typeElapsed = std::max(0.0f, typeDuration);
                typeActive = false;
            }
        }
    }
}

void TextObj::reflect(Reflector &r) {
    Renderable::reflect(r);
    r.str("markup", markup);
    r.str("fontName", fontName);
    r.num("fontSize", fontSize);
    r.str("rubyFontName", rubyFontName);
    r.num("rubyFontSize", rubyFontSize);
    r.num("fieldW", fieldW);
    r.num("fieldH", fieldH);
    r.integer("fieldType", fieldType);
    r.num("pitch", pitch);
    r.num("rowSpace", rowSpace);
    r.num("rubyOffset", rubyOffset);
    r.num("rubyMarginRate", rubyMarginRate);
    r.num("fontR", fontR);
    r.num("fontG", fontG);
    r.num("fontB", fontB);
    r.num("fontA", fontA);
    r.num("rubyR", rubyR);
    r.num("rubyG", rubyG);
    r.num("rubyB", rubyB);
    r.num("rubyA", rubyA);
    r.flag("shadow", shadow);
    r.num("shadowDX", shadowDX);
    r.num("shadowDY", shadowDY);
    r.num("shadowR", shadowR);
    r.num("shadowG", shadowG);
    r.num("shadowB", shadowB);
    r.num("shadowA", shadowA);
    r.num("typingSpeed", typingSpeed);
    r.num("minTypingTime", minTypingTime);
    r.num("maxTypingTime", maxTypingTime);
    // Saves written before the reference typing model have no marker.
    int model = r.reading() ? 0 : 2;
    r.integer("typingModel", model);
    if (r.reading()) typingLegacy = model < 2;
    r.integer("typingThreshold", typingThreshold);
    r.flag("typeBegin", typeBegin);
    r.flag("typePushed", typePushed);
    r.flag("typeActive", typeActive);
    r.dbl("typeElapsed", typeElapsed);
    r.num("typeDuration", typeDuration);
    r.num("typeRange", typeRange);
    r.dbl("typeClock", typeClock);
    r.integer("typeBase", typeBase);
    std::string carry;
    for (size_t i = 0; i < typeCarry.size(); ++i) {
        char buf[32];
        std::snprintf(buf, sizeof buf, i ? ",%.3f" : "%.3f", typeCarry[i]);
        carry += buf;
    }
    r.str("typeCarry", carry);
    if (r.reading()) {
        typeCarry.clear();
        const char *p = carry.c_str();
        while (*p) {
            char *end = nullptr;
            float f = std::strtof(p, &end);
            if (end == p) break;
            typeCarry.push_back(f);
            p = *end == ',' ? end + 1 : end;
        }
        shadowShading = 0.0f;
        charBaseAlpha = 1.0f;
        rubyBaseAlpha = 1.0f;
    }
    r.num("shadowShading", shadowShading);
    r.num("charBaseAlpha", charBaseAlpha);
    r.num("rubyBaseAlpha", rubyBaseAlpha);
    auto reflectCharFx = [&](const char *prefix, CharEffect &fx) {
        if (r.reading()) fx = {};
        std::string p(prefix);
        r.flag((p + ".enabled").c_str(), fx.enabled);
        r.dbl((p + ".timeMs").c_str(), fx.timeMs);
        r.num((p + ".dx").c_str(), fx.dx);
        r.num((p + ".dy").c_str(), fx.dy);
        r.num((p + ".fromAlpha").c_str(), fx.fromAlpha);
        r.num((p + ".fromScale").c_str(), fx.fromScale);
        r.num((p + ".fromRotation").c_str(), fx.fromRotation);
        r.num((p + ".accel").c_str(), fx.accel);
        r.num((p + ".shake").c_str(), fx.shake);
        r.flag((p + ".random").c_str(), fx.random);
    };
    reflectCharFx("charFx", charFx);
    reflectCharFx("rubyFx", rubyFx);
    int colorCount = r.reading() ? 0 : static_cast<int>(charColors.size());
    r.integer("charColorCount", colorCount);
    if (r.reading()) {
        charColors.clear();
        int n = std::clamp(colorCount, 0, 16384);
        for (int i = 0; i < n; ++i) {
            std::string k = "cc." + std::to_string(i);
            int idx = -1;
            float c[4] = {1, 1, 1, 1};
            r.integer((k + ".i").c_str(), idx);
            r.num((k + ".r").c_str(), c[0]);
            r.num((k + ".g").c_str(), c[1]);
            r.num((k + ".b").c_str(), c[2]);
            r.num((k + ".a").c_str(), c[3]);
            if (idx >= 0) charColors[idx] = std::vector<float>(c, c + 4);
        }
    } else {
        int i = 0;
        for (const auto &kv : charColors) {
            std::string k = "cc." + std::to_string(i++);
            int idx = kv.first;
            float c[4] = {
                kv.second.size() > 0 ? kv.second[0] : 1.0f,
                kv.second.size() > 1 ? kv.second[1] : 1.0f,
                kv.second.size() > 2 ? kv.second[2] : 1.0f,
                kv.second.size() > 3 ? kv.second[3] : 1.0f,
            };
            r.integer((k + ".i").c_str(), idx);
            r.num((k + ".r").c_str(), c[0]);
            r.num((k + ".g").c_str(), c[1]);
            r.num((k + ".b").c_str(), c[2]);
            r.num((k + ".a").c_str(), c[3]);
        }
    }
}

void TextObj::afterDeserialize() {
    dirty = true;
    if (!typingLegacy) return;
    // Older saves stored 0 for unset typing times and 40 (ms per character) as the speed;
    // their text was fully shown, so keep it that way.
    typingLegacy = false;
    if (!(minTypingTime > 0)) minTypingTime = 0.02f;
    if (!(maxTypingTime > 0)) maxTypingTime = 0.8f;
    if (typingSpeed == 40.0f) typingSpeed = 0.29511747f;
    typePushed = true;
    typeBegin = false;
    typeActive = false;
    typeElapsed = 0;
    typeDuration = 0;
    typeRange = 0;
    typeClock = 0;
    typeBase = 0;
    typeCarry.clear();
}

void TextObj::emit(std::vector<DrawItem> &out) {
    if (dirty) layout();
    std::string font = vm ? vm->resolveFont(fontName) : fontName;
    std::string rfont = vm ? vm->resolveFont(rubyFontName.empty() ? fontName : rubyFontName) : font;
    DrawItem base;
    if (!fillTransform(base)) return;
    base.kind = DrawItem::Glyph;
    uint32_t sub = 1;
    for (const auto &g : glyphs) {
        float shown = glyphTypeAlpha(g);
        if (shown <= 0) continue;
        const CharEffect &fxc = g.ruby ? rubyFx : charFx;
        float p = 1;
        if (fxc.enabled && !typePushed && fxc.timeMs > 0) {
            double start = glyphAppearMs(g);
            p = static_cast<float>(std::max(0.0, std::min(1.0, (typeClock - start) / fxc.timeMs)));
            p = easeAccel(p, fxc.accel);
        }
        DrawItem item = base;
        item.subId = sub++;
        item.italic = g.italic;
        item.text = g.ch;
        item.texture = g.ruby ? rfont : font;
        item.fontSize = g.ruby ? rubyFontSize : fontSize;
        item.x = base.x + g.x + fxc.dx * (1 - p);
        item.y = base.y + g.y + fxc.dy * (1 - p);
        item.w = g.w;
        item.h = g.h;
        if (fxc.shake > 0 && p < 1 && vm) {
            std::uniform_real_distribution<float> d(-1.0f, 1.0f);
            item.x += fxc.shake * (1 - p) * d(vm->rng());
            item.y += fxc.shake * (1 - p) * d(vm->rng());
        }
        // Transform glyph center by the text object's own transform so per-glyph scale and
        // rotation from the appearance effect pivot around the glyph's own center.
        float gcx = item.x + item.w * 0.5f;
        float gcy = item.y + item.h * 0.5f;
        float dx = (gcx - base.pivotX) * base.scaleX;
        float dy = (gcy - base.pivotY) * base.scaleY;
        float rad = base.rotation * kPi / 180.0f;
        float cs = std::cos(rad), sn = std::sin(rad);
        float tcx = base.pivotX + dx * cs - dy * sn;
        float tcy = base.pivotY + dx * sn + dy * cs;
        item.pivotX = tcx;
        item.pivotY = tcy;
        item.x = tcx - item.w * 0.5f;
        item.y = tcy - item.h * 0.5f;
        float glyphScale = fxc.enabled ? lerp(fxc.fromScale, 1.0f, p) : 1.0f;
        item.scaleX = base.scaleX * glyphScale;
        item.scaleY = base.scaleY * glyphScale;
        item.rotation = base.rotation + (fxc.enabled ? fxc.fromRotation * (1 - p) : 0.0f);
        item.r = base.r * g.r;
        item.g = base.g * g.g;
        item.b = base.b * g.b;
        float baseAlpha = g.ruby ? rubyBaseAlpha : charBaseAlpha;
        item.a = base.a * g.a * baseAlpha * shown * (fxc.enabled ? lerp(fxc.fromAlpha, 1.0f, p) : 1.0f);
        if (shadow) {
            DrawItem s = item;
            s.shadow = true;
            s.x += shadowDX;
            s.y += shadowDY;
            s.pivotX += shadowDX;
            s.pivotY += shadowDY;
            s.r = shadowR;
            s.g = shadowG;
            s.b = shadowB;
            s.a = item.a * shadowA;
            out.push_back(s);
        }
        out.push_back(item);
    }
}

// ---------------------------------------------------------------- SoundObj

void SoundGroups::reflect(Reflector &r) {
    // Keep the old array of group names. Earlier saves have no ducking parameters.
    std::vector<std::string> names;
    for (const auto &it : members) names.push_back(it.first);
    r.strings("groups", names);
    if (r.reading()) members.clear();
    for (size_t i = 0; i < names.size(); ++i) {
        auto &m = members[names[i]];
        auto suffix = std::to_string(i);
        r.integer(("groupPriority" + suffix).c_str(), m.priority);
        r.num(("groupMinor" + suffix).c_str(), m.minor);
    }
    r.num("groupGain", gain);
    r.dbl("groupFadeIn", fadeIn);
    r.dbl("groupFadeOut", fadeOut);
    r.integer("groupTempoIn", tempoIn);
    r.integer("groupTempoOut", tempoOut);
    r.tween("groupFade", fade);
    fade.dims = 1;
}

void SoundGroups::collect(std::map<std::string, int> &priorities) const {
    for (const auto &it : members) {
        auto &best = priorities.emplace(it.first, it.second.priority).first->second;
        best = std::max(best, it.second.priority);
    }
}

float SoundGroups::mix(const DieselVM &vm, const std::map<std::string, int> &priorities, double dtMs) {
    float volume = 1, target = 1;
    for (const auto &it : members) {
        volume *= vm.groupVolume(it.first);
        auto best = priorities.find(it.first);
        if (best != priorities.end() && best->second > it.second.priority)
            target = std::min(target, it.second.minor);
    }
    if (target != gain) {
        bool rising = target > gain;
        fade.setScalar(gain, target, rising ? fadeIn : fadeOut, rising ? tempoIn : tempoOut);
    }
    fade.step(dtMs);
    return volume * fade.current(gain);
}

SoundObj::SoundObj(DieselVM *owner, const char *cls) : DObject(owner, cls) {}

SoundObj::~SoundObj() {
    if (vm && !vm->closing() && !path.empty()) {
        MediaCommand c;
        c.op = MediaCommand::Unload;
        c.id = id;
        vm->queueMedia(c);
    }
}

void SoundObj::construct(HSQUIRRELVM v, SQInteger firstArg, SQInteger top) {
    DObject::construct(v, firstArg, top);
    if (firstArg <= top && sq_gettype(v, firstArg) == OT_STRING && vm) {
        const SQChar *s = "";
        sq_getstring(v, firstArg, &s);
        if (vm->archive().contains(s)) load(s);
    }
}

bool SoundObj::load(const std::string &p) {
    if (!vm) return false;
    const SQPakEntry *e = vm->archive().find(p);
    if (!e) {
        static const char *const exts[] = {".ogg", ".m4a", ".wav"};
        std::string base = p;
        size_t dot = base.find_last_of('.');
        size_t slash = base.find_last_of('/');
        if (dot != std::string::npos && (slash == std::string::npos || dot > slash)) base = base.substr(0, dot);
        for (const char *ext : exts) {
            e = vm->archive().find(base + ext);
            if (e) break;
        }
    }
    path = e ? e->key : SQPakArchive::normalize(p);
    if (!e) vm->log(LogWarning, "sonido no encontrado: " + p);
    playing = paused = finished = false;
    stopAfterFade = false;
    volumeTw.active = false;
    seekPending = false;
    posMs = durMs = 0;
    MediaCommand c;
    c.op = MediaCommand::Load;
    c.id = id;
    c.path = path;
    vm->queueMedia(c);
    return e != nullptr;
}

void SoundObj::play(double fadeMs) {
    if (!vm || path.empty()) return;
    playing = true;
    paused = false;
    finished = false;
    if (!seekPending) posMs = 0;
    seekPending = false;
    stopAfterFade = false;
    if (fadeMs > 0) {
        float a = 0, b = volume;
        volumeTw.start(1, &a, &b, fadeMs, 0);
    } else {
        volumeTw.active = false;
    }
    MediaCommand c;
    c.op = MediaCommand::Play;
    c.id = id;
    c.path = path;
    c.valueMs = fadeMs;
    vm->queueMedia(c);
    // Play starts a fresh voice. A seek issued before play is consumed once.
    if (posMs > 0) {
        c.op = MediaCommand::Seek;
        c.valueMs = posMs;
        vm->queueMedia(c);
    }
}

void SoundObj::stop(double fadeMs) {
    if (!vm) return;
    if (fadeMs > 0 && playing) {
        float a = volume, b = 0;
        if (volumeTw.active) volumeTw.value(&a);
        volumeTw.start(1, &a, &b, fadeMs, 0);
        stopAfterFade = true;
        return;
    }
    playing = false;
    paused = false;
    stopAfterFade = false;
    volumeTw.active = false;
    MediaCommand c;
    c.op = MediaCommand::Stop;
    c.id = id;
    vm->queueMedia(c);
}

void SoundObj::update(double dtMs) {
    panTw.step(dtMs);
    frequencyTw.step(dtMs);
    if (volumeTw.active) {
        volumeTw.step(dtMs);
        if (!volumeTw.active && stopAfterFade) {
            stop(0);
        }
    }
}

void SoundObj::reflect(Reflector &r) {
    DObject::reflect(r);
    r.str("path", path);
    r.integer("type", type);
    groups.reflect(r);
    r.num("volume", volume);
    r.tween("volumeTw", volumeTw);
    r.flag("stopAfterFade", stopAfterFade);
    r.num("pan", pan);
    r.tween("panTw", panTw);
    r.num("frequency", frequency);
    r.tween("frequencyTw", frequencyTw);
    r.flag("loop", loop);
    if (r.reading()) playCount = loop ? -1 : 0;
    r.integer("playCount", playCount);
    r.integer("loopStartMs", loopStartMs);
    r.integer("loopEndMs", loopEndMs);
    r.flag("seekPending", seekPending);
    r.flag("playing", playing);
    r.flag("paused", paused);
    r.flag("finished", finished);
    r.dbl("positionMs", posMs);
    r.dbl("durationMs", durMs);
    r.num("x3", x3);
    r.num("y3", y3);
    r.num("z3", z3);
    r.integer("reverbPreset", reverbPreset);
    r.num("echoDelay", echoDelay);
    r.num("echoFeedback", echoFeedback);
    r.num("echoMix", echoMix);
}

void SoundObj::afterDeserialize() {
    if (!vm) return;
    volumeTw.dims = panTw.dims = frequencyTw.dims = 1;
    if (!volumeTw.active) stopAfterFade = false;
    if (!std::isfinite(posMs) || posMs < 0) posMs = 0;
    if (!std::isfinite(durMs) || durMs < 0) durMs = 0;
    amplitude = pulse = 0;
    MediaCommand c;
    c.op = path.empty() ? MediaCommand::Unload : MediaCommand::Load;
    c.id = id;
    c.path = path;
    vm->queueMedia(c);
    if (!playing || finished || path.empty()) {
        playing = paused = false;
        return;
    }
    // play() initializes a fresh voice and would erase the saved fade and position.
    // The host applies this command batch and the resolved mix before scheduling PCM.
    c.op = MediaCommand::Play;
    vm->queueMedia(c);
    if (posMs > 0) {
        c.op = MediaCommand::Seek;
        c.valueMs = posMs;
        vm->queueMedia(c);
    }
    if (paused) {
        c.op = MediaCommand::Pause;
        c.valueMs = 0;
        vm->queueMedia(c);
    }
}

// ---------------------------------------------------------------- ActionObj (SQAction1D)

ActionObj::ActionObj(DieselVM *owner) : DObject(owner, "SQAction1D") {}

void ActionObj::setRange(float from, float to, double timeMs, float accel) {
    keys.clear();
    keys.push_back(Key{0, from, 0});
    keys.push_back(Key{std::max(0.0, timeMs), to, accel});
    elapsed = 0;
    nowNoPower = from;
    current = from * power;
}

void ActionObj::setAction(float from, float to, double timeMs, int tempoIndex) {
    tempo = (tempoIndex >= 0 && tempoIndex <= 60) ? tempoIndex : 0;
    float accel = static_cast<float>(tempo);
    keys.clear();
    keys.push_back(Key{0, from, 0});
    keys.push_back(Key{std::max(0.0, timeMs), to, accel});
    elapsed = 0;
    paused = false;
    if (timeMs <= 0) {
        running = false;
        nowNoPower = to;
        current = to * power;
        keys.front().value = to;
    } else {
        running = (from != to);
        nowNoPower = from;
        current = from * power;
    }
}

void ActionObj::recompute() {
    nowNoPower = evaluate(elapsed);
    current = nowNoPower * power;
}

double ActionObj::totalTime() const { return keys.empty() ? 0 : keys.back().timeMs; }

float ActionObj::evaluate(double t) const {
    if (keys.empty()) return nowNoPower;
    if (t <= keys.front().timeMs) return keys.front().value;
    if (t >= keys.back().timeMs) return keys.back().value;
    for (size_t i = 1; i < keys.size(); ++i) {
        if (t <= keys[i].timeMs) {
            const Key &a = keys[i - 1], &b = keys[i];
            double span = b.timeMs - a.timeMs;
            float p = span > 0 ? static_cast<float>((t - a.timeMs) / span) : 1.0f;
            if (bezier && keys.size() > 2) {
                // Cubic Hermite (Catmull-Rom tangents) through the keys.
                float p0 = i >= 2 ? keys[i - 2].value : a.value;
                float p3 = i + 1 < keys.size() ? keys[i + 1].value : b.value;
                float m1 = (b.value - p0) / 2, m2 = (p3 - a.value) / 2;
                float u = p, u2 = u * u, u3 = u2 * u;
                return (2 * u3 - 3 * u2 + 1) * a.value + (u3 - 2 * u2 + u) * m1 + (-2 * u3 + 3 * u2) * b.value +
                       (u3 - u2) * m2;
            }
            return lerp(a.value, b.value, easeAccel(p, b.accel));
        }
    }
    return keys.back().value;
}

void ActionObj::update(double dtMs) {
    if (!running || paused) return;
    elapsed += dtMs;
    double total = totalTime();
    if (elapsed >= total) {
        if (loop && total > 0) {
            elapsed = std::fmod(elapsed, total);
        } else {
            elapsed = total;
            running = false;
        }
    }
    nowNoPower = evaluate(elapsed);
    current = nowNoPower * power;
}

void ActionObj::reflect(Reflector &r) {
    DObject::reflect(r);
    r.dbl("elapsed", elapsed);
    r.flag("running", running);
    r.flag("paused", paused);
    r.flag("loop", loop);
    r.num("current", current);
    r.num("nowNoPower", nowNoPower);
    r.num("power", power);
    r.integer("tempo", tempo);
    r.integer("bezier", bezier);
    int n = static_cast<int>(keys.size());
    r.integer("keyCount", n);
    if (n >= 0 && n < 4096) keys.resize(static_cast<size_t>(n));
    for (int i = 0; i < static_cast<int>(keys.size()); ++i) {
        std::string k = "key" + std::to_string(i);
        r.dbl((k + ".t").c_str(), keys[static_cast<size_t>(i)].timeMs);
        r.num((k + ".v").c_str(), keys[static_cast<size_t>(i)].value);
        r.num((k + ".a").c_str(), keys[static_cast<size_t>(i)].accel);
    }
}

// ---------------------------------------------------------------- FileObj (SQFile)

FileObj::FileObj(DieselVM *owner) : DObject(owner, "SQFile") {}

FileObj::~FileObj() { close(); }

bool FileObj::open(const std::string &path, const std::string &mode) {
    close();
    if (!vm) return false;
    bool write = mode.find('w') != std::string::npos || mode.find('a') != std::string::npos ||
                 mode.find('+') != std::string::npos;
    std::string real = vm->sandboxPath(path);
    data.clear();
    pos = 0;
    if (!real.empty()) {
        // "w" starts empty: the old contents are not read, only replaced on close().
        if (mode.find('w') == std::string::npos && readWholeFile(real, data)) {
            if (mode.find('a') != std::string::npos) pos = data.size();
            opened = true;
            writable = write;
            realPath = real;
            return true;
        }
        if (write) {
            // An existing file that cannot be read must not be replaced by an empty one.
            if (mode.find('w') == std::string::npos && fileExists(real)) return false;
            size_t slash = real.find_last_of('/');
            if (slash != std::string::npos) vm->ensureDirectory(real.substr(0, slash));
            opened = true;
            writable = true;
            dirty = true;
            realPath = real;
            return true;
        }
    }
    if (write) return false;
    // Read-only game data from the archive.
    if (vm->archive().readPath(path, data)) {
        opened = true;
        writable = false;
        realPath.clear();
        return true;
    }
    return false;
}

void FileObj::close() {
    if (opened && writable && dirty && !realPath.empty() && !writeFileSafely(realPath, data.data(), data.size()) && vm) {
        vm->log(LogError, "no se pudo escribir " + realPath.substr(realPath.find_last_of('/') + 1) +
                              " (" + std::to_string(data.size()) + " bytes); se conserva la versión anterior");
    }
    opened = false;
    writable = false;
    dirty = false;
}

void FileObj::construct(HSQUIRRELVM v, SQInteger firstArg, SQInteger top) {
    DObject::construct(v, firstArg, top);
    if (firstArg <= top && sq_gettype(v, firstArg) == OT_STRING) {
        const SQChar *s = "";
        sq_getstring(v, firstArg, &s);
        nutName = s;
    }
}

void FileObj::reflect(Reflector &r) {
    DObject::reflect(r);
    r.str("nutName", nutName);
    r.integer("codePage", codePage);
}

// ---------------------------------------------------------------- ParticleObj

ParticleObj::ParticleObj(DieselVM *owner) : Renderable(owner, "SQParticle") {}

void ParticleObj::construct(HSQUIRRELVM v, SQInteger firstArg, SQInteger top) {
    DObject::construct(v, firstArg, top);
    if (firstArg <= top && sq_gettype(v, firstArg) == OT_STRING && vm) {
        const SQChar *s = "";
        sq_getstring(v, firstArg, &s);
        if (vm->archive().contains(s)) texture = SQPakArchive::normalize(s);
    }
}

void ParticleObj::update(double dtMs) {
    Renderable::update(dtMs);
    float dt = static_cast<float>(dtMs) / 1000.0f;
    for (auto &p : parts) {
        p.age += static_cast<float>(dtMs);
        p.vy += gravity * dt;
        p.x += p.vx * dt;
        p.y += p.vy * dt;
    }
    parts.erase(std::remove_if(parts.begin(), parts.end(), [](const P &p) { return p.age >= p.life; }), parts.end());
    if (!active) return;
    emitAcc += emitRate * dtMs / 1000.0;
    while (emitAcc >= 1 && parts.size() < 2000) {
        emitAcc -= 1;
        float r1 = (xorshift(seed) % 10000) / 10000.0f;
        float r2 = (xorshift(seed) % 10000) / 10000.0f;
        float a = (angle + (r1 - 0.5f) * spread) * kPi / 180.0f;
        float sp = speed * (0.5f + r2);
        parts.push_back(P{x + centerX, y + centerY, std::cos(a) * sp, std::sin(a) * sp, 0, life});
    }
}

void ParticleObj::emit(std::vector<DrawItem> &out) const {
    uint32_t sub = 1;
    for (const auto &p : parts) {
        float t = p.life > 0 ? p.age / p.life : 1;
        float s = lerp(startScale, endScale, t);
        DrawItem item;
        fillTransform(item);
        item.kind = texture.empty() ? DrawItem::Color : DrawItem::Particle;
        item.subId = sub++;
        item.texture = texture;
        item.w = item.h = 8;
        if (vm && !texture.empty()) {
            if (const SQPakEntry *e = vm->archive().find(texture)) {
                item.w = static_cast<float>(e->origW);
                item.h = static_cast<float>(e->origH);
            }
        }
        item.srcW = item.w;
        item.srcH = item.h;
        item.x = p.x - item.w / 2;
        item.y = p.y - item.h / 2;
        item.pivotX = p.x;
        item.pivotY = p.y;
        item.scaleX = item.scaleY = s;
        item.rotation = 0;
        item.a *= 1 - t;
        out.push_back(item);
    }
}

void ParticleObj::reflect(Reflector &r) {
    Renderable::reflect(r);
    r.str("texture", texture);
    r.num("emitRate", emitRate);
    r.num("life", life);
    r.num("speed", speed);
    r.num("spread", spread);
    r.num("gravity", gravity);
    r.num("angle", angle);
    r.num("startScale", startScale);
    r.num("endScale", endScale);
    r.flag("active", active);
}

// ---------------------------------------------------------------- CameraObj

CameraObj::CameraObj(DieselVM *owner) : DObject(owner, "SQCamera") {}

float CameraObj::screenHeightAt(float depth, float referenceFov) const {
    const float degrees = referenceFov > 0 ? referenceFov : fov;
    return 2 * depth * std::tan(degrees * kPi / 360.0f);
}

void CameraObj::setMoveTimer(double ms) {
    if (moveTw.dims < 2 || moveTw.dims > 3) return;
    moveTw.setElapsed(ms);
    moveTw.active = moveTw.elapsed < moveTw.duration;
    float v[3];
    moveTw.value(v);
    x = v[0];
    y = v[1];
    if (moveTw.dims == 3) z = v[2];
}

void CameraObj::update(double dtMs) {
    float v[4];
    if (moveTw.active) setMoveTimer(moveTw.elapsed + dtMs);
    if (zoomTw.active) {
        zoomTw.step(dtMs);
        zoomTw.value(v);
        zoom = v[0];
    }
}

void CameraObj::reflect(Reflector &r) {
    DObject::reflect(r);
    int savedId = static_cast<int>(id);
    r.integer("savedCameraId", savedId);
    bool scene = vm && vm->sceneCamera == id;
    bool active = vm && vm->activeCamera == id;
    r.flag("sceneCamera", scene);
    r.flag("activeCamera", active);
    if (r.reading() && vm) {
        if (scene) vm->sceneCamera = id;
        else if (vm->sceneCamera == id) vm->sceneCamera = 0;
        if (active) vm->activeCamera = id;
        else if (vm->activeCamera == id) vm->activeCamera = 0;
    }
    r.num("x", x);
    r.num("y", y);
    r.num("z", z);
    r.num("fov", fov);
    r.num("aspect", aspect);
    r.num("nearZ", nearZ);
    r.num("farZ", farZ);
    r.num("timelineMs", timelineMs);
    r.num("zoom", zoom);
    r.num("rotation", rotation);
    r.tween("moveTw", moveTw);
    r.tween("zoomTw", zoomTw);
}

void CameraObj::afterDeserialize() {
    if (moveTw.dims != 2 && moveTw.dims != 3) moveTw = Tween{};
    zoomTw.dims = 1;
    if (!(fov > 0 && fov < 180)) fov = 45;
    if (!(aspect > 0)) aspect = 1;
}

// ---------------------------------------------------------------- GenericObj

GenericObj::GenericObj(DieselVM *owner, const char *cls) : DObject(owner, cls) { sq_resetobject(&callback); }

GenericObj::~GenericObj() {
    if (vm) vm->releaseObject(callback);
}

void GenericObj::reflect(Reflector &r) {
    DObject::reflect(r);
    std::vector<std::string> keys;
    if (!r.reading()) {
        keys.reserve(props.size());
        for (const auto &kv : props) keys.push_back(kv.first);
    }
    r.strings("propKeys", keys);
    if (r.reading()) {
        props.clear();
        for (const auto &k : keys) {
            std::string val;
            r.str(("p." + k).c_str(), val);
            props[k] = std::move(val);
        }
    } else {
        for (auto &kv : props) r.str(("p." + kv.first).c_str(), kv.second);
    }
}

}  // namespace diesel
