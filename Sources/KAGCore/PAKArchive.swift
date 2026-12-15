import Foundation

/// One table-of-contents entry of a `KAGPAK01` container (or of a loose asset directory).
public struct PAKEntry: Equatable {
    /// Normalised lowercase key (`fgimage/demo/eyes.png`).
    public let key: String
    public let offset: UInt64
    public let length: UInt64
    /// `scenario`, `config`, `json`, `image`, `audio`, `video`, `font`, `script`, `text`, `binary`.
    public let kind: String
    /// Original relative path (case preserved) of the payload actually stored.
    public let realPath: String
    /// Original script-visible path before transcoding (`bgm/theme.ogg`).
    public let sourcePath: String?
    public let geometry: ImageGeometry?
    public let isAlias: Bool
    public let codec: String?

    public init(key: String, offset: UInt64, length: UInt64, kind: String, realPath: String,
                sourcePath: String? = nil, geometry: ImageGeometry? = nil, isAlias: Bool = false, codec: String? = nil) {
        self.key = key
        self.offset = offset
        self.length = length
        self.kind = kind
        self.realPath = realPath
        self.sourcePath = sourcePath
        self.geometry = geometry
        self.isAlias = isAlias
        self.codec = codec
    }

    /// File extension of the stored payload (`m4a` for transcoded `.ogg`).
    public var payloadExtension: String {
        (realPath as NSString).pathExtension.lowercased()
    }
}

/// Path normalisation shared with `tools/pack_assets.py` (`normalize_key`).
public enum AssetPath {
    public static let audioRemap: [String: String] = ["ogg": "m4a", "oga": "m4a", "opus": "m4a"]
    public static let videoRemap: [String: String] = ["webm": "mp4", "ogv": "mp4"]
    public static let textExtensions: Set<String> = ["ks", "tjs", "json", "txt", "csv", "js", "css", "html", "htm", "xml"]

    /// Most TOC entries and resolved image keys already have the packer's spelling.
    /// Leave Unicode, whitespace and any unusual components to the full normalizer.
    private static func isSimpleKey(_ path: String) -> Bool {
        guard !path.hasPrefix("data/") else { return false }
        var componentStart = true
        for byte in path.utf8 {
            switch byte {
            case 0...32, 65...90, 92, 127...255: return false
            case 47: // "/"
                if componentStart { return false }
                componentStart = true
            case 46 where componentStart: return false // "." or ".."
            default: componentStart = false
            }
        }
        return !componentStart
    }

    public static func normalize(_ path: String) -> String {
        if isSimpleKey(path) { return path }
        var p = path.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: .whitespacesAndNewlines)
        while p.hasPrefix("./") {
            p.removeFirst(2)
        }
        while p.hasPrefix("/") {
            p.removeFirst()
        }
        if p.lowercased().hasPrefix("data/") {
            p.removeFirst(5)
        }
        var parts: [Substring] = []
        for comp in p.split(separator: "/", omittingEmptySubsequences: true) {
            if comp == "." { continue }
            if comp == ".." {
                if !parts.isEmpty { parts.removeLast() }
                continue
            }
            parts.append(comp)
        }
        return parts.joined(separator: "/").lowercased()
    }

    public static func pathExtension(_ key: String) -> String {
        guard let last = key.split(separator: "/").last, let dot = last.lastIndex(of: ".") else { return "" }
        return String(last[last.index(after: dot)...]).lowercased()
    }

    static func replacingExtension(_ key: String, with newExtension: String) -> String {
        let ext = pathExtension(key)
        guard !ext.isEmpty else { return key + "." + newExtension }
        return String(key.dropLast(ext.count)) + newExtension
    }

    /// Candidate keys tried in order: the key itself, then hardware-friendly remaps
    /// (`.ogg` -> `.m4a`, `.webm` -> `.mp4`) and, for extension-less storage names, the
    /// formats TyranoScript would try.
    public static func candidates(for key: String) -> [String] {
        var result = [key]
        let ext = pathExtension(key)
        if let remapped = audioRemap[ext] ?? videoRemap[ext] {
            result.append(replacingExtension(key, with: remapped))
        }
        if ext == "m4a" {
            result.append(replacingExtension(key, with: "ogg"))
        }
        if ext == "mp4" {
            result.append(replacingExtension(key, with: "webm"))
        }
        if ext.isEmpty {
            for candidate in ["ks", "m4a", "ogg", "mp3", "png", "jpg", "mp4", "webm"] {
                result.append(key + "." + candidate)
            }
        }
        return result
    }

    public static func isRemote(_ path: String) -> Bool {
        let lower = path.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
    }
}

/// Random-access asset source used by the runtime (a `.pak` container or a loose folder).
public protocol AssetProvider: AnyObject {
    /// All normalised keys.
    var keys: [String] { get }
    /// Exact lookup of a normalised key (no remapping).
    func rawEntry(forKey key: String) -> PAKEntry?
    func readData(_ entry: PAKEntry) throws -> Data
    func readData(_ entry: PAKEntry, range: Range<UInt64>) throws -> Data
}

public extension AssetProvider {
    /// Case-insensitive lookup with `.ogg -> .m4a` / `.webm -> .mp4` remapping.
    func entry(for path: String) -> PAKEntry? {
        let key = AssetPath.normalize(path)
        if let exact = rawEntry(forKey: key) { return exact }
        for candidate in AssetPath.candidates(for: key).dropFirst() {
            if let entry = rawEntry(forKey: candidate) {
                return entry
            }
        }
        return nil
    }

    func data(for path: String) -> Data? {
        guard let entry = entry(for: path) else { return nil }
        return try? readData(entry)
    }

    func text(for path: String) -> String? {
        guard let data = data(for: path) else { return nil }
        return KAGTextDecoder.decodeNormalized(data)
    }

    func exists(_ path: String) -> Bool {
        entry(for: path) != nil
    }

    /// Resolves a tag `storage` value relative to a data folder (`fgimage`, `image`, `bgm`...).
    /// Paths starting with `./data/` or `data/` are absolute; `fallbackFolders` are searched
    /// when the asset is not found in `folder` (KAG games frequently mix image folders).
    func resolve(storage: String, folder: String, fallbackFolders: [String] = []) -> PAKEntry? {
        let trimmed = KAGText.trim(storage)
        guard !trimmed.isEmpty, !AssetPath.isRemote(trimmed) else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("./data/") || lower.hasPrefix("data/") || lower.hasPrefix("/data/") {
            return entry(for: trimmed)
        }
        if lower.hasPrefix("../") {
            // `../others/plugin/x/image.png` relative to the folder.
            return entry(for: folder + "/" + trimmed)
        }
        if let found = entry(for: folder + "/" + trimmed) {
            return found
        }
        for other in fallbackFolders where other != folder {
            if let found = entry(for: other + "/" + trimmed) {
                return found
            }
        }
        return nil
    }
}

/// Random-access `FileHandle` reader for `KAGPAK01` containers.
///
/// Layout: 32-byte little-endian header (`"KAGPAK01"`, version `UInt32`, entry count `UInt32`,
/// TOC offset `UInt64`, TOC size `UInt64`), 64-byte aligned raw payloads, JSON TOC.
public final class PAKArchive: AssetProvider {
    public struct Header: Equatable {
        public let version: UInt32
        public let entryCount: UInt32
        public let tocOffset: UInt64
        public let tocSize: UInt64
    }

    public enum PAKError: Error, CustomStringConvertible {
        case invalidHeader(String)
        case invalidTOC(String)
        case outOfBounds(String)
        case readFailed(String)

        public var description: String {
            switch self {
            case .invalidHeader(let why): return "invalid KAGPAK01 header: \(why)"
            case .invalidTOC(let why): return "invalid KAGPAK01 table of contents: \(why)"
            case .outOfBounds(let key): return "payload out of bounds: \(key)"
            case .readFailed(let why): return "read failed: \(why)"
            }
        }
    }

    public static let magic: [UInt8] = Array("KAGPAK01".utf8)
    public static let headerSize = 32
    public static let alignment: UInt64 = 64

    public let url: URL
    public let header: Header
    public let fileSize: UInt64
    /// Languages announced by the packer (`["es-419", "en-US"]` when `--translate-es` ran).
    public let languages: [String]
    public let translationLanguage: String?
    private let entries: [String: PAKEntry]
    private let handle: FileHandle
    private let lock = NSLock()

    public init(url: URL) throws {
        self.url = url
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        self.fileSize = size
        let handle = try FileHandle(forReadingFrom: url)
        self.handle = handle

        guard size >= UInt64(PAKArchive.headerSize) else {
            throw PAKError.invalidHeader("file is only \(size) bytes")
        }
        let headerData = try handle.read(upToCount: PAKArchive.headerSize) ?? Data()
        guard headerData.count == PAKArchive.headerSize else { throw PAKError.invalidHeader("short read") }
        let bytes = [UInt8](headerData)
        guard Array(bytes[0..<8]) == PAKArchive.magic else { throw PAKError.invalidHeader("bad magic") }
        func le32(_ o: Int) -> UInt32 {
            UInt32(bytes[o]) | UInt32(bytes[o + 1]) << 8 | UInt32(bytes[o + 2]) << 16 | UInt32(bytes[o + 3]) << 24
        }
        func le64(_ o: Int) -> UInt64 {
            UInt64(le32(o)) | UInt64(le32(o + 4)) << 32
        }
        let header = Header(version: le32(8), entryCount: le32(12), tocOffset: le64(16), tocSize: le64(24))
        guard header.version == 1 else { throw PAKError.invalidHeader("unsupported version \(header.version)") }
        guard header.tocOffset >= UInt64(PAKArchive.headerSize), header.tocOffset + header.tocSize <= size else {
            throw PAKError.invalidHeader("TOC outside of file")
        }
        self.header = header

        try handle.seek(toOffset: header.tocOffset)
        guard let tocData = try handle.read(upToCount: Int(header.tocSize)), tocData.count == Int(header.tocSize) else {
            throw PAKError.invalidTOC("short TOC read")
        }
        let toc: RawTOC
        do {
            toc = try JSONDecoder().decode(RawTOC.self, from: tocData)
        } catch {
            throw PAKError.invalidTOC(String(describing: error))
        }
        var map: [String: PAKEntry] = [:]
        map.reserveCapacity(toc.entries.count)
        for (key, raw) in toc.entries {
            guard raw.offset + raw.length <= header.tocOffset else { throw PAKError.outOfBounds(key) }
            var geometry: ImageGeometry?
            if let ow = raw.origW, let oh = raw.origH {
                geometry = ImageGeometry(origW: ow, origH: oh, cropX: raw.cropX ?? 0, cropY: raw.cropY ?? 0,
                                         cropW: raw.cropW ?? ow, cropH: raw.cropH ?? oh)
            }
            let normalized = AssetPath.normalize(key)
            map[normalized] = PAKEntry(key: normalized, offset: raw.offset, length: raw.length, kind: raw.kind ?? "binary",
                                       realPath: raw.realPath ?? key, sourcePath: raw.sourcePath, geometry: geometry,
                                       isAlias: raw.alias ?? false, codec: raw.codec)
        }
        self.entries = map
        self.languages = toc.meta?.languages ?? []
        self.translationLanguage = toc.meta?.translation
    }

    deinit {
        try? handle.close()
    }

    public var keys: [String] { Array(entries.keys) }
    public var count: Int { entries.count }

    public func rawEntry(forKey key: String) -> PAKEntry? {
        entries[key]
    }

    public func readData(_ entry: PAKEntry) throws -> Data {
        try readData(entry, range: 0..<entry.length)
    }

    public func readData(_ entry: PAKEntry, range: Range<UInt64>) throws -> Data {
        let lower = min(range.lowerBound, entry.length)
        let upper = min(range.upperBound, entry.length)
        guard upper > lower else { return Data() }
        lock.lock()
        defer { lock.unlock() }
        do {
            try handle.seek(toOffset: entry.offset + lower)
            let count = Int(upper - lower)
            guard let data = try handle.read(upToCount: count), data.count == count else {
                throw PAKError.readFailed("short read for \(entry.key)")
            }
            return data
        } catch let error as PAKError {
            throw error
        } catch {
            throw PAKError.readFailed("\(entry.key): \(error)")
        }
    }

    private struct RawTOC: Decodable {
        let format: String?
        let version: Int?
        let entries: [String: RawEntry]
        let meta: RawMeta?
    }

    private struct RawMeta: Decodable {
        let languages: [String]?
        let translation: String?
    }

    private struct RawEntry: Decodable {
        let offset: UInt64
        let length: UInt64
        let kind: String?
        let realPath: String?
        let sourcePath: String?
        let origW: Int?
        let origH: Int?
        let cropX: Int?
        let cropY: Int?
        let cropW: Int?
        let cropH: Int?
        let alias: Bool?
        let codec: String?
    }
}

/// Loose `data/` directory provider with optional patch ZIP overlays (development mode and
/// unit tests). Text files are decoded (UTF-8 / CP1252 / CP932) and returned as UTF-8.
public final class DirectoryAssetProvider: AssetProvider {
    private enum Source {
        case file(URL, realPath: String, size: UInt64)
        case zip(ZipArchive, ZipArchive.Entry, realPath: String)
    }

    public let dataDirectory: URL
    private var sources: [String: Source] = [:]
    private var entryCache: [String: PAKEntry] = [:]
    private let lock = NSLock()

    /// - Parameters:
    ///   - directory: either the `data` folder itself or `resources/app` containing it.
    ///   - overlays: patch archives whose `resources/app/data/...` or `data/...` entries
    ///     replace files of the directory (applied in order).
    public init(directory: URL, overlays: [ZipArchive] = []) throws {
        let fm = FileManager.default
        var dataDir = directory
        if directory.lastPathComponent.lowercased() != "data" {
            dataDir = directory.appendingPathComponent("data", isDirectory: true)
        }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dataDir.path, isDirectory: &isDir), isDir.boolValue else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: dataDir.path])
        }
        self.dataDirectory = dataDir
        let basePath = dataDir.resolvingSymlinksInPath().standardizedFileURL.path
        if let enumerator = fm.enumerator(at: dataDir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) {
            for case let fileURL as URL in enumerator {
                let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values?.isRegularFile == true else { continue }
                let full = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
                guard full.hasPrefix(basePath) else { continue }
                var rel = String(full.dropFirst(basePath.count))
                while rel.hasPrefix("/") { rel.removeFirst() }
                let key = AssetPath.normalize(rel)
                sources[key] = .file(fileURL, realPath: rel, size: UInt64(values?.fileSize ?? 0))
            }
        }
        for zip in overlays {
            for entry in zip.entries where !entry.isDirectory {
                guard let logical = DirectoryAssetProvider.patchLogicalPath(entry.path) else { continue }
                sources[AssetPath.normalize(logical)] = .zip(zip, entry, realPath: logical)
            }
        }
    }

    /// Same rules as `patch_logical_path` in `tools/pack_assets.py`.
    public static func patchLogicalPath(_ member: String) -> String? {
        var name = member.replacingOccurrences(of: "\\", with: "/")
        while name.hasPrefix("./") { name.removeFirst(2) }
        while name.hasPrefix("/") { name.removeFirst() }
        let lower = name.lowercased()
        if lower.hasPrefix("__macosx/") || lower.hasSuffix(".ds_store") { return nil }
        for prefix in ["resources/app/data/", "app/data/", "data/"] where lower.hasPrefix(prefix) {
            return String(name.dropFirst(prefix.count))
        }
        if let range = lower.range(of: "/resources/app/data/") {
            let offset = lower.distance(from: lower.startIndex, to: range.upperBound)
            return String(name.dropFirst(offset))
        }
        if let range = lower.range(of: "/data/") {
            let head = lower[lower.startIndex..<range.lowerBound]
            if !head.contains("/") {
                let offset = lower.distance(from: lower.startIndex, to: range.upperBound)
                return String(name.dropFirst(offset))
            }
        }
        return nil
    }

    public var keys: [String] { Array(sources.keys) }

    public func rawEntry(forKey key: String) -> PAKEntry? {
        lock.lock()
        if let cached = entryCache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        guard let source = sources[key] else { return nil }
        let ext = AssetPath.pathExtension(key)
        let realPath: String
        let length: UInt64
        switch source {
        case .file(_, let rp, let size):
            realPath = rp
            length = size
        case .zip(_, let entry, let rp):
            realPath = rp
            length = entry.uncompressedSize
        }
        var geometry: ImageGeometry?
        if ["png", "jpg", "jpeg", "gif", "webp", "bmp"].contains(ext), let head = try? readRaw(source, maxBytes: 65_536) {
            if let size = ImageHeader.dimensions(head) {
                geometry = ImageGeometry.full(width: size.width, height: size.height)
            }
        }
        let entry = PAKEntry(key: key, offset: 0, length: length, kind: DirectoryAssetProvider.kind(forExtension: ext),
                             realPath: realPath, geometry: geometry)
        lock.lock()
        entryCache[key] = entry
        lock.unlock()
        return entry
    }

    public func readData(_ entry: PAKEntry) throws -> Data {
        guard let source = sources[entry.key] else { throw CocoaError(.fileNoSuchFile) }
        let raw = try readRaw(source, maxBytes: nil)
        if AssetPath.textExtensions.contains(AssetPath.pathExtension(entry.key)) {
            return Data(KAGTextDecoder.decodeNormalized(raw).utf8)
        }
        return raw
    }

    public func readData(_ entry: PAKEntry, range: Range<UInt64>) throws -> Data {
        guard let source = sources[entry.key] else { throw CocoaError(.fileNoSuchFile) }
        switch source {
        case .file(let url, _, _):
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: range.lowerBound)
            return try handle.read(upToCount: Int(range.upperBound - range.lowerBound)) ?? Data()
        case .zip:
            let all = try readRaw(source, maxBytes: nil)
            let lower = Int(min(range.lowerBound, UInt64(all.count)))
            let upper = Int(min(range.upperBound, UInt64(all.count)))
            return all.subdata(in: lower..<upper)
        }
    }

    private func readRaw(_ source: Source, maxBytes: Int?) throws -> Data {
        switch source {
        case .file(let url, _, _):
            if let maxBytes = maxBytes {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                return try handle.read(upToCount: maxBytes) ?? Data()
            }
            return try Data(contentsOf: url)
        case .zip(let zip, let entry, _):
            let data = try zip.read(entry)
            if let maxBytes = maxBytes, data.count > maxBytes {
                return data.prefix(maxBytes)
            }
            return data
        }
    }

    static func kind(forExtension ext: String) -> String {
        switch ext {
        case "ks": return "scenario"
        case "tjs": return "config"
        case "json": return "json"
        case "png", "jpg", "jpeg", "gif", "webp", "bmp": return "image"
        case "ogg", "oga", "m4a", "mp3", "wav", "aac", "opus", "caf": return "audio"
        case "webm", "mp4", "ogv", "mov", "m4v": return "video"
        case "ttf", "otf", "woff", "woff2", "ttc": return "font"
        case "js": return "script"
        case "txt", "csv", "css", "html", "htm", "xml": return "text"
        default: return "binary"
        }
    }
}

/// Image header sniffing (PNG / JPEG / GIF / BMP dimensions).
public enum ImageHeader {
    public static func isPNG(_ data: Data) -> Bool {
        let sig: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        return data.count >= 8 && Array(data.prefix(8)) == sig
    }

    public static func dimensions(_ data: Data) -> (width: Int, height: Int)? {
        let b = [UInt8](data.prefix(65_536))
        if isPNG(data), b.count >= 24 {
            let w = Int(b[16]) << 24 | Int(b[17]) << 16 | Int(b[18]) << 8 | Int(b[19])
            let h = Int(b[20]) << 24 | Int(b[21]) << 16 | Int(b[22]) << 8 | Int(b[23])
            return (w, h)
        }
        if b.count >= 4, b[0] == 0xFF, b[1] == 0xD8 {
            var i = 2
            while i + 9 < b.count {
                if b[i] != 0xFF { i += 1; continue }
                let marker = b[i + 1]
                if marker == 0xFF { i += 1; continue }
                if marker == 0xD8 || marker == 0x01 || (0xD0...0xD7).contains(marker) { i += 2; continue }
                let segLen = Int(b[i + 2]) << 8 | Int(b[i + 3])
                if [0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF].contains(Int(marker)) {
                    let h = Int(b[i + 5]) << 8 | Int(b[i + 6])
                    let w = Int(b[i + 7]) << 8 | Int(b[i + 8])
                    return (w, h)
                }
                i += 2 + segLen
            }
            return nil
        }
        if b.count >= 10, b[0] == 0x47, b[1] == 0x49, b[2] == 0x46 {
            return (Int(b[6]) | Int(b[7]) << 8, Int(b[8]) | Int(b[9]) << 8)
        }
        if b.count >= 26, b[0] == 0x42, b[1] == 0x4D {
            let w = Int(Int32(bitPattern: UInt32(b[18]) | UInt32(b[19]) << 8 | UInt32(b[20]) << 16 | UInt32(b[21]) << 24))
            let h = Int(Int32(bitPattern: UInt32(b[22]) | UInt32(b[23]) << 8 | UInt32(b[24]) << 16 | UInt32(b[25]) << 24))
            return (w, abs(h))
        }
        return nil
    }
}

/// `KAGPAK01` writer (used by unit tests and tooling; the production packer is
/// `tools/pack_assets.py`).
public enum PAKWriter {
    public struct Item {
        public var key: String
        public var data: Data
        public var kind: String
        public var realPath: String
        public var geometry: ImageGeometry?
        public var sourcePath: String?

        public init(key: String, data: Data, kind: String, realPath: String, geometry: ImageGeometry? = nil, sourcePath: String? = nil) {
            self.key = key
            self.data = data
            self.kind = kind
            self.realPath = realPath
            self.geometry = geometry
            self.sourcePath = sourcePath
        }
    }

    public static func write(_ items: [Item], to url: URL, languages: [String] = ["en-US"]) throws {
        var body = Data(count: PAKArchive.headerSize)
        func pad() {
            let rem = UInt64(body.count) % PAKArchive.alignment
            if rem != 0 {
                body.append(Data(count: Int(PAKArchive.alignment - rem)))
            }
        }
        pad()
        var entries: [String: Any] = [:]
        for item in items {
            pad()
            let offset = body.count
            body.append(item.data)
            var entry: [String: Any] = [
                "offset": offset,
                "length": item.data.count,
                "kind": item.kind,
                "realPath": item.realPath,
            ]
            if let g = item.geometry {
                entry["origW"] = g.origW
                entry["origH"] = g.origH
                entry["cropX"] = g.cropX
                entry["cropY"] = g.cropY
                entry["cropW"] = g.cropW
                entry["cropH"] = g.cropH
            }
            if let source = item.sourcePath {
                entry["sourcePath"] = source
            }
            entries[AssetPath.normalize(item.key)] = entry
        }
        pad()
        let tocOffset = body.count
        let toc: [String: Any] = [
            "format": "KAGPAK01",
            "version": 1,
            "generator": "KAGCore.PAKWriter",
            "meta": ["languages": languages],
            "entries": entries,
        ]
        let tocData = try JSONSerialization.data(withJSONObject: toc, options: [.sortedKeys])
        body.append(tocData)
        var header = Data(PAKArchive.magic)
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { header.append(contentsOf: $0) }
        }
        appendLE(UInt32(1))
        appendLE(UInt32(entries.count))
        appendLE(UInt64(tocOffset))
        appendLE(UInt64(tocData.count))
        body.replaceSubrange(0..<PAKArchive.headerSize, with: header)
        try body.write(to: url, options: .atomic)
    }
}
