import Foundation

public struct BacklogEntry: Codable, Equatable, Identifiable {
    public var id: Int
    public var speaker: String?
    public var text: String

    public init(id: Int, speaker: String?, text: String) {
        self.id = id
        self.speaker = speaker
        self.text = text
    }
}

/// Fixed-capacity ring buffer implementing `kag.pushBackLog` (`add` / `join`) semantics.
/// Capacity comes from `Config.tjs` `maxBackLogNum` (150 by default); the oldest entry is
/// dropped once the capacity is exceeded.
public final class Backlog {
    public private(set) var capacity: Int
    private var buffer: [BacklogEntry?]
    private var head = 0
    public private(set) var count = 0
    private var nextID = 1

    public var onChange: (() -> Void)?

    public init(capacity: Int) {
        self.capacity = max(0, capacity)
        self.buffer = Array(repeating: nil, count: max(1, capacity))
    }

    public var isEnabled: Bool { capacity > 0 }

    /// Entries from oldest to newest.
    public var entries: [BacklogEntry] {
        (0..<count).compactMap { buffer[(head + $0) % buffer.count] }
    }

    public var last: BacklogEntry? {
        guard count > 0 else { return nil }
        return buffer[(head + count - 1) % buffer.count]
    }

    public func append(speaker: String?, text: String) {
        guard isEnabled else { return }
        let entry = BacklogEntry(id: nextID, speaker: speaker, text: text)
        nextID += 1
        if count < capacity {
            buffer[(head + count) % buffer.count] = entry
            count += 1
        } else {
            buffer[head] = entry
            head = (head + 1) % buffer.count
        }
        onChange?()
    }

    /// `type == "join"`: concatenates to the newest entry (or appends when empty).
    public func join(_ text: String) {
        guard isEnabled else { return }
        guard count > 0 else {
            append(speaker: nil, text: text)
            return
        }
        let index = (head + count - 1) % buffer.count
        buffer[index]?.text += text
        onChange?()
    }

    public func removeAll() {
        buffer = Array(repeating: nil, count: buffer.count)
        head = 0
        count = 0
        onChange?()
    }

    public func replaceAll(with entries: [BacklogEntry]) {
        removeAll()
        for entry in entries.suffix(capacity) {
            append(speaker: entry.speaker, text: entry.text)
        }
    }
}
