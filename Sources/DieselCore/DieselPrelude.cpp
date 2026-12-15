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

SQMATH_RET_1 <- 0.0; SQMATH_RET_2 <- 0.0; SQMATH_RET_3 <- 0.0; SQMATH_RET_4 <- 0.0;
SQMATH_RET_5 <- 0.0; SQMATH_RET_6 <- 0.0; SQMATH_RET_7 <- 0.0; SQMATH_RET_8 <- 0.0;
SQMATH_RET_9 <- 0.0; SQMATH_RET_10 <- 0.0; SQMATH_RET_11 <- 0.0; SQMATH_RET_12 <- 0.0;
SQMATH_RET_13 <- 0.0; SQMATH_RET_14 <- 0.0; SQMATH_RET_15 <- 0.0; SQMATH_RET_16 <- 0.0;
SQMATH_V3_1_X <- 0.0; SQMATH_V3_1_Y <- 0.0; SQMATH_V3_1_Z <- 0.0;
SQMATH_V3_2_X <- 0.0; SQMATH_V3_2_Y <- 0.0; SQMATH_V3_2_Z <- 0.0;
SQMATH_Q_1_X <- 0.0; SQMATH_Q_1_Y <- 0.0; SQMATH_Q_1_Z <- 0.0; SQMATH_Q_1_W <- 1.0;
SQMATH_Q_2_X <- 0.0; SQMATH_Q_2_Y <- 0.0; SQMATH_Q_2_Z <- 0.0; SQMATH_Q_2_W <- 1.0;

function _sqmath_v3_ret(x, y, z) { SQMATH_RET_1 = x; SQMATH_RET_2 = y; SQMATH_RET_3 = z; return Vector3D(x, y, z); }
function _sqmath_q_ret(x, y, z, w) { SQMATH_RET_1 = x; SQMATH_RET_2 = y; SQMATH_RET_3 = z; SQMATH_RET_4 = w; return Quaternion(x, y, z, w); }

function SQMATH_V3_Add(...) {
    if (vargc >= 2) return _sqmath_v3_ret(vargv[0].x + vargv[1].x, vargv[0].y + vargv[1].y, vargv[0].z + vargv[1].z);
    return _sqmath_v3_ret(SQMATH_V3_1_X + SQMATH_V3_2_X, SQMATH_V3_1_Y + SQMATH_V3_2_Y, SQMATH_V3_1_Z + SQMATH_V3_2_Z);
}
function SQMATH_V3_Sub(...) {
    if (vargc >= 2) return _sqmath_v3_ret(vargv[0].x - vargv[1].x, vargv[0].y - vargv[1].y, vargv[0].z - vargv[1].z);
    return _sqmath_v3_ret(SQMATH_V3_1_X - SQMATH_V3_2_X, SQMATH_V3_1_Y - SQMATH_V3_2_Y, SQMATH_V3_1_Z - SQMATH_V3_2_Z);
}
SQMATH_V3_Subtract <- SQMATH_V3_Sub;
function SQMATH_V3_Scale(a, s) { return _sqmath_v3_ret(a.x * s, a.y * s, a.z * s); }
function SQMATH_V3_MulS(...) {
    local s = vargc >= 2 ? vargv[1] : (vargc == 1 ? vargv[0] : 1.0);
    if (vargc >= 2) return _sqmath_v3_ret(vargv[0].x * s, vargv[0].y * s, vargv[0].z * s);
    return _sqmath_v3_ret(SQMATH_V3_1_X * s, SQMATH_V3_1_Y * s, SQMATH_V3_1_Z * s);
}
function SQMATH_V3_DivS(...) {
    local s = vargc >= 2 ? vargv[1].tofloat() : (vargc == 1 ? vargv[0].tofloat() : 1.0);
    if (s == 0.0) s = 1.0;
    if (vargc >= 2) return _sqmath_v3_ret(vargv[0].x / s, vargv[0].y / s, vargv[0].z / s);
    return _sqmath_v3_ret(SQMATH_V3_1_X / s, SQMATH_V3_1_Y / s, SQMATH_V3_1_Z / s);
}
function SQMATH_V3_Dot(...) {
    local r = vargc >= 2 ? (vargv[0].x * vargv[1].x + vargv[0].y * vargv[1].y + vargv[0].z * vargv[1].z)
                         : (SQMATH_V3_1_X * SQMATH_V3_2_X + SQMATH_V3_1_Y * SQMATH_V3_2_Y + SQMATH_V3_1_Z * SQMATH_V3_2_Z);
    SQMATH_RET_1 = r; return r;
}
function SQMATH_V3_Cross(...) {
    if (vargc >= 2) { local a = vargv[0], b = vargv[1]; return _sqmath_v3_ret(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x); }
    return _sqmath_v3_ret(SQMATH_V3_1_Y * SQMATH_V3_2_Z - SQMATH_V3_1_Z * SQMATH_V3_2_Y,
                          SQMATH_V3_1_Z * SQMATH_V3_2_X - SQMATH_V3_1_X * SQMATH_V3_2_Z,
                          SQMATH_V3_1_X * SQMATH_V3_2_Y - SQMATH_V3_1_Y * SQMATH_V3_2_X);
}
function SQMATH_V3_LengthSq(...) {
    local r = vargc >= 1 ? (vargv[0].x * vargv[0].x + vargv[0].y * vargv[0].y + vargv[0].z * vargv[0].z)
                         : (SQMATH_V3_1_X * SQMATH_V3_1_X + SQMATH_V3_1_Y * SQMATH_V3_1_Y + SQMATH_V3_1_Z * SQMATH_V3_1_Z);
    SQMATH_RET_1 = r; return r;
}
SQMATH_V3_LenSq <- SQMATH_V3_LengthSq;
function SQMATH_V3_Length(...) {
    local r = sqrt(vargc >= 1 ? SQMATH_V3_LengthSq(vargv[0]) : SQMATH_V3_LengthSq());
    SQMATH_RET_1 = r; return r;
}
SQMATH_V3_Len <- SQMATH_V3_Length;
function SQMATH_V3_Normalize(...) {
    local x = vargc >= 1 ? vargv[0].x : SQMATH_V3_1_X;
    local y = vargc >= 1 ? vargv[0].y : SQMATH_V3_1_Y;
    local z = vargc >= 1 ? vargv[0].z : SQMATH_V3_1_Z;
    local l = sqrt(x * x + y * y + z * z);
    return l > 0 ? _sqmath_v3_ret(x / l, y / l, z / l) : _sqmath_v3_ret(0.0, 0.0, 0.0);
}
SQMATH_V3_Norm <- SQMATH_V3_Normalize;
function SQMATH_V3_Lerp(a, b, t) { return _sqmath_v3_ret(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, a.z + (b.z - a.z) * t); }
function SQMATH_V3_Distance(a, b) { return SQMATH_V3_Length(SQMATH_V3_Sub(a, b)); }
function SQMATH_V3_Rotate(v, q) {
    local p = SQMATH_Q_Multiply(SQMATH_Q_Multiply(q, Quaternion(v.x, v.y, v.z, 0.0)), SQMATH_Q_Conjugate(q));
    return _sqmath_v3_ret(p.x, p.y, p.z);
}
function SQMATH_V3_RotQ(...) {
    return SQMATH_V3_Rotate(Vector3D(SQMATH_V3_1_X, SQMATH_V3_1_Y, SQMATH_V3_1_Z),
                            Quaternion(SQMATH_Q_1_X, SQMATH_Q_1_Y, SQMATH_Q_1_Z, SQMATH_Q_1_W));
}
function SQMATH_V3_RotAxis(...) {
    local ang = vargc >= 1 ? vargv[0] : 0.0;
    local q = SQMATH_Q_RotationAxis(Vector3D(SQMATH_V3_2_X, SQMATH_V3_2_Y, SQMATH_V3_2_Z), ang);
    return SQMATH_V3_Rotate(Vector3D(SQMATH_V3_1_X, SQMATH_V3_1_Y, SQMATH_V3_1_Z), q);
}
function SQMATH_V3_RotZXY(...) {
    local rx = vargc >= 1 ? vargv[0] : SQMATH_V3_2_X;
    local ry = vargc >= 2 ? vargv[1] : SQMATH_V3_2_Y;
    local rz = vargc >= 3 ? vargv[2] : SQMATH_V3_2_Z;
    local q = SQMATH_Q_RotationYawPitchRoll(ry, rx, rz);
    return SQMATH_V3_Rotate(Vector3D(SQMATH_V3_1_X, SQMATH_V3_1_Y, SQMATH_V3_1_Z), q);
}

function SQMATH_Q_Identity() { return _sqmath_q_ret(0.0, 0.0, 0.0, 1.0); }
function SQMATH_Q_Add(...) {
    if (vargc >= 2) return _sqmath_q_ret(vargv[0].x + vargv[1].x, vargv[0].y + vargv[1].y, vargv[0].z + vargv[1].z, vargv[0].w + vargv[1].w);
    return _sqmath_q_ret(SQMATH_Q_1_X + SQMATH_Q_2_X, SQMATH_Q_1_Y + SQMATH_Q_2_Y, SQMATH_Q_1_Z + SQMATH_Q_2_Z, SQMATH_Q_1_W + SQMATH_Q_2_W);
}
function SQMATH_Q_Sub(...) {
    if (vargc >= 2) return _sqmath_q_ret(vargv[0].x - vargv[1].x, vargv[0].y - vargv[1].y, vargv[0].z - vargv[1].z, vargv[0].w - vargv[1].w);
    return _sqmath_q_ret(SQMATH_Q_1_X - SQMATH_Q_2_X, SQMATH_Q_1_Y - SQMATH_Q_2_Y, SQMATH_Q_1_Z - SQMATH_Q_2_Z, SQMATH_Q_1_W - SQMATH_Q_2_W);
}
function SQMATH_Q_RotationAxis(...) {
    local axis = vargc >= 2 ? vargv[0] : Vector3D(SQMATH_V3_1_X, SQMATH_V3_1_Y, SQMATH_V3_1_Z);
    local angle = vargc >= 2 ? vargv[1] : (vargc == 1 ? vargv[0] : 0.0);
    local n = SQMATH_V3_Normalize(axis), s = sin(angle * 0.5);
    return _sqmath_q_ret(n.x * s, n.y * s, n.z * s, cos(angle * 0.5));
}
SQMATH_Q_RotAxis <- SQMATH_Q_RotationAxis;
function SQMATH_Q_RotationYawPitchRoll(yaw, pitch, roll) {
    local cy = cos(yaw * 0.5), sy = sin(yaw * 0.5), cp = cos(pitch * 0.5), sp = sin(pitch * 0.5);
    local cr = cos(roll * 0.5), sr = sin(roll * 0.5);
    return _sqmath_q_ret(cy * sp * cr + sy * cp * sr, sy * cp * cr - cy * sp * sr, cy * cp * sr - sy * sp * cr, cy * cp * cr + sy * sp * sr);
}
function SQMATH_Q_RotXYZ(...) {
    local rx = vargc >= 1 ? vargv[0] : SQMATH_V3_1_X;
    local ry = vargc >= 2 ? vargv[1] : SQMATH_V3_1_Y;
    local rz = vargc >= 3 ? vargv[2] : SQMATH_V3_1_Z;
    return SQMATH_Q_RotationYawPitchRoll(ry, rx, rz);
}
function SQMATH_Q_Multiply(...) {
    local a = vargc >= 2 ? vargv[0] : Quaternion(SQMATH_Q_1_X, SQMATH_Q_1_Y, SQMATH_Q_1_Z, SQMATH_Q_1_W);
    local b = vargc >= 2 ? vargv[1] : Quaternion(SQMATH_Q_2_X, SQMATH_Q_2_Y, SQMATH_Q_2_Z, SQMATH_Q_2_W);
    return _sqmath_q_ret(a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
                         a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
                         a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
                         a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z);
}
SQMATH_Q_Mul <- SQMATH_Q_Multiply;
function SQMATH_Q_Dot(...) {
    local r = vargc >= 2 ? (vargv[0].x * vargv[1].x + vargv[0].y * vargv[1].y + vargv[0].z * vargv[1].z + vargv[0].w * vargv[1].w)
                         : (SQMATH_Q_1_X * SQMATH_Q_2_X + SQMATH_Q_1_Y * SQMATH_Q_2_Y + SQMATH_Q_1_Z * SQMATH_Q_2_Z + SQMATH_Q_1_W * SQMATH_Q_2_W);
    SQMATH_RET_1 = r; return r;
}
function SQMATH_Q_LenSq(...) {
    local q = vargc >= 1 ? vargv[0] : Quaternion(SQMATH_Q_1_X, SQMATH_Q_1_Y, SQMATH_Q_1_Z, SQMATH_Q_1_W);
    local r = q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w;
    SQMATH_RET_1 = r; return r;
}
function SQMATH_Q_Length(...) { local r = sqrt(vargc >= 1 ? SQMATH_Q_LenSq(vargv[0]) : SQMATH_Q_LenSq()); SQMATH_RET_1 = r; return r; }
SQMATH_Q_Len <- SQMATH_Q_Length;
function SQMATH_Q_Normalize(...) {
    local q = vargc >= 1 ? vargv[0] : Quaternion(SQMATH_Q_1_X, SQMATH_Q_1_Y, SQMATH_Q_1_Z, SQMATH_Q_1_W);
    local l = sqrt(q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w);
    return l > 0 ? _sqmath_q_ret(q.x / l, q.y / l, q.z / l, q.w / l) : SQMATH_Q_Identity();
}
SQMATH_Q_Norm <- SQMATH_Q_Normalize;
function SQMATH_Q_Conjugate(...) {
    local q = vargc >= 1 ? vargv[0] : Quaternion(SQMATH_Q_1_X, SQMATH_Q_1_Y, SQMATH_Q_1_Z, SQMATH_Q_1_W);
    return _sqmath_q_ret(-q.x, -q.y, -q.z, q.w);
}
SQMATH_Q_Conj <- SQMATH_Q_Conjugate;
function SQMATH_Q_Inverse(q) { local d = SQMATH_Q_Dot(q, q); return d > 0 ? _sqmath_q_ret(-q.x / d, -q.y / d, -q.z / d, q.w / d) : SQMATH_Q_Identity(); }
function SQMATH_Q_Slerp(a, b, t) {
    local d = SQMATH_Q_Dot(a, b), bx = b.x, by = b.y, bz = b.z, bw = b.w;
    if (d < 0) { d = -d; bx = -bx; by = -by; bz = -bz; bw = -bw; }
    if (d > 0.9995) return SQMATH_Q_Normalize(Quaternion(a.x + (bx - a.x) * t, a.y + (by - a.y) * t, a.z + (bz - a.z) * t, a.w + (bw - a.w) * t));
    local th = acos(d), s = sin(th), wa = sin((1.0 - t) * th) / s, wb = sin(t * th) / s;
    return _sqmath_q_ret(a.x * wa + bx * wb, a.y * wa + by * wb, a.z * wa + bz * wb, a.w * wa + bw * wb);
}

MOUSE_FREE <- 0; MOUSE_RELEASE <- 1; MOUSE_PUSH <- 2; MOUSE_HOLD <- 3;
TOUCH_NONE <- 0; TOUCH_DOWN <- 1; TOUCH_HOLD <- 2; TOUCH_UP <- 3;
BLEND_DISABLE <- 0; BLEND_ALPHA <- 1; BLEND_ADD <- 2; BLEND_SUB <- 3; BLEND_MUL <- 4; BLEND_SCREEN <- 5;
SOUND_TYPE_BGM <- 0; SOUND_TYPE_VOICE <- 1; SOUND_TYPE_SE <- 2; SOUND_TYPE_SYSTEM <- 3; SOUND_TYPE_MOVIE <- 4; SOUND_TYPE_BGV <- 5; SOUND_TYPE_ALL <- 99;
MB_OK <- 0; MB_OKCANCEL <- 1; MB_YESNO <- 4; IDOK <- 1; IDCANCEL <- 2; IDYES <- 6; IDNO <- 7;
)SQ";

const char *preludeSource() { return kPrelude; }

}  // namespace diesel
