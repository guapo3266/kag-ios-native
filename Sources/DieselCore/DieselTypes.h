// Plain data exchanged between DieselCore and the platform layer (iOS bridge, tests):
// the per-frame display list, media (sound/movie) state and commands, input and dialogs.
#ifndef DIESEL_TYPES_H
#define DIESEL_TYPES_H

#include <cstdint>
#include <string>
#include <vector>

namespace diesel {

/// Indices into DrawItem::fx. Zero means "effect off" for every slot except the level/scale ones
/// documented below.
enum FxIndex {
    FX_BLUR = 0,          // gaussian blur radius in canvas pixels
    FX_RADIAL_BLUR,       // radial (zoom) blur strength 0..1
    FX_DIR_BLUR,          // directional blur length in pixels
    FX_DIR_ANGLE,         // directional blur angle in degrees
    FX_MONOCHROME,        // 0..1
    FX_SEPIA,             // 0..1
    FX_NEGAPOSI,          // 0..1
    FX_BRIGHTNESS,        // -1..1 (added)
    FX_SATURATION,        // -1..1 (0 = unchanged, -1 = grey)
    FX_HUE,               // normalized hue shift in turns (0..1 = 0..360 degrees)
    FX_GLOW,              // 0..1
    FX_BALANCE_R,         // -1..1 (added per channel)
    FX_BALANCE_G,
    FX_BALANCE_B,
    FX_LEVEL_LOW,         // input black point 0..1 (0 = unchanged)
    FX_LEVEL_HIGH,        // input white point 0..1 (0 = unchanged, treated as 1)
    FX_LEVEL_GAMMA,       // gamma (0 = unchanged, treated as 1)
    FX_SHADING,           // shading power 0..1 (multiplies by the shading colour)
    FX_SHADE_R,
    FX_SHADE_G,
    FX_SHADE_B,
    FX_RIPPLE_AMP,        // pixels
    FX_RIPPLE_FREQ,       // waves across the sprite
    FX_RIPPLE_PHASE,      // radians (advances with time)
    FX_RASTER_AMP,        // pixels (horizontal line offset)
    FX_RASTER_FREQ,       // waves across the sprite height
    FX_RASTER_PHASE,      // radians
    FX_LENS,              // -1..1 barrel (+) / pincushion (-)
    FX_DISPLACEMENT,      // displacement strength in pixels (needs DrawItem::displacementMap)
    FX_LENS_X, FX_LENS_Y, FX_LENS_RADIUS,  // source pixels
    FX_RIPPLE_X, FX_RIPPLE_Y, FX_RIPPLE_SPEED,
    FX_RASTER_ROTATE, FX_RASTER_SPEED,
    FX_MONO_CB, FX_MONO_CR,
    FX_SHADE_LEVEL, FX_SHADE_DENSITY,
    FX_TRAIL_COUNT, FX_TRAIL_ALPHA, FX_TRAIL_INTERVAL, FX_TRAIL_BACK,
    FX_VERTEX_X0, FX_VERTEX_Y0, FX_VERTEX_X1, FX_VERTEX_Y1,
    FX_VERTEX_X2, FX_VERTEX_Y2, FX_VERTEX_X3, FX_VERTEX_Y3,
    FX_COUNT
};

struct DrawItem {
    enum Kind : uint8_t { Image = 0, Color = 1, Glyph = 2, Movie = 3, Screen = 4, Particle = 5, Group = 6 };

    uint32_t objectId = 0;   // stable id of the script object
    uint32_t subId = 0;      // glyph / split piece / particle index inside the object (0 = whole)
    uint32_t parentId = 0;   // 0 = screen, otherwise the Group (render target) that contains it
    uint8_t kind = Image;
    uint8_t blend = 1;       // 0 disable, 1 alpha, 2 add, 3 subtract, 4 multiply, 5 screen, 6 overlay
    uint8_t filtering = 1;   // 0 nearest, 1 linear
    bool shadow = false;     // glyph shadow pass
    bool italic = false;     // glyph italic style (<I>...</I>)

    std::string texture;     // SQPAK01 key (Image), font archive key or font name (Glyph)
    std::string text;        // UTF-8 character (Glyph)
    float fontSize = 0;

    float srcX = 0, srcY = 0, srcW = 0, srcH = 0;  // source rect in ORIGINAL image pixels
    float x = 0, y = 0, w = 0, h = 0;              // destination rect (top-left origin, canvas px)
    float pivotX = 0, pivotY = 0;                  // canvas point scale/rotation happen around
    float scaleX = 1, scaleY = 1, rotation = 0;    // rotation in degrees, clockwise
    float r = 1, g = 1, b = 1, a = 1;
    float uvOffsetX = 0, uvOffsetY = 0;            // texture scroll in source pixels

    std::string mask;            // SQPAK01 key of a mask texture (alpha or luminance of the mask multiplies)
    bool maskHasTransform = false; // true when mask comes from an SQSpriteMask with screen-space transform
    bool maskDiffuseOnly = false;  // true: sample mask alpha silhouette (setDiffuseOnly); false: luminance
    float maskX = 0, maskY = 0, maskW = 0, maskH = 0;        // mask dest rect (top-left origin, canvas px)
    float maskPivotX = 0, maskPivotY = 0;                    // mask transform pivot (canvas px)
    float maskScaleX = 1, maskScaleY = 1, maskRotation = 0;  // mask scale and clockwise degrees
    float maskAlpha = 1;                                     // mask opacity 0..1
    std::string displacementMap; // SQPAK01 key of a displacement map
    std::string rule;            // transition rule image (empty = cross fade)
    float ruleProgress = 1;      // 0..1
    float ruleVague = 0;         // softness 0..1
    bool ruleReverse = false;
    uint32_t mediaId = 0;        // movie id (Movie) / screen capture version (Screen) / copy source (Group)
    uint32_t captureIndex = 0;   // first excluded draw index in the previously presented frame
    bool liveCapture = false;    // Screen item updates its capture every frame while active
    float fx[FX_COUNT] = {};
};

struct MediaCommand {
    enum Op : uint8_t { Load = 0, Play, Stop, Pause, Resume, Seek, Unload, Preload };
    Op op = Load;
    bool movie = false;
    uint32_t id = 0;
    std::string path;      // SQPAK01 key
    double valueMs = 0;    // fade time for Play/Stop, position for Seek
};

struct MediaState {
    uint32_t id = 0;
    bool movie = false;
    std::string path;
    float volume = 1;      // effective volume after type/group/master volumes and fades
    float pan = 0;         // -1..1
    float rate = 1;        // playback rate (pitch)
    bool loop = false;
    int playCount = 0, loopStartMs = 0, loopEndMs = 0;
    bool playing = false;
    bool paused = false;
    int reverbPreset = -1; // -1 = off
    float echoDelayMs = 0, echoFeedback = 0, echoMix = 0;
};

struct TouchPoint {
    int id = 0;
    float x = 0, y = 0;   // canvas coordinates
    int phase = 0;        // 0 began, 1 moved, 2 stationary, 3 ended, 4 cancelled
};

struct MessageBoxRequest {
    uint32_t token = 0;
    std::string title;
    std::string text;
    int buttons = 0;      // 0 OK, 1 OK/Cancel, 4 Yes/No (Win32 MB_* values)
};

enum LogLevel { LogInfo = 0, LogWarning = 1, LogError = 2 };

struct LogLine {
    int level = LogInfo;
    std::string text;
};

}  // namespace diesel

#endif
