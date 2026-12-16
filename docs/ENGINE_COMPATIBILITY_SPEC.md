# KAG / TyranoScript v5 Native iOS Engine — Technical Specification

## 1. System Overview & Hard Architectural Constraints

This project implements a **100% native iOS runtime** in Swift (`iOS 16.0+`) for visual novels authored on TyranoScript v5 (KAG3 dialect), alongside an offline Python asset compiler (`tools/pack_assets.py`).

### Non-Negotiable Architecture Rules
- **Zero WebView / Zero DOM**: `WKWebView`, `UIWebView`, HTML, and CSS are strictly prohibited.
- **Rendering**: `SpriteKit` (`SKView` / `SKScene` backed by Metal) at logical resolution **`1600x900`** (`ScreenRatio = fix`, landscape orientation, aspect-fit letterbox/pillarbox). Coordinate conversion must map KAG top-left `(0, 0)` coordinates cleanly to SpriteKit coordinates.
- **UI Overlays**: `SwiftUI` overlays hosted above `SKView` for:
  - 100-slot paginated Save/Load screen (`saveload_ex` parity: 10 pages x 10 slots, lock/unlock per slot, delete slot, screenshot thumbnail, timestamp, `new` badge).
  - Scrollable text `backlog` (up to 150 entries with speaker name + body).
  - Modal confirmation/alert dialogs (`ts_util` `[dialog]` / `[dialog_opt]`).
  - Native keyboard accessory input bar for `[edit]` + `[commit]` tags so iOS software keyboard never occludes inputs placed around `y = 649`.
  - Dual-mode `assets.pak` loader (`Bundle.main` auto-detection on startup; if absent, SwiftUI `fileImporter` allowing the user to pick `assets.pak` from the iOS Files app and persist/bookmark or copy it into `Application Support`).
- **Scripting VM**: Apple's native `JavaScriptCore` (`JSContext`, no DOM) executing `[iscript]...[endscript]`, `[eval exp="..."]`, `[if exp="..."]`, `[elsif exp="..."]`, `[emb exp="..."]`, `&expr` attribute bindings, and `cond="..."` guards.
- **Audio & Video**: `AVAudioEngine` / `AVAudioPlayer` for hardware-decoded `.m4a` (AAC) BGM/SE channels (mapped transparently from `.ogg` script references) and `AVPlayer` layer for `.mp4` (H.264, mapped transparently from `.webm` script references).

---

## 2. Binary Container Format (`assets.pak`) & Offline Pipeline (`tools/pack_assets.py`)

Target game packages contain **~38,000 loose files (~2.5 GB)**, including ~35,200 full-canvas `1500x1600` RGBA PNG character sublayers where ~85% of pixels are transparent `(0,0,0,0)`. Signing 38,000 loose files in an `.ipa` breaks `codesign` and SideStore/AltStore RAM limits, and loading untrimmed `1500x1600` RGBA textures across 38 stacked character layers consumes >360 MB VRAM per character and triggers iOS Jetsam OOM kills.

### 2.1 `tools/pack_assets.py` CLI Contract
Must support the following exact CLI flags (tested against `fixtures/demo-game` and `fixtures/demo-spanish-patch.zip`):
```bash
python tools/pack_assets.py \
  --app-dir <path/to/resources/app> \
  --patch-zip <optional/path/to/patch.zip> \
  --translate-es \
  --output <path/to/assets.pak>
```

### 2.2 Pipeline Stages in `tools/pack_assets.py`
1. **Non-destructive Staging / Patch Overlay**:
   - Read from `--app-dir` (`data/...`). If `--patch-zip` is provided, overlay entries starting with `resources/app/data/...` or `data/...` in memory / temp staging without mutating `--app-dir`.
2. **Scenario & Text Encoding Normalization (Critical)**:
   - Patch `.ks` and `.tjs` files may be encoded in `UTF-8` (with or without BOM), `CP1252` (`Windows-1252` / ANSI with Spanish `¿`, `¡`, `ñ`, accented vowels), or `Shift-JIS` (`cp932`).
   - Attempt strict UTF-8 decode first; on `UnicodeDecodeError`, detect/decode `cp1252` (if valid Western/Spanish byte distribution) or `cp932`, and store normalized **UTF-8** in `assets.pak`. Never emit U+FFFD replacement characters.
3. **Dictionary Translation Pass (`--translate-es`)**:
   - Inspect `data/others/translate/assets/config.json` to find `translate.file` (e.g., `demo_dict.json` or any `<id>.json`).
   - For entries in `text` and `chara` that have a non-empty `en-US` string and lack `es-419`:
     - Mask all KAG tags and inline placeholders (`[...]`, `%var`, `&expr`, `\r`, `\n`) as immutable tokens (`__KAG_0__`, `__KAG_1__`, ...) before translation, and restore + validate 1:1 token integrity afterward.
     - Translate `en-US` -> neutral Latin American Spanish (`es-419`) in concurrent batches (using `deep-translator` / Google GTX batch endpoint with retry/cache on disk so interrupted runs resume instantly, and graceful fallback to `en-US` if offline).
     - **CRITICAL LOGIC SAFETY**: Do **NOT** machine-translate `branch`, `eval`, or `script` internal string identifiers (such as item IDs in `tf.item=='red potpourri'` or `f.temp.bought=='sundress'`), because scenarios compare those exact English strings in conditional expressions! Preserve `en-US` values for `branch`, `eval`, and `script` (only translating display-only `chara` and `text` units), set active dictionary language to `es-419` with fallback to `en-US`, and bundle the updated JSON into `assets.pak`.
4. **Lossless Alpha-Trimming for PNG Sprites**:
   - For every PNG in `data/fgimage/`, `data/image/`, and `data/bgimage/`:
     - Compute the exact non-zero alpha bounding box `(cropX, cropY, cropW, cropH)` relative to the top-left of `(origW, origH)`.
     - If completely transparent (`cropW == 0` or `cropH == 0`), store a `1x1` transparent PNG with `(cropX: 0, cropY: 0, cropW: 1, cropH: 1, origW, origH)`.
     - Otherwise crop losslessly to `(cropX, cropY, cropW, cropH)` and re-encode as **lossless PNG** (using Pillow / `zlib`), recording `(origW, origH, cropX, cropY, cropW, cropH)` in the `assets.pak` TOC entry.
5. **Hardware Media Transcoding**:
   - Convert `.ogg` files in `data/bgm/` and `data/sound/` to `.m4a` (`aac`, 160k stereo) via `ffmpeg` (if installed on PATH; also index under normalized logical path so requests for `foo.ogg` resolve directly to the `.m4a` payload).
   - Convert `.webm` files in `data/video/` to `.mp4` (`libx264` + `aac`, `yuv420p`) via `ffmpeg`, indexed so `logo.webm` resolves to the `.mp4` payload.
6. **`KAGPAK01` Binary Layout**:
   - Header (`32 bytes`, little-endian):
     - Magic: `8 bytes` ASCII `"KAGPAK01"`
     - Version: `UInt32` (`1`)
     - Entry Count: `UInt32`
     - TOC Offset: `UInt64`
     - TOC Uncompressed Size: `UInt64`
   - Concatenated 64-byte-aligned raw file payloads (uncompressed in the `.pak` container so PNG/M4A/MP4 payloads can be read via `FileHandle` / `Data(bytesNoCopy:)` zero-copy slice without double decompression).
   - JSON or binary TOC at `TOC Offset` mapping normalized lowercase/case-insensitive relative paths (e.g. `fgimage/demo/eyes.png`) to `{ offset, length, kind, origW, origH, cropX, cropY, cropW, cropH, realPath }`.

---

## 3. KAG Parser, Macro & `JSContext` Compatibility Quirks

No third-party JavaScript engine sources are shipped in this repository; the behaviors below are specified here and pinned by the Swift tests in `Tests/KAGCoreTests/` (which use synthetic fixtures such as `Fixtures.syntheticConfig`). Your Swift implementation (`Sources/KAGCore/`) must handle all of the following real-world KAG dialect behaviors:

1. **Identifier Characters in Tag & Macro Names**:
   - Tag and macro names contain slashes (`/`) and leading/trailing underscores (`_`), e.g.:
     `[jump/]`, `[jump/b]`, `[btn/]`, `[btn/fix]`, `[btn/xy]`, `[btn/fix_n]`, `[bg/]`, `[wt/]`, `[anim/]`, `[font/]`, `[se/]`, `[bgm/stop]`, `[f/]`, `[f/st]`, `[p_]`, `[lr_]`, `[_]`.
   - Both `[tag ...]` inline syntax and `@tag ...` line syntax must be parsed identically. Lines starting with `;` are comments; `*label` defines jump/call targets.
2. **Permissive Attribute Parsing (`kag.parser.js` parity)**:
   - Must tolerate **unclosed trailing quotes** before `]`, e.g.:
     `[button_ex name="b1" tip="demo/tip.png" cond="mp.pos=='static']`
   - Must tolerate **bare flag attributes** without `=value`, e.g.:
     `[if eval exp="sf.config.bgm>=1"]`
   - Must support unquoted values containing slashes, asterisks, arithmetic, or dots (`storage=ALL/pre/macro_bace.ks`, `target=*button`, `mw=960-32`).
3. **Dynamic Attribute Expansion (`%param`, `&expr`, `cond="..."`)**:
   - On every tag or macro invocation:
     1. Evaluate `cond="..."` first in `JSContext` (with current `f`, `sf`, `tf`, `mp` in scope). If falsy, skip the tag completely.
     2. Expand `%foo` attributes from the active macro scope `mp["foo"]` (note: `[iscript]` inside a macro frequently mutates `mp.*` and creates new `mp.*` keys before forwarding `%gr`, `%str`, `%expp` to child tags, including `[eval exp=%expp]`!).
     3. Evaluate `&expr` attributes (e.g. `storage=&f.g_info.ks`, `volume=&sf.config.bgm*20`) in `JSContext`.
4. **`JavaScriptCore` (`JSContext`) Global Scope**:
   - Expose persistent `f` (save-slot game state), `sf` (global system persistent state saved automatically to disk), `tf` (transient runtime variables), and lexical stack `mp` (macro parameter stack pushed on macro call and popped on `[endmacro]`).
   - Note: scripts frequently test undefined macro args via `if (mp.x != mp.non)` where `mp.non` is `undefined`. Ensure `mp` is a real JS object on the macro call stack!
   - Expose `TG.stat.default_font.size` and `TG.stat.font.size` (initialized from `Config.tjs` `defaultFontSize = 27`) because macros compute font scaling via `(+TG.stat.default_font.size / 27)` and allow dynamic font resizing.
   - Do **not** expose Node `fs`/`process`/`require`, eliminating any desktop code-execution surface.
5. **`TyranoTranslate` Runtime AST Hook**:
   - Implement the reduce + translate + memory pass in Swift (`ScenarioTranslator`):
     - Group consecutive text + configured inline macros (`config.translate.macro`, e.g. `name`, `p_`, `lr_`, `button`, `tx_img`, etc.) into units.
     - Replace matching keys across `text`, `chara`, `graphic`, `eval`, `branch`, `script` using `es-419` first, falling back to `en-US`, and re-parse replaced KAG fragments back into the scenario instruction stream.

---

## 4. Complete Tag Inventory Required

Implement clean, modular handlers in `Sources/KAGCore/` + `Sources/KAGRenderer/` for all primitive tags used by target scenarios:

- **Flow & Stack**: `if`, `elsif`, `else`, `endif`, `eval`, `iscript`, `endscript`, `jump`, `call`, `return`, `macro`, `endmacro`, `s`, `wait`, `wt`, `clearstack` (clears call/if stacks cleanly without losing `f`/`sf`), `clearvar` (supports `exp=tf.foo` single-key delete or full `f`/`tf` clear), `clearsysvar`, `sleepgame` / `awakegame` (full state push/pop including layers, buttons, call stack, and scenario cursor), `title`, `close`, `plugin`, `loadjs` (graceful handling for built-in plugins), `apply_local_patch` (no-op).
- **Composite Characters & Layers**:
  - Base layer (`bg`), numbered foreground layers (`0..5`, `image`, `freeimage`, `layopt`), and screen blend overlays (`layermode` supporting `multiply` and `overlay` `SKBlendMode` / Metal shaders + `free_layermode`).
  - Multi-part composite characters (`chara_config`, `chara_new`, `chara_show`, `chara_hide`, `chara_mod`, `chara_move`, `chara_layer`, `chara_layer_mod`, `chara_part`, `chara_part_reset`).
  - A single character stacks up to **38 `chara_layer` parts** sorted by `zindex`, with `allow_storage=true` direct PNG overrides in `chara_part` (e.g. `00.png` = invisible `1x1` part). Position trimmed `SKTexture` subnodes using `(cropX, cropY, origW, origH)` so visual alignment is pixel-identical to full-canvas `1500x1600` PNGs while using ~85% less VRAM, backed by an LRU texture cache with memory-warning eviction.
- **Message & Typography**: `current`, `position` (supports `frame="00.png"` image frames and `color`/`opacity`), `ptext`, `font`, `resetfont`, `deffont`, `chara_ptext`, `emb`, `r`, `l`, `p`, `cm`, `er`, `delay`, `resetdelay`, `configdelay`, `nowait`, `endnowait`, `nolog`, `endnolog`, `autoconfig`, `autostart`, `autostop`, `skipstart`, `skipstop`, `cancelskip`, `hidemenubutton`.
- **Interactive UI & Plugins**:
  - `button` (normal `graphic`, `enterimg`, `fix="true"` role buttons, `role="sleepgame"` / `"save"` / `"load"` / `"backlog"` / `"skip"` / `"auto"` / `"title"`, `auto_next`), `button_ex` (`tip` PNG overlay on hover/long-press at `tip_x`/`tip_y` or `tip_pos`), `button_ex_restore`, `clearfix` (with optional `name=`), `clickable`, `link`/`endlink`.
  - `edit` + `commit`: renders an interactive text box at `(left, top, width, height)` on the `1600x900` canvas; tapping it opens a native SwiftUI input bar anchored above the iOS keyboard and writes the committed value back to the JS target expression (`name="tf.c_word"` or `name="f.player.name"`) upon `[commit]`.
  - `showsave`, `showload`, `saveload_ex` (100 slots, 10 pages, lock, delete, scene thumbnail capture), `backlog`, `dialog` / `dialog_opt`.
  - `anim`, `keyframe`, `frame`, `endkeyframe`, `kanim` mapped to `SKAction` animations.
  - `key_event`, `clear_key_event`, `start_keyconfig`, `stop_keyconfig`, `screen_full` (safe state tracking / no-op where desktop-only).

---

## 5. Native iOS Touch Gestures & Haptics

Implement the following native iOS touch gestures on the game view without interfering with button taps:
1. **Single tap** on canvas (outside active buttons): advance text (`[l]` / `[p]`) or fast-complete typewriter reveal.
2. **Swipe up (1 finger)**: open the native SwiftUI `Backlog` sheet (`maxBackLogNum = 150`).
3. **Two-finger tap**: toggle message window visibility (`message0`/`message1` + fix buttons) cleanly so the user can inspect artwork unobstructed; any tap restores it.
4. **Long-press on any `button` / `button_ex`**: preview its `enterimg` state and display its `button_ex` `tip` sprite (or `hint` text) without triggering the click action until finger-up inside bounds (drag outside cancels).
5. **Subtle Haptics**: `UIImpactFeedbackGenerator(style: .light)` on button press, slot save/load, and gesture toggles (respecting iOS system haptics settings).

---

## 6. Project Structure & Codemagic CI Compatibility

Structure the repository so both **Swift Package Manager (`swift test` on `KAGCore`)** and **XcodeGen (`project.yml` -> `KAGNativeiOS.xcodeproj`)** work cleanly with `codemagic.yaml`:

- `Package.swift` — Exposes `KAGCore` (pure Foundation + JavaScriptCore library: PAK reader, Config.tjs parser, KAG parser, `TyranoTranslate` AST pass, JS state VM, save serializer) and `KAGCoreTests` testing against `fixtures/demo-game/`.
- `project.yml` — XcodeGen spec generating `KAGNativeiOS.xcodeproj` (`iOS 16.0`, bundle ID `com.kagengine.nativeios`, Landscape Left/Right, full screen, `UIFileSharingEnabled: true`, `LSSupportsOpeningDocumentsInPlace: true`, linking `KAGCore` + app target `App/`). If `App/Resources/assets.pak` exists at build time, bundle it; otherwise build an ultralight `<10 MB` `.ipa` that prompts for `assets.pak` via Files on first launch.
- `App/` — SwiftUI lifecycle (`KAGNativeApp.swift`), `GameContainerView.swift`, `SpriteKitStage.swift`, `SaveLoadView.swift`, `BacklogView.swift`, `DialogOverlayView.swift`, `AudioVideoManager.swift`, `HapticsManager.swift`.
- `tools/pack_assets.py` + `tools/requirements.txt` (`Pillow`, `deep-translator`).
