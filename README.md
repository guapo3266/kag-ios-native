# KAG Native iOS

Native iOS 16+ runtime for TyranoScript v5 / KAG3 visual novels (SpriteKit + JavaScriptCore +
AVFoundation + SwiftUI, no web view) and the offline `KAGPAK01` asset compiler.
The full contract is in [`docs/ENGINE_COMPATIBILITY_SPEC.md`](docs/ENGINE_COMPATIBILITY_SPEC.md).

## Layout

| Path | Contents |
| --- | --- |
| `tools/pack_assets.py` | Asset compiler: patch overlay, UTF-8/CP1252/CP932 normalisation, `--translate-es`, lossless alpha trimming, ffmpeg transcoding, `KAGPAK01` writer |
| `tools/verify_pak.py` | Independent container verifier (header, TOC, UTF-8 text, pixel-exact PNG reconstruction, dictionary invariants) |
| `tools/tests/` | Python unit tests (`python3 -m unittest discover -s tools/tests`) |
| `Sources/KAGCore/` | Platform-neutral engine: PAK reader, `Config.tjs`, KAG parser, TyranoTranslate port, JavaScriptCore bridge, VM, saves |
| `Tests/KAGCoreTests/` | `swift test` suite (parser quirks, CP1252 patch, translation, `%param`/`&expr`/`TG.stat`, sleepgame, save/load) |
| `App/` | SwiftUI app: SpriteKit stage, touch gestures, save/load, backlog, dialogs, `[edit]` input bar, audio/video |
| `tools/pack_diesel_assets.py` | Diesel packer: NPK3 reader (AES-256-CBC key only through `--npk-key`), loose folders, image sniffing and trimming, video to H.264 MP4, `SQPAK01` writer |
| `tools/verify_sqpak.py` | `SQPAK01` verifier (header, TOC, alignment, ranges, `SCRP` bytecode, image magic, crop bounds) |
| `tools/run_dieselcore_tests.py` | Builds and runs the DieselCore C++ suite with g++ or clang++ |
| `Sources/DieselCore/` | Diesel engine in C++17: Squirrel 2.2.4 (32-bit bytecode), `setting.ini`, `SQ*` classes, tasks, serializer, Vorbis |
| `Tests/DieselCoreTests/` | C++ tests (bytecode, serializer, tasks, display list, audio state, sandbox, demo pak end to end) |
| `App/Diesel/` | Diesel iOS layer: ObjC++ bridge, SpriteKit stage and effects, AVAudioEngine audio, movies from the pak, native menu |
| `docs/DIESEL_ENGINE_API.md` | Diesel engine reference: packing, runtime, serializer format, iOS layer |
| `project.yml` | XcodeGen spec producing `KAGNativeiOS.xcodeproj` (used by `codemagic.yaml`) |

## Packing a game

```bash
python3 -m pip install -r tools/requirements.txt
python3 tools/pack_assets.py --app-dir path/to/resources/app --patch-zip patch.zip --translate-es --output assets.pak
python3 tools/verify_pak.py assets.pak --app-dir path/to/resources/app --patch-zip patch.zip
```

* `--translate-es` caches translations in `.translation_cache.json` (resumable) and never touches the
  `branch`, `eval` or `script` dictionary sections (their string literals take part in comparisons).
  During long runs, completed batches are checkpointed every five seconds as results arrive,
  and again on exit. A forced termination can lose results since the last checkpoint.
  Without network access entries fall back to `en-US`.
* Inside tags only the human text of `tx1`, `tx2`, `tx`, `text` and `hint` attributes is translated
  (`[tx_img tx1='Name:' ]`, `&'Label '` string literals); `%params`, JavaScript paths, file names,
  colours and numbers stay byte-identical, as does the `reduce.tagToString` spacing. The `graphic`
  and `hint` sections (button tooltips) are translated too, and `es-419` values identical to `en-US`
  are refreshed. Caches written by older versions drop their untranslated identity entries once.
* Install `ffmpeg` to convert `.ogg` to `.m4a` (AAC 160k) and `.webm` to `.mp4` (H.264). Without it the
  original files are stored and a warning is printed.

## Packing a Diesel game

```bash
python3 tools/pack_diesel_assets.py --game-dir path/to/game --npk-key <64 hex chars> --trim -o game.pak
python3 tools/pack_diesel_assets.py --loose-dir fixtures/demo-diesel --trim -o demo-diesel.pak
python3 tools/verify_sqpak.py game.pak
```

The NPK3 key is only read from `--npk-key` or `DIESEL_NPK_KEY`; it is never stored. The app picks the
engine from the first 8 bytes of each `.pak` (`KAGPAK01` or `SQPAK01`) and shows a library when more
than one game is installed. See [docs/DIESEL_ENGINE_API.md](docs/DIESEL_ENGINE_API.md).

## Building the app

```bash
swift test
xcodegen generate
xcodebuild build -project KAGNativeiOS.xcodeproj -scheme KAGNativeiOS -configuration Release -sdk iphoneos
```

Put `assets.pak` in `App/Resources/` to bundle it. Otherwise the app starts with an import screen
(Files app, copy or link in place) and also picks up `assets.pak` copied into its Documents folder
through Finder file sharing. When both an imported copy and a Documents copy exist, the most recently
written or placed one is used. Leaving a game returns to the library.

### Inside LiveContainer

`App/LCAppInfo.plist` holds the settings LiveContainer gives the app the first time it is installed
there: landscape lock, no multitasking window and the fix for the file picker. iOS does not read it.
Keep it as a private app. The folder of a shared app cannot be seen in Files.

## Diesel diagnostics

Diesel games write every engine message (warnings such as unknown script methods or missing images,
save and load timings, errors) to `Documents/DieselLogs/<game>-<hash>.txt`. The file is visible in
the Files app and can be shared from the game's controls (`…`). Its first line, like the meter in the
same place, names the build.

## Measuring performance

Use a three-finger tap in the game to open the performance overlay. Since build `rendimiento-4`,
`Actualizaciones de escena evitadas` counts redundant layer refreshes skipped since the last tap.
Compare the longest frame and main-thread time on the same device, scene and save slot. The app
enables `KAGRuntimeVM.Options.coalesceStageUpdates` for SpriteKit. The default for custom drivers
preserves individual events.

To time the offline packer and verifier, run the following commands with Pillow installed.
The first uses the unmodified demo. The second adds identical sprites in a temporary directory
to measure how much work deduplication saves. Both check trimmed pixels and report median times.

```bash
python3 tools/benchmark_assets.py --rounds 7
python3 tools/benchmark_assets.py --copies 64 --rounds 3
```

## Landscape controls

Gameplay keeps the game's aspect ratio inside the available safe area. The native menu button
uses the side margin when it fits. At normal text sizes the menu shows three columns on an
iPhone 12 in landscape. With larger text or less room it switches to fewer columns and scrolls.
The menu button follows `[showmenubutton]` and `[hidemenubutton]`. The swipe shortcut is independent.

Small scene controls get a 44-point touch target without scaling their artwork. A direct hit
takes priority over a neighbouring control's padding. Between controls the nearest edge wins.
The same rule applies when releasing a long press.

### Gestures

* Tap to advance the text, finish the current line or press a button.
* Swipe down from inside the scene to open the menu.
* Swipe up to read the backlog.
* Tap with two fingers to hide or show the message window and fixed buttons.
* Tap with three fingers to toggle the performance overlay.
* Hold a button to preview its artwork and tip or text hint. Release inside the button to
  activate it or outside to cancel.
