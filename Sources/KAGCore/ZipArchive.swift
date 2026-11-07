import Foundation
#if canImport(Compression)
import Compression
#endif

/// Minimal read-only ZIP reader (stored and DEFLATE entries) used to overlay patch archives
/// such as `fixtures/demo-spanish-patch.zip` on a loose `data/` directory.
public final class ZipArchive {
    public struct Entry: Equatable {
        public let path: String
        public let method: UInt16
        public let compressedSize: UInt64
        public let uncompressedSize: UInt64
        public let localHeaderOffset: UInt64

        public var isDirectory: Bool { path.hasSuffix("/") }
    }

    public enum ZipError: Error, CustomStringConvertible {
        case notAZip
        case corrupt(String)
        case unsupportedMethod(UInt16)
        case decompressionFailed(String)

        public var description: String {
            switch self {
            case .notAZip: return "not a ZIP archive"
            case .corrupt(let why): return "corrupt ZIP archive: \(why)"
            case .unsupportedMethod(let m): return "unsupported ZIP compression method \(m)"
            case .decompressionFailed(let path): return "could not inflate \(path)"
            }
        }
    }

    public let url: URL
    public private(set) var entries: [Entry] = []
    private let data: Data

    public init(url: URL) throws {
        self.url = url
        self.data = try Data(contentsOf: url, options: .mappedIfSafe)
        self.entries = try ZipArchive.readCentralDirectory(data)
    }

    public func entry(named path: String) -> Entry? {
        entries.first { $0.path == path }
    }

    public func read(_ entry: Entry) throws -> Data {
        let lho = Int(entry.localHeaderOffset)
        guard lho + 30 <= data.count, ZipArchive.u32(data, lho) == 0x0403_4B50 else {
            throw ZipError.corrupt("bad local header for \(entry.path)")
        }
        let nameLen = Int(ZipArchive.u16(data, lho + 26))
        let extraLen = Int(ZipArchive.u16(data, lho + 28))
        let start = lho + 30 + nameLen + extraLen
        let end = start + Int(entry.compressedSize)
        guard end <= data.count else { throw ZipError.corrupt("truncated data for \(entry.path)") }
        let payload = data.subdata(in: start..<end)
        switch entry.method {
        case 0:
            return payload
        case 8:
            return try ZipArchive.inflate(payload, expectedSize: Int(entry.uncompressedSize), path: entry.path)
        default:
            throw ZipError.unsupportedMethod(entry.method)
        }
    }

    // MARK: Parsing

    static func u16(_ d: Data, _ offset: Int) -> UInt16 {
        let base = d.startIndex + offset
        return UInt16(d[base]) | (UInt16(d[base + 1]) << 8)
    }

    static func u32(_ d: Data, _ offset: Int) -> UInt32 {
        let base = d.startIndex + offset
        return UInt32(d[base]) | (UInt32(d[base + 1]) << 8) | (UInt32(d[base + 2]) << 16) | (UInt32(d[base + 3]) << 24)
    }

    static func u64(_ d: Data, _ offset: Int) -> UInt64 {
        UInt64(u32(d, offset)) | (UInt64(u32(d, offset + 4)) << 32)
    }

    static func readCentralDirectory(_ d: Data) throws -> [Entry] {
        guard d.count >= 22 else { throw ZipError.notAZip }
        var eocd = -1
        let minPos = max(0, d.count - 22 - 65_535)
        var pos = d.count - 22
        while pos >= minPos {
            if u32(d, pos) == 0x0605_4B50 {
                eocd = pos
                break
            }
            pos -= 1
        }
        guard eocd >= 0 else { throw ZipError.notAZip }
        var count = UInt64(u16(d, eocd + 10))
        var cdOffset = UInt64(u32(d, eocd + 16))
        // ZIP64 end of central directory locator.
        if (count == 0xFFFF || cdOffset == 0xFFFF_FFFF), eocd >= 20, u32(d, eocd - 20) == 0x0706_4B50 {
            let z64 = Int(u64(d, eocd - 20 + 8))
            if z64 + 56 <= d.count, u32(d, z64) == 0x0606_4B50 {
                count = u64(d, z64 + 32)
                cdOffset = u64(d, z64 + 48)
            }
        }
        var entries: [Entry] = []
        var p = Int(cdOffset)
        for _ in 0..<count {
            guard p + 46 <= d.count, u32(d, p) == 0x0201_4B50 else { throw ZipError.corrupt("bad central directory") }
            let flags = u16(d, p + 8)
            let method = u16(d, p + 10)
            var csize = UInt64(u32(d, p + 20))
            var usize = UInt64(u32(d, p + 24))
            let nameLen = Int(u16(d, p + 28))
            let extraLen = Int(u16(d, p + 30))
            let commentLen = Int(u16(d, p + 32))
            var lho = UInt64(u32(d, p + 42))
            guard p + 46 + nameLen <= d.count else { throw ZipError.corrupt("truncated file name") }
            let nameData = d.subdata(in: (d.startIndex + p + 46)..<(d.startIndex + p + 46 + nameLen))
            let name: String
            if flags & 0x0800 != 0, let utf8 = String(data: nameData, encoding: .utf8) {
                name = utf8
            } else if let utf8 = String(data: nameData, encoding: .utf8) {
                name = utf8
            } else {
                name = KAGTextDecoder.decode(nameData).text
            }
            // ZIP64 extra field.
            var e = p + 46 + nameLen
            let extraEnd = e + extraLen
            while e + 4 <= extraEnd && e + 4 <= d.count {
                let tag = u16(d, e)
                let size = Int(u16(d, e + 2))
                if tag == 0x0001 {
                    var q = e + 4
                    if usize == 0xFFFF_FFFF, q + 8 <= e + 4 + size { usize = u64(d, q); q += 8 }
                    if csize == 0xFFFF_FFFF, q + 8 <= e + 4 + size { csize = u64(d, q); q += 8 }
                    if lho == 0xFFFF_FFFF, q + 8 <= e + 4 + size { lho = u64(d, q) }
                }
                e += 4 + size
            }
            entries.append(Entry(path: name.replacingOccurrences(of: "\\", with: "/"), method: method,
                                 compressedSize: csize, uncompressedSize: usize, localHeaderOffset: lho))
            p += 46 + nameLen + extraLen + commentLen
        }
        return entries
    }

    static func inflate(_ payload: Data, expectedSize: Int, path: String) throws -> Data {
        #if canImport(Compression)
        if expectedSize == 0 { return Data() }
        var output = Data(count: expectedSize)
        let written = output.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) -> Int in
            payload.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Int in
                guard let d = dst.bindMemory(to: UInt8.self).baseAddress,
                      let s = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(d, expectedSize, s, payload.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == expectedSize else { throw ZipError.decompressionFailed(path) }
        return output
        #else
        throw ZipError.unsupportedMethod(8)
        #endif
    }
}
