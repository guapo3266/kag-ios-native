// DieselVM: one running Diesel game. Owns the Squirrel 2.2.4 VM, the SQPAK01 archive, the
// cooperative task scheduler (main.nut and SQApp.callTask run as Squirrel threads that yield with
// Suspend()), the native object registry and the per-frame outputs for the platform layer.
#ifndef DIESEL_VM_H
#define DIESEL_VM_H

#include <squirrel.h>

#include <cstdint>
#include <deque>
#include <map>
#include <memory>
#include <random>
#include <set>
#include <string>
#include <tuple>
#include <unordered_map>
#include <vector>

#include "DieselConfig.h"
#include "DieselObjects.h"
#include "DieselTypes.h"
#include "SQPakArchive.h"
#include "SettingIni.h"
#include "TextUtil.h"

namespace diesel {

class DObject;
class Renderable;
class SpriteObj;

/// Platform services. The defaults make DieselCore fully usable headless (tests, tools).
class DieselHost {
public:
    virtual ~DieselHost() = default;
    /// Advance width of one character; `font` is an archive key, a [Font] name or empty.
    virtual float glyphAdvance(const std::string &font, float size, uint32_t codepoint);
    virtual float lineHeight(const std::string &font, float size) { (void)font; return size * 1.25f; }
    virtual void log(int level, const std::string &text) { (void)level; (void)text; }
    virtual void systemCall(const std::string &argument) { (void)argument; }
    /// Converts script strings from the game's code page to UTF-8 (identity for UTF-8 games).
    virtual std::string toUTF8(const std::string &bytes, int codePage) { (void)codePage; return bytes; }
    /// Saves a captured screen or sprite texture scaled to width x height into `realPath` (sandboxed).
    virtual bool saveSpriteImage(const std::string &realPath, uint32_t screenVersion, const std::string &textureKey,
                                 int width, int height, int format, uint32_t captureIndex) {
        (void)captureIndex;
        (void)realPath;
        (void)screenVersion;
        (void)textureKey;
        (void)width;
        (void)height;
        (void)format;
        return false;
    }
};

struct InputState {
    struct Touch {
        int id = 0;
        float x = 0, y = 0, startX = 0, startY = 0, prevX = 0, prevY = 0, vx = 0, vy = 0;
        double startMs = 0;
        int state = 0;  // TOUCH_* (0 none, 1 down/began, 2 hold/moved, 3 up/ended)
        bool moving = false;
        bool endedAfterTick = false;
    };
    std::vector<Touch> touches;
    float cursorX = 0, cursorY = 0, prevCursorX = 0, prevCursorY = 0;
    bool left = false, right = false, prevLeft = false, prevRight = false;
    float wheel = 0;
    bool cursorVisible = true;
    std::map<int, bool> keys, prevKeys;
};

struct DieselStats {
    double scriptMs = 0;      // last frame
    double maxScriptMs = 0;
    uint64_t frames = 0;
    size_t objects = 0;
    size_t drawItems = 0;
    size_t tasks = 0;
};

class DieselVM {
public:
    DieselVM(std::shared_ptr<SQPakArchive> archive, DieselHost *host);
    ~DieselVM();
    DieselVM(const DieselVM &) = delete;
    DieselVM &operator=(const DieselVM &) = delete;

    /// Reads setting.ini, creates the Squirrel VM, registers the 28 globals, the native classes
    /// and the script prelude (Vector2D, ColorF, SQMATH_*). `saveRoot` is this game's private
    /// save folder (Application Support/DieselSaves/<gameHash>/ on iOS).
    bool boot(const std::string &saveRoot, const std::string &tempRoot, std::string *error);
    /// Runs media/script/main.nut on the main task (until its first Suspend()).
    bool start(const std::string &entry = "media/script/main.nut");
    /// One frame: input edges, timers, hit tests, wakes every task, builds the display list.
    void tick(double dtSeconds);

    // ---- platform input ----
    void setTouches(const std::vector<TouchPoint> &touches);
    void setMouse(float x, float y, bool left, bool right, float wheel);
    /// Two-finger gesture started: the primary touch must not produce a click.
    void cancelPointer();
    /// Right button pressed and released over the next two frames (two-finger tap on iOS).
    void rightClick(float x, float y);
    /// The first active touch drives the virtual mouse (cursor + left button). On by default.
    bool touchAsMouse = true;
    void setKey(int code, bool down);
    void reportMedia(uint32_t id, bool movie, bool playing, bool finished, double posMs, double durMs, float amplitude,
                     float pulse);
    void answerMessageBox(uint32_t token, int result);

    // ---- per-frame outputs ----
    const std::vector<DrawItem> &drawItems() const { return drawItems_; }
    const std::vector<MediaState> &mediaStates() const { return mediaStates_; }
    std::vector<MediaCommand> takeMediaCommands();
    bool takeMessageBox(MessageBoxRequest &out);
    std::vector<LogLine> takeLogs();
    const std::string &lastError() const { return lastError_; }
    bool rebootRequested() const { return rebootRequested_; }
    bool exitRequested() const { return exitRequested_; }
    const DieselStats &stats() const { return stats_; }
    std::string windowTitle() const { return windowTitle_; }
    float screenFadeAlpha() const { return fadeAlpha_; }

    // ---- services used by globals and classes ----
    HSQUIRRELVM vm() const { return vm_; }
    DieselHost *host() const { return host_; }
    SQPakArchive &archive() { return *archive_; }
    const DieselSettings &settings() const { return settings_; }
    int screenWidth() const { return settings_.screenWidth; }
    int screenHeight() const { return settings_.screenHeight; }
    KinsokuRules &kinsoku() { return kinsoku_; }
    InputState &input() { return input_; }
    std::mt19937 &rng() { return rng_; }
    double nowMs() const { return nowMs_; }
    double frameMs() const { return frameMs_; }
    double realMs() const;

    static DieselVM *from(HSQUIRRELVM v);
    /// Compiles Squirrel source into a SCRP-wrapped bytecode file: "SCRP", u32 offset (16),
    /// u32 body size, u32 total size, then the 0xFAFA 'RIQS' closure stream (32-bit SQInteger).
    static bool compileToScrp(const std::string &source, const std::string &sourceName, std::vector<uint8_t> &out,
                              std::string *error);
    /// Stable identifier of a game (FNV-1a 64 of WINDOW_NAME|SAVE_PATH, or of the fallback name).
    static std::string gameHash(const DieselSettings &settings, const std::string &fallbackName);

    void log(int level, const std::string &text);
    void scriptError(const std::string &text);

    // Script loading
    std::string resolveScriptPath(const std::string &path) const;
    /// Pushes the compiled closure of a script (SCRP bytecode or UTF-8 source) on `v`.
    bool loadScript(HSQUIRRELVM v, const std::string &path, std::string *error);
    /// Loads and runs a script with the root table as `this`; `once` = Import semantics.
    bool runScript(HSQUIRRELVM v, const std::string &path, bool once, std::string *error);
    bool precompile(const std::string &path);

    // Tasks
    uint32_t startTask(HSQUIRRELVM v, SQInteger closureIdx, SQInteger firstArg, SQInteger nargs, const std::string &name);
    bool isTaskThread(HSQUIRRELVM v) const;
    /// Borrowed until the scheduler next runs. Used to preserve live receivers across load.
    std::vector<HSQUIRRELVM> activeTaskThreads() const;
    bool taskAlive(uint32_t id) const;
    void killTask(uint32_t id);
    uint32_t nextScreenVersion() { return ++screenVersion_; }
    uint32_t captureIndex(const Renderable &screen) const;
    void setTaskWait(HSQUIRRELVM v, int frames);
    uint32_t requestMessageBox(HSQUIRRELVM v, const std::string &text, const std::string &title, int buttons,
                               bool &suspended);
    void requestReboot() { rebootRequested_ = true; }
    void requestExit() { exitRequested_ = true; }
    void setCloseCallback(HSQUIRRELVM v, SQInteger idx);
    /// Calls the script close callback (if any). Returns false when the script refused.
    bool invokeCloseCallback();

    // Objects
    uint32_t registerObject(DObject *o);
    void unregisterObject(DObject *o);
    /// Releases a Squirrel reference safely (deferred if called during GC sweep).
    void releaseObject(HSQOBJECT &obj);
    /// Defer collection until the scheduler and serializer have unwound.
    void requestCollection() { collectionPending_ = true; }
    DObject *object(uint32_t id) const;
    SpriteObj *findRenderTarget(const std::string &name) const;
    /// The render target or screen capture called `name`: what "suf://<name>" stands for.
    SpriteObj *findSurface(const std::string &name) const;
    SpriteObj *findNamedSprite(const std::string &name) const;
    DObject *findNamedObject(const std::string &name, const char *cls = nullptr) const;
    const std::unordered_map<uint32_t, DObject *> &objects() const { return objects_; }
    void queueMedia(const MediaCommand &cmd) { mediaCommands_.push_back(cmd); }
    bool closing() const { return closing_; }

    // Paths (all file access is confined to the save and temp folders)
    std::string saveRoot() const { return saveRoot_; }
    std::string tempRoot() const { return tempRoot_; }
    void setSaveSubfolder(const std::string &requested);
    /// Maps a script path to a real path inside the sandbox; empty when it escapes the sandbox.
    std::string sandboxPath(const std::string &path) const;
    /// Rebases an absolute path from an earlier location of the save or temp folder (another
    /// install of the app) onto the current one: `root` + `rel`. False when it is not one.
    bool rebaseForeignPath(const std::string &path, std::string &root, std::string &rel) const;
    bool ensureDirectory(const std::string &realPath) const;

    // Fonts registered with SQApp.loadFont / loadSystemFont / [Font]
    std::map<std::string, std::string> &fonts() { return fonts_; }
    std::map<std::string, float> &fontSizes() { return fontSizes_; }
    std::string resolveFont(const std::string &name) const;
    float resolveFontSize(const std::string &name, float fallback) const;

    // Global state for SQApp / SQSoundDevice
    float masterVolume = 1;
    std::map<int, float> typeVolumes;
    std::map<std::string, float> groupVolumes;
    std::map<int, Tween> typeFades;
    std::map<std::string, Tween> groupFades;
    float typeVolume(int type) const;
    float groupVolume(const std::string &name) const;
    std::map<std::string, std::string> config;
    bool clearFlag = false;
    int frameRate = 60;
    double maxFrameMs = 100;
    double nextMaxFrameMs = 0;  // one-frame cap requested by SQApp.setMaxFrameTime()
    float frameSpeed = 1;
    int cursorShape = 0;
    std::string windowTitle_;
    void startFade(float toAlpha, double timeMs, float r, float g, float b);
    void startFade(float toAlpha, double timeMs);
    bool saveConfig() const;
    bool loadConfig();

    // Camera (SQCamera / SQScene): applied to every item of the screen.
    uint32_t activeCamera = 0;
    uint32_t sceneCamera = 0;  // SQCamera.setSceneCamera applies only to scene layers

    /// Path of the script being executed (for Import cycles and messages).
    std::vector<std::string> scriptStack;

    /// Reference table of SerializeRootTable (owned by DieselSerializer.cpp).
    void *serializerState = nullptr;
    void (*serializerCleanup)(DieselVM *) = nullptr;
    /// Function prototypes of every loaded script, by file and nested index (owned by
    /// DieselSerializer.cpp): lets saves name code that a fresh VM can load from the archive.
    void *scriptProtos = nullptr;
    void (*scriptProtosCleanup)(DieselVM *) = nullptr;

private:
    struct Task {
        uint32_t id = 0;
        HSQOBJECT thread;
        HSQUIRRELVM vm = nullptr;
        int waitFrames = 0;
        uint32_t dialogToken = 0;
        int dialogResult = 0;
        bool dialogAnswered = false;
        bool done = false;
        bool kill = false;
        std::string name;
    };

    bool registerAll(std::string *error);
    void updateInputEdges();
    int rightClickFrames_ = 0;
    bool leftLatched_ = false;
    bool leftReleaseAfterTick_ = false;
    void updateObjects(double dtMs);
    void hitTest();
    void runTasks();
    void wakeTask(Task &task);
    void buildDisplayList();
    void buildMediaStates();
    void finishTask(Task &task);
    Task *findTask(HSQUIRRELVM v);
    bool loadScriptClosure(HSQUIRRELVM v, const std::string &key, std::string *error);

    std::shared_ptr<SQPakArchive> archive_;
    DieselHost *host_;
    DieselHost defaultHost_;
    HSQUIRRELVM vm_ = nullptr;
    DieselSettings settings_;
    KinsokuRules kinsoku_;
    InputState input_;
    std::mt19937 rng_;

    std::deque<std::unique_ptr<Task>> tasks_;
    uint32_t nextTaskId_ = 1;
    uint32_t nextObjectId_ = 1;
    std::unordered_map<uint32_t, DObject *> objects_;
    size_t objectsAfterCollection_ = 0;
    unsigned framesSinceCollection_ = 0;
    bool collectionPending_ = false;
    bool collecting_ = false;
    std::vector<HSQOBJECT> deferredReleases_;
    std::set<std::string> imported_;

    std::vector<DrawItem> drawItems_;
    using Layer = std::tuple<int, float, uint32_t>;
    std::vector<Layer> presentedLayers_;
    std::vector<MediaState> mediaStates_;
    std::vector<MediaCommand> mediaCommands_;
    std::deque<MessageBoxRequest> messageBoxes_;
    uint32_t nextDialogToken_ = 1;
    uint32_t screenVersion_ = 0;
    std::vector<LogLine> logs_;
    std::string lastError_;
    std::map<std::string, std::string> fonts_;
    std::map<std::string, float> fontSizes_;

    HSQOBJECT closeCallback_;
    bool hasCloseCallback_ = false;
    bool rebootRequested_ = false;
    bool exitRequested_ = false;
    bool closing_ = false;
    bool booted_ = false;

    double nowMs_ = 0;
    double frameMs_ = 0;
    double realStart_ = 0;

    float fadeAlpha_ = 0, fadeFrom_ = 0, fadeTo_ = 0, fadeR_ = 0, fadeG_ = 0, fadeB_ = 0;
    double fadeElapsed_ = 0, fadeDuration_ = 0;

    std::string saveBase_;
    std::string saveRoot_;
    std::string tempRoot_;
    DieselStats stats_;
};

}  // namespace diesel

#endif
