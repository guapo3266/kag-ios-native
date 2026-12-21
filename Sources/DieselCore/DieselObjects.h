// Native objects behind the SQ* classes exposed to Squirrel: sprites, text, sound, files,
// interpolators, particles, cameras and stubs. They hold state only; DieselVM advances them every
// frame and turns the visible ones into DrawItems.
#ifndef DIESEL_OBJECTS_H
#define DIESEL_OBJECTS_H

#include <squirrel.h>

#include <cstdint>
#include <cstdio>
#include <map>
#include <memory>
#include <string>
#include <vector>

#include "DieselTypes.h"

namespace diesel {

class DieselVM;

/// KAG-style acceleration: 0 linear, > 0 starts slow (t^(1+a)), < 0 ends slow.
float easeAccel(float t, float accel);

struct Tween {
    bool active = false;
    double elapsed = 0, duration = 0;
    float from[4] = {0, 0, 0, 0};
    float to[4] = {0, 0, 0, 0};
    float accel = 0;
    int loop = 0;  // 0 once, 1 repeat, 2 ping-pong
    int dims = 1;

    void start(int n, const float *a, const float *b, double durationMs, float acceleration, int loopMode = 0);
    /// Advances by dt; returns true while running.
    bool step(double dtMs);
    void value(float *out) const;
    float progress() const;
    float current(float target) const;
    void setScalar(float &target, float value, double ms, int tempo);
    void seekScalar(double ms);
    double remaining() const;
    void setElapsed(double ms);
    void finish();
};

class Reflector {
public:
    virtual ~Reflector() = default;
    virtual void num(const char *name, float &v) = 0;
    virtual void integer(const char *name, int &v) = 0;
    virtual void flag(const char *name, bool &v) = 0;
    virtual void str(const char *name, std::string &v) = 0;
    virtual void strings(const char *name, std::vector<std::string> &values) = 0;
    /// True while restoring state (fields absent from the table keep their value).
    virtual bool reading() const { return false; }
    void dbl(const char *name, double &v);
    void tween(const char *name, Tween &t);
};

class DObject {
public:
    DObject(DieselVM *vm, const char *className);
    virtual ~DObject();
    DObject(const DObject &) = delete;
    DObject &operator=(const DObject &) = delete;

    DieselVM *vm;
    uint32_t id;
    std::string className;
    std::string name;  // logical script name passed to the constructor (e.g. surface / mask name)

    // SQObjectBase
    bool lock = false;
    bool disused = false;
    bool erase = false;
    bool hidable = false;
    int priority = 0;
    float timeScale = 1;

    virtual void update(double /*dtMs*/) {}
    virtual void reflect(Reflector &r);
    virtual void afterDeserialize() {}
    /// Constructor arguments `SQXxx(...)`; `firstArg` is the stack index of the first one.
    virtual void construct(HSQUIRRELVM v, SQInteger firstArg, SQInteger top);
    virtual bool isRenderable() const { return false; }
};

/// SQRendererBase: transform, colour, timers and 2D effects shared by sprites and text.
class Renderable : public DObject {
public:
    Renderable(DieselVM *vm, const char *className);
    bool isRenderable() const override { return true; }

    float x = 0, y = 0, z = 0;
    float width = 0, height = 0;
    float centerX = 0, centerY = 0;  // pixel offset (setPivot), also used by older saves
    float centerU = 0, centerV = 0;  // normalized origin (setCenter)
    float scaleX = 1, scaleY = 1;
    float rotation = 0;              // degrees
    float alpha = 1;
    float colorR = 1, colorG = 1, colorB = 1;
    int blend = 1;  // BLEND_MODE_NORMAL
    int filtering = 1;
    bool visible = true;
    float uvX = 0, uvY = 0;

    Tween moveTw, fadeTw, scaleTw, rotateTw, colorTw, scrollTw, shakeTw, pathTw;
    float shakeAmpX = 0, shakeAmpY = 0;
    float shakeEndX = 0, shakeEndY = 0, shakeFrequency = 0;
    int shakeInterpolation = 0, shakeBeat = 0;
    bool shakeRandom = false;
    float shakeOffX = 0, shakeOffY = 0;

    // Bezier / spline movement
    std::vector<float> pathPoints;  // xyz triples, including the starting position during playback
    void beginPath(int mode, double ms, float tempo);
    void samplePath();
    void seekTween(Tween &t, double ms);
    int pathMode = 0;                // 0 bezier, 1 catmull-rom spline
    bool actionCompatible = false;

    // Effects: current values + optional tweens
    float fx[FX_COUNT] = {};
    Tween fxTw[FX_COUNT];


    // Interaction
    bool clickable = false;
    bool changeCursor = false;
    bool over = false, down = false, up = false;
    bool pressedInside = false;

    uint32_t captureTarget = 0;  // render-target group this object draws into
    uint32_t linkParent = 0;     // weak transform link, independent of captureTarget
    uint32_t cameraId = 0;
    float cameraScale = 1;       // world units per pixel at the reference distance

    void update(double dtMs) override;
    void reflect(Reflector &r) override;

    void setEffect(int index, float value, double timeMs = 0, float accel = 0);
    /// Canvas-space hit test against the transformed rectangle.
    bool hitTest(float px, float py) const;
    bool fillTransform(DrawItem &item) const;
    float projectedCameraScale() const;
    void link(Renderable *parent);
};

// Shared by audio voices and the sound track of movie sprites.
struct SoundGroups {
    struct Member { int priority = 0; float minor = 1; };
    std::map<std::string, Member> members;
    float gain = 1;
    double fadeIn = 100, fadeOut = 100;
    int tempoIn = 0, tempoOut = 0;
    Tween fade;

    void reflect(Reflector &r);
    void collect(std::map<std::string, int> &priorities) const;
    float mix(const DieselVM &vm, const std::map<std::string, int> &priorities, double dtMs);
};

class SpriteObj : public Renderable {
public:
    enum Kind { Empty = 0, Image, ColorFill, Screen, Scene, Movie, RenderTarget, Mask };
    SpriteObj(DieselVM *vm, const char *className = "SQSprite");
    ~SpriteObj() override;

    int kind = Empty;
    std::string texture;
    float srcX = 0, srcY = 0, srcW = 0, srcH = 0;
    float fillR = 1, fillG = 1, fillB = 1, fillA = 1;
    std::string maskTexture;
    uint32_t maskSprite = 0;
    std::string displacementMap;
    bool diffuseOnly = false;
    bool capture = false;
    uint32_t copyTarget = 0;
    uint32_t surfaceSource = 0;  // sprite whose picture this one shows: create("suf://<name>")
    bool delayRendering = false;
    uint32_t screenVersion = 0;
    uint32_t sceneId = 0;

    // Transition (rule wipe / fade)
    std::string rule;
    float ruleVague = 0;
    bool ruleReverse = false;
    Tween transitionTw;
    float transitionProgress = 1;

    // splitFace / split actions
    int splitCols = 0, splitRows = 0;
    struct SplitAction {
        double delayMs = 0, timeMs = 0;
        float dx = 0, dy = 0, alpha = 1, scale = 1, rotation = 0, accel = 0;
    };
    std::vector<SplitAction> splitActions;  // one per piece (or one for all)
    double splitElapsed = -1;               // < 0 when not running

    // Movie
    bool moviePlaying = false, moviePaused = false, movieLoop = false, movieFinished = false;
    float movieVolume = 1;
    Tween movieVolumeTw;
    SoundGroups movieGroups;
    double moviePosMs = 0, movieDurMs = 0;
    void unloadMovie();

    void update(double dtMs) override;
    void reflect(Reflector &r) override;
    void afterDeserialize() override;
    void construct(HSQUIRRELVM v, SQInteger firstArg, SQInteger top) override;

    bool loadImage(const std::string &path);
    bool showSurface(const std::string &name);
    void emit(std::vector<DrawItem> &out) const;
};

struct Glyph {
    std::string ch;
    float x = 0, y = 0, w = 0, h = 0;  // relative to the text object, top-left of the cell
    bool ruby = false;
    bool italic = false;
    int order = 0;                     // typing order (ruby glyphs share their base order)
    int slot = 0;                      // typing slot: characters and line breaks each take one
    float typeStart = 0;               // alpha offset while typing (see TextObj typing model)
    float r = 1, g = 1, b = 1, a = 1;
    bool customColor = false;
};

struct CharEffect {
    double timeMs = 0;
    float dx = 0, dy = 0, fromAlpha = 1, fromScale = 1, fromRotation = 0, accel = 0;
    float shake = 0;
    bool random = false;
    bool enabled = false;
};

class TextObj : public Renderable {
public:
    explicit TextObj(DieselVM *vm);

    std::string markup;
    std::string fontName;
    float fontSize = 24;
    std::string rubyFontName;
    float rubyFontSize = 12;
    float fieldW = 0, fieldH = 0;
    int fieldType = 0;
    float pitch = 0, rowSpace = 0, rubyOffset = 0, rubyMarginRate = 0;
    float fontR = 1, fontG = 1, fontB = 1, fontA = 1;
    float rubyR = 1, rubyG = 1, rubyB = 1, rubyA = 1;
    bool shadow = false;
    float shadowDX = 2, shadowDY = 2;
    float shadowR = 0, shadowG = 0, shadowB = 0, shadowA = 0.8f;
    float shadowShading = 0;

    // Typing, in the reference engine's units. print() starts it: glyph k (one slot per
    // character or line break) starts at alpha -48*k and a linear sweep of the alpha
    // range A = max(255 - start) runs for 16*A/R ms, where the per-frame alpha rate
    // R = Rmax + (Rmin - Rmax) * (1 - speed)^4 and Rmin/Rmax = 255 / (60 * min/max time).
    // speed <= 0 types instantly. A threshold >= 0 (alpha 0..255) makes glyphs appear
    // whole once they reach it instead of fading in.
    static constexpr float kTypingSlotAlpha = -48.0f;
    float typingSpeed = 0.29511747f;
    float minTypingTime = 0.02f, maxTypingTime = 0.8f;  // seconds
    int typingThreshold = -1;
    bool typeBegin = false;    // beginType flag (print raises it, clear lowers it)
    bool typePushed = false;   // pushAll(): every glyph opaque
    bool typeActive = false;   // the typing sweep is running
    double typeElapsed = 0;    // ms into the sweep
    float typeDuration = 0;    // ms
    float typeRange = 0;       // alpha range A
    double typeClock = 0;      // ms since the last print, drives per-glyph appear effects
    int typeBase = 0;          // first typing slot of the last print
    int typeSlots = 0;         // slots in the laid-out markup
    std::vector<float> typeCarry;  // start alpha of glyphs printed before typeBase
    bool typingLegacy = false;     // restored from a save written before this model
    float charBaseAlpha = 1.0f, rubyBaseAlpha = 1.0f;

    CharEffect charFx, rubyFx;
    std::map<int, std::vector<float>> charColors;

    std::vector<Glyph> glyphs;
    int glyphCount = 0;  // number of typing positions
    bool dirty = true;

    void print(const std::string &text, bool append);
    void clear();
    void layout();
    std::string plainString() const;
    int visibleCount() const;
    bool isTyping() const;
    void pushAll();
    void resetType();
    void setTypingSpeed(float speed);
    void setTypingTimer(double ms);
    /// Starts the sweep over the current glyphs (what print() does after laying out).
    void startTyping();
    static float typingRateFor(float seconds);
    float typingRate() const;
    /// Current position of the sweep (0..typeRange).
    float typeValue() const;
    /// Visibility factor 0..1 of a glyph under the typing sweep.
    float glyphTypeAlpha(const Glyph &g) const;
    /// ms after print() at which the glyph starts to show.
    double glyphAppearMs(const Glyph &g) const;
    void update(double dtMs) override;
    void reflect(Reflector &r) override;
    void afterDeserialize() override;
    void construct(HSQUIRRELVM v, SQInteger firstArg, SQInteger top) override;
    void emit(std::vector<DrawItem> &out);
};

class SoundObj : public DObject {
public:
    SoundObj(DieselVM *vm, const char *className = "SQSound");
    ~SoundObj() override;

    std::string path;
    int type = 0;
    SoundGroups groups;
    float volume = 1;
    Tween volumeTw, panTw, frequencyTw;
    float pan = 0;
    float frequency = 1;
    bool loop = false;
    int playCount = 0, loopStartMs = 0, loopEndMs = 0;
    bool seekPending = false;
    bool playing = false, paused = false, finished = false;
    bool stopAfterFade = false;
    int reverbPreset = -1;
    float echoDelay = 0, echoFeedback = 0, echoMix = 0;
    double posMs = 0, durMs = 0;
    float amplitude = 0, pulse = 0;
    float x3 = 0, y3 = 0, z3 = 0;  // SQSound3D position

    bool load(const std::string &p);
    void play(double fadeMs);
    void stop(double fadeMs);
    void update(double dtMs) override;
    void reflect(Reflector &r) override;
    void afterDeserialize() override;
    void construct(HSQUIRRELVM v, SQInteger firstArg, SQInteger top) override;
};

class ActionObj : public DObject {
public:
    explicit ActionObj(DieselVM *vm);
    struct Key {
        double timeMs = 0;
        float value = 0;
        float accel = 0;
    };
    std::vector<Key> keys;
    double elapsed = 0;
    bool running = false, paused = false, loop = false;
    float current = 0;
    float nowNoPower = 0;
    float power = 1.0f;
    int tempo = 0;
    int bezier = 0;  // 1 = smooth (cubic Hermite through keys)

    void setRange(float from, float to, double timeMs, float accel);
    void setAction(float from, float to, double timeMs, int tempoIndex);
    void recompute();
    double totalTime() const;
    float evaluate(double t) const;
    void update(double dtMs) override;
    void reflect(Reflector &r) override;
};

class FileObj : public DObject {
public:
    explicit FileObj(DieselVM *vm);
    ~FileObj() override;
    std::string nutName;
    std::vector<uint8_t> data;   // whole file for read mode
    size_t pos = 0;
    bool opened = false, writable = false, dirty = false;
    std::string realPath;
    int codePage = 65001;
    bool open(const std::string &path, const std::string &mode);
    void close();
    void construct(HSQUIRRELVM v, SQInteger firstArg, SQInteger top) override;
    void reflect(Reflector &r) override;
};

class ParticleObj : public Renderable {
public:
    explicit ParticleObj(DieselVM *vm);
    std::string texture;
    float emitRate = 30, life = 1000, speed = 60, spread = 360, gravity = 0, startScale = 1, endScale = 0.5f;
    float angle = 270;
    bool active = false;
    uint32_t seed = 1;
    struct P {
        float x, y, vx, vy, age, life;
    };
    std::vector<P> parts;
    double emitAcc = 0;
    void update(double dtMs) override;
    void reflect(Reflector &r) override;
    void construct(HSQUIRRELVM v, SQInteger firstArg, SQInteger top) override;
    void emit(std::vector<DrawItem> &out) const;
};

class CameraObj : public DObject {
public:
    explicit CameraObj(DieselVM *vm);
    float x = 0, y = 0, z = 0, zoom = 1, rotation = 0;
    float fov = 45, aspect = 1, nearZ = 1, farZ = 10000;
    float timelineMs = 0;  // independent of the direct move channel
    Tween moveTw, zoomTw;
    float screenHeightAt(float depth, float referenceFov = -1) const;
    void setMoveTimer(double ms);
    void update(double dtMs) override;
    void reflect(Reflector &r) override;
    void afterDeserialize() override;
};

class GenericObj : public DObject {
public:
    GenericObj(DieselVM *vm, const char *className);
    std::map<std::string, std::string> props;
    HSQOBJECT callback;
    bool running = false;
    ~GenericObj() override;
    void reflect(Reflector &r) override;
};

}  // namespace diesel

#endif
