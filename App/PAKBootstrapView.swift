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
    enum Origin: String {
        case bundled = "Incluido en la app"
        case documents = "Carpeta de la app"
        case imported = "Importado"
        case linked = "Vinculado"
    }

    let url: URL
    let engine: PakEngine
    let size: Int64
    let date: Date
    let origin: Origin
    /// Survives reinstalls (container paths change): origin + file name, or the bookmark index.
    let stableId: String

    var id: String { stableId }
    var name: String { url.deletingPathExtension().lastPathComponent }
}

/// Finds every `.pak` (KAGPAK01 or SQPAK01) in the bundle, Documents (File Sharing),
/// `Application Support/KAGGame/` and linked files, and starts the right engine. With a single
/// game it starts at once; with several it shows the library.
@MainActor
final class PAKLibrary: ObservableObject {
    enum Phase: Equatable {
        case searching
        case library(message: String?)
        case importing(String)
        case ready
    }

    @Published var phase: Phase = .searching
    @Published private(set) var items: [PakItem] = []
    @Published private(set) var session: GameSession?
    @Published private(set) var dieselSession: DieselSession?
    @Published private(set) var lastPlayed: PakItem?

    static let bookmarksKey = "KAGLinkedPakBookmarks"
    static let legacyBookmarkKey = "KAGLinkedPakBookmark"
    static let lastPlayedKey = "PAKLastPlayed"

    private var scopedURLs: [URL] = []
    private var isOpening = false
    private var activeName: String?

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

    private func bookmarks() -> [Data] {
        var list = UserDefaults.standard.array(forKey: PAKLibrary.bookmarksKey) as? [Data] ?? []
        if let legacy = UserDefaults.standard.data(forKey: PAKLibrary.legacyBookmarkKey) {
            list.append(legacy)
            UserDefaults.standard.removeObject(forKey: PAKLibrary.legacyBookmarkKey)
            UserDefaults.standard.set(list, forKey: PAKLibrary.bookmarksKey)
        }
        return list
    }

    private func scan() -> [PakItem] {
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
        var kept: [Data] = []
        for data in bookmarks() {
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
                continue
            }
            let scoped = url.startAccessingSecurityScopedResource()
            guard let item = PAKLibrary.makeItem(url, origin: .linked, stableId: "linked:\(url.lastPathComponent)") else {
                if scoped { url.stopAccessingSecurityScopedResource() }
                continue
            }
            if scoped { scopedURLs.append(url) }
            let refreshed = stale ? (try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)) : nil
            kept.append(refreshed ?? data)
            found.append(item)
        }
        UserDefaults.standard.set(kept, forKey: PAKLibrary.bookmarksKey)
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
        return unique.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Rescans the device. `autoStart`: a single game starts immediately.
    func locate(autoStart: Bool = true, message: String? = nil) {
        guard !isOpening else { return }
        phase = .searching
        let begin = CACurrentMediaTime()
        items = scan()
        PerformanceMonitor.shared.addStartup("buscar .pak", seconds: CACurrentMediaTime() - begin)
        let lastId = UserDefaults.standard.string(forKey: PAKLibrary.lastPlayedKey)
        lastPlayed = items.first { $0.id == lastId }
        if autoStart, items.count == 1, let only = items.first {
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
        phase = .importing("Abriendo \(item.name)…")
        Task { @MainActor in
            let opened = await PAKLibrary.openArchive(item.url, engine: item.engine)
            self.isOpening = false
            if let message = opened.error {
                self.phase = .library(message: "No se pudo abrir \(item.url.lastPathComponent): \(message)")
                return
            }
            UserDefaults.standard.set(item.id, forKey: PAKLibrary.lastPlayedKey)
            self.lastPlayed = item
            self.activeName = item.url.lastPathComponent
            let begin = CACurrentMediaTime()
            if let archive = opened.kag {
                let session = GameSession(assets: archive)
                session.onExit = { [weak self] in self?.unmount() }
                self.session = session
            } else if let archive = opened.diesel {
                let session = DieselSession(archive: archive)
                session.onExit = { [weak self] in self?.unmount() }
                self.dieselSession = session
            }
            PerformanceMonitor.shared.addStartup("crear sesión", seconds: CACurrentMediaTime() - begin)
            self.phase = .ready
        }
    }

    /// Closes the running game and returns to the library ("Cambiar juego" in both engines).
    func unmount() {
        session = nil
        dieselSession = nil
        let message = activeName.map { "Se cerró \($0). Elige otro juego o importa uno nuevo." }
        activeName = nil
        locate(autoStart: false, message: message)
    }

    /// Copies the picked file into Application Support/KAGGame/ (works after the source disappears).
    func importCopy(from url: URL) {
        guard let folder = PAKLibrary.importFolder, !isOpening else { return }
        phase = .importing("Copiando \(url.lastPathComponent)…")
        let scoped = url.startAccessingSecurityScopedResource()
        let name = url.pathExtension.lowercased() == "pak" ? url.lastPathComponent : url.lastPathComponent + ".pak"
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
                                  userInfo: [NSLocalizedDescriptionKey: "no es un .pak de KAG (KAGPAK01) ni de Diesel (SQPAK01)"])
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
                    self.phase = .library(message: "La importación falló: \(failed)")
                    return
                }
                self.items = self.scan()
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
            phase = .library(message: "\(url.lastPathComponent) no es un .pak de KAG ni de Diesel.")
            return
        }
        do {
            let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            var list = bookmarks()
            list.append(bookmark)
            UserDefaults.standard.set(list, forKey: PAKLibrary.bookmarksKey)
        } catch {
            phase = .library(message: "No se pudo vincular el archivo: \(error.localizedDescription)")
            return
        }
        items = scan()
        if let item = items.first(where: { $0.origin == .linked && $0.url.lastPathComponent == url.lastPathComponent }) {
            open(item)
        } else {
            phase = .library(message: nil)
        }
    }

    /// Forgets a linked file (the file itself is not touched).
    func unlink(_ item: PakItem) {
        guard item.origin == .linked else { return }
        let list = bookmarks().filter { data in
            var stale = false
            let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
            return url?.lastPathComponent != item.url.lastPathComponent
        }
        UserDefaults.standard.set(list, forKey: PAKLibrary.bookmarksKey)
        locate(autoStart: false)
    }
}

struct PAKBootstrapView: View {
    @StateObject private var library = PAKLibrary()
    @State private var showImporter = false
    @State private var linkMode = false
    @Environment(\.dynamicTypeSize) private var typeSize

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
                libraryScreen
            }
        }
        .onAppear {
            if library.phase == .searching {
                library.locate()
            }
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

    private var libraryScreen: some View {
        ZStack {
            LinearGradient(colors: [GameTheme.panel, GameTheme.background],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .ignoresSafeArea()
            GeometryReader { proxy in
                let wide = proxy.size.width >= 600 && typeSize < .xxLarge
                let layout = wide
                    ? AnyLayout(HStackLayout(alignment: .top, spacing: 32))
                    : AnyLayout(VStackLayout(spacing: 20))
                ScrollView {
                    layout {
                        introduction
                        VStack(spacing: 12) {
                            status
                            if case .library = library.phase {
                                gameList
                                actions
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .frame(maxWidth: wide ? 900 : 520)
                    .frame(maxWidth: .infinity, minHeight: max(0, proxy.size.height - 32))
                    .padding(16)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 14) {
            Image(systemName: "books.vertical.fill")
                .font(.system(size: 36, weight: .medium))
                .foregroundStyle(GameTheme.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("KAG Native")
                    .font(.largeTitle.bold())
                    .foregroundStyle(.white)
                    .accessibilityAddTraits(.isHeader)
                Text("Compilación \(BuildInfo.label) · motores KAG y Diesel")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.68))
            }
            if case .library = library.phase, library.items.isEmpty {
                Text("Elige el archivo **.pak** de tu juego en la app Archivos.")
                    .font(.body)
                    .foregroundStyle(.white)
                Text("También puedes copiarlo a la carpeta de la app desde Finder o iTunes y volver a buscarlo.")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.72))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var status: some View {
        switch library.phase {
        case .searching:
            ProgressView("Buscando juegos…")
                .tint(GameTheme.accent)
                .foregroundStyle(.white)
        case .importing(let message):
            ProgressView(message)
                .tint(GameTheme.accent)
                .foregroundStyle(.white)
        case .library(let message):
            if let message = message {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .ready:
            ProgressView()
        }
    }

    @ViewBuilder
    private var gameList: some View {
        if let last = library.lastPlayed, library.items.count > 1 {
            Button {
                HapticsManager.shared.buttonPress()
                library.open(last)
            } label: {
                Label("Continuar: \(last.name)", systemImage: "play.fill")
                    .font(.headline)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .foregroundStyle(GameTheme.ink)
                    .background(GameTheme.accent, in: RoundedRectangle(cornerRadius: 14))
                    .contentShape(Rectangle())
            }
            .buttonStyle(GameButtonStyle())
            .accessibilityHint("Abre el último juego usado.")
        }
        ForEach(library.items) { item in
            Button {
                HapticsManager.shared.buttonPress()
                library.open(item)
            } label: {
                PakRow(item: item, isLast: item.id == library.lastPlayed?.id)
            }
            .buttonStyle(GameButtonStyle())
            .contextMenu {
                if item.origin == .linked {
                    Button(role: .destructive) {
                        library.unlink(item)
                    } label: {
                        Label("Quitar vínculo", systemImage: "xmark.circle")
                    }
                }
            }
        }
    }

    private var actions: some View {
        VStack(spacing: 10) {
            importButton("Importar .pak", icon: "square.and.arrow.down", link: false)
            importButton("Vincular sin copiar", icon: "link", link: true)
            Button {
                HapticsManager.shared.buttonPress()
                library.locate(autoStart: false)
            } label: {
                Label("Buscar de nuevo", systemImage: "arrow.clockwise")
                    .font(.body.weight(.medium))
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .foregroundStyle(GameTheme.accent)
                    .contentShape(Rectangle())
            }
            .buttonStyle(GameButtonStyle())
        }
        .padding(.top, 4)
    }

    private func importButton(_ title: String, icon: String, link: Bool) -> some View {
        Button {
            HapticsManager.shared.buttonPress()
            linkMode = link
            showImporter = true
        } label: {
            Label(title, systemImage: icon)
                .font(.headline)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 52)
                .foregroundStyle(link || !library.items.isEmpty ? Color.white : GameTheme.ink)
                .background(link || !library.items.isEmpty ? GameTheme.control : GameTheme.accent,
                            in: RoundedRectangle(cornerRadius: 14))
                .contentShape(Rectangle())
        }
        .buttonStyle(GameButtonStyle())
        .accessibilityHint(link ? "Conserva el archivo en su ubicación original." : "Guarda una copia dentro de la app.")
    }
}

/// Library row: name, engine, size, date and where the file lives.
private struct PakRow: View {
    let item: PakItem
    let isLast: Bool

    private static let sizeFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: item.engine == .kag ? "text.book.closed.fill" : "gamecontroller.fill")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(GameTheme.accent)
                .frame(width: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(item.name)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(item.engine.rawValue)
                        .font(.caption.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .foregroundStyle(GameTheme.ink)
                        .background(GameTheme.accent, in: Capsule())
                    if isLast {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.caption)
                            .foregroundStyle(GameTheme.accent)
                            .accessibilityLabel("Último usado")
                    }
                }
                Text("\(PakRow.sizeFormatter.string(fromByteCount: item.size)) · \(item.date.formatted(date: .abbreviated, time: .shortened)) · \(item.origin.rawValue)")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white.opacity(0.5))
                .accessibilityHidden(true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
        .background(GameTheme.control, in: RoundedRectangle(cornerRadius: 14))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
