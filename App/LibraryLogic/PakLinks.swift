import Foundation

/// The games played from where the player keeps them, without a copy in the app. Each one is a
/// bookmark and the name its file had when it was chosen. Kept apart from the views so the rules can
/// be tested (Swift package target `LibraryLogic`); `PAKLibrary` owns one.
///
/// A link is only forgotten when the player removes it. Its file can be out of reach for a while (a
/// drive that is not connected, a permission that iOS gives back later), so one that does not open is
/// reported as missing and tried again the next time.
public struct PakLinks {
    public struct Link: Equatable {
        public let name: String
        public var bookmark: Data

        public init(name: String, bookmark: Data) {
            self.name = name
            self.bookmark = bookmark
        }
    }

    /// A link whose file can be read now. `scoped`: access was granted and has to be given back.
    public struct Found {
        public let name: String
        public let url: URL
        public let scoped: Bool
    }

    public private(set) var links: [Link] = []

    public init() {}

    /// `stored` is what `stored` returned. `bookmarks` are the ones kept by the versions that did not
    /// save the name: it is read from the bookmark itself.
    public init(stored: [[String: Any]], bookmarks: [Data] = []) {
        for entry in stored {
            guard let name = entry["name"] as? String, let bookmark = entry["bookmark"] as? Data else { continue }
            add(Link(name: name, bookmark: bookmark))
        }
        for bookmark in bookmarks {
            guard let name = PakLinks.name(in: bookmark) else { continue }
            add(Link(name: name, bookmark: bookmark))
        }
    }

    public var stored: [[String: Any]] {
        links.map { ["name": $0.name, "bookmark": $0.bookmark] }
    }

    /// Two files with the same name are the same game: the last one chosen stands.
    public mutating func add(_ link: Link) {
        if let index = index(of: link.name) {
            links[index] = link
        } else {
            links.append(link)
        }
    }

    public mutating func remove(_ name: String) {
        links.removeAll { PakLinks.same($0.name, name) }
    }

    /// Looks for every file. `accepts` tells whether what is there now is a game. A bookmark that iOS
    /// reports as out of date is replaced; one that fails is left as it was.
    public mutating func resolve(accepts: (URL) -> Bool) -> (found: [Found], missing: [String]) {
        var found: [Found] = []
        var missing: [String] = []
        for index in links.indices {
            let link = links[index]
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: link.bookmark, options: [], relativeTo: nil,
                                     bookmarkDataIsStale: &stale) else {
                missing.append(link.name)
                continue
            }
            let scoped = url.startAccessingSecurityScopedResource()
            guard accepts(url) else {
                if scoped { url.stopAccessingSecurityScopedResource() }
                missing.append(link.name)
                continue
            }
            if stale, let fresh = try? PakLinks.bookmark(for: url) { links[index].bookmark = fresh }
            found.append(Found(name: link.name, url: url, scoped: scoped))
        }
        return (found, missing)
    }

    public static func bookmark(for url: URL) throws -> Data {
        try url.bookmarkData(options: [], includingResourceValuesForKeys: [.nameKey], relativeTo: nil)
    }

    private func index(of name: String) -> Int? {
        links.firstIndex { PakLinks.same($0.name, name) }
    }

    private static func same(_ one: String, _ other: String) -> Bool {
        one.lowercased() == other.lowercased()
    }

    private static func name(in bookmark: Data) -> String? {
        if let name = URL.resourceValues(forKeys: [.nameKey], fromBookmarkData: bookmark)?.name { return name }
        var stale = false
        return (try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil,
                         bookmarkDataIsStale: &stale))?.lastPathComponent
    }
}
