import CryptoKit
import KAGCore
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// Engine of a `.pak`, detected from its first 8 bytes.
enum PakEngine: String {
    case kag = "KAG"
    case diesel = "Diesel"

    static func detect(_ url: URL) -> PakEngine? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 8), head.count == 8 else { return nil }
        if head == Data("KAGPAK01".utf8) { return .kag }
        if head == Data("SQPAK01".utf8) + Data([0]) { return .diesel }
        return nil
    }
}

/// One game found on the device.
struct PakItem: Identifiable, Equatable {
    enum Origin {
        case bundled, documents, imported, linked
    }

    let url: URL
    let engine: PakEngine
    let size: Int64
    let date: Date
    let origin: Origin
    /// Survives reinstalls (container paths change): origin + file name.
    let stableId: String

    var id: String { stableId }
    var name: String { url.deletingPathExtension().lastPathComponent }
    /// The name under which `PakLinks` keeps it, if it is a linked game.
    var linkName: String? { origin == .linked ? String(stableId.dropFirst("linked:".count)) : nil }
}

/// Finds every `.pak` (KAGPAK01 or SQPAK01) in the bundle, Documents (File Sharing),
/// `Application Support/KAGGame/` and linked files, and starts the right engine. With a single
/// game it starts at once; with several it shows the library.
@MainActor
final class PAKLibrary: ObservableObject {
    enum Phase: Equatable {
        case searching
        case library(message: String?)
        case copying(name: String)
        case opening(id: String)
        case ready
    }

    @Published var phase: Phase = .searching
    @Published private(set) var items: [PakItem] = []
    @Published private(set) var session: GameSession?
    @Published private(set) var dieselSession: DieselSession?
    @Published private(set) var covers: [String: UIImage] = [:]
    @Published private(set) var titles: [String: String] = [:]
    @Published private(set) var lastPlayed: PakItem?
    /// Linked games whose file cannot be read now, by file name.
    @Published private(set) var missing: [String] = []
    /// Games whose file has already been asked for a name and a picture.
    @Published private(set) var introduced: Set<String> = []

    static let linksKey = "KAGLinkedPaks"
    /// Where the versions before `linksKey` kept their bookmarks.
    static let bookmarksKey = "KAGLinkedPakBookmarks"
    static let legacyBookmarkKey = "KAGLinkedPakBookmark"
    static let lastPlayedKey = "PAKLastPlayed"

    private var scopedURLs: [URL] = []
    private var isOpening = false
    private lazy var links = PAKLibrary.storedLinks() {
        didSet { UserDefaults.standard.set(links.stored, forKey: PAKLibrary.linksKey) }
    }

    /// The game to go on with comes first.
    var shelf: [PakItem] {
        guard let last = lastPlayed else { return items }
        return [last] + items.filter { $0.id != last.id }
    }

    func title(of item: PakItem) -> String { titles[item.id] ?? item.name }

    /// The cover and the title of a linked game are kept while its file is away.
    static func linkId(_ name: String) -> String { "linked:\(name)" }

    func title(ofMissing name: String) -> String {
        titles[PAKLibrary.linkId(name)] ?? (name as NSString).deletingPathExtension
    }

    /// The app's own folder in Files: a game moved there shows up without taking the space twice.
    static var folderInFiles: URL? {
        guard let documents = try? FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                           appropriateFor: nil, create: true) else { return nil }
        var parts = URLComponents(url: documents, resolvingAgainstBaseURL: false)
        parts?.scheme = "shareddocuments"
        return parts?.url
    }

    static var importFolder: URL? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true) else { return nil }
        return base.appendingPathComponent("KAGGame", isDirectory: true)
    }

    /// When a copy was last written or placed on the device: Finder keeps the original
    /// modification date when it copies a file, so the creation date of the copy counts too.
    static func freshness(of url: URL) -> Date {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
        return max(values?.contentModificationDate ?? .distantPast, values?.creationDate ?? .distantPast)
    }

    private static func pakFiles(in folder: URL?) -> [URL] {
        guard let folder = folder,
              let urls = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                                       options: [.skipsHiddenFiles]) else { return [] }
        return urls.filter { $0.pathExtension.lowercased() == "pak" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func makeItem(_ url: URL, origin: PakItem.Origin, stableId: String) -> PakItem? {
        guard let engine = PakEngine.detect(url) else { return nil }
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return PakItem(url: url, engine: engine, size: Int64(values?.fileSize ?? 0), date: freshness(of: url),
                       origin: origin, stableId: stableId)
    }

    /// Same game copied twice (e.g. imported and also left in Documents): size + first 64 KB.
    private static func fingerprint(_ item: PakItem) -> String {
        var head = Data()
        if let handle = try? FileHandle(forReadingFrom: item.url) {
            head = (try? handle.read(upToCount: 65_536)) ?? Data()
            try? handle.close()
        }
        let digest = SHA256.hash(data: head).map { String(format: "%02x", $0) }.joined()
        return "\(item.size)-\(digest)"
    }

    private static func storedLinks() -> PakLinks {
        let defaults = UserDefaults.standard
        let stored = defaults.array(forKey: linksKey) as? [[String: Any]] ?? []
        var bookmarks = defaults.array(forKey: bookmarksKey) as? [Data] ?? []
        if let legacy = defaults.data(forKey: legacyBookmarkKey) { bookmarks.append(legacy) }
        let links = PakLinks(stored: stored, bookmarks: bookmarks)
        if !bookmarks.isEmpty {
            defaults.set(links.stored, forKey: linksKey)
            defaults.removeObject(forKey: bookmarksKey)
            defaults.removeObject(forKey: legacyBookmarkKey)
        }
        return links
    }

    private func scan() -> (items: [PakItem], missing: [String]) {
        for url in scopedURLs { url.stopAccessingSecurityScopedResource() }
        scopedURLs.removeAll()
        var found: [PakItem] = []
        for url in (Bundle.main.urls(forResourcesWithExtension: "pak", subdirectory: nil) ?? []) {
            if let item = PAKLibrary.makeItem(url, origin: .bundled, stableId: "bundle:\(url.lastPathComponent)") { found.append(item) }
        }
        let documents = try? FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        for url in PAKLibrary.pakFiles(in: documents) {
            if let item = PAKLibrary.makeItem(url, origin: .documents, stableId: "documents:\(url.lastPathComponent)") { found.append(item) }
        }
        for url in PAKLibrary.pakFiles(in: PAKLibrary.importFolder) {
            if let item = PAKLibrary.makeItem(url, origin: .imported, stableId: "imported:\(url.lastPathComponent)") { found.append(item) }
        }
        let linked = links.resolve { PakEngine.detect($0) != nil }
        for link in linked.found {
            if link.scoped { scopedURLs.append(link.url) }
            if let item = PAKLibrary.makeItem(link.url, origin: .linked, stableId: PAKLibrary.linkId(link.name)) {
                found.append(item)
            }
        }
        // Duplicates keep the most recently placed copy (an updated assets.pak wins).
        var byPrint: [String: PakItem] = [:]
        var order: [String] = []
        for item in found {
            let print = PAKLibrary.fingerprint(item)
            if let existing = byPrint[print] {
                if item.date > existing.date { byPrint[print] = item }
            } else {
                byPrint[print] = item
                order.append(print)
            }
        }
        var unique = order.compactMap { byPrint[$0] }
        // Same file name in different folders: the fresher one stands for the game.
        var byName: [String: PakItem] = [:]
        for item in unique {
            let key = item.url.lastPathComponent.lowercased()
            if let existing = byName[key], existing.date >= item.date { continue }
            byName[key] = item
        }
        unique = unique.filter { byName[$0.url.lastPathComponent.lowercased()]?.id == $0.id }
        return (unique.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending },
                // A game that is also here by another way is not missing.
                linked.missing.filter { byName[$0.lowercased()] == nil })
    }

    private func refresh() {
        (items, missing) = scan()
        let lastId = UserDefaults.standard.string(forKey: PAKLibrary.lastPlayedKey)
        lastPlayed = items.first { $0.id == lastId }
        for id in items.map(\.id) + missing.map(PAKLibrary.linkId) {
            if covers[id] == nil { covers[id] = GameCovers.image(for: id) }
            titles[id] = GameCovers.title(for: id)
        }
    }

    /// A drive that was connected or a file that was put back while the app was away.
    func lookForMissing() {
        guard case .library = phase, !missing.isEmpty else { return }
        refresh()
    }

    /// Opens a missing game if its file is back. Returns false if the file has to be chosen again.
    func openMissing(_ name: String) -> Bool {
        guard case .library = phase else { return true }
        refresh()
        guard let item = items.first(where: {
            $0.id == PAKLibrary.linkId(name) || $0.url.lastPathComponent.lowercased() == name.lowercased()
        }) else { return false }
        open(item)
        return true
    }

    /// Gives the games not played yet the name and the title screen they carry inside.
    func introduceGames() async {
        guard case .library = phase else { return }
        for item in items where covers[item.id] == nil && !introduced.contains(item.id) {
            let found = await GameCovers.introduce(item.url, engine: item.engine, id: item.id)
            if titles[item.id] == nil, let title = found.title {
                GameCovers.store(title: title, for: item.id)
                titles[item.id] = GameCovers.title(for: item.id)
            }
            if covers[item.id] == nil { covers[item.id] = found.cover }
            introduced.insert(item.id)
            if Task.isCancelled { return }
        }
    }

    /// Names and sizes of the files that can arrive from outside the app (Finder, Files).
    private static func folderContents() -> [String: Int] {
        var sizes: [String: Int] = [:]
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        for url in pakFiles(in: documents) {
            // A new URL each time: resource values are cached in the URL.
            sizes[url.lastPathComponent] = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        }
        return sizes
    }

    /// Keeps the library up to date while it is on screen. A file that is still being copied keeps
    /// growing: it shows up once two looks in a row agree.
    func watchFolder() async {
        var shown = PAKLibrary.folderContents()
        var previous = shown
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, case .library = phase else { continue }
            let now = PAKLibrary.folderContents()
            if now == previous && now != shown {
                shown = now
                refresh()
                await introduceGames()
            }
            previous = now
        }
    }

    /// Rescans the device. `autoStart`: a single game starts immediately.
    func locate(autoStart: Bool = true, message: String? = nil) {
        guard !isOpening else { return }
        phase = .searching
        let begin = CACurrentMediaTime()
        refresh()
        PerformanceMonitor.shared.addStartup("buscar .pak", seconds: CACurrentMediaTime() - begin)
        if autoStart, items.count == 1, missing.isEmpty, let only = items.first {
            open(only)
        } else {
            phase = .library(message: message)
        }
    }

    private final class Opened: @unchecked Sendable {
        let kag: PAKArchive?
        let diesel: DSLArchive?
        let error: String?

        init(kag: PAKArchive? = nil, diesel: DSLArchive? = nil, error: String? = nil) {
            self.kag = kag
            self.diesel = diesel
            self.error = error
        }
    }

    /// Opens the archive off the main thread (a full game's table of contents is large).
    private static func openArchive(_ url: URL, engine: PakEngine) async -> Opened {
        let begin = CACurrentMediaTime()
        let opened = await Task.detached(priority: .userInitiated) { () -> Opened in
            switch engine {
            case .kag:
                do {
                    return Opened(kag: try PAKArchive(url: url))
                } catch {
                    return Opened(error: "\(error)")
                }
            case .diesel:
                do {
                    return Opened(diesel: try DSLArchive(path: url.path))
                } catch {
                    return Opened(error: error.localizedDescription)
                }
            }
        }.value
        PerformanceMonitor.shared.addStartup("abrir pak", seconds: CACurrentMediaTime() - begin)
        return opened
    }

    func open(_ item: PakItem) {
        guard !isOpening else { return }
        isOpening = true
        phase = .opening(id: item.id)
        Task { @MainActor in
            let opened = await PAKLibrary.openArchive(item.url, engine: item.engine)
            self.isOpening = false
            if let message = opened.error {
                self.refresh()
                self.phase = .library(message: "\(item.url.lastPathComponent): \(message)")
                return
            }
            UserDefaults.standard.set(item.id, forKey: PAKLibrary.lastPlayedKey)
            self.lastPlayed = item
            let begin = CACurrentMediaTime()
            if let archive = opened.kag {
                let session = GameSession(assets: archive)
                session.onExit = { [weak self] in
                    self?.rememberScene()
                    self?.unmount()
                }
                self.session = session
            } else if let archive = opened.diesel {
                let session = DieselSession(archive: archive)
                session.onExit = { [weak self] in self?.unmount() }
                session.onLeavingScene = { [weak self] in self?.remember(scene: $0) }
                self.dieselSession = session
            }
            PerformanceMonitor.shared.addStartup("crear sesión", seconds: CACurrentMediaTime() - begin)
            self.phase = .ready
        }
    }

    /// Closes the running game and returns to the library.
    func unmount() {
        session = nil
        dieselSession = nil
        locate(autoStart: false)
    }

    /// The running game's cover becomes `scene`, and its name the one the game gives itself.
    private func remember(scene: CGImage) {
        guard let item = lastPlayed, let title = session?.title ?? dieselSession?.title else { return }
        GameCovers.store(title: title, for: item.id)
        titles[item.id] = GameCovers.title(for: item.id)
        Task { @MainActor in
            if let cover = await GameCovers.store(scene: scene, for: item.id) { self.covers[item.id] = cover }
        }
    }

    /// KAG sessions do not report their scene: it is read from the stage. (Diesel ones do, before
    /// they empty it.)
    func rememberScene() {
        guard let png = session?.scene.snapshotPNG(maxWidth: 1280), let image = UIImage(data: png)?.cgImage else { return }
        remember(scene: image)
    }

    /// Copies the picked file into Application Support/KAGGame/ (works after the source disappears).
    func importCopy(from url: URL) {
        guard let folder = PAKLibrary.importFolder, !isOpening else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        let name = url.pathExtension.lowercased() == "pak" ? url.lastPathComponent : url.lastPathComponent + ".pak"
        phase = .copying(name: (name as NSString).deletingPathExtension)
        let destination = folder.appendingPathComponent(name)
        Task.detached(priority: .userInitiated) {
            var failure: String?
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                let temporary = folder.appendingPathComponent(name + ".partial")
                try? fm.removeItem(at: temporary)
                try fm.copyItem(at: url, to: temporary)
                switch PakEngine.detect(temporary) {
                case .kag:
                    _ = try PAKArchive(url: temporary)
                case .diesel:
                    _ = try DSLArchive(path: temporary.path)
                case nil:
                    try? fm.removeItem(at: temporary)
                    throw NSError(domain: "PAKLibrary", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "no es un juego de KAG ni de Diesel."])
                }
                if fm.fileExists(atPath: destination.path) {
                    try fm.removeItem(at: destination)
                }
                try fm.moveItem(at: temporary, to: destination)
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                var mutable = destination
                try? mutable.setResourceValues(values)
            } catch {
                failure = error.localizedDescription
            }
            if scoped { url.stopAccessingSecurityScopedResource() }
            let failed = failure
            await MainActor.run {
                if let failed = failed {
                    self.phase = .library(message: "\(name): \(failed)")
                    return
                }
                self.refresh()
                if let item = self.items.first(where: { $0.origin == .imported && $0.url.lastPathComponent == name }) {
                    self.open(item)
                } else {
                    self.phase = .library(message: nil)
                }
            }
        }
    }

    /// Opens the file in place (Files app document) and remembers it with a bookmark.
    func link(_ url: URL) {
        guard !isOpening else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard PakEngine.detect(url) != nil else {
            phase = .library(message: "\(url.lastPathComponent): no es un juego de KAG ni de Diesel.")
            return
        }
        do {
            links.add(PakLinks.Link(name: url.lastPathComponent, bookmark: try PakLinks.bookmark(for: url)))
        } catch {
            phase = .library(message: "\(url.lastPathComponent): \(error.localizedDescription)")
            return
        }
        refresh()
        if let item = items.first(where: { $0.id == PAKLibrary.linkId(url.lastPathComponent) }) {
            open(item)
        } else {
            phase = .library(message: nil)
        }
    }

    /// Forgets a linked file (the file itself is not touched).
    func unlink(_ name: String) {
        links.remove(name)
        locate(autoStart: false)
    }
}

struct PAKBootstrapView: View {
    @StateObject private var library = PAKLibrary()
    @State private var showImporter = false
    @State private var linkMode = false

    private var allowedTypes: [UTType] {
        var types: [UTType] = []
        if let pak = UTType(filenameExtension: "pak") {
            types.append(pak)
        }
        types.append(.data)
        return types
    }

    var body: some View {
        Group {
            if let session = library.session, library.phase == .ready {
                GameContainerView(session: session)
                    .id(ObjectIdentifier(session))
            } else if let session = library.dieselSession, library.phase == .ready {
                DieselContainerView(session: session)
                    .id(ObjectIdentifier(session))
            } else {
                LibraryView(library: library) { link in
                    linkMode = link
                    showImporter = true
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            library.lookForMissing()
        }
        .onAppear {
            if library.phase == .searching {
                library.locate()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            library.rememberScene()
        }
        .onOpenURL { url in
            library.importCopy(from: url)
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: allowedTypes) { result in
            switch result {
            case .success(let url):
                if linkMode {
                    library.link(url)
                } else {
                    library.importCopy(from: url)
                }
            case .failure(let error):
                library.phase = .library(message: error.localizedDescription)
            }
        }
    }
}
