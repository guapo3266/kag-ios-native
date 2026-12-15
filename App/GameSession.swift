import AVFoundation
import Combine
import KAGCore
import QuartzCore
import SpriteKit
import SwiftUI

enum SaveLoadMode: String, Identifiable {
    case save
    case load

    var id: String { rawValue }
}

struct DialogPresentation: Identifiable {
    let id = UUID()
    var request: DialogRequest
    var completion: (UIResponse) -> Void
}

struct EditPresentation: Identifiable {
    var edit: EditState
    var completion: (UIResponse) -> Void

    var id: String { edit.id }
}

struct MoviePresentation: Identifiable {
    let id = UUID()
    let player: AVPlayer
    let loader: PAKResourceLoader
    let skippable: Bool
    let completion: () -> Void
}

/// Owns the VM, renderer, audio and persistence for one mounted `assets.pak`.
@MainActor
final class GameSession: ObservableObject {
    let assets: AssetProvider
    let saveStore: SaveStore?
    let audio: AudioVideoManager
    let textures: TextureCache
    let scene: KAGStageScene
    let touch = NativeTouchController()
    private(set) var vm: KAGRuntimeVM

    @Published var showBacklog = false
    @Published var saveLoadMode: SaveLoadMode?
    @Published var dialog: DialogPresentation?
    @Published var editing: EditPresentation?
    @Published var movie: MoviePresentation?
    @Published var showMenu = false
    @Published private(set) var showsMenuButton = false
    @Published private(set) var buttonHint: (text: String, above: Bool)?
    @Published var messagesHiddenByUser = false
    @Published var title: String
    @Published var toast: String?
    @Published private(set) var slotsVersion = 0
    @Published private(set) var backlogEntries: [BacklogEntry] = []
    @Published private(set) var isAuto = false
    @Published private(set) var isSkipping = false
    /// Diagnostics overlay (menu or three-finger tap); remembered across launches.
    @Published var showPerformance = UserDefaults.standard.bool(forKey: "KAGShowPerformance") {
        didSet { UserDefaults.standard.set(showPerformance, forKey: "KAGShowPerformance") }
    }

    var pendingThumbnail: Data?
    var onExit: (() -> Void)?
    private var systemSaveTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var started = false
    private weak var skView: SKView?

    init(assets: AssetProvider) {
        self.assets = assets
        let vm = KAGRuntimeVM(assets: assets, options: GameSession.vmOptions(for: assets))
        self.vm = vm
        self.title = vm.title
        self.saveStore = try? SaveStore(directory: SaveStore.defaultDirectory(projectID: vm.config.projectID),
                                        slotCount: max(1, vm.config.configSaveSlotNum), slotsPerPage: 10)
        self.audio = AudioVideoManager(assets: assets)
        let textures = TextureCache(assets: assets)
        self.textures = textures
        self.scene = KAGStageScene(assets: assets, textures: textures,
                                   logicalSize: CGSize(width: vm.stage.width, height: vm.stage.height),
                                   stateProvider: { StageState(config: TJSConfig()) })
        scene.stateProvider = { [weak self] in
            self?.vm.stage ?? StageState(config: TJSConfig())
        }
        scene.onLog = { message in
            #if DEBUG
            print("[KAG][stage] \(message)")
            #endif
        }
        audio.onLog = { message in
            #if DEBUG
            print("[KAG][audio] \(message)")
            #endif
        }
        wire(vm)
    }

    /// When the game ships the translation plugin, its dictionary is active before `first.ks`
    /// is parsed, so no scenario or early `[eval]` ever runs in the source language.
    static func vmOptions(for assets: AssetProvider) -> KAGRuntimeVM.Options {
        var options = KAGRuntimeVM.Options(forceTranslation: assets.exists("others/translate/assets/config.json"))
        options.coalesceStageUpdates = true
        return options
    }

    // MARK: Wiring

    private func wire(_ vm: KAGRuntimeVM) {
        vm.stageDriver = { [weak self] event, done in
            guard let self = self else {
                done()
                return
            }
            self.scene.handle(event, completion: done)
        }
        vm.audioDriver = { [weak self] command, done in
            guard let self = self else {
                done()
                return
            }
            self.audio.handle(command, completion: done)
        }
        vm.uiDriver = { [weak self] request, done in
            guard let self = self else {
                done(.done)
                return
            }
            self.handleUI(request, done)
        }
        vm.timerDriver = { milliseconds, block in
            Task { @MainActor in
                if milliseconds > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(milliseconds * 1_000_000))
                }
                block()
            }
        }
        vm.onLog = { level, message in
            #if DEBUG
            print("[KAG][\(level.rawValue)] \(message)")
            #endif
        }
        vm.onStateChange = { [weak self] in
            self?.refreshFlags()
        }
        vm.onSystemVariablesChanged = { [weak self] json in
            self?.scheduleSystemSave(json)
        }
        vm.onAutoSave = { [weak self] snapshot in
            guard let store = self?.saveStore else { return }
            do {
                try store.saveSpecial("auto", snapshot: snapshot)
            } catch {
                self?.showToast(String(describing: error))
            }
        }
        vm.autoSaveProvider = { [weak self] in
            self?.saveStore?.loadSpecial("auto")
        }
        vm.backlog.onChange = { [weak self] in
            guard let self = self, self.showBacklog else { return }
            self.backlogEntries = self.vm.backlog.entries
        }
    }

    func attach(view: SKView) {
        skView = view
        touch.scene = scene
        touch.attach(to: view)
        touch.onTapCanvas = { [weak self] in
            self?.resetPerformance()
            self?.vm.tap()
        }
        touch.onButton = { [weak self] id in
            guard let self else { return }
            self.resetPerformance()
            let hidesWindow = self.vm.stage.button(id: id)?.role == "window"
            self.vm.clickButton(id: id)
            if hidesWindow && self.vm.stage.messagesHidden {
                self.messagesHiddenByUser = true
            }
        }
        touch.onClickable = { [weak self] id in
            self?.resetPerformance()
            self?.vm.clickClickable(id: id)
        }
        touch.onLink = { [weak self] id in
            self?.resetPerformance()
            self?.vm.clickLink(id: id)
        }
        touch.onThreeFingerTap = { [weak self] in self?.showPerformance.toggle() }
        touch.onEdit = { [weak self] id in self?.vm.beginEditing(id: id) }
        touch.onMenu = { [weak self] in self?.showMenu = true }
        touch.onSwipeUp = { [weak self] in self?.openBacklog() }
        touch.onTwoFingerTap = { [weak self] in self?.toggleMessageWindow() }
        touch.onRestoreMessages = { [weak self] in self?.toggleMessageWindow() }
        touch.onButtonPreview = { [weak self] id, on in
            guard let self else { return }
            self.vm.setButtonHighlighted(id: id, highlighted: on)
            // Prefer the game's own tip sprite. Plain hints use readable native text
            // on the opposite side of the screen from the player's finger.
            if on, let button = self.vm.stage.button(id: id), button.tip == nil, !button.hint.isEmpty {
                self.buttonHint = (button.hint, button.y + button.size.height / 2 >= self.vm.stage.height / 2)
            } else if self.buttonHint != nil {
                self.buttonHint = nil
            }
        }
        touch.isUserHidingMessages = { [weak self] in
            guard let self = self else { return false }
            return self.messagesHiddenByUser && self.vm.stage.messagesHidden
        }
        touch.isInputBlocked = { [weak self] in
            guard let self = self else { return true }
            return self.isOverlayPresented
        }
    }

    var isOverlayPresented: Bool {
        showBacklog || saveLoadMode != nil || dialog != nil || editing != nil || movie != nil || showMenu
    }

    func start() {
        guard !started else { return }
        started = true
        resetPerformance()
        let begin = CACurrentMediaTime()
        vm.start(systemVariablesJSON: saveStore?.loadSystemVariablesJSON())
        PerformanceMonitor.shared.addStartup("iniciar juego", seconds: CACurrentMediaTime() - begin)
        refreshFlags()
    }

    // MARK: Diagnostics

    /// Starts a new measurement window for the performance overlay.
    func resetPerformance() {
        PerformanceMonitor.shared.reset()
        vm.resetPerformanceCounters()
    }

    func performanceReport() -> String {
        PerformanceMonitor.shared.report(vm: vm.performance)
    }

    /// `[title]` / `role=title`: restarts from `first.ks` with a fresh interpreter.
    func restart() {
        flush()
        audio.stopAll()
        textures.removeAll()
        let fresh = KAGRuntimeVM(assets: assets, options: GameSession.vmOptions(for: assets))
        vm = fresh
        wire(fresh)
        messagesHiddenByUser = false
        scene.rebuild()
        fresh.start(systemVariablesJSON: saveStore?.loadSystemVariablesJSON())
        refreshFlags()
    }

    func exitGame() {
        flush()
        audio.stopAll()
        onExit?()
    }

    func flush() {
        systemSaveTask?.cancel()
        saveStore?.saveSystemVariablesJSON(vm.engine.systemVariablesJSON())
    }

    private func refreshFlags() {
        let menuVisible = vm.stage.menuButtonVisible && !vm.stage.messagesHidden
        if showsMenuButton != menuVisible { showsMenuButton = menuVisible }
        if messagesHiddenByUser && !vm.stage.messagesHidden { messagesHiddenByUser = false }
        if isAuto != vm.isAuto { isAuto = vm.isAuto }
        if isSkipping != vm.isSkipping { isSkipping = vm.isSkipping }
        if title != vm.title { title = vm.title }
    }

    private func scheduleSystemSave(_ json: String) {
        systemSaveTask?.cancel()
        systemSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            self?.saveStore?.saveSystemVariablesJSON(json)
        }
    }

    // MARK: UI requests from the VM

    private func handleUI(_ request: UIRequest, _ done: @escaping (UIResponse) -> Void) {
        switch request {
        case .showSave:
            openSaveLoad(.save)
            done(.done)
        case .showLoad:
            openSaveLoad(.load)
            done(.done)
        case .showBacklog:
            openBacklog()
            done(.done)
        case .showMenu:
            showMenu = true
            done(.done)
        case .dialog(let request):
            dialog = DialogPresentation(request: request, completion: done)
        case .edit(let edit):
            editing = EditPresentation(edit: edit, completion: done)
        case .movie(let request):
            playMovie(request, done)
        case .alert(let message):
            dialog = DialogPresentation(
                request: DialogRequest(type: "alert", title: "", text: message, okLabel: "OK", cancelLabel: "", style: vm.dialogStyle),
                completion: done)
        case .backToTitle:
            confirm("¿Volver a la pantalla de título? Se perderá el progreso no guardado.") { [weak self] ok in
                if ok { self?.restart() }
            }
            done(.done)
        case .close(let ask):
            if ask {
                confirm("¿Salir del juego?") { [weak self] ok in
                    done(.confirmed(ok))
                    if ok { self?.exitGame() }
                }
            } else {
                done(.confirmed(true))
                exitGame()
            }
        case .quickSaveDone:
            HapticsManager.shared.saveCompleted()
            showToast("Guardado rápido completado")
            done(.done)
        case .openURL(let raw):
            if let url = URL(string: raw) {
                UIApplication.shared.open(url)
            }
            done(.done)
        case .titleChanged(let newTitle):
            title = newTitle
            done(.done)
        }
    }

    func confirm(_ text: String, completion: @escaping (Bool) -> Void) {
        let request = DialogRequest(type: "confirm", title: "", text: text, okLabel: "Aceptar", cancelLabel: "Cancelar", style: vm.dialogStyle)
        dialog = DialogPresentation(request: request) { response in
            if case .confirmed(let ok) = response {
                completion(ok)
            } else {
                completion(true)
            }
        }
    }

    func resolveDialog(confirmed: Bool) {
        guard let current = dialog else { return }
        dialog = nil
        HapticsManager.shared.buttonPress()
        current.completion(.confirmed(confirmed))
    }

    func commitEdit(_ text: String) {
        guard let current = editing else { return }
        editing = nil
        current.completion(.text(text))
    }

    func cancelEdit() {
        guard let current = editing else { return }
        editing = nil
        current.completion(.done)
    }

    private func playMovie(_ request: MovieRequest, _ done: @escaping (UIResponse) -> Void) {
        guard let pair = audio.makeMoviePlayer(request) else {
            done(.done)
            return
        }
        let (player, loader) = pair
        movie = MoviePresentation(player: player, loader: loader, skippable: request.skippable) { [weak self] in
            self?.movie = nil
            done(.done)
        }
    }

    // MARK: Gestures

    func openBacklog() {
        backlogEntries = vm.backlog.entries
        showBacklog = true
    }

    func toggleMessageWindow() {
        messagesHiddenByUser.toggle()
        vm.setMessageWindowHiddenByUser(messagesHiddenByUser)
    }

    func toggleAuto() {
        if vm.isAuto { vm.stopAuto() } else { vm.startAuto() }
        HapticsManager.shared.gestureToggle()
        refreshFlags()
    }

    func toggleSkip() {
        if vm.isSkipping { vm.stopSkip() } else { vm.startSkip() }
        HapticsManager.shared.gestureToggle()
        refreshFlags()
    }

    // MARK: Save / load

    func openSaveLoad(_ mode: SaveLoadMode) {
        if mode == .save {
            pendingThumbnail = captureThumbnail()
        }
        saveLoadMode = mode
    }

    private func captureThumbnail() -> Data? {
        if let key = vm.saveImageOverrideKey, let data = assets.data(for: key) {
            return data
        }
        return scene.snapshotPNG()
    }

    var slotsPerPage: Int { saveStore?.slotsPerPage ?? 10 }
    var pageCount: Int { saveStore?.pageCount ?? 10 }

    func slots(page: Int) -> [SaveSlotMetadata] {
        _ = slotsVersion
        return saveStore?.slots(onPage: page) ?? []
    }

    func isNewest(_ slot: Int) -> Bool {
        saveStore?.isNewest(slot) ?? false
    }

    func thumbnail(slot: Int) -> UIImage? {
        saveStore?.thumbnailData(slot: slot).flatMap { UIImage(data: $0) }
    }

    @discardableResult
    func save(slot: Int) -> Bool {
        guard let store = saveStore else { return false }
        let snapshot = vm.pendingSaveSnapshot ?? vm.makeSnapshot()
        do {
            try store.save(snapshot, slot: slot, thumbnailPNG: pendingThumbnail)
            slotsVersion += 1
            HapticsManager.shared.saveCompleted()
            showToast("Partida guardada en la ranura \(slot + 1)")
            return true
        } catch {
            HapticsManager.shared.refused()
            showToast(String(describing: error))
            return false
        }
    }

    @discardableResult
    func load(slot: Int) -> Bool {
        guard let store = saveStore else { return false }
        do {
            let snapshot = try store.load(slot: slot)
            saveLoadMode = nil
            showMenu = false
            messagesHiddenByUser = false
            HapticsManager.shared.saveCompleted()
            vm.restore(snapshot)
            refreshFlags()
            return true
        } catch {
            HapticsManager.shared.refused()
            showToast(String(describing: error))
            return false
        }
    }

    func delete(slot: Int) {
        guard let store = saveStore else { return }
        do {
            try store.delete(slot: slot)
            slotsVersion += 1
            HapticsManager.shared.gestureToggle()
        } catch {
            HapticsManager.shared.refused()
            showToast(String(describing: error))
        }
    }

    func toggleLock(slot: Int) {
        guard let store = saveStore else { return }
        do {
            try store.toggleLock(slot: slot)
            slotsVersion += 1
            HapticsManager.shared.gestureToggle()
        } catch {
            HapticsManager.shared.refused()
        }
    }

    func rememberPage(_ page: Int, mode: SaveLoadMode) {
        if mode == .save {
            saveStore?.savePage = page
        } else {
            saveStore?.loadPage = page
        }
    }

    func initialPage(for mode: SaveLoadMode) -> Int {
        mode == .save ? (saveStore?.savePage ?? 0) : (saveStore?.loadPage ?? 0)
    }

    // MARK: Toast

    func showToast(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }
}
