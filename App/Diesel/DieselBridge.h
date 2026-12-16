// Objective-C face of DieselCore (C++). Swift only sees this header (through the bridging
// header); every C++ type stays inside DieselBridge.mm.
#import <Foundation/Foundation.h>
#import <AVFAudio/AVFAudio.h>

NS_ASSUME_NONNULL_BEGIN

/// Effect slots of a draw item (mirror of DieselCore FxIndex; checked by static_assert).
typedef NS_ENUM(NSInteger, DSLFx) {
    DSLFxBlur = 0,
    DSLFxRadialBlur,
    DSLFxDirBlur,
    DSLFxDirAngle,
    DSLFxMonochrome,
    DSLFxSepia,
    DSLFxNegaposi,
    DSLFxBrightness,
    DSLFxSaturation,
    DSLFxHue,  // normalized hue shift in turns (0..1 = 0..360 degrees)
    DSLFxGlow,
    DSLFxBalanceR,
    DSLFxBalanceG,
    DSLFxBalanceB,
    DSLFxLevelLow,
    DSLFxLevelHigh,
    DSLFxLevelGamma,
    DSLFxShading,
    DSLFxShadeR,
    DSLFxShadeG,
    DSLFxShadeB,
    DSLFxRippleAmp,
    DSLFxRippleFreq,
    DSLFxRipplePhase,
    DSLFxRasterAmp,
    DSLFxRasterFreq,
    DSLFxRasterPhase,
    DSLFxLens,
    DSLFxDisplacement,
    DSLFxLensX, DSLFxLensY, DSLFxLensRadius,
    DSLFxRippleX, DSLFxRippleY, DSLFxRippleSpeed,
    DSLFxRasterRotate, DSLFxRasterSpeed,
    DSLFxMonoCb, DSLFxMonoCr,
    DSLFxShadeLevel, DSLFxShadeDensity,
    DSLFxTrailCount, DSLFxTrailAlpha, DSLFxTrailInterval, DSLFxTrailBack,
    DSLFxVertexX0, DSLFxVertexY0, DSLFxVertexX1, DSLFxVertexY1,
    DSLFxVertexX2, DSLFxVertexY2, DSLFxVertexX3, DSLFxVertexY3,
    DSLFxCount
};

typedef NS_ENUM(uint8_t, DSLDrawKind) {
    DSLDrawKindImage = 0,
    DSLDrawKindColor = 1,
    DSLDrawKindGlyph = 2,
    DSLDrawKindMovie = 3,
    DSLDrawKindScreen = 4,
    DSLDrawKindParticle = 5,
    DSLDrawKindGroup = 6,
};

/// One drawable of the current frame. Strings are indices into the engine string table
/// (`-stringAtIndex:`), -1 = none. Rectangles use canvas pixels with a top-left origin.
typedef struct {
    uint32_t objectId;
    uint32_t subId;
    uint32_t parentId;
    uint8_t kind;
    uint8_t blend;      // 0 disable, 1 normal (alpha), 2 add, 3 subtract, 4 multiply, 5 screen, 6 overlay, 7..20 extended
    uint8_t filtering;  // 0 nearest, 1 linear
    uint8_t shadow;
    uint8_t italic;
    int32_t texture;    // image key / font name (glyphs)
    int32_t text;       // glyph character (UTF-8)
    int32_t mask;
    uint8_t maskHasTransform;  // 1 when mask uses screen-space rect/transform from SQSpriteMask
    uint8_t maskDiffuseOnly;   // 1: sample mask alpha silhouette (setDiffuseOnly); 0: luminance
    float maskX, maskY, maskW, maskH;
    float maskPivotX, maskPivotY;
    float maskScaleX, maskScaleY, maskRotation;
    float maskAlpha;
    int32_t displacementMap;
    int32_t rule;
    float fontSize;
    float srcX, srcY, srcW, srcH;
    float x, y, w, h;
    float pivotX, pivotY;
    float scaleX, scaleY, rotation;
    float r, g, b, a;
    float uvOffsetX, uvOffsetY;
    float ruleProgress, ruleVague;
    uint8_t ruleReverse;
    uint32_t mediaId;
    uint32_t captureIndex;
    uint8_t liveCapture;
    float fx[DSLFxCount];
} DSLDrawItem;

typedef struct {
    uint32_t id;
    uint8_t movie;
    int32_t path;
    float volume, pan, rate;
    uint8_t loop, playing, paused;
    int32_t playCount, loopStartMs, loopEndMs;
    int32_t reverbPreset;
    float echoDelayMs, echoFeedback, echoMix;
} DSLMediaState;

typedef struct {
    int32_t identifier;
    float x, y;
    float viewX, viewY;
    int32_t phase;  // 0 began, 1 moved, 2 stationary, 3 ended, 4 cancelled
} DSLTouch;

typedef NS_ENUM(NSInteger, DSLMediaOp) {
    DSLMediaOpLoad = 0,
    DSLMediaOpPlay,
    DSLMediaOpStop,
    DSLMediaOpPause,
    DSLMediaOpResume,
    DSLMediaOpSeek,
    DSLMediaOpUnload,
    DSLMediaOpPreload,
};

@interface DSLMediaCommand : NSObject
@property (nonatomic, readonly) DSLMediaOp op;
@property (nonatomic, readonly) BOOL movie;
@property (nonatomic, readonly) uint32_t mediaId;
@property (nonatomic, readonly, copy) NSString *path;
@property (nonatomic, readonly) double valueMs;
@end

@interface DSLMessageBox : NSObject
@property (nonatomic, readonly) uint32_t token;
@property (nonatomic, readonly, copy) NSString *title;
@property (nonatomic, readonly, copy) NSString *text;
@property (nonatomic, readonly) NSInteger buttons;  // 0 OK, 1 OK/Cancel, 4 Yes/No
@end

@interface DSLLogLine : NSObject
@property (nonatomic, readonly) NSInteger level;  // 0 info, 1 warning, 2 error
@property (nonatomic, readonly, copy) NSString *text;
@end

@interface DSLPakEntry : NSObject
@property (nonatomic, readonly, copy) NSString *key;
@property (nonatomic, readonly, copy) NSString *kind;
@property (nonatomic, readonly, copy) NSString *realFormat;
@property (nonatomic, readonly, copy) NSString *sourcePath;
@property (nonatomic, readonly) uint64_t offset;
@property (nonatomic, readonly) uint64_t length;
@property (nonatomic, readonly) NSInteger origW, origH, cropX, cropY, cropW, cropH;
@property (nonatomic, readonly) BOOL trimmed;
@end

/// A SQPAK01 archive (thread-safe reads).
@interface DSLArchive : NSObject
- (nullable instancetype)initWithPath:(NSString *)path error:(NSError **)error NS_DESIGNATED_INITIALIZER NS_SWIFT_NAME(init(path:));
- (instancetype)init NS_UNAVAILABLE;
/// YES when the first 8 bytes of the file are "SQPAK01\0".
+ (BOOL)isArchiveAtPath:(NSString *)path NS_SWIFT_NAME(isArchive(atPath:));
@property (nonatomic, readonly, copy) NSString *path;
@property (nonatomic, readonly) NSInteger count;
@property (nonatomic, readonly) uint64_t fileSize;
/// The TOC "game" block (name, width, height, version, savePath).
@property (nonatomic, readonly, copy) NSDictionary<NSString *, id> *gameInfo;
/// Stable id of the game (setting.ini WINDOW_NAME + SAVE_PATH): names its save folder.
@property (nonatomic, readonly, copy) NSString *gameHash;
/// WINDOW_NAME from setting.ini (empty when missing).
@property (nonatomic, readonly, copy) NSString *windowName;
- (nullable DSLPakEntry *)entryForPath:(NSString *)path NS_SWIFT_NAME(entry(forPath:));
- (nullable NSData *)dataForPath:(NSString *)path NS_SWIFT_NAME(data(forPath:));
- (nullable NSData *)dataForEntry:(DSLPakEntry *)entry NS_SWIFT_NAME(data(for:));
/// Bytes [offset, offset+length) of an entry's payload (clamped), for streaming readers.
- (nullable NSData *)dataForEntry:(DSLPakEntry *)entry offset:(uint64_t)offset length:(uint64_t)length NS_SWIFT_NAME(data(for:offset:length:));
- (NSArray<DSLPakEntry *> *)entriesOfKind:(NSString *)kind NS_SWIFT_NAME(entries(ofKind:));
@end

/// Text metrics supplied by the iOS layer (CoreText), called synchronously during -tick:.
@protocol DSLEngineHost <NSObject>
- (float)glyphAdvanceForFont:(NSString *)font size:(float)size codepoint:(uint32_t)codepoint NS_SWIFT_NAME(glyphAdvance(forFont:size:codepoint:));
- (float)lineHeightForFont:(NSString *)font size:(float)size NS_SWIFT_NAME(lineHeight(forFont:size:));
- (void)engineLogLevel:(NSInteger)level text:(NSString *)text NS_SWIFT_NAME(engineLogLevel(_:text:));
- (BOOL)saveSpriteImageAtPath:(NSString *)realPath screenVersion:(uint32_t)screenVersion
                   textureKey:(NSString *)textureKey width:(NSInteger)width height:(NSInteger)height
                       format:(NSInteger)format captureIndex:(uint32_t)captureIndex
    NS_SWIFT_NAME(saveSpriteImage(atPath:screenVersion:textureKey:width:height:format:captureIndex:));
@end

/// One running Diesel game (DieselVM). Main thread only.
@interface DSLEngine : NSObject
- (instancetype)initWithArchive:(DSLArchive *)archive host:(id<DSLEngineHost>)host NS_DESIGNATED_INITIALIZER NS_SWIFT_NAME(init(archive:host:));
- (instancetype)init NS_UNAVAILABLE;
- (BOOL)bootWithSaveRoot:(NSString *)saveRoot tempRoot:(NSString *)tempRoot error:(NSError **)error NS_SWIFT_NAME(boot(withSaveRoot:tempRoot:));
- (BOOL)start;
- (void)tick:(double)seconds NS_SWIFT_NAME(tick(_:));

- (BOOL)submitTouches:(const DSLTouch *_Nullable)touches count:(NSInteger)count height:(float)height time:(double)time
    NS_SWIFT_NAME(submitTouches(_:count:height:time:));
- (void)cancelPointer;
- (void)rightClickAtX:(float)x y:(float)y NS_SWIFT_NAME(rightClick(atX:y:));
- (void)setMouseX:(float)x y:(float)y left:(BOOL)left right:(BOOL)right wheel:(float)wheel NS_SWIFT_NAME(setMouse(x:y:left:right:wheel:));
- (void)setKey:(NSInteger)code down:(BOOL)down NS_SWIFT_NAME(setKey(_:down:));

/// Valid until the next -tick:. NULL when the list is empty.
- (const DSLDrawItem *_Nullable)drawItemsWithCount:(NSInteger *)count NS_RETURNS_INNER_POINTER NS_SWIFT_NAME(drawItems(withCount:));
- (const DSLMediaState *_Nullable)mediaStatesWithCount:(NSInteger *)count NS_RETURNS_INNER_POINTER NS_SWIFT_NAME(mediaStates(withCount:));
- (NSString *)stringAtIndex:(int32_t)index NS_SWIFT_NAME(string(at:));
- (NSArray<DSLMediaCommand *> *)takeMediaCommands;
- (void)reportMedia:(uint32_t)mediaId movie:(BOOL)movie playing:(BOOL)playing finished:(BOOL)finished
         positionMs:(double)positionMs durationMs:(double)durationMs amplitude:(float)amplitude pulse:(float)pulse NS_SWIFT_NAME(reportMedia(_:movie:playing:finished:positionMs:durationMs:amplitude:pulse:));
- (nullable DSLMessageBox *)takeMessageBox;
- (void)answerMessageBox:(uint32_t)token result:(NSInteger)result NS_SWIFT_NAME(answerMessageBox(_:result:));
- (NSArray<DSLLogLine *> *)takeLogs;
/// Runs the script's close callback; NO = the script asked to keep running.
- (BOOL)invokeCloseCallback;

@property (nonatomic, readonly) NSInteger screenWidth;
@property (nonatomic, readonly) NSInteger screenHeight;
@property (nonatomic, readonly, copy) NSString *windowTitle;
@property (nonatomic, readonly, copy) NSString *gameHash;
@property (nonatomic, readonly, copy) NSString *lastError;
@property (nonatomic, readonly) BOOL rebootRequested;
@property (nonatomic, readonly) BOOL exitRequested;
@property (nonatomic, readonly) double scriptMs;
@property (nonatomic, readonly) double maxScriptMs;
@property (nonatomic, readonly) NSInteger objectCount;
@property (nonatomic, readonly) NSInteger taskCount;
@property (nonatomic, readonly) NSInteger fontCount;
@property (nonatomic, readonly) NSDictionary<NSString *, NSString *> *fonts;
@end

/// Ogg Vorbis decoder (stb_vorbis) producing deinterleaved float PCM.
@interface DSLVorbisDecoder : NSObject
- (nullable instancetype)initWithData:(NSData *)data NS_DESIGNATED_INITIALIZER NS_SWIFT_NAME(init(data:));
- (instancetype)init NS_UNAVAILABLE;
@property (nonatomic, readonly) NSInteger channels;
@property (nonatomic, readonly) double sampleRate;
@property (nonatomic, readonly) int64_t totalFrames;
@property (nonatomic, readonly) int64_t loopStart;   // -1 = none
@property (nonatomic, readonly) int64_t loopLength;  // -1 = none
@property (nonatomic, readonly) int64_t position;
- (BOOL)seekToFrame:(int64_t)frame NS_SWIFT_NAME(seek(toFrame:));
- (void)setLoopCount:(int32_t)count startMs:(int32_t)startMs endMs:(int32_t)endMs
    NS_SWIFT_NAME(setLoop(count:startMs:endMs:));
/// Decodes up to `frames` frames into a new buffer (nil at the end). `rms` receives the RMS level.
- (nullable AVAudioPCMBuffer *)readBufferWithFrames:(AVAudioFrameCount)frames format:(AVAudioFormat *)format
                                             looping:(BOOL)looping rms:(float *)rms
    NS_SWIFT_NAME(readBuffer(withFrames:format:looping:rms:));
@end

NS_ASSUME_NONNULL_END
