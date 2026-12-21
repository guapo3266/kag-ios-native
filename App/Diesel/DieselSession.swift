import UIKit
import QuartzCore
import SpriteKit
import SwiftUI

/// Text metrics and logs from DieselCore, answered synchronously during a tick (main thread).
private final class DieselHostAdapter: NSObject, DSLEngineHost {
    let fonts: DieselFontRegistry
    var onLog: ((Int, String) -> Void)?
    var onSaveSpriteImage: ((String, UInt32, String, Int, Int, Int, UInt32) -> Bool)?

    init(fonts: DieselFontRegistry) {
        self.fonts = fonts
    }

    func glyphAdvance(forFont font: String, size: Float, codepoint: UInt32) -> Float {
        fonts.advance(font: font, size: size, codepoint: codepoint)
    }

    func lineHeight(forFont font: String, size: Float) -> Float {
        fonts.lineHeight(font: font, size: size)
    }

    func engineLogLevel(_ level: Int, text: String) {
        onLog?(level, text)
    }

    func saveSpriteImage(atPath realPath: String, screenVersion: UInt32, textureKey: String,
                         width: Int, height: Int, format: Int, captureIndex: UInt32) -> Bool {
        onSaveSpriteImage?(realPath, screenVersion, textureKey, width, height, format, captureIndex) ?? false
    }
}

extension DSLArchive {
    /// The name the game gives its window.
    var gameTitle: String? {
        if !windowName.isEmpty { return windowName }
        guard let name = gameInfo["name"] as? String, !name.isEmpty else { return nil }
        return name
    }
}

/// Every DieselCore message (info, warnings, errors) in Documents/DieselLogs, visible in the Files app.
/// Warnings (unknown script methods, missing images, save timings) never reach the screen, so this
/// file is what explains a game that waits forever. Written on its own queue, rotated at 2 MB.
final class DieselLogFile: @unchecked Sendable {
    let url: URL
    private let queue = DispatchQueue(label: "diesel.log", qos: .utility)
    private var handle: FileHandle?
    private var size: UInt64 = 0
    private let formatter: DateFormatter
    private static let limit: UInt64 = 2 << 20

    init?(gameHash: String, title: String) {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let folder = documents.appendingPathComponent("DieselLogs", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let unsafe = CharacterSet(charactersIn: "/\\:?*\"<>|").union(.newlines).union(.controlCharacters)
        let cleaned = title.components(separatedBy: unsafe).joined(separator: "_").trimmingCharacters(in: .whitespaces)
        let name = cleaned.isEmpty ? "diesel" : String(cleaned.prefix(40))
        url = folder.appendingPathComponent("\(name)-\(gameHash.prefix(8)).txt")
        formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    }

    func append(level: Int, text: String) {
        let date = Date()
        queue.async { [self] in
            let tag = level >= 2 ? "ERROR" : (level == 1 ? "AVISO" : "INFO")
            writeLine("\(formatter.string(from: date)) [\(tag)] \(text)\n")
        }
    }

    func section(_ text: String) {
        let date = Date()
        queue.async { [self] in
            writeLine("\n=== \(formatter.string(from: date)) · \(text) ===\n")
        }
    }

    /// Waits for pending lines (before the file is shared).
    func flush() {
        queue.sync {
            _ = try? handle?.synchronize()
        }
    }

    private func writeLine(_ line: String) {
        if handle == nil {
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            handle = try? FileHandle(forWritingTo: url)
            size = (try? handle?.seekToEnd()) ?? 0
        }
        guard let handle = handle else { return }
        let data = Data(line.utf8)
        try? handle.write(contentsOf: data)
        size += UInt64(data.count)
        if size > DieselLogFile.limit {
            try? handle.close()
            self.handle = nil
            let old = url.deletingPathExtension().appendingPathExtension("anterior.txt")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: url, to: old)
            size = 0
        }
    }
}

/// A running Diesel (Squirrel 2.2.4) game: owns DieselCore through the ObjC++ bridge, the
/// SpriteKit stage, audio and movies. Saves live in Application Support/DieselSaves/<gameHash>/.
@MainActor
final class DieselSession: ObservableObject {
    let archive: DSLArchive
    let scene: DieselScene
    @Published var showMenu = false
    @Published var showPerformance = false
    @Published private(set) var needsAudioResume = false
    @Published var muted = false {
        didSet {
            audio.muted = muted
            movies.setMuted(muted)
            // Unmuting is the player asking for sound: also recover a session that iOS left
            // interrupted.
            if oldValue && !muted { resumeAudio() }
        }
    }
    @Published private(set) var messageBox: DSLMessageBox?
    @Published private(set) var startupError: String?
    @Published var toast: String?
    @Published private(set) var title: String

    var onExit: (() -> Void)?
    /// The scene on screen when the player leaves the game or the app.
    var onLeavingScene: ((CGImage) -> Void)?
    /// Documents/DieselLogs/<game>.txt (nil if Documents is unavailable).
    var logURL: URL? { logFile?.url }

    private var engine: DSLEngine?
    private let logFile: DieselLogFile?
    private let fonts: DieselFontRegistry
    private let host: DieselHostAdapter
    private let textures: DieselTextureCache
    private let glyphs: DieselGlyphCache
    private let audio: DieselAudioManager
    private let movies: DieselMovieManager
    private var renderer: DieselRenderer!
    private weak var view: SKView?
    private var memoryObserver: NSObjectProtocol?
    private var started = false
    private var runID = 0
    private var lastFonts: [String: String]?
    /// The app is inactive (Control Center, a call banner, the app switcher) or in the background:
    /// the game clock stops until both are over.
    private var inactive = false
    private var inBackground = false
    private var toastTask: Task<Void, Never>?
    private var recentErrors: [String] = []
    private var errorCount = 0
    private var frameCount = 0
    private var frameSeconds = 0.0
    private var lastReportTime = CACurrentMediaTime()
    private var fps = 0.0
    private var engineSeconds = 0.0
    private var renderSeconds = 0.0

    static var savesRoot: URL? {
        try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("DieselSaves", isDirectory: true)
    }

    init(archive: DSLArchive) {
        self.archive = archive
        let width = (archive.gameInfo["width"] as? NSNumber)?.intValue ?? 1024
        let height = (archive.gameInfo["height"] as? NSNumber)?.intValue ?? 576
        let stage = DieselScene(size: CGSize(width: max(16, width), height: max(16, height)))
        stage.scaleMode = .aspectFit
        stage.backgroundColor = .black
        stage.anchorPoint = .zero
        let fontRegistry = DieselFontRegistry(archive: archive)
        let textureCache = DieselTextureCache(archive: archive)
        let glyphCache = DieselGlyphCache(fonts: fontRegistry)
        let movieManager = DieselMovieManager(archive: archive)
        scene = stage
        fonts = fontRegistry
        host = DieselHostAdapter(fonts: fontRegistry)
        textures = textureCache
        glyphs = glyphCache
        audio = DieselAudioManager(archive: archive)
        movies = movieManager
        let shownTitle = archive.gameTitle ?? (archive.path as NSString).lastPathComponent
        title = shownTitle
        let log = DieselLogFile(gameHash: archive.gameHash, title: shownTitle)
        logFile = log
        let stageRenderer = DieselRenderer(scene: stage, textures: textureCache, glyphs: glyphCache, movies: movieManager)
        renderer = stageRenderer
        stage.session = self
        audio.onNeedsResume = { [weak self] in self?.needsAudioResume = true }
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.textures.purgeInactive()
                self?.glyphs.purgeInactive()
                self?.renderer.purgeInactive()
                self?.audio.purgePreloads()
            }
        }
        host.onSaveSpriteImage = { realPath, screenVersion, textureKey, width, height, format, captureIndex in
            stageRenderer.saveSpriteImage(atPath: realPath, screenVersion: screenVersion,
                                          textureKey: textureKey, width: width, height: height, format: format,
                                          captureIndex: captureIndex)
        }
        renderer.log = { [weak self] text in
            log?.append(level: 1, text: "iOS: " + text)
            Task { @MainActor [weak self] in
                self?.received(level: 1, text: text)
            }
        }
        movies.log = { [weak self] text in
            log?.append(level: 1, text: "vídeo: " + text)
            Task { @MainActor [weak self] in
                self?.received(level: 1, text: text)
            }
        }
    }

    deinit {
        if let memoryObserver { NotificationCenter.default.removeObserver(memoryObserver) }
        audio.shutdown()
        movies.shutdown()
    }

    // MARK: lifecycle

    func attach(view: SKView) {
        self.view = view
        renderer.view = view
        glyphs.renderScale = max(1, view.contentScaleFactor * 1.5)
        view.presentScene(scene)
    }

    /// Boots DieselCore and runs media/script/main.nut (the first frames continue from the scene).
    func start() {
        guard !started else { return }
        started = true
        let currentRun = runID
        host.onLog = { [weak self, log = logFile] level, text in
            log?.append(level: level, text: text)
            guard level >= 2 else { return }
            Task { @MainActor [weak self] in
                guard let self, self.runID == currentRun else { return }
                self.received(level: level, text: text)
            }
        }
        logFile?.section("arranque · \(title) · compilación \(BuildInfo.label)")
        let begin = CACurrentMediaTime()
        guard let saves = DieselSession.savesRoot?.appendingPathComponent(archive.gameHash, isDirectory: true) else {
            startupError = "No se pudo preparar la carpeta de partidas."
            return
        }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        let temp = caches.appendingPathComponent("DieselTemp", isDirectory: true).appendingPathComponent(archive.gameHash, isDirectory: true)
        try? FileManager.default.createDirectory(at: saves, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var tempURL = temp
        try? tempURL.setResourceValues(excluded)

        // Audio session and Audio Units warm up in the background while DieselCore boots, so the
        // first sound does not stall a frame (effect shaders warm up on the first frame).
        audio.prewarm()
        let engine = DSLEngine(archive: archive, host: host)
        do {
            try engine.boot(withSaveRoot: saves.path, tempRoot: temp.path)
        } catch {
            startupError = "DieselCore no pudo arrancar: \(error.localizedDescription)"
            return
        }
        self.engine = engine
        syncFonts(from: engine)
        syncCanvas(from: engine)
        if !engine.windowTitle.isEmpty { title = engine.windowTitle }
        let ok = engine.start()
        // A boot script can request a reboot before its first Suspend. Let the
        // next frame replace the VM without recursing or presenting stale dialogs.
        if engine.rebootRequested { return }
        syncFonts(from: engine)
        syncCanvas(from: engine)
        if !engine.windowTitle.isEmpty { title = engine.windowTitle }
        PerformanceMonitor.shared.addStartup("arrancar Diesel", seconds: CACurrentMediaTime() - begin)
        if !ok, !engine.lastError.isEmpty {
            showToast("Error de script: \(engine.lastError)")
        }
        scene.resetClock()
        pollEngine()
    }

    /// Called by the scene once per frame.
    func frame(seconds: Double) {
        guard let engine = engine, startupError == nil else { return }
        if engine.rebootRequested { restart(); return }
        // The game waits while a native overlay is up: time does not advance, the display list
        // does not change (the stage keeps its nodes, nothing to redraw) and movies hold.
        let overlay = messageBox != nil || showMenu
        movies.setMenuPaused(overlay)
        if overlay {
            PerformanceMonitor.shared.pauseFrameClock()
            return
        }
        let t0 = CACurrentMediaTime()
        engine.tick(seconds)
        if engine.rebootRequested { restart(); return }
        if engine.exitRequested { exitGame(scriptRequested: true); return }
        let t1 = CACurrentMediaTime()
        pollEngine()
        renderer.apply(engine: engine, view: view)
        let t2 = CACurrentMediaTime()
        engineSeconds += t1 - t0
        renderSeconds += t2 - t1
        frameCount += 1
        frameSeconds += seconds
    }

    /// Font registrations from the script. A replaced font (same name, another file) also drops
    /// the glyph bitmaps drawn with the old one.
    private func syncFonts(from engine: DSLEngine) {
        let current = engine.fonts
        guard current != lastFonts else { return }
        let replaced = lastFonts.map { old in old.contains { current[$0.key] != nil && current[$0.key] != $0.value } } ?? false
        lastFonts = current
        fonts.aliases = current
        if replaced { glyphs.removeAll() }
    }

    /// The canvas size from setting.ini, which the archive's game info may not carry.
    private func syncCanvas(from engine: DSLEngine) {
        let size = CGSize(width: max(16, engine.screenWidth), height: max(16, engine.screenHeight))
        guard engine.screenWidth > 0, engine.screenHeight > 0, scene.size != size else { return }
        scene.size = size
    }

    private func pollEngine() {
        guard let engine = engine else { return }
        syncFonts(from: engine)
        for command in engine.takeMediaCommands() {
            if command.movie {
                movies.handle(command)
            } else {
                audio.handle(command)
            }
        }
        audio.update(engine: engine)
        movies.update(engine: engine)
        if messageBox == nil, let box = engine.takeMessageBox() {
            HapticsManager.shared.buttonPress()
            clearInput()
            messageBox = box
        }
        PerformanceMonitor.shared.frame(at: CACurrentMediaTime())
    }

    private func received(level: Int, text: String) {
        #if DEBUG
        print("[Diesel] \(text)")
        #endif
        guard level >= 2 else { return }
        errorCount += 1
        recentErrors.append(text)
        if recentErrors.count > 5 { recentErrors.removeFirst() }
        if errorCount == 1 {
            showToast(text.components(separatedBy: "\n").first ?? text)
        }
    }

    func showToast(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    // MARK: input

    func submitTouches(_ touches: UnsafePointer<DSLTouch>?, count: Int, height: Float, time: Double) {
        guard !showMenu, messageBox == nil, let engine = engine else { return }
        if engine.submitTouches(touches, count: count, height: height, time: time) { openMenu() }
    }

    private func clearInput() {
        (view as? DieselSKView)?.clearTouches()
        engine?.cancelPointer()
    }

    func openMenu() {
        HapticsManager.shared.gestureToggle()
        clearInput()
        PerformanceMonitor.shared.pauseFrameClock()
        showMenu = true
    }

    /// Native dialog answer: Win32 IDOK 1, IDCANCEL 2, IDYES 6, IDNO 7.
    func answer(_ result: Int, for box: DSLMessageBox) {
        guard messageBox === box else { return }
        engine?.answerMessageBox(box.token, result: result)
        messageBox = nil
    }

    // MARK: menu actions

    /// One wheel notch up, which is how Diesel games open their history (a two-finger drag sends
    /// the same).
    func openHistory() {
        showMenu = false
        engine?.setMouse(x: Float(scene.size.width / 2), y: Float(scene.size.height / 2), left: false, right: false, wheel: 1)
    }

    private func reportScene() {
        guard startupError == nil, engine != nil, let onLeavingScene, let view,
              let image = view.texture(from: scene, crop: CGRect(origin: .zero, size: scene.size))?.cgImage() else { return }
        onLeavingScene(image)
    }

    func resumeAudio() {
        needsAudioResume = false
        audio.resumeFromUser()
        movies.resumeFromUser()
    }

    /// Restarts the game from main.nut (saves are kept).
    func restart() {
        logFile?.append(level: 0, text: engine?.rebootRequested == true ? "reinicio pedido por el juego" : "reinicio desde el menú")
        tearDownRun()
        start()
    }

    private func tearDownRun() {
        runID &+= 1
        toastTask?.cancel()
        toastTask = nil
        toast = nil
        clearInput()
        scene.resetClock()
        PerformanceMonitor.shared.pauseFrameClock()
        audio.shutdown()
        movies.shutdown()
        renderer.removeAll()
        textures.removeAll()
        glyphs.removeAll()
        needsAudioResume = false
        engine = nil
        lastFonts = nil
        fonts.aliases = [:]
        messageBox = nil
        startupError = nil
        errorCount = 0
        recentErrors.removeAll()
        frameCount = 0
        frameSeconds = 0
        engineSeconds = 0
        renderSeconds = 0
        fps = 0
        lastReportTime = CACurrentMediaTime()
        started = false
        showMenu = false
    }

    /// Leaves the game. The script's close callback runs only when the player leaves from the
    /// menu: a script that asked to exit has already done its own closing.
    func exitGame(scriptRequested: Bool = false) {
        reportScene()
        if !scriptRequested, let engine = engine {
            _ = engine.invokeCloseCallback()
        }
        tearDownRun()
        scene.isPaused = true
        onExit?()
    }

    func enterBackground() {
        inBackground = true
        clearInput()
        PerformanceMonitor.shared.pauseFrameClock()
        scene.isPaused = true
        audio.pauseAll()
        movies.pauseAll()
    }

    func enterForeground() {
        inBackground = false
        audio.resumeAll()
        movies.resumeAll()
        if !inactive { resumeClock() }
    }

    /// Control Center, Notification Center, a call banner or the app switcher covers the game:
    /// touches in flight are dropped and the game clock stops (sound goes on, as iOS decides).
    func resignActive() {
        if !inactive { reportScene() }
        inactive = true
        clearInput()
        PerformanceMonitor.shared.pauseFrameClock()
        scene.isPaused = true
    }

    func becomeActive() {
        guard inactive else { return }
        inactive = false
        if !inBackground { resumeClock() }
    }

    private func resumeClock() {
        PerformanceMonitor.shared.pauseFrameClock()
        scene.resetClock()
        scene.isPaused = false
    }

    // MARK: diagnostics

    func flushLog() {
        logFile?.flush()
    }

    func performanceReport() -> String {
        let now = CACurrentMediaTime()
        let elapsed = now - lastReportTime
        if elapsed >= 0.5 {
            fps = Double(frameCount) / elapsed
            lastReportTime = now
            frameCount = 0
        }
        let monitor = PerformanceMonitor.shared
        var lines: [String] = []
        lines.append("Diesel · compilación \(BuildInfo.label)")
        lines.append(String(format: "FPS: %.0f · script %.1f ms (máx %.1f ms) · total motor %.1f s · dibujo %.1f s",
                            fps, engine?.scriptMs ?? 0, engine?.maxScriptMs ?? 0, engineSeconds, renderSeconds))
        lines.append("Objetos \(engine?.objectCount ?? 0) · tareas \(engine?.taskCount ?? 0) · nodos \(renderer.lastNodeCount)")
        lines.append(String(format: "Texturas: %ld (%.0f MB) · decodificadas %ld en %.2f s",
                            textures.count, Double(textures.bytes) / 1_048_576, textures.decodeCount, textures.decodeSeconds))
        lines.append(String(format: "Hilo principal bloqueado: %.2f s · frame más largo %.2f s",
                            monitor.blockedSeconds, monitor.longestFrameGap))
        if !monitor.startup.isEmpty {
            lines.append("Arranque: " + monitor.startup.map { "\($0.name) " + String(format: "%.2f s", $0.seconds) }.joined(separator: " · "))
        }
        if errorCount > 0 {
            lines.append("Errores de script: \(errorCount)")
            if let last = recentErrors.last { lines.append(String(last.prefix(160))) }
        }
        return lines.joined(separator: "\n")
    }
}
