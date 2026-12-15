// Squirrel source executed before any game script: value types (Vector2D, Vector3D, ColorF,
// Rect2DF, Quaternion), SQMATH_V3_* / SQMATH_Q_* helpers and input/blend/sound constants.
#include "DieselBind.h"

namespace diesel {

static const char *kPrelude = R"SQ(
class Vector2D {
    x = 0.0;
    y = 0.0;
    constructor(...) {
        if (vargc >= 2) { this.x = vargv[0].tofloat(); this.y = vargv[1].tofloat(); }
        else if (vargc == 1 && vargv[0] != null) { this.x = vargv[0].x.tofloat(); this.y = vargv[0].y.tofloat(); }
    }
    function set(px, py) { this.x = px.tofloat(); this.y = py.tofloat(); return this; }
    function length() { return sqrt(x * x + y * y); }
    function lengthSq() { return x * x + y * y; }
    function normalize() { local l = length(); return l > 0 ? Vector2D(x / l, y / l) : Vector2D(0, 0); }
    function dot(o) { return x * o.x + y * o.y; }
    function cross(o) { return x * o.y - y * o.x; }
    function distance(o) { local dx = o.x - x, dy = o.y - y; return sqrt(dx * dx + dy * dy); }
    function lerp(o, t) { return Vector2D(x + (o.x - x) * t, y + (o.y - y) * t); }
    function _add(o) { return Vector2D(x + o.x, y + o.y); }
    function _sub(o) { return Vector2D(x - o.x, y - o.y); }
    function _mul(o) {
        local t = typeof o;
        if (t == "integer" || t == "float") return Vector2D(x * o, y * o);
        return Vector2D(x * o.x, y * o.y);
    }
    function _div(o) {
        local t = typeof o;
        if (t == "integer" || t == "float") return Vector2D(x / o.tofloat(), y / o.tofloat());
        return Vector2D(x / o.x, y / o.y);
    }
    function _unm() { return Vector2D(-x, -y); }
    function _tostring() { return "Vector2D(" + x + ", " + y + ")"; }
}

class Vector3D {
    x = 0.0;
    y = 0.0;
    z = 0.0;
    constructor(...) {
        if (vargc >= 3) { this.x = vargv[0].tofloat(); this.y = vargv[1].tofloat(); this.z = vargv[2].tofloat(); }
        else if (vargc == 1 && vargv[0] != null) { this.x = vargv[0].x.tofloat(); this.y = vargv[0].y.tofloat(); this.z = vargv[0].z.tofloat(); }
    }
    function set(px, py, pz) { this.x = px.tofloat(); this.y = py.tofloat(); this.z = pz.tofloat(); return this; }
    function length() { return sqrt(x * x + y * y + z * z); }
    function _add(o) { return Vector3D(x + o.x, y + o.y, z + o.z); }
    function _sub(o) { return Vector3D(x - o.x, y - o.y, z - o.z); }
    function _mul(o) {
        local t = typeof o;
        if (t == "integer" || t == "float") return Vector3D(x * o, y * o, z * o);
        return Vector3D(x * o.x, y * o.y, z * o.z);
    }
    function _unm() { return Vector3D(-x, -y, -z); }
    function _tostring() { return "Vector3D(" + x + ", " + y + ", " + z + ")"; }
}

class ColorF {
    r = 1.0;
    g = 1.0;
    b = 1.0;
    a = 1.0;
    constructor(...) {
        if (vargc >= 3) {
            this.r = vargv[0].tofloat(); this.g = vargv[1].tofloat(); this.b = vargv[2].tofloat();
            this.a = vargc >= 4 ? vargv[3].tofloat() : 1.0;
        } else if (vargc == 1 && typeof vargv[0] == "integer") {
            local c = vargv[0];
            this.a = ((c >> 24) & 255) / 255.0; this.r = ((c >> 16) & 255) / 255.0;
            this.g = ((c >> 8) & 255) / 255.0; this.b = (c & 255) / 255.0;
            if (c >= 0 && c <= 0xFFFFFF) this.a = 1.0;
        } else if (vargc == 1 && vargv[0] != null) {
            this.r = vargv[0].r; this.g = vargv[0].g; this.b = vargv[0].b; this.a = vargv[0].a;
        }
    }
    function set(cr, cg, cb, ...) { this.r = cr.tofloat(); this.g = cg.tofloat(); this.b = cb.tofloat(); if (vargc > 0) this.a = vargv[0].tofloat(); return this; }
    function toARGB() {
        local c8 = function(v) { local n = (v * 255.0 + 0.5).tointeger(); return n < 0 ? 0 : (n > 255 ? 255 : n); }
        return (c8(a) << 24) | (c8(r) << 16) | (c8(g) << 8) | c8(b);
    }
    function _tostring() { return "ColorF(" + r + ", " + g + ", " + b + ", " + a + ")"; }
}

class Rect2DF {
    x = 0.0;
    y = 0.0;
    w = 0.0;
    h = 0.0;
    constructor(...) {
        if (vargc >= 4) { this.x = vargv[0].tofloat(); this.y = vargv[1].tofloat(); this.w = vargv[2].tofloat(); this.h = vargv[3].tofloat(); }
        else if (vargc == 1 && vargv[0] != null) { this.x = vargv[0].x; this.y = vargv[0].y; this.w = vargv[0].w; this.h = vargv[0].h; }
    }
    function contains(px, py) { return px >= x && py >= y && px < x + w && py < y + h; }
    function getRight() { return x + w; }
    function getBottom() { return y + h; }
    function _tostring() { return "Rect2DF(" + x + ", " + y + ", " + w + ", " + h + ")"; }
}

class Quaternion {
    x = 0.0;
    y = 0.0;
    z = 0.0;
    w = 1.0;
    constructor(...) {
        if (vargc >= 4) { this.x = vargv[0].tofloat(); this.y = vargv[1].tofloat(); this.z = vargv[2].tofloat(); this.w = vargv[3].tofloat(); }
    }
    function _tostring() { return "Quaternion(" + x + ", " + y + ", " + z + ", " + w + ")"; }
}

function SQMATH_V3_Add(a, b) { return Vector3D(a.x + b.x, a.y + b.y, a.z + b.z); }
function SQMATH_V3_Sub(a, b) { return Vector3D(a.x - b.x, a.y - b.y, a.z - b.z); }
SQMATH_V3_Subtract <- SQMATH_V3_Sub;
function SQMATH_V3_Scale(a, s) { return Vector3D(a.x * s, a.y * s, a.z * s); }
function SQMATH_V3_Dot(a, b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
function SQMATH_V3_Cross(a, b) { return Vector3D(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x); }
function SQMATH_V3_LengthSq(a) { return a.x * a.x + a.y * a.y + a.z * a.z; }
function SQMATH_V3_Length(a) { return sqrt(SQMATH_V3_LengthSq(a)); }
function SQMATH_V3_Normalize(a) { local l = SQMATH_V3_Length(a); return l > 0 ? Vector3D(a.x / l, a.y / l, a.z / l) : Vector3D(0, 0, 0); }
function SQMATH_V3_Lerp(a, b, t) { return Vector3D(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, a.z + (b.z - a.z) * t); }
function SQMATH_V3_Distance(a, b) { return SQMATH_V3_Length(SQMATH_V3_Sub(a, b)); }
function SQMATH_V3_Rotate(v, q) {
    local p = SQMATH_Q_Multiply(SQMATH_Q_Multiply(q, Quaternion(v.x, v.y, v.z, 0.0)), SQMATH_Q_Conjugate(q));
    return Vector3D(p.x, p.y, p.z);
}

function SQMATH_Q_Identity() { return Quaternion(0.0, 0.0, 0.0, 1.0); }
function SQMATH_Q_RotationAxis(axis, angle) {
    local n = SQMATH_V3_Normalize(axis), s = sin(angle * 0.5);
    return Quaternion(n.x * s, n.y * s, n.z * s, cos(angle * 0.5));
}
function SQMATH_Q_RotationYawPitchRoll(yaw, pitch, roll) {
    local cy = cos(yaw * 0.5), sy = sin(yaw * 0.5), cp = cos(pitch * 0.5), sp = sin(pitch * 0.5);
    local cr = cos(roll * 0.5), sr = sin(roll * 0.5);
    return Quaternion(cy * sp * cr + sy * cp * sr, sy * cp * cr - cy * sp * sr, cy * cp * sr - sy * sp * cr, cy * cp * cr + sy * sp * sr);
}
function SQMATH_Q_Multiply(a, b) {
    return Quaternion(a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
                      a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
                      a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
                      a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z);
}
function SQMATH_Q_Dot(a, b) { return a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w; }
function SQMATH_Q_Length(q) { return sqrt(SQMATH_Q_Dot(q, q)); }
function SQMATH_Q_Normalize(q) { local l = SQMATH_Q_Length(q); return l > 0 ? Quaternion(q.x / l, q.y / l, q.z / l, q.w / l) : SQMATH_Q_Identity(); }
function SQMATH_Q_Conjugate(q) { return Quaternion(-q.x, -q.y, -q.z, q.w); }
function SQMATH_Q_Inverse(q) { local d = SQMATH_Q_Dot(q, q); return d > 0 ? Quaternion(-q.x / d, -q.y / d, -q.z / d, q.w / d) : SQMATH_Q_Identity(); }
function SQMATH_Q_Slerp(a, b, t) {
    local d = SQMATH_Q_Dot(a, b), bx = b.x, by = b.y, bz = b.z, bw = b.w;
    if (d < 0) { d = -d; bx = -bx; by = -by; bz = -bz; bw = -bw; }
    if (d > 0.9995) return SQMATH_Q_Normalize(Quaternion(a.x + (bx - a.x) * t, a.y + (by - a.y) * t, a.z + (bz - a.z) * t, a.w + (bw - a.w) * t));
    local th = acos(d), s = sin(th), wa = sin((1.0 - t) * th) / s, wb = sin(t * th) / s;
    return Quaternion(a.x * wa + bx * wb, a.y * wa + by * wb, a.z * wa + bz * wb, a.w * wa + bw * wb);
}

MOUSE_FREE <- 0; MOUSE_PUSH <- 1; MOUSE_HOLD <- 2; MOUSE_RELEASE <- 3;
TOUCH_NONE <- 0; TOUCH_DOWN <- 1; TOUCH_HOLD <- 2; TOUCH_UP <- 3;
BLEND_ALPHA <- 0; BLEND_ADD <- 1; BLEND_SUB <- 2; BLEND_MUL <- 3; BLEND_SCREEN <- 4;
SOUND_TYPE_BGM <- 0; SOUND_TYPE_SE <- 1; SOUND_TYPE_VOICE <- 2; SOUND_TYPE_SYSTEM <- 3;
MB_OK <- 0; MB_OKCANCEL <- 1; MB_YESNO <- 4; IDOK <- 1; IDCANCEL <- 2; IDYES <- 6; IDNO <- 7;
)SQ";

const char *preludeSource() { return kPrelude; }

}  // namespace diesel
