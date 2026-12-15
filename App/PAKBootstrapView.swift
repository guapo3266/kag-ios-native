import KAGCore
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// Locates and validates `assets.pak`.
///
/// Order: bundled `assets.pak` (`Bundle.main`), a copy previously imported into
/// `Application Support/KAGGame/assets.pak`, a linked (bookmarked, opened-in-place) file from
/// the Files app. Otherwise a native onboarding screen offers `fileImporter`.
@MainActor
final class PAKLibrary: ObservableObject {
    enum Phase: Equatable {
        case searching
        case needsImport(message: String?)
        case importing(String)
        case ready
    }

    @Published var phase: Phase = .searching
    @Published private(set) var session: GameSession?
    private var securityScopedURL: URL?

    static let bookmarkKey = "KAGLinkedPakBookmark"

    static var importedURL: URL? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else {
            return nil
        }
        return base.appendingPathComponent("KAGGame", isDirectory: true).appendingPathComponent("assets.pak")
    }

    private enum Candidate {
        case file(URL)
        case bookmark(URL, scoped: Bool, stale: Bool)

        var url: URL {
            switch self {
            case .file(let url), .bookmark(let url, _, _):
                return url
            }
        }
    }

    /// Carries an opened archive out of the background task that decoded its table of contents.
    private final class OpenedArchive: @unchecked Sendable {
        let result: Result<PAKArchive, Error>

        init(_ result: Result<PAKArchive, Error>) {
            self.result = result
        }
    }

    private var isOpening = false
    private var activeName: String?
    private var activeFolder: String?

    func locate() {
        guard !isOpening else { return }
        phase = .searching
        var candidates: [Candidate] = []
        if let bundled = Bundle.main.url(forResource: "assets", withExtension: "pak") {
            candidates.append(.file(bundled))
        }
        var imported: URL?
        if let url = PAKLibrary.importedURL, FileManager.default.fileExists(atPath: url.path) {
            imported = url
        }
        // File Sharing (Finder / iTunes) drops files into Documents.
        var shared: URL?
        if let documents = try? FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false) {
            let url = documents.appendingPathComponent("assets.pak")
            if FileManager.default.fileExists(atPath: url.path) {
                shared = url
            }
        }
        // A newer assets.pak copied into Documents must win over an older one imported earlier
        // (and the other way round), so the most recently written or placed copy goes first.
        if let imported = imported, let shared = shared, PAKLibrary.freshness(of: shared) > PAKLibrary.freshness(of: imported) {
            candidates.append(.file(shared))
            candidates.append(.file(imported))
        } else {
            if let imported = imported { candidates.append(.file(imported)) }
            if let shared = shared { candidates.append(.file(shared)) }
        }
        if let data = UserDefaults.standard.data(forKey: PAKLibrary.bookmarkKey) {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) {
                let scoped = url.startAccessingSecurityScopedResource()
                candidates.append(.bookmark(url, scoped: scoped, stale: stale))
            } else {
                UserDefaults.standard.removeObject(forKey: PAKLibrary.bookmarkKey)
            }
        }
        mountCandidates(candidates)
    }

    /// When a copy was last written or placed on the device: Finder keeps the original
    /// modification date when it copies a file, so the creation date of the copy counts too.
    static func freshness(of url: URL) -> Date {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
        return max(values?.contentModificationDate ?? .distantPast, values?.creationDate ?? .distantPast)
    }

    private func mountCandidates(_ candidates: [Candidate]) {
        isOpening = true
        Task { @MainActor in
            await self.mountFirst(candidates)
            self.isOpening = false
        }
    }

    /// Opens the first readable candidate. The 37k-entry table of contents of a full game is a
    /// multi-megabyte JSON document, so it is decoded off the main thread.
    private func mountFirst(_ candidates: [Candidate]) async {
        var lastError: String?
        for candidate in candidates {
            switch await PAKLibrary.openArchive(at: candidate.url) {
            case .success(let archive):
                if case .bookmark(let url, let scoped, let stale) = candidate {
                    if scoped { securityScopedURL = url }
                    if stale, let refreshed = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                        UserDefaults.standard.set(refreshed, forKey: PAKLibrary.bookmarkKey)
                    }
                }
                activeName = candidate.url.lastPathComponent
                activeFolder = candidate.url.deletingLastPathComponent().lastPathComponent
                present(archive)
                return
            case .failure(let error):
                lastError = "No se pudo abrir \(candidate.url.lastPathComponent): \(error)"
                if case .bookmark(let url, let scoped, _) = candidate {
                    if scoped { url.stopAccessingSecurityScopedResource() }
                    UserDefaults.standard.removeObject(forKey: PAKLibrary.bookmarkKey)
                }
            }
        }
        phase = .needsImport(message: lastError)
    }

    private static func openArchive(at url: URL) async -> Result<PAKArchive, Error> {
        let begin = CACurrentMediaTime()
        let opened = await Task.detached(priority: .userInitiated) {
            OpenedArchive(Result { try PAKArchive(url: url) })
        }.value
        PerformanceMonitor.shared.addStartup("abrir pak", seconds: CACurrentMediaTime() - begin)
        return opened.result
    }

    private func present(_ archive: PAKArchive) {
        let begin = CACurrentMediaTime()
        let session = GameSession(assets: archive)
        PerformanceMonitor.shared.addStartup("crear sesión", seconds: CACurrentMediaTime() - begin)
        session.onExit = { [weak self] in
            self?.unmount()
        }
        self.session = session
        phase = .ready
    }

    /// Closes the running game and returns to the file selector (nothing is searched again
    /// automatically, so another assets.pak can be picked).
    func unmount() {
        session = nil
        if let url = securityScopedURL {
            url.stopAccessingSecurityScopedResource()
            securityScopedURL = nil
        }
        var message: String?
        if let name = activeName {
            let folder = activeFolder.map { " (\($0))" } ?? ""
            message = "Se cerró \(name)\(folder). Elige otro archivo o pulsa “Buscar de nuevo” para usar el más reciente."
        }
        activeName = nil
        activeFolder = nil
        phase = .needsImport(message: message)
    }

    /// Copies the picked file into Application Support (works after the source disappears).
    func importCopy(from url: URL) {
        guard let destination = PAKLibrary.importedURL else { return }
        phase = .importing("Copiando \(url.lastPathComponent)…")
        let scoped = url.startAccessingSecurityScopedResource()
        Task.detached(priority: .userInitiated) {
            let result: Result<Void, Error>
            do {
                let fm = FileManager.default
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                let temporary = destination.deletingLastPathComponent().appendingPathComponent("assets.pak.partial")
                try? fm.removeItem(at: temporary)
                try fm.copyItem(at: url, to: temporary)
                _ = try PAKArchive(url: temporary)
                if fm.fileExists(atPath: destination.path) {
                    try fm.removeItem(at: destination)
                }
                try fm.moveItem(at: temporary, to: destination)
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                var mutableDestination = destination
                try? mutableDestination.setResourceValues(values)
                result = .success(())
            } catch {
                result = .failure(error)
            }
            if scoped { url.stopAccessingSecurityScopedResource() }
            await MainActor.run {
                switch result {
                case .success:
                    UserDefaults.standard.removeObject(forKey: PAKLibrary.bookmarkKey)
                    self.phase = .importing("Abriendo \(destination.lastPathComponent)…")
                    self.mountCandidates([.file(destination)])
                case .failure(let error):
                    self.phase = .needsImport(message: "La importación falló: \(error.localizedDescription)")
                }
            }
        }
    }

    /// Opens the file in place (Files app document) and remembers it with a bookmark.
    func link(_ url: URL) {
        guard !isOpening else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        let bookmark: Data
        do {
            bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            if scoped { url.stopAccessingSecurityScopedResource() }
            phase = .needsImport(message: "No se pudo vincular el archivo: \(error.localizedDescription)")
            return
        }
        isOpening = true
        phase = .importing("Abriendo \(url.lastPathComponent)…")
        Task { @MainActor in
            switch await PAKLibrary.openArchive(at: url) {
            case .success(let archive):
                UserDefaults.standard.set(bookmark, forKey: PAKLibrary.bookmarkKey)
                if scoped { self.securityScopedURL = url }
                self.activeName = url.lastPathComponent
                self.activeFolder = url.deletingLastPathComponent().lastPathComponent
                self.present(archive)
            case .failure(let error):
                if scoped { url.stopAccessingSecurityScopedResource() }
                self.phase = .needsImport(message: "No se pudo abrir \(url.lastPathComponent): \(error)")
            }
            self.isOpening = false
        }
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
            } else {
                onboarding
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
                library.phase = .needsImport(message: error.localizedDescription)
            }
        }
    }

    private var onboarding: some View {
        ZStack {
            LinearGradient(colors: [GameTheme.panel, GameTheme.background],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .ignoresSafeArea()
            GeometryReader { proxy in
                // Measure the usable space, leaving the notch and home indicator clear.
                let wide = proxy.size.width >= 600 && typeSize < .xxLarge
                let layout = wide
                    ? AnyLayout(HStackLayout(spacing: 32))
                    : AnyLayout(VStackLayout(spacing: 20))
                ScrollView {
                    layout {
                        introduction
                        importStatus
                    }
                    .frame(maxWidth: wide ? 820 : 480)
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
                Text("Compilación \(BuildInfo.label)")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.68))
            }
            if case .needsImport = library.phase {
                Text("Elige el archivo **assets.pak** de tu juego en la app Archivos.")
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

    private var importStatus: some View {
        VStack(spacing: 12) {
            switch library.phase {
            case .searching:
                ProgressView("Buscando assets.pak…")
            case .importing(let message):
                ProgressView(message)
            case .needsImport(let message):
                if let message = message {
                    Text(message)
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                importButton("Copiar a la app", icon: "square.and.arrow.down", link: false)
                importButton("Vincular sin copiar", icon: "link", link: true)
                Button {
                    HapticsManager.shared.buttonPress()
                    library.locate()
                } label: {
                    Label("Buscar de nuevo", systemImage: "arrow.clockwise")
                        .font(.body.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(GameTheme.accent)
                        .contentShape(Rectangle())
                }
                .buttonStyle(GameButtonStyle())
            case .ready:
                ProgressView()
            }
        }
        .foregroundStyle(.white)
        .tint(GameTheme.accent)
        .frame(maxWidth: .infinity)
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
                .foregroundStyle(link ? Color.white : GameTheme.ink)
                .background(link ? GameTheme.control : GameTheme.accent, in: RoundedRectangle(cornerRadius: 14))
                .contentShape(Rectangle())
        }
        .buttonStyle(GameButtonStyle())
        .accessibilityHint(link ? "Conserva el archivo en su ubicación original." : "Guarda una copia dentro de la app.")
    }
}
