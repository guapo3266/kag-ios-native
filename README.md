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
| `project.yml` | XcodeGen spec producing `KAGNativeiOS.xcodeproj` (used by `codemagic.yaml`) |

## Packing a game

```bash
python3 -m pip install -r tools/requirements.txt
python3 tools/pack_assets.py --app-dir path/to/resources/app --patch-zip patch.zip --translate-es --output assets.pak
python3 tools/verify_pak.py assets.pak --app-dir path/to/resources/app --patch-zip patch.zip
```

* `--translate-es` caches translations in `.translation_cache.json` (resumable) and never touches the
  `branch`, `eval` or `script` dictionary sections (their string literals take part in comparisons).
  Without network access entries fall back to `en-US`.
* Inside tags only the human text of `tx1`, `tx2`, `tx`, `text` and `hint` attributes is translated
  (`[tx_img tx1='Name:' ]`, `&'Label '` string literals); `%params`, JavaScript paths, file names,
  colours and numbers stay byte-identical, as does the `reduce.tagToString` spacing. The `graphic`
  and `hint` sections (button tooltips) are translated too, and `es-419` values identical to `en-US`
  are refreshed. Caches written by older versions drop their untranslated identity entries once.
* Install `ffmpeg` to convert `.ogg` to `.m4a` (AAC 160k) and `.webm` to `.mp4` (H.264). Without it the
  original files are stored and a warning is printed.

## Building the app

```bash
swift test
xcodegen generate
xcodebuild build -project KAGNativeiOS.xcodeproj -scheme KAGNativeiOS -configuration Release -sdk iphoneos
```

Put `assets.pak` in `App/Resources/` to bundle it. Otherwise the app starts with an import screen
(Files app, copy or link in place) and also picks up `assets.pak` copied into its Documents folder
through Finder file sharing. When both an imported copy and a Documents copy exist, the most recently
written or placed one is used; the in-game menu entry "Cambiar assets.pak" returns to the selector.

## Gestures

* Tap: advance `[l]`/`[p]`, finish the current line, or press a button.
* Swipe up: backlog.
* Two-finger tap: hide/show the message window and fix buttons.
* Long press on a button: preview its `enterimg` and `button_ex` tip; release inside the button to activate.
