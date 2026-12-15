import Foundation

/// Metadata of one save slot (`saveload_ex` parity: title, date, lock, thumbnail, `new`).
public struct SaveSlotMetadata: Codable, Equatable, Identifiable {
    public var index: Int
    public var title: String
    public var date: Date?
    public var locked: Bool
    public var hasThumbnail: Bool
    public var comment: String

    public var id: Int { index }
    public var isEmpty: Bool { date == nil }

    public init(index: Int, title: String = "", date: Date? = nil, locked: Bool = false, hasThumbnail: Bool = false, comment: String = "") {
        self.index = index
        self.title = title
        self.date = date
        self.locked = locked
        self.hasThumbnail = hasThumbnail
        self.comment = comment
    }

    /// `saveload_ex` `zeroDate() + "　" + zeroTime()` format: `2026/11/06　17:51:02`.
    public var dateString: String {
        guard let date = date else { return "" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy/MM/dd'\u{3000}'HH:mm:ss"
        return formatter.string(from: date)
    }
}

/// Persistent storage for save slots (JSON snapshots + PNG thumbnails), system variables
/// (`sf`) and the quick / auto save slots.
///
/// Layout inside `directory`:
/// `slots.json` (metadata index), `slot_000.json` + `slot_000.png`, `system.json`,
/// `quick.json`, `auto.json`.
public final class SaveStore {
    public enum SaveError: Error, CustomStringConvertible {
        case invalidSlot(Int)
        case locked(Int)
        case empty(Int)

        public var description: String {
            switch self {
            case .invalidSlot(let i): return "save slot \(i) does not exist"
            case .locked(let i): return "save slot \(i + 1) is locked"
            case .empty(let i): return "save slot \(i + 1) is empty"
            }
        }
    }

    private struct Index: Codable {
        var slots: [SaveSlotMetadata]
        var newestSlot: Int?
        var savePage: Int
        var loadPage: Int
    }

    public let directory: URL
    public let slotCount: Int
    public let slotsPerPage: Int
    public private(set) var slots: [SaveSlotMetadata]
    public private(set) var newestSlot: Int?
    public var savePage: Int = 0 { didSet { try? writeIndex() } }
    public var loadPage: Int = 0 { didSet { try? writeIndex() } }
    public var onChange: (() -> Void)?

    private let fileManager = FileManager.default

    public init(directory: URL, slotCount: Int = 100, slotsPerPage: Int = 10) throws {
        self.directory = directory
        self.slotCount = max(1, slotCount)
        self.slotsPerPage = max(1, slotsPerPage)
        self.slots = (0..<max(1, slotCount)).map { SaveSlotMetadata(index: $0) }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = fileManager.fileExists(atPath: indexURL.path) ? try Data(contentsOf: indexURL) : nil
        if let data, let index = try? SaveStore.decoder.decode(Index.self, from: data) {
            for slot in index.slots where slot.index >= 0 && slot.index < self.slotCount {
                slots[slot.index] = slot
            }
            newestSlot = index.newestSlot
            savePage = index.savePage
            loadPage = index.loadPage
        } else {
            try recoverSlots()
        }
    }

    /// Only scan when the index is missing or corrupt. An indexed empty slot may
    /// have a leftover file from a deletion and must stay empty.
    private func recoverSlots() throws {
        let files = Set(try fileManager.contentsOfDirectory(atPath: directory.path))
        var newestDate: Date?
        for slot in slots.indices {
            let url = snapshotURL(slot)
            guard files.contains(url.lastPathComponent),
                  let snapshot = try? GameSnapshot.decode(Data(contentsOf: url)) else { continue }

            // Locks are stored only in the lost index. Protect recovered progress by default.
            slots[slot] = SaveSlotMetadata(index: slot, title: snapshot.title, date: snapshot.date,
                                           locked: true, hasThumbnail: files.contains(thumbnailURL(slot).lastPathComponent))
            if let newestDate, newestDate >= snapshot.date { continue }
            newestDate = snapshot.date
            newestSlot = slot
        }
        // Keep recovered saves accessible even if the index cannot be written yet.
        if newestSlot != nil { try? writeIndex() }
    }

    /// Default location: `Application Support/KAGSaves/<projectID>`.
    public static func defaultDirectory(projectID: String) throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let safe = projectID.replacingOccurrences(of: "/", with: "_")
        return base.appendingPathComponent("KAGSaves", isDirectory: true).appendingPathComponent(safe.isEmpty ? "default" : safe, isDirectory: true)
    }

    public var pageCount: Int { (slotCount + slotsPerPage - 1) / slotsPerPage }

    public func slots(onPage page: Int) -> [SaveSlotMetadata] {
        let start = max(0, page) * slotsPerPage
        guard start < slotCount else { return [] }
        return Array(slots[start..<min(slotCount, start + slotsPerPage)])
    }

    public func isNewest(_ slot: Int) -> Bool { newestSlot == slot }

    // MARK: Slots

    public func save(_ snapshot: GameSnapshot, slot: Int, thumbnailPNG: Data?) throws {
        try validate(slot)
        if slots[slot].locked { throw SaveError.locked(slot) }
        try snapshot.encoded().write(to: snapshotURL(slot), options: .atomic)
        if let png = thumbnailPNG {
            try png.write(to: thumbnailURL(slot), options: .atomic)
        } else if fileManager.fileExists(atPath: thumbnailURL(slot).path) {
            try? fileManager.removeItem(at: thumbnailURL(slot))
        }
        slots[slot] = SaveSlotMetadata(index: slot, title: snapshot.title, date: snapshot.date, locked: false,
                                       hasThumbnail: thumbnailPNG != nil, comment: slots[slot].comment)
        newestSlot = slot
        try writeIndex()
        onChange?()
    }

    public func load(slot: Int) throws -> GameSnapshot {
        try validate(slot)
        guard !slots[slot].isEmpty else { throw SaveError.empty(slot) }
        return try GameSnapshot.decode(Data(contentsOf: snapshotURL(slot)))
    }

    /// Deletes a slot (refused while locked, like `saveload_ex`).
    public func delete(slot: Int) throws {
        try validate(slot)
        if slots[slot].locked { throw SaveError.locked(slot) }
        try? fileManager.removeItem(at: snapshotURL(slot))
        try? fileManager.removeItem(at: thumbnailURL(slot))
        slots[slot] = SaveSlotMetadata(index: slot)
        if newestSlot == slot { newestSlot = nil }
        try writeIndex()
        onChange?()
    }

    /// Locking is only possible on non-empty slots.
    public func setLocked(_ locked: Bool, slot: Int) throws {
        try validate(slot)
        guard !slots[slot].isEmpty else { throw SaveError.empty(slot) }
        slots[slot].locked = locked
        try writeIndex()
        onChange?()
    }

    public func toggleLock(slot: Int) throws {
        try validate(slot)
        try setLocked(!slots[slot].locked, slot: slot)
    }

    public func setComment(_ comment: String, slot: Int) throws {
        try validate(slot)
        slots[slot].comment = comment
        try writeIndex()
        onChange?()
    }

    public func thumbnailData(slot: Int) -> Data? {
        guard slot >= 0, slot < slotCount, slots[slot].hasThumbnail else { return nil }
        return try? Data(contentsOf: thumbnailURL(slot))
    }

    // MARK: Quick / auto saves

    public func saveSpecial(_ name: String, snapshot: GameSnapshot) throws {
        try snapshot.encoded().write(to: directory.appendingPathComponent("\(name).json"), options: .atomic)
    }

    public func loadSpecial(_ name: String) -> GameSnapshot? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("\(name).json")) else { return nil }
        return try? GameSnapshot.decode(data)
    }

    // MARK: System variables (sf)

    public func loadSystemVariablesJSON() -> String? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("system.json")) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func saveSystemVariablesJSON(_ json: String) {
        try? Data(json.utf8).write(to: directory.appendingPathComponent("system.json"), options: .atomic)
    }

    // MARK: Files

    private var indexURL: URL { directory.appendingPathComponent("slots.json") }

    public func snapshotURL(_ slot: Int) -> URL {
        directory.appendingPathComponent(String(format: "slot_%03d.json", slot))
    }

    public func thumbnailURL(_ slot: Int) -> URL {
        directory.appendingPathComponent(String(format: "slot_%03d.png", slot))
    }

    private func validate(_ slot: Int) throws {
        guard slot >= 0, slot < slotCount else { throw SaveError.invalidSlot(slot) }
    }

    private func writeIndex() throws {
        let index = Index(slots: slots, newestSlot: newestSlot, savePage: savePage, loadPage: loadPage)
        try SaveStore.encoder.encode(index).write(to: indexURL, options: .atomic)
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }()
}
