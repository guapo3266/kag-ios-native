# Diesel engine (Squirrel 2.2.4) — DieselCore

The app runs two engines. The first 8 bytes of a `.pak` choose the engine:

| Magic | Engine | Runtime |
| --- | --- | --- |
| `KAGPAK01` | KAG | `Sources/KAGCore` (Swift) + `App/*.swift` |
| `SQPAK01\0` | Diesel | `Sources/DieselCore` (C++17 static library) + `App/Diesel/` |

Neither engine's code nor its saves touch the other's. KAG keeps `SaveStore` as it was. Diesel
saves go to `Application Support/DieselSaves/<gameHash>/`, where `gameHash` is derived from
`WINDOW_NAME` + `SAVE_PATH` in `setting.ini`.

## Packing a Diesel game (`SQPAK01`)

```
python3 tools/pack_diesel_assets.py --game-dir <game folder> --npk-key <64 hex chars> -o game.pak --trim
python3 tools/pack_diesel_assets.py --loose-dir <unpacked folder> -o game.pak --trim
python3 tools/verify_sqpak.py game.pak
python3 tools/verify_sqpak.py game.pak --check-payloads
```

* **NPK3 archives** (`--game-dir`): AES-256-CBC (the IV is in each archive header), segments that
  are stored, zstd, zlib or raw deflate, and a per-file SHA-256 check. The key is only accepted
  through `--npk-key` or the `DIESEL_NPK_KEY` environment variable and is never stored anywhere.
  Mount order: unknown top-level archives in alphabetical order, then the known base order,
  then `patch/*.npk` in alphabetical order. Later archives override earlier ones.
* **AES backends**, fastest first: `cryptography`, `pycryptodome`, Windows `bcrypt.dll`, macOS
  CommonCrypto, then pure Python. Each backend is checked against a probe before it is used.
  `--aes-backend` forces one.
* **Images**: the real format is sniffed from the magic bytes (PNG, WebP, JPEG, BMP, DDS), whatever
  the extension says, and stored as `realFormat`. `--trim` crops transparent borders from PNG and
  lossless WebP and records `origW/origH/cropX/cropY/cropW/cropH`, so the engine still sees the
  original size. Identical payloads are stored once (SHA-256).
* **Scripts**: `.nut` files are copied byte for byte. That covers source text and `SCRP` bytecode.
* **Video**: transcoded to H.264/AAC MP4 with faststart through ffmpeg (`DIESEL_FFMPEG`,
  `KAG_FFMPEG`, `PATH` or `imageio-ffmpeg`). The original name stays as an alias of the `.mp4`
  entry. `--no-video-transcode` keeps the originals.
* **Audio**: `.ogg` is copied byte for byte, since iOS decodes it with stb_vorbis.
  `--transcode-audio` turns other formats into AAC.
* **Shaders**: compiled Direct3D shaders (`.cso`) are left out. The iOS renderer implements its
  effects natively.
* **Container**: 32-byte header `<8sIIQQ>` (`SQPAK01\0`, version, entry count, TOC offset, TOC length),
  payloads aligned to 64 bytes, JSON TOC. The TOC has one entry per normalised key (lower case,
  `/` separators), plus a `game` block taken from `setting.ini`.
* **Optional image validation** with `--check-payloads` compares PNG, WebP, JPEG, BMP and DDS
  header dimensions to the stored crop and streams the CRC of each PNG chunk. Duplicate
  payloads are read once. JSON includes `imagePayloadsChecked`. Audio, video and compressed
  pixel streams are not decoded by this check.

## Runtime

`DieselVM` owns one Squirrel 2.2.4 VM. Integers and floats are 32-bit, even on arm64, because of
the bytecode (see `ThirdParty/squirrel/DIESEL_PATCHES.md`). On boot it:

1. reads `setting.ini` (`[Init] SCREEN_WIDTH/SCREEN_HEIGHT/WINDOW_NAME/CODE_PAGE`,
   `[App] VERSION/SAVE_PATH`, fonts),
2. registers the globals and the `SQ*` classes, and runs the script prelude,
3. runs `media/script/main.nut`, as source or as `SCRP` bytecode.

Each frame, `tick(seconds)` does the following:

* It wakes the cooperative tasks: threads created by `SQApp.callTask`/`SQProcess`, which give
  way with `Suspend()`.
* It advances actions, fades and typing.
* It builds the display list.
* It queues media commands for the iOS layer.

`dt` is capped at `maxFrameMs` (100 ms) so that a stall does not make everything jump.

### Globals

`Import`, `IncludeFile`, `PreCompile`, `Suspend`, `CountTextLength` (RUBY markup aware),
`TokenizeText`, `CompareSqObject`, `RandomI`, `RandomF`, `GetScreenWidth`, `GetScreenHeight`,
`GetSavePathRoot`, `SetSavePathRoot`, `GetTempPathRoot`, `FileCopy`, `FileMove`, `FileDelete`,
`SystemCall` (passed to the host and logged; iOS runs nothing), `RebootRequest`, `IsEcoMode`, `GetClearFlag`, `SetClearTrue`,
`ResetNGCode`, plus the serializer below.

Every path a script uses resolves inside the archive (read-only), or inside the game's save or
temporary folder (read-write). Paths that try to climb out (`..`, absolute paths) are rejected.
The one exception is an absolute path whose last two folders are those of the current save or
temporary folder: scripts keep the absolute save folder in a global that travels inside every
save, and iOS gives the app's data container a new path when the app is reinstalled or updated,
so after loading an older save that path is rebased onto the current folder instead of failing.

### Classes

| Class | Highlights |
| --- | --- |
| `SQObjectBase` | lock, disused, priority, erase, hidable, time scale, object id |
| `SQRendererBase` | position/size/pivot (`setPivot` pixels, `setCenter` normalized origin), weak transform hierarchy (`link`), `move`/`move3D`/`fade`/`scale`/`rotate` with 60-curve Diesel tempo easing, 3D Bézier and spline paths, `shake`/`randomShake` (interpolated amplitude and frequency), `scroll`, colour and blend mode, motion-trail blur (`setBlur`), radial and directional blur, colour balance, hue, saturation, brightness, glow, level, negative, monochrome (YCbCr `Cb`/`Cr`), sepia, depth-of-field shading blur (`setShadingParameter`/`setShadingPower`), radial ripple, rotated raster scroll, lens distortion (center and radius), 4-corner `moveVertex`, clickable areas (`isOver`/`isDown`/`isUp`/`hitTest`) |
| `SQSprite` | `create`, `createSubresource`, `createColor`, `createScreen` (snapshot), `createMovie` (playback, `seek`, volume fades, sound-group ducking), `setCamera`/`getCameraScale`, rule transitions (`transition`, vague, reverse), masks, displacement maps, split-face actions |
| `SQSpriteMask`, `SQSpriteRenderTarget` | mask texture and offscreen sprite group (or live screen capture when created with a truthy third argument). Every native object stores the logical name passed to its constructor (`getName()`). Assign any renderer (`SQSprite`, `SQText`, `SQParticle`, nested `SQSpriteRenderTarget`) to a group with `setSurface(nameOrGroup)` or `setCaptureTarget(nameOrGroup)`, and detach it with `"null"` or `null`. `setMask`, `setDisplacementMap` and `setCopyTarget` also resolve logical object names. |
| `SQText` | fields, fonts and sizes, ruby text (`[base|ruby]` markup), shadows, typing (speed, min/max time, threshold), per-character and per-ruby actions, character rectangles |
| `SQSound`, `SQSound3D` | load, play, stop, pause, `seek` (ms), volume/pan/frequency with fades and timers, finite and segmented loop (`setLoop(count, startMs, endMs)` plus `LOOPSTART`/`LOOPLENGTH` tags), echo, reverb presets, amplitude and pulse, priority-based sound-group ducking and type volumes |
| `SQSoundDevice` | master volume, type volume and group volume (with fades) |
| `SQFile` | sandboxed reads and writes of strings, integers and floats, with code-page conversion. `readString(line)`: `false` or `0` reads a NUL-terminated string, an integer above 1 reads that many bytes, anything else (no argument, `null`, `1`, `true`) reads one line; every mode returns null at the end of the file, which is what loops such as "read until null" wait for |
| `SQAction1D` | key-framed value animation (ranges, Bézier, loop) |
| `SQApp` | time, frame rate, touches, mouse, keys, gamepad count, textures, fonts, mounts, sound groups, files, window title, cursor, screen fades, tasks (`callTask`, `isTaskAlive`, `killTask`), close callback, `exit`, `showMessageBox` (shown as a native dialog; the script waits for the answer), system configuration |
| `SQProcess` | runs a function as a task (`setFunction` releases the previous one) |
| `SQDisplacementMap`, `SQShadeMask` | texture holders with strength and threshold |
| `SQParticle` | simple emitter (`isActive`, plus its legacy spelling `isActivle`) |
| `SQCamera`, `SQScene` | perspective 3D camera (`create`, `move3D`, `getMove`, `calcScreenSize`, `getFov`, `setSceneCamera`, timeline/move timers) plus 2D zoom/rotation |
| `SQDes` | development helper of the reference runtime, answered as a normal run: no dropped file (`getLatestDroppedFileName`/`getDroppedFileName` return `""`, `isDroppedFile` false), `getRunStates()` returns 1 (running), `printLogWarning`/`printLogError` write the text to the log as a warning or an error, and `reset`, `setRunFileName` and `setLatestDroppedFileName` do nothing |
| `SQSprite3D`, `SQModel`, `SQModelCharacter`, `SQBone`, `SQPhysics`, `SQRigidBody`, `SQJoint`, `SQPointLight`, `SQNull3D`, `SQLine` | stubs: every method returns null, and each one is logged once |

An unknown method on any of these classes logs a warning once and returns null, so scripts keep
running.

`SQApp.getPlatformName()` returns `"Windows"`, the desktop name of the reference runtime. Script
frameworks key pointer semantics on it: under any other name their buttons keep gamepad focus
once hovered, so a button the player touched would stay in its hover image. Touch input here
drives the mouse pointer, so the desktop name is the right one.

#### Paths, transitions and text tags

* Bézier paths (`setBezier` points after `beginBezier`, or a framework's Bézier move): up to four
  points form one curve of that degree. Longer paths are consecutive cubic segments of four
  points, each one starting where the previous one ends (frameworks repeat the joint point), and
  each segment takes an equal share of the time. A last lone point is reached in a straight line.
* `transition(src, dst, rate, rule, time, tempo)`: a time of 0 or less jumps to the end alpha and
  leaves the sprite's own alpha alone. With a rule image, a transition towards a lower alpha runs
  the rule reversed.
* `setColor(r, g, b)` without a time sets the colour at once; `stopAction()` jumps every running
  action to its end; `fadeinScreen(time)` keeps the colour of the screen fade.
* Text markup: `<I>` ... `</I>` draws italic (the font's italic face, or an oblique slant when it
  has none) and `<center>` centres each line in the text field.

#### Text typing (`SQText`)

The native units are those the reference runtime uses; frameworks usually convert their own
settings before calling (a 0..1000 text speed and millisecond times multiplied by 0.001):

* `setTypingSpeed(s)`: 0..1, 0 prints instantly. Mid-sweep, the elapsed time is rescaled so the
  sweep keeps its progress.
* `setMinTypingTime(t)` / `setMaxTypingTime(t)`: seconds a character takes to fade in at full
  and at zero speed (defaults 0.02 and 0.8). Each maps to an alpha rate per 1/60 s frame,
  `R(t) = 255 / (60 t)`; the getters return the same seconds.
* The rate at speed `s` is `Rmax + (Rmin - Rmax) * (1 - s)^4`.
* `print(text)` appends to the current text (`clear()` empties it) and starts a sweep over the new
  characters: character `k` of the call starts at alpha `-48 k` (line breaks count), so the sweep
  must raise the alpha by `A = 255 + 48 (n - 1)`. It lasts `D = trunc(16 A / R)` ms and is linear.
  Characters already shown keep their alpha.
* `setTypingThreshold(t)`: stored as `trunc(t * 255)`. With a threshold, whole characters appear
  once their alpha reaches it instead of fading in.
* `beginType(flag)` only gates the sweep; `isTyping()` is true while it runs. `pushAll()` shows
  every character at once and the sweep reports its end on the next frame, so one tap completes
  the line and the next one advances. `resetType()` types the current text again.
* `getTotalTime()` and `getDurationTime()` both return `D` (the reference runtime answers both
  with the total), `getRemainTime()` returns `D - elapsed`, and `getTypingTimer()` /
  `setTypingTimer(ms)` read and restore the elapsed time (saves use them). `getTypingAlphaRange()`
  returns `A / 255`.
* Saves from before this model, which have no `typingModel` marker, load with their text fully
  shown and the default typing times.

### Serializer (`SerializeRootTable` / `DeserializeRootTable`)

`SerializeRootTable(fileKey, table, filter1, filter2)` writes a binary file into the save folder.
`DeserializeRootTable` reads it back into a table. `CreateReferenceTable` and `ClearReferenceTable`
keep object identity across several files.

Every file the engine writes in the save folder (these saves, `SQFile` and the system configuration)
goes through `writeFileSafely` (`FileUtil.h`): the data goes to a `.tmp` file next to it, which
replaces the real one only when every byte was written. If the write fails, for example because the
device is full, the previous file stays as it was; `SQFile` also logs an error. `SQFile` writes on
`close()`, and only if something was written.

Saving runs on the main thread, and games save on every scene change, so its cost shows as dropped
frames. The writer walks the object graph once: paths are shared nodes instead of one string per
object, and records go straight into the output buffer. The bytes depend only on the state: saving
the same state twice gives the same file.

The binary format has four sections. Each one starts with a 4-byte tag, a NUL and a `u32` length:

| Section | Contents |
| --- | --- |
| `ROOT` | magic `DSV1`, version, object count, root value |
| `INSC` | classes used by instances, by path from the root table |
| `REFT` | the object table: one tagged record per object, as listed below |
| `INSR` | results of the instances' `serialize()` hooks |

The tags in `REFT` are:

* `STRI`: strings.
* `TABL`, and `TABI` (a table reached by a path from the root).
* `ARRY`: arrays.
* `NTCI`: native closures, matched by their C function.
* `CLSI`: classes.
* `INST` and `INSI`: instances.
* `INRE`: instance references.
* `WEKI`: weak references.
* `FUNC`, `FNCI` and `FNCS`: function prototypes. `FUNC` copies the bytecode, `FNCI` reaches a
  prototype through a live closure, and `FNCS` names a prototype of a script file by archive key and
  nested function index (a fresh VM loads the script from the archive, without running it, to find it).
* `CLOS` and `CLOP`: closures and their free variables. `CLOP` also records the path where the
  closure lives (a root function or a class method). On load, the live function at that path is
  reused only if its bytecode matches the saved one; otherwise the closure is rebuilt from its
  prototype. Scenes redefine root functions (`Import` runs the script again, so `::main` changes),
  and a rebooted game has not imported every scene yet, so a path alone can name the wrong code.
  Version 1 files used `CLOI` (path only) and still load.
* `THRD` and `THRI`: threads, including suspended ones with their stack, call frames and traps.

Instances in the ignore list of `CreateReferenceTable(orderCallback, ignore)` are written as
`INRE` and linked again to the live object at the same path when loading. Transient ones, such as
the process performing the save, no longer exist at that point: they come back as null, which is
what the save asked for (frameworks purge those entries afterwards), and the load logs them as
information rather than as a warning. A missing path for a native closure, closure or thread is
still a warning.

After the hooks run, each restored instance whose `m_LastActionInfo.transition` table has no
`transition_timer` gets one: the elapsed time of the transition restored on its `m_Sprite`
(0 without a sprite). Frameworks replay the last action from that table after a load and read the
field, which the reference runtime fills from its own reset callbacks.

Values are written as a `u8` kind (null, i32, f32, bool, ref) followed by the payload. On load,
threads are created first. Native closures are matched by their C function, because Squirrel
re-registers its base library every time a thread is created. The format version is 2; files of
version 1 still load. Each save and load writes its object count and duration to the log, and an
invalid thread record says which call frame failed.

## iOS layer (`App/Diesel/`)

| File | Role |
| --- | --- |
| `DieselBridge.h/.mm` | Objective-C++ face of DieselCore: archive, engine, display list as C structs, media commands, message boxes, Vorbis decoder |
| `DieselStageView.swift` | `DieselScene` (fixed canvas, aspect-fit, 60 FPS), `DieselRenderer` (one reused `SKSpriteNode` per drawable), texture cache (ImageIO, trimmed images, LRU of about 128 MB, large images decoded in the background two at a time, save thumbnails re-checked on disk at most twice a second), effects shader, touch input |
| `DieselText.swift` | fonts from the archive (CoreText), glyph metrics for the engine, glyph textures |
| `DieselSession.swift` | Owns the engine, the menu actions and the log: every DieselCore message (info, warnings, errors) goes to `Documents/DieselLogs/<game>-<hash>.txt`, visible in the Files app and shared from the game's controls, rotated at 2 MB |
| `DieselAudioManager.swift` | `AVAudioEngine`. Each sound runs player → varispeed (pitch) → [delay (echo) → reverb, attached when first needed] → its own mixer (volume, pan) → main mixer, always in stereo. Ogg is streamed through stb_vorbis with seamless loop points; the RMS level and the lip-sync pulse (RMS on the 16-bit scale, 0..32767) are reported back to the engine. The whole graph is rebuilt when iOS resets its media services. |
| `Logic/DieselAudioGate.swift` | Pure rules for when audio may play (background, interruptions, waiting for the player) and when to reclaim the audio session; also built as the `DieselAppLogic` package target for tests |
| `DieselMovieManager.swift` | `AVPlayer` + `AVAssetResourceLoaderDelegate` (scheme `sqpak://`) reading byte ranges straight from the archive, drawn with `SKVideoNode`. Playback goes through the node's own `play()` / `pause()` (a node whose player was started directly keeps showing the same frame), and once per frame the player is brought back to the state the script asked for, in case SpriteKit paused or started it. Seeks wait until the item is ready and land exactly; a looping movie plays again once its seek back to the start completes; a movie that fails is reported finished. Movies hold while the native menu or a dialog is open, during interruptions and when the headphones are unplugged. |
| `DieselSession.swift` | owns the engine and the managers, pumps one frame per scene update, reports performance |
| `DieselContainerView.swift` | SwiftUI screen: native controls, script message boxes, performance overlay |

### Blend modes and the effects shader

| `BLEND_MODE` | Drawn as |
| --- | --- |
| 0 disable | the source replaces the destination |
| 1 normal | alpha blending |
| 2 add, 3 sub | additive and subtractive |
| 4 multiply | multiply weighted by the source alpha (transparent pixels leave the destination as is) |
| 5 screen | screen |
| 6 overlay | approximated: a sprite cannot read the colour below it, so the shader outputs the colour around neutral grey and draws it as 2 × source × destination. Exact for the darker half of the destination; brighter areas take the tint more strongly than a true overlay |

Other values draw as normal, except a few extended ones that map to the nearest of the above.

Effects run in one SpriteKit shader whose variants declare only the per-node attributes they use,
at most 12 `vec4` (a GPU limit on what reaches the fragment shader). Every effect is computed
over the drawable's whole source rectangle, so trimmed images and cropped sources keep their
centres and amplitudes. The linear colour effects (hue in turns, saturation, monochrome, sepia,
negative, balance, brightness, shading tint, glow) are folded into one colour matrix. Ripple and
raster amplitudes are in source pixels. If a drawable asks for more effects than fit, lens,
radial and directional blur and colour level are dropped first, then the waves, and the log says
so once. Shaders are cached by variant and texture, least recently used out first.

Masks: a mask sprite (`setMask` with an `SQSpriteMask`) masks in screen space. The masked
drawable samples the mask through both transforms (its own and the mask sprite's position,
pivot, scale and rotation), so a tint the size of the screen shows only where the mask lies.
Outside the mask nothing shows. `setDiffuseOnly(true)` uses the mask image's alpha as the
silhouette (stencils of character images); otherwise its luminance. The mask sprite's alpha
scales the result, and a hidden mask sprite hides what it masks. Solid colour fills run the same
shader when they are masked, in a rule transition or have colour effects.

Gestures:

* One finger positions the cursor for a frame before pressing at the initial location. This
  lets hover-driven sliders acquire focus. Moves coalesce per frame while dragging. Single-finger
  input drives the mouse pointer channel without emitting duplicate touch contacts so scripts
  checking both `isMouseDownL` and `isTouchUp` advance once per tap.
* A stationary two-finger tap sends a right click after both fingers lift. Vertical motion
  with two fingers sends one wheel step per 22 view points (up 6, down 5, idle 4) from the
  first frame, in both directions, and never opens the menu. Once scrolling starts, changing
  direction keeps scrolling; a vertical pinch is not a scroll. Neither gesture forwards a left
  release.
* A one-finger downward swipe from the top fifth (90 points) opens the native controls, as does the
  ☰ button in the letterbox margin. The game waits while they are open.
* The controls are icons in the black bar beside the game, on the side without the notch or the
  Dynamic Island, or under it when the bar is there (iPad). On a screen without bars they appear over
  the edge of the game, and a handle at the top centre shows for five seconds when the game starts.
* The history control sends one wheel step up, as a two-finger drag does.

Text layout measures Latin words across inline colour tags before wrapping. Explicit
breaks, glyph indices, ruby groups and CJK line rules are preserved. A word wider than
the entire field wraps by character. CoreText rasterizes the ink bounds with a pixel of
padding independently of the logical advance and baseline.

A memory warning evicts unused images, glyphs, inactive screen captures and audio preloads.
Audio pauses during interruptions and backgrounding. A route or graph change rebuilds
scheduled buffers from the last completed chunk. Script-paused voices stay paused.
After headphones disconnect or iOS withholds automatic resumption, use “Reanudar audio”.
iOS does not always end an interruption (for example, another app kept playing while the
game was away). So `DieselAudioGate` (`App/Diesel/Logic/`, tested by `swift test`) also
reactivates the session in four cases:

* when the app returns to the foreground or becomes active;
* on “Reanudar audio”;
* when “Silencio” is turned off;
* every 1.5 s at most while a sound waits to play.

A call that still holds the audio makes activation fail, and the interruption stays.

### Screen captures and render targets

`createScreen()` (and `SQSpriteRenderTarget.create(w, h, 1)`) captures the canvas of the previous
frame while active (`capture == true`) and freezes once `stop()` / `setCapture(false)` is called
(`play()` resumes live capture). The renderer hides nodes at or above the screen sprite in
(priority, z, object id) order and restores visibility after capture. The same cutoff applies to an
immediate `saveImage` before the next tick. Sandbox images are checked against file identity,
modification time and size. Replacing a texture refreshes the displayed node even if the path and
source rectangle stay the same.

Children of a render target draw in its local pixel coordinates. The resulting texture
is blended, transformed and filtered once in its parent. Groups can nest and `setCopyTarget` lets
one render target draw another group's children. A save containing the group, copy target, mask
and children reconnects all restored object IDs cleanly.

A named render target or screen capture is also a picture: `sprite.create("suf://<name>")` shows
whatever that surface shows, live and at its size, without taking another capture. The link is saved.
If the surface is deleted, a screen capture leaves its last picture. An unknown name fails like a
missing image: `create` returns -1 and the log says so.

"imagen no encontrada" in the log therefore means one of two things: the game names a picture its
own archive does not have, or a script uses a way of naming pictures the engine does not know yet.
The shader supports nine-sample Gaussian/shading blur, radial and directional blur (clockwise degrees), centered radial lens distortion, centered radial ripple, rotated raster scroll, YCbCr-tinted monochrome, and red/green displacement in source pixels. Transparent map areas have zero displacement. Cropped maps retain their original position. Four-corner `moveVertex` distortion uses SpriteKit's `SKWarpGeometryGrid`, and multi-argument `setBlur` renders decaying afterimage trails. Periodic garbage collection between ticks reclaims unreachable cyclic script wrappers without leaking native objects.

### Audio and reset

Sound saves include source, volume envelope, pending stop, type, group membership,
loop flag, playback position and pause state. Active sounds queue load, play, optional
seek and optional pause. The mixer applies current master, type and group settings before
scheduling buffers. Loop boundaries come from the reopened Vorbis stream. Positions use
the last completed buffer, so replay can include part of one chunk. Older saves without
position information start at the beginning.

Stream loads restore a root script instance in place when a scheduler task still uses it
as `this` and the saved key and class match. This keeps reset requests visible to the
running task, including when loading older saves.

Script-managed scene resets can stay inside the current VM. `RebootRequest` replaces it
on the main thread before presenting pending media or dialogs. Native restart and exit
clear contacts, scheduled audio, video players, alerts and cached images. Pending decodes
and callbacks from an earlier run cannot repopulate the new scene. Saves stay on disk.

The `PAKBootstrapView` library looks for `.pak` files in these places:

* the app bundle;
* `Documents/` (File Sharing);
* `Application Support/KAGGame/`;
* files linked from the Files app.

If it finds a single game, it starts that game at once. If it finds several, `LibraryView` shows them
as covers, the last one played first. Leaving a game returns there. A file copied to `Documents/`
while the library is open appears by itself once its size stops changing. "Abrir carpeta", in the `+`
menu, shows `Documents/` in the Files app: a game moved there from the same device does not take the
space twice.

A linked file is only forgotten when the player removes it (`App/LibraryLogic/PakLinks.swift`). While
it cannot be read, its place in the library shows a folder icon. A tap looks for the file again and,
if it is still away, asks for it.

The cover of a game is the last scene the player saw. It is taken when they leave the game or the app
(`GameCovers.swift`, `Application Support/Covers/`), unless the screen is black at that moment. The
title is the one the game gives itself.

A game that has not been played yet is asked for both once the library is on screen. The title comes
from `WINDOW_NAME` (Diesel) or `System.title` (KAG). The cover is the full-screen image named `title`,
or else the first one inside a folder with that name. Later ones are never used, because some games
change their title screen as the story goes on. Without such an image, the title fills the cover.

## Tests

```
python3 -m unittest discover -s tools/tests          # packers, AES, NPK3, SQPAK01 verifier
python3 tools/pack_diesel_assets.py --loose-dir fixtures/demo-diesel -o /tmp/demo-diesel.pak --trim
DIESEL_TEST_PAK=/tmp/demo-diesel.pak python3 tools/run_dieselcore_tests.py   # g++ or clang++ (CXX=...)
```

`fixtures/demo-diesel/` is a small original game that exercises `Import`, `IncludeFile`, `SCRP`
bytecode (built from `fixtures/demo-diesel-src/`), trimmed PNG, WebP disguised as PNG, ruby text,
`SQAction1D`, `SQFile`, message boxes and a save/load round trip.
