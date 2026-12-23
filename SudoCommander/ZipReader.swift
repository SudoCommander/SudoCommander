import Foundation
import Compression
import zlib

/// Minimal read-only ZIP reader for the text search in Office and OpenDocument files.
///
/// Reads the central directory and extracts single entries that are stored (method 0)
/// or deflated (method 8), which is what Office and OpenDocument containers use. ZIP64
/// and other methods are not supported and fail with ``ZipReader/ZipError``.
/// Encryption is not detected: a deflated encrypted entry usually fails as `corrupt`,
/// a stored one returns its encrypted bytes. Uses the system Compression framework,
/// no dependency.
enum ZipReader {

    /// One file in the archive, as listed in the central directory.
    struct Entry: Equatable {
        let path: String
        let method: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    enum ZipError: Error, Equatable {
        case notAZip
        case corrupt
        case unsupportedMethod(UInt16)
        case tooLarge
    }

    /// Lists the entries of the ZIP archive in `data`.
    ///
    /// - Throws: ``ZipError/notAZip`` if no end-of-central-directory record is found,
    ///   ``ZipError/corrupt`` if the central directory is inconsistent.
    static func entries(in data: Data) throws -> [Entry] {
        guard let eocd = endOfCentralDirectory(in: data) else { throw ZipError.notAZip }
        let count = Int(data.le16(at: eocd + 10))
        var offset = Int(data.le32(at: eocd + 16))
        var result: [Entry] = []
        result.reserveCapacity(count)
        for _ in 0..<count {
            guard offset + 46 <= data.count, data.le32(at: offset) == 0x02014B50 else { throw ZipError.corrupt }
            let nameLength = Int(data.le16(at: offset + 28))
            let extraLength = Int(data.le16(at: offset + 30))
            let commentLength = Int(data.le16(at: offset + 32))
            guard offset + 46 + nameLength <= data.count else { throw ZipError.corrupt }
            let nameData = data.subdata(in: data.startIndex + offset + 46 ..< data.startIndex + offset + 46 + nameLength)
            result.append(Entry(
                // Office/ODF write UTF-8 names. Other names (often a DOS code page)
                // are decoded as ISO Latin-1, which accepts any byte.
                path: String(bytes: nameData, encoding: .utf8) ?? String(bytes: nameData, encoding: .isoLatin1) ?? "",
                method: data.le16(at: offset + 10),
                compressedSize: Int(data.le32(at: offset + 20)),
                uncompressedSize: Int(data.le32(at: offset + 24)),
                localHeaderOffset: Int(data.le32(at: offset + 42))))
            offset += 46 + nameLength + extraLength + commentLength
        }
        return result
    }

    /// Returns the uncompressed bytes of `entry`.
    ///
    /// - Parameters:
    ///   - entry: An entry listed by ``entries(in:)`` for the same `data`.
    ///   - data: The whole archive.
    ///   - limit: Maximum uncompressed size accepted.
    /// - Throws: ``ZipError/tooLarge`` above `limit`, ``ZipError/unsupportedMethod(_:)``
    ///   for methods other than stored/deflate, ``ZipError/corrupt`` for broken data.
    static func extract(_ entry: Entry, from data: Data, limit: Int) throws -> Data {
        guard entry.uncompressedSize <= limit else { throw ZipError.tooLarge }
        if entry.method == 0 {
            guard entry.compressedSize == entry.uncompressedSize else { throw ZipError.corrupt }
        }
        let header = entry.localHeaderOffset
        guard header + 30 <= data.count, data.le32(at: header) == 0x04034B50 else { throw ZipError.corrupt }
        let start = header + 30 + Int(data.le16(at: header + 26)) + Int(data.le16(at: header + 28))
        guard start + entry.compressedSize <= data.count else { throw ZipError.corrupt }
        let payload = data.subdata(in: data.startIndex + start ..< data.startIndex + start + entry.compressedSize)
        switch entry.method {
        case 0:
            return payload
        case 8:
            return try inflate(payload, expectedSize: entry.uncompressedSize)
        default:
            throw ZipError.unsupportedMethod(entry.method)
        }
    }

    /// Inflates raw DEFLATE data (RFC 1951) with `COMPRESSION_ZLIB` of the Compression framework.
    ///
    /// - Throws: ``ZipReader/ZipError/corrupt`` if the output does not have `expectedSize` bytes.
    private static func inflate(_ payload: Data, expectedSize: Int) throws -> Data {
        // Decode into expectedSize + 1 bytes so an oversized DEFLATE stream cannot
        // silently truncate to expectedSize.
        let capacity = expectedSize + 1
        var output = Data(count: capacity)
        let written = output.withUnsafeMutableBytes { dst -> Int in
            payload.withUnsafeBytes { src -> Int in
                guard let dstBase = dst.bindMemory(to: UInt8.self).baseAddress,
                      let srcBase = src.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                if expectedSize == 0 {
                    return isCompleteEmptyDeflate(srcBase, count: payload.count, scratch: dstBase) ? 0 : -1
                }
                return compression_decode_buffer(dstBase, capacity, srcBase, payload.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == expectedSize else { throw ZipError.corrupt }
        return output.prefix(expectedSize)
    }

    // The buffer decoder returns zero for both an error and a valid empty stream.
    // With a spare output byte, END must be reached without consuming that byte.
    private static func isCompleteEmptyDeflate(_ input: UnsafePointer<UInt8>, count: Int,
                                               scratch: UnsafeMutablePointer<UInt8>) -> Bool {
        guard count > 0, let size = uInt(exactly: count) else { return false }
        // Apple's buffer decoder may read past DEFLATE's terminator. System zlib
        // reports the number of bytes belonging to this exact raw stream.
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
        else { return false }
        defer { inflateEnd(&stream) }
        stream.next_in = UnsafeMutablePointer(mutating: input) // zlib does not modify input.
        stream.avail_in = size
        stream.next_out = scratch
        stream.avail_out = 1
        return zlib.inflate(&stream, Z_FINISH) == Z_STREAM_END && stream.total_out == 0 && stream.avail_in == 0
    }

    /// Offset of the end-of-central-directory record (searched from the end, the
    /// record may be followed by a comment of up to 64 KB).
    private static func endOfCentralDirectory(in data: Data) -> Int? {
        guard data.count >= 22 else { return nil }
        let lowest = max(0, data.count - 22 - 65_535)
        var offset = data.count - 22
        while offset >= lowest {
            if data.le32(at: offset) == 0x06054B50 {
                let commentLength = Int(data.le16(at: offset + 20))
                if offset + 22 + commentLength == data.count {
                    return offset
                }
            }
            offset -= 1
        }
        return nil
    }
}

private extension Data {
    func le16(at offset: Int) -> UInt16 {
        let base = startIndex + offset
        return UInt16(self[base]) | UInt16(self[base + 1]) << 8
    }

    func le32(at offset: Int) -> UInt32 {
        let base = startIndex + offset
        return UInt32(self[base]) | UInt32(self[base + 1]) << 8
            | UInt32(self[base + 2]) << 16 | UInt32(self[base + 3]) << 24
    }
}
