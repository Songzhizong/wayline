import Foundation
import Compression
import zlib

/// Single, fixed-name ZIP member. Never extract paths supplied by a backup.
enum BackupZIP {
    private static let name = Data("wayline.json".utf8)
    private static let start = 30 + name.count
    private static let overhead = start + 46 + name.count + 22

    private static func envelope(_ compressed: Data, original: Data) -> Data {
        let crc = original.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) }
        var result = Data()
        func short(_ value: Int) {
            result.append(UInt8(truncatingIfNeeded: value))
            result.append(UInt8(truncatingIfNeeded: value >> 8))
        }
        func long(_ value: Int) { short(value); short(value >> 16) }
        func metadata() {
            short(20); short(0); short(8); short(0); short(33)
            long(Int(crc)); long(compressed.count); long(original.count)
            short(name.count); short(0)
        }
        long(0x04034b50)
        metadata()
        result += name
        result += compressed
        let offset = result.count
        long(0x02014b50); short(20)
        metadata()
        short(0); short(0); short(0); long(0); long(0)
        result += name
        let size = result.count - offset
        long(0x06054b50); short(0); short(0); short(1); short(1)
        long(size); long(offset); short(0)
        return result
    }

    static func pack(_ json: Data) throws -> Data {
        guard json.count <= SettingsArchive.limit else { throw CocoaError(.fileWriteOutOfSpace) }
        let compressed = try (json as NSData).compressed(using: .zlib) as Data
        let bytes = envelope(compressed, original: json)
        guard bytes.count <= SettingsArchive.limit else { throw CocoaError(.fileWriteOutOfSpace) }
        return bytes
    }

    static func unpack(_ bytes: Data) throws -> Data {
        let invalid = CocoaError(.fileReadCorruptFile)
        guard bytes.count > overhead, bytes.count <= SettingsArchive.limit else { throw invalid }
        let count = bytes.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 22, as: UInt32.self))) }
        guard count > 0, count <= SettingsArchive.limit else { throw invalid }
        let compressed = bytes.subdata(in: start..<(bytes.count - overhead + start))
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw invalid }
        defer { inflateEnd(&stream) }
        var json = Data(count: count + 1)
        let status = compressed.withUnsafeBytes { input in
            json.withUnsafeMutableBytes { output in
                stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(input.count)
                stream.next_out = output.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(output.count)
                return inflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END, stream.total_out == count, stream.avail_in == 0 else { throw invalid }
        json.removeLast()
        guard envelope(compressed, original: json) == bytes else { throw invalid }
        return json
    }
}
