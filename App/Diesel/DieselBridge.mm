// Objective-C++ bridge between the Swift app and DieselCore (C++). See DieselBridge.h.
#import "DieselBridge.h"

#include <algorithm>
#include <climits>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

#include "DieselGestures.h"
#include "DieselVM.h"
#include "DieselVorbis.h"
#include "SQPakArchive.h"

static_assert(static_cast<int>(DSLFxCount) == static_cast<int>(diesel::FX_COUNT), "DSLFx must mirror diesel::FxIndex");
static_assert(static_cast<int>(DSLFxDisplacement) == static_cast<int>(diesel::FX_DISPLACEMENT), "DSLFx must mirror diesel::FxIndex");
static_assert(static_cast<int>(DSLFxRipplePhase) == static_cast<int>(diesel::FX_RIPPLE_PHASE), "DSLFx must mirror diesel::FxIndex");
static_assert(static_cast<int>(DSLFxMonoCb) == static_cast<int>(diesel::FX_MONO_CB), "DSLFx must mirror diesel::FxIndex");
static_assert(static_cast<int>(DSLFxShadeLevel) == static_cast<int>(diesel::FX_SHADE_LEVEL), "DSLFx must mirror diesel::FxIndex");
static_assert(static_cast<int>(DSLFxTrailCount) == static_cast<int>(diesel::FX_TRAIL_COUNT), "DSLFx must mirror diesel::FxIndex");
static_assert(static_cast<int>(DSLFxVertexX0) == static_cast<int>(diesel::FX_VERTEX_X0), "DSLFx must mirror diesel::FxIndex");
static_assert(static_cast<int>(DSLFxVertexY3) == static_cast<int>(diesel::FX_VERTEX_Y3), "DSLFx must mirror diesel::FxIndex");
static_assert(static_cast<int>(DSLDrawKindGroup) == static_cast<int>(diesel::DrawItem::Group),
              "DSLDrawKind must mirror diesel::DrawItem::Kind");
static_assert(static_cast<int>(DSLMediaOpPreload) == static_cast<int>(diesel::MediaCommand::Preload),
              "DSLMediaOp must mirror diesel::MediaCommand::Op");

static NSString *const DSLErrorDomain = @"DieselCore";

static NSString *ToNS(const std::string &s) {
    NSString *out = [[NSString alloc] initWithBytes:s.data() length:s.size() encoding:NSUTF8StringEncoding];
    if (!out) out = [[NSString alloc] initWithBytes:s.data() length:s.size() encoding:NSISOLatin1StringEncoding];
    return out ?: @"";
}

static std::string ToStd(NSString *s) {
    if (!s) return std::string();
    const char *c = s.UTF8String;
    return c ? std::string(c) : std::string();
}

static NSError *MakeError(NSString *message) {
    return [NSError errorWithDomain:DSLErrorDomain code:1 userInfo:@{NSLocalizedDescriptionKey: message}];
}

// ------------------------------------------------------------------ value objects

@interface DSLMediaCommand ()
- (instancetype)initWithCommand:(const diesel::MediaCommand &)command;
@end

@implementation DSLMediaCommand
- (instancetype)initWithCommand:(const diesel::MediaCommand &)command {
    if ((self = [super init])) {
        _op = (DSLMediaOp)command.op;
        _movie = command.movie;
        _mediaId = command.id;
        _path = ToNS(command.path);
        _valueMs = command.valueMs;
    }
    return self;
}
@end

@interface DSLMessageBox ()
- (instancetype)initWithRequest:(const diesel::MessageBoxRequest &)request;
@end

@implementation DSLMessageBox
- (instancetype)initWithRequest:(const diesel::MessageBoxRequest &)request {
    if ((self = [super init])) {
        _token = request.token;
        _title = ToNS(request.title);
        _text = ToNS(request.text);
        _buttons = request.buttons;
    }
    return self;
}
@end

@interface DSLLogLine ()
- (instancetype)initWithLevel:(NSInteger)level text:(NSString *)text;
@end

@implementation DSLLogLine
- (instancetype)initWithLevel:(NSInteger)level text:(NSString *)text {
    if ((self = [super init])) {
        _level = level;
        _text = [text copy];
    }
    return self;
}
@end

@interface DSLPakEntry ()
@property (nonatomic, readonly) diesel::SQPakEntry entry;
- (instancetype)initWithEntry:(const diesel::SQPakEntry &)entry;
@end

@implementation DSLPakEntry
- (instancetype)initWithEntry:(const diesel::SQPakEntry &)entry {
    if ((self = [super init])) {
        _entry = entry;
        _key = ToNS(entry.key);
        _kind = ToNS(entry.kind);
        _realFormat = ToNS(entry.realFormat);
        _sourcePath = ToNS(entry.sourcePath);
        _offset = entry.offset;
        _length = entry.length;
        _origW = entry.origW;
        _origH = entry.origH;
        _cropX = entry.cropX;
        _cropY = entry.cropY;
        _cropW = entry.cropW;
        _cropH = entry.cropH;
        _trimmed = entry.trimmed;
    }
    return self;
}
@end

// ------------------------------------------------------------------ archive

@interface DSLArchive ()
@property (nonatomic, readonly) std::shared_ptr<diesel::SQPakArchive> archive;
@end

@implementation DSLArchive {
    std::shared_ptr<diesel::SQPakArchive> _archive;
}

+ (BOOL)isArchiveAtPath:(NSString *)path {
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!handle) return NO;
    NSData *head = [handle readDataOfLength:8];
    [handle closeFile];
    return head.length == 8 && diesel::SQPakArchive::sniff(static_cast<const uint8_t *>(head.bytes), 8);
}

- (instancetype)initWithPath:(NSString *)path error:(NSError **)error {
    if ((self = [super init])) {
        _archive = std::make_shared<diesel::SQPakArchive>();
        std::string err;
        if (!_archive->open(ToStd(path), &err)) {
            if (error) *error = MakeError([NSString stringWithFormat:@"SQPAK01 inválido: %@", ToNS(err)]);
            return nil;
        }
        _path = [path copy];
        NSMutableDictionary *info = [NSMutableDictionary dictionary];
        const diesel::Json &game = _archive->toc().get("game");
        if (game.isObject()) {
            for (const char *key : {"name", "version", "savePath", "engine"}) {
                const diesel::Json &v = game.get(key);
                if (v.isString()) info[@(key)] = ToNS(v.asString());
            }
            for (const char *key : {"width", "height"}) {
                const diesel::Json &v = game.get(key);
                if (v.isNumber()) info[@(key)] = @(v.asInt());
            }
        }
        _gameInfo = [info copy];
        std::string ini;
        if (!_archive->readText("setting.ini", ini)) {
            for (const auto &e : _archive->entries()) {
                if (e.key.size() >= 11 && e.key.compare(e.key.size() - 11, 11, "setting.ini") == 0) {
                    _archive->readText(e.key, ini);
                    break;
                }
            }
        }
        diesel::DieselSettings settings;
        settings.load(ini);
        _windowName = ToNS(settings.windowName);
        _gameHash = ToNS(diesel::DieselVM::gameHash(settings, ToStd(path.lastPathComponent)));
    }
    return self;
}

- (std::shared_ptr<diesel::SQPakArchive>)archive {
    return _archive;
}

- (NSInteger)count {
    return static_cast<NSInteger>(_archive->entries().size());
}

- (uint64_t)fileSize {
    return _archive->fileSize();
}

- (DSLPakEntry *)entryForPath:(NSString *)path {
    const diesel::SQPakEntry *e = _archive->find(ToStd(path));
    return e ? [[DSLPakEntry alloc] initWithEntry:*e] : nil;
}

- (NSData *)dataForPath:(NSString *)path {
    const diesel::SQPakEntry *e = _archive->find(ToStd(path));
    if (!e) return nil;
    std::vector<uint8_t> bytes;
    if (!_archive->read(*e, bytes)) return nil;
    return [NSData dataWithBytes:bytes.data() length:bytes.size()];
}

- (NSData *)dataForEntry:(DSLPakEntry *)entry {
    std::vector<uint8_t> bytes;
    if (!_archive->read(entry.entry, bytes)) return nil;
    return [NSData dataWithBytes:bytes.data() length:bytes.size()];
}

- (NSData *)dataForEntry:(DSLPakEntry *)entry offset:(uint64_t)offset length:(uint64_t)length {
    std::vector<uint8_t> bytes;
    if (!_archive->readRange(entry.entry, offset, length, bytes)) return nil;
    return [NSData dataWithBytes:bytes.data() length:bytes.size()];
}

- (NSArray<DSLPakEntry *> *)entriesOfKind:(NSString *)kind {
    std::string k = ToStd(kind);
    NSMutableArray *out = [NSMutableArray array];
    for (const auto &e : _archive->entries()) {
        if (e.kind == k) [out addObject:[[DSLPakEntry alloc] initWithEntry:e]];
    }
    return out;
}

@end

// ------------------------------------------------------------------ engine

namespace {

class BridgeHost : public diesel::DieselHost {
public:
    __weak id<DSLEngineHost> host = nil;
    std::unordered_map<std::string, NSString *> fontNames;

    NSString *font(const std::string &name) {
        auto it = fontNames.find(name);
        if (it != fontNames.end()) return it->second;
        NSString *ns = ToNS(name);
        fontNames[name] = ns;
        return ns;
    }

    float glyphAdvance(const std::string &fontName, float size, uint32_t codepoint) override {
        id<DSLEngineHost> h = host;
        if (!h) return diesel::DieselHost::glyphAdvance(fontName, size, codepoint);
        return [h glyphAdvanceForFont:font(fontName) size:size codepoint:codepoint];
    }

    float lineHeight(const std::string &fontName, float size) override {
        id<DSLEngineHost> h = host;
        if (!h) return size * 1.25f;
        return [h lineHeightForFont:font(fontName) size:size];
    }

    void log(int level, const std::string &text) override {
        id<DSLEngineHost> h = host;
        if (h) [h engineLogLevel:level text:ToNS(text)];
    }

    std::string toUTF8(const std::string &bytes, int codePage) override {
        if (codePage == 65001 || codePage == 0) return bytes;
        NSStringEncoding enc = NSUTF8StringEncoding;
        if (codePage == 932) enc = CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingDOSJapanese);
        else if (codePage == 1252) enc = NSWindowsCP1252StringEncoding;
        else if (codePage == 936) enc = CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);
        else if (codePage == 949) enc = CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingDOSKorean);
        NSString *s = [[NSString alloc] initWithBytes:bytes.data() length:bytes.size() encoding:enc];
        return s ? ToStd(s) : bytes;
    }

    bool saveSpriteImage(const std::string &realPath, uint32_t screenVersion, const std::string &textureKey,
                         int width, int height, int format, uint32_t captureIndex) override {
        id<DSLEngineHost> h = host;
        if (!h) return false;
        return [h saveSpriteImageAtPath:ToNS(realPath)
                          screenVersion:screenVersion
                             textureKey:ToNS(textureKey)
                                  width:width
                                 height:height
                                 format:format
                           captureIndex:captureIndex] != NO;
    }
};

}  // namespace

@implementation DSLEngine {
    DSLArchive *_archiveObject;
    std::unique_ptr<BridgeHost> _host;
    std::unique_ptr<diesel::DieselVM> _vm;
    std::vector<DSLDrawItem> _items;
    std::vector<DSLMediaState> _media;
    std::unordered_map<std::string, int32_t> _stringIndex;
    NSMutableArray<NSString *> *_strings;
    diesel::DieselGestures _gestures;
    std::vector<diesel::Contact> _touches;
}

- (instancetype)initWithArchive:(DSLArchive *)archive host:(id<DSLEngineHost>)host {
    if ((self = [super init])) {
        _archiveObject = archive;
        _host.reset(new BridgeHost());
        _host->host = host;
        _vm.reset(new diesel::DieselVM(archive.archive, _host.get()));
        _strings = [NSMutableArray array];
    }
    return self;
}

- (void)dealloc {
    _vm.reset();  // the VM releases script objects through the host: destroy it first
    _host.reset();
}

- (BOOL)bootWithSaveRoot:(NSString *)saveRoot tempRoot:(NSString *)tempRoot error:(NSError **)error {
    std::string err;
    if (!_vm->boot(ToStd(saveRoot), ToStd(tempRoot), &err)) {
        if (error) *error = MakeError(ToNS(err));
        return NO;
    }
    return YES;
}

- (BOOL)start {
    return _vm->start();
}

- (int32_t)intern:(const std::string &)s {
    if (s.empty()) return -1;
    auto it = _stringIndex.find(s);
    if (it != _stringIndex.end()) return it->second;
    int32_t index = static_cast<int32_t>(_strings.count);
    [_strings addObject:ToNS(s)];
    _stringIndex[s] = index;
    return index;
}

- (void)tick:(double)seconds {
    _gestures.advance(*_vm, seconds);
    _vm->tick(seconds);
    const auto &items = _vm->drawItems();
    _items.resize(items.size());
    for (size_t i = 0; i < items.size(); ++i) {
        const diesel::DrawItem &src = items[i];
        DSLDrawItem &d = _items[i];
        d.objectId = src.objectId;
        d.subId = src.subId;
        d.parentId = src.parentId;
        d.kind = src.kind;
        d.blend = src.blend;
        d.filtering = src.filtering;
        d.shadow = src.shadow ? 1 : 0;
        d.italic = src.italic ? 1 : 0;
        d.texture = [self intern:src.texture];
        d.text = [self intern:src.text];
        d.mask = [self intern:src.mask];
        d.maskHasTransform = src.maskHasTransform ? 1 : 0;
        d.maskDiffuseOnly = src.maskDiffuseOnly ? 1 : 0;
        d.maskX = src.maskX;
        d.maskY = src.maskY;
        d.maskW = src.maskW;
        d.maskH = src.maskH;
        d.maskPivotX = src.maskPivotX;
        d.maskPivotY = src.maskPivotY;
        d.maskScaleX = src.maskScaleX;
        d.maskScaleY = src.maskScaleY;
        d.maskRotation = src.maskRotation;
        d.maskAlpha = src.maskAlpha;
        d.displacementMap = [self intern:src.displacementMap];
        d.rule = [self intern:src.rule];
        d.fontSize = src.fontSize;
        d.srcX = src.srcX;
        d.srcY = src.srcY;
        d.srcW = src.srcW;
        d.srcH = src.srcH;
        d.x = src.x;
        d.y = src.y;
        d.w = src.w;
        d.h = src.h;
        d.pivotX = src.pivotX;
        d.pivotY = src.pivotY;
        d.scaleX = src.scaleX;
        d.scaleY = src.scaleY;
        d.rotation = src.rotation;
        d.r = src.r;
        d.g = src.g;
        d.b = src.b;
        d.a = src.a;
        d.uvOffsetX = src.uvOffsetX;
        d.uvOffsetY = src.uvOffsetY;
        d.ruleProgress = src.ruleProgress;
        d.ruleVague = src.ruleVague;
        d.ruleReverse = src.ruleReverse ? 1 : 0;
        d.mediaId = src.mediaId;
        d.captureIndex = src.captureIndex;
        d.liveCapture = src.liveCapture ? 1 : 0;
        for (int k = 0; k < diesel::FX_COUNT; ++k) d.fx[k] = src.fx[k];
    }
    const auto &media = _vm->mediaStates();
    _media.resize(media.size());
    for (size_t i = 0; i < media.size(); ++i) {
        const diesel::MediaState &m = media[i];
        DSLMediaState &d = _media[i];
        d.id = m.id;
        d.movie = m.movie ? 1 : 0;
        d.path = [self intern:m.path];
        d.volume = m.volume;
        d.pan = m.pan;
        d.rate = m.rate;
        d.loop = m.loop ? 1 : 0;
        d.playCount = m.playCount;
        d.loopStartMs = m.loopStartMs;
        d.loopEndMs = m.loopEndMs;
        d.playing = m.playing ? 1 : 0;
        d.paused = m.paused ? 1 : 0;
        d.reverbPreset = m.reverbPreset;
        d.echoDelayMs = m.echoDelayMs;
        d.echoFeedback = m.echoFeedback;
        d.echoMix = m.echoMix;
    }
}

- (BOOL)submitTouches:(const DSLTouch *_Nullable)touches count:(NSInteger)count height:(float)height time:(double)time {
    _touches.clear();
    for (NSInteger i = 0; touches && i < count; ++i) {
        diesel::TouchPoint t;
        t.id = touches[i].identifier;
        t.x = touches[i].x;
        t.y = touches[i].y;
        t.phase = touches[i].phase;
        _touches.push_back({t, touches[i].viewX, touches[i].viewY});
    }
    return _gestures.submit(*_vm, _touches, height, time);
}

- (void)cancelPointer {
    _gestures.reset(*_vm);
}

- (void)rightClickAtX:(float)x y:(float)y {
    _vm->rightClick(x, y);
}

- (void)setMouseX:(float)x y:(float)y left:(BOOL)left right:(BOOL)right wheel:(float)wheel {
    _vm->setMouse(x, y, left, right, wheel);
}

- (void)setKey:(NSInteger)code down:(BOOL)down {
    _vm->setKey(static_cast<int>(code), down);
}

- (const DSLDrawItem *_Nullable)drawItemsWithCount:(NSInteger *)count {
    if (count) *count = static_cast<NSInteger>(_items.size());
    return _items.empty() ? nullptr : _items.data();
}

- (const DSLMediaState *_Nullable)mediaStatesWithCount:(NSInteger *)count {
    if (count) *count = static_cast<NSInteger>(_media.size());
    return _media.empty() ? nullptr : _media.data();
}

- (NSString *)stringAtIndex:(int32_t)index {
    if (index < 0 || index >= static_cast<int32_t>(_strings.count)) return @"";
    return _strings[static_cast<NSUInteger>(index)];
}

- (NSArray<DSLMediaCommand *> *)takeMediaCommands {
    std::vector<diesel::MediaCommand> cmds = _vm->takeMediaCommands();
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:cmds.size()];
    for (const auto &c : cmds) [out addObject:[[DSLMediaCommand alloc] initWithCommand:c]];
    return out;
}

- (void)reportMedia:(uint32_t)mediaId movie:(BOOL)movie playing:(BOOL)playing finished:(BOOL)finished
         positionMs:(double)positionMs durationMs:(double)durationMs amplitude:(float)amplitude pulse:(float)pulse {
    _vm->reportMedia(mediaId, movie, playing, finished, positionMs, durationMs, amplitude, pulse);
}

- (DSLMessageBox *)takeMessageBox {
    diesel::MessageBoxRequest req;
    if (!_vm->takeMessageBox(req)) return nil;
    return [[DSLMessageBox alloc] initWithRequest:req];
}

- (void)answerMessageBox:(uint32_t)token result:(NSInteger)result {
    _vm->answerMessageBox(token, static_cast<int>(result));
}

- (NSArray<DSLLogLine *> *)takeLogs {
    std::vector<diesel::LogLine> lines = _vm->takeLogs();
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:lines.size()];
    for (const auto &l : lines) [out addObject:[[DSLLogLine alloc] initWithLevel:l.level text:ToNS(l.text)]];
    return out;
}

- (BOOL)invokeCloseCallback {
    return _vm->invokeCloseCallback();
}

- (NSInteger)screenWidth {
    return _vm->screenWidth();
}

- (NSInteger)screenHeight {
    return _vm->screenHeight();
}

- (NSString *)windowTitle {
    return ToNS(_vm->windowTitle());
}

- (NSString *)gameHash {
    NSString *fallback = _archiveObject.path.lastPathComponent ?: @"game.pak";
    return ToNS(diesel::DieselVM::gameHash(_vm->settings(), ToStd(fallback)));
}

- (NSString *)lastError {
    return ToNS(_vm->lastError());
}

- (BOOL)rebootRequested {
    return _vm->rebootRequested();
}

- (BOOL)exitRequested {
    return _vm->exitRequested();
}

- (double)scriptMs {
    return _vm->stats().scriptMs;
}

- (double)maxScriptMs {
    return _vm->stats().maxScriptMs;
}

- (NSInteger)objectCount {
    return static_cast<NSInteger>(_vm->stats().objects);
}

- (NSInteger)taskCount {
    return static_cast<NSInteger>(_vm->stats().tasks);
}

- (NSInteger)fontCount {
    return static_cast<NSInteger>(_vm->fonts().size());
}

- (NSDictionary<NSString *, NSString *> *)fonts {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (const auto &kv : _vm->fonts()) out[ToNS(kv.first)] = ToNS(kv.second);
    return out;
}

@end

// ------------------------------------------------------------------ vorbis

@implementation DSLVorbisDecoder {
    DieselVorbis *_decoder;
}

- (instancetype)initWithData:(NSData *)data {
    if ((self = [super init])) {
        if (data.length == 0 || data.length > INT_MAX) return nil;
        _decoder = dv_open_memory(static_cast<const unsigned char *>(data.bytes), static_cast<int>(data.length));
        if (!_decoder) return nil;
    }
    return self;
}

- (void)dealloc {
    dv_close(_decoder);
}

- (NSInteger)channels {
    return dv_channels(_decoder);
}

- (double)sampleRate {
    return dv_sample_rate(_decoder);
}

- (int64_t)totalFrames {
    return dv_total_frames(_decoder);
}

- (int64_t)loopStart {
    return dv_loop_start(_decoder);
}

- (int64_t)loopLength {
    return dv_loop_length(_decoder);
}

- (int64_t)position {
    return dv_tell(_decoder);
}

- (BOOL)seekToFrame:(int64_t)frame {
    return dv_seek(_decoder, frame) != 0;
}

- (void)setLoopCount:(int32_t)count startMs:(int32_t)startMs endMs:(int32_t)endMs {
    dv_set_loop(_decoder, count, startMs, endMs);
}

- (AVAudioPCMBuffer *)readBufferWithFrames:(AVAudioFrameCount)frames format:(AVAudioFormat *)format
                                   looping:(BOOL)looping rms:(float *)rms {
    if (frames == 0 || format.commonFormat != AVAudioPCMFormatFloat32 || format.isInterleaved) return nil;
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
    if (!buffer) return nil;
    NSInteger outChannels = format.channelCount;
    NSInteger srcChannels = dv_channels(_decoder);
    if (outChannels <= 0 || srcChannels <= 0) return nil;
    float *const *dest = buffer.floatChannelData;
    auto readPCM = looping ? dv_read_looped : dv_read;
    int got;
    if (srcChannels == outChannels) {
        got = readPCM(_decoder, dest, static_cast<int>(outChannels), static_cast<int>(frames));
    } else {
        // Decode the first min(src, out) channels, then copy the last decoded one into the rest
        // (mono -> stereo duplicates; extra source channels are dropped by stb_vorbis).
        NSInteger n = MIN(srcChannels, outChannels);
        got = readPCM(_decoder, dest, static_cast<int>(n), static_cast<int>(frames));
        for (NSInteger c = n; c < outChannels && got > 0; ++c) std::memcpy(dest[c], dest[n - 1], sizeof(float) * static_cast<size_t>(got));
    }
    if (got <= 0) return nil;
    buffer.frameLength = static_cast<AVAudioFrameCount>(got);
    if (rms) {
        double sum = 0;
        for (int i = 0; i < got; ++i) sum += static_cast<double>(dest[0][i]) * dest[0][i];
        *rms = static_cast<float>(std::sqrt(sum / got));
    }
    return buffer;
}

@end
