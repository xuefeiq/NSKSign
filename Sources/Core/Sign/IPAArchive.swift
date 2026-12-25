import Foundation
import Compression

/// iOS 没有公开的 zip API，这里用 Compression framework 的 raw DEFLATE
/// 实现最小可用的 zip 读写（支持 stored / deflate，不支持加密与 zip64）。
enum ZipError: LocalizedError {
    case badArchive(String)
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .badArchive(let m): return "IPA 结构异常：\(m)"
        case .unsupported(let m): return "不支持：\(m)"
        }
    }
}

struct ZipEntry {
    var name: String
    var method: UInt16
    var crc32: UInt32
    var compressedSize: UInt32
    var uncompressedSize: UInt32
    var localHeaderOffset: UInt32
    var externalAttributes: UInt32
    var modDate: UInt16
    var modTime: UInt16

    var isDirectory: Bool { name.hasSuffix("/") }

    /// 可执行位（zip 存在 external attr 的高 16 位）
    var isExecutable: Bool {
        ((externalAttributes >> 16) & 0o111) != 0
    }
}

// MARK: - 读

final class ZipReader {
    private let data: Data
    private(set) var entries: [ZipEntry] = []
    private var entryIndex: [String: Int] = [:]

    init(url: URL) throws {
        self.data = try Data(contentsOf: url, options: .mappedIfSafe)
        try parseCentralDirectory()
    }

    init(data: Data) throws {
        self.data = data
        try parseCentralDirectory()
    }

    func entry(named name: String) -> ZipEntry? {
        guard let i = entryIndex[name] else { return nil }
        return entries[i]
    }

    /// 读单个文件的解压内容
    func read(_ entry: ZipEntry) throws -> Data {
        let off = Int(entry.localHeaderOffset)
        guard off + 30 <= data.count else { throw ZipError.badArchive("local header 越界") }
        guard u32(off) == 0x04034b50 else { throw ZipError.badArchive("local header 签名错误") }
        let nameLen = Int(u16(off + 26))
        let extraLen = Int(u16(off + 28))
        let bodyStart = off + 30 + nameLen + extraLen
        let bodyEnd = bodyStart + Int(entry.compressedSize)
        guard bodyEnd <= data.count else { throw ZipError.badArchive("文件数据越界") }
        let raw = data.subdata(in: bodyStart..<bodyEnd)

        switch entry.method {
        case 0:
            return raw
        case 8:
            return try Self.inflate(raw, expectedSize: Int(entry.uncompressedSize))
        default:
            throw ZipError.unsupported("压缩方式 \(entry.method)")
        }
    }

    func read(named name: String) throws -> Data {
        guard let e = entry(named: name) else { throw ZipError.badArchive("找不到 \(name)") }
        return try read(e)
    }

    // MARK: 解析

    private func parseCentralDirectory() throws {
        // 1. 从尾部找 EOCD
        let minEOCD = 22
        guard data.count >= minEOCD else { throw ZipError.badArchive("文件太小") }
        var eocd = -1
        let scanStart = max(0, data.count - 65557)
        var i = data.count - minEOCD
        while i >= scanStart {
            if u32(i) == 0x06054b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw ZipError.badArchive("找不到中央目录结尾") }

        let total = Int(u16(eocd + 10))
        let cdOffset = Int(u32(eocd + 16))
        if u16(eocd + 4) == 0xFFFF || cdOffset == 0xFFFF_FFFF {
            throw ZipError.unsupported("zip64")
        }

        // 2. 遍历中央目录
        var p = cdOffset
        entries.reserveCapacity(total)
        for _ in 0..<total {
            guard p + 46 <= data.count, u32(p) == 0x02014b50 else {
                throw ZipError.badArchive("中央目录项签名错误 @\(p)")
            }
            let method = u16(p + 10)
            let modTime = u16(p + 12)
            let modDate = u16(p + 14)
            let crc = u32(p + 16)
            let csize = u32(p + 20)
            let usize = u32(p + 24)
            let nameLen = Int(u16(p + 28))
            let extraLen = Int(u16(p + 30))
            let commentLen = Int(u16(p + 32))
            let extAttr = u32(p + 38)
            let localOff = u32(p + 42)

            guard p + 46 + nameLen <= data.count else { throw ZipError.badArchive("文件名越界") }
            let nameData = data.subdata(in: (p + 46)..<(p + 46 + nameLen))
            let name = String(data: nameData, encoding: .utf8)
                ?? String(data: nameData, encoding: .isoLatin1) ?? ""

            let e = ZipEntry(name: name, method: method, crc32: crc,
                             compressedSize: csize, uncompressedSize: usize,
                             localHeaderOffset: localOff, externalAttributes: extAttr,
                             modDate: modDate, modTime: modTime)
            if !e.isDirectory {
                entryIndex[name] = entries.count
            }
            entries.append(e)
            p += 46 + nameLen + extraLen + commentLen
        }
    }

    // MARK: 小工具

    private func u16(_ off: Int) -> UInt16 {
        guard off + 2 <= data.count else { return 0 }
        return UInt16(data[off]) | (UInt16(data[off + 1]) << 8)
    }

    private func u32(_ off: Int) -> UInt32 {
        guard off + 4 <= data.count else { return 0 }
        return UInt32(data[off]) | (UInt32(data[off + 1]) << 8)
            | (UInt32(data[off + 2]) << 16) | (UInt32(data[off + 3]) << 24)
    }

    static func inflate(_ src: Data, expectedSize: Int) throws -> Data {
        if expectedSize == 0 { return Data() }
        var out = Data(count: expectedSize)
        let written: Int = out.withUnsafeMutableBytes { dst in
            src.withUnsafeBytes { srcBuf in
                guard let dstPtr = dst.bindMemory(to: UInt8.self).baseAddress,
                      let srcPtr = srcBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(
                    dstPtr, expectedSize, srcPtr, src.count, nil, COMPRESSION_ZLIB
                )
            }
        }
        guard written > 0 else { throw ZipError.badArchive("解压失败") }
        if written < expectedSize { out = out.prefix(written) }
        return out
    }
}

// MARK: - 写

final class ZipWriter {
    private var buffer = Data()
    private var central = Data()
    private var count: UInt16 = 0

    func addFile(path: String, data: Data, executable: Bool = false) throws {
        let crc = Self.crc32(data)
        let compressed = try Self.deflate(data)
        let useDeflate = compressed.count < data.count
        let payload = useDeflate ? compressed : data
        let method: UInt16 = useDeflate ? 8 : 0
        let localOffset = UInt32(buffer.count)
        let nameData = Data(path.utf8)

        let flags: UInt16 = 0x0800          // UTF-8 文件名

        // Local file header
        buffer.append(u32le(0x04034b50))
        buffer.append(u16le(20))            // version needed
        buffer.append(u16le(flags))
        buffer.append(u16le(method))
        buffer.append(u16le(0))             // mod time
        buffer.append(u16le(0x21))          // mod date (1980-01-01)
        buffer.append(u32le(crc))
        buffer.append(u32le(UInt32(payload.count)))
        buffer.append(u32le(UInt32(data.count)))
        buffer.append(u16le(UInt16(nameData.count)))
        buffer.append(u16le(0))
        buffer.append(nameData)
        buffer.append(payload)

        // Central directory entry
        let extAttr: UInt32 = (executable ? 0o100755 : 0o100644) << 16
        central.append(u32le(0x02014b50))
        central.append(u16le(20))           // version made by
        central.append(u16le(20))           // version needed
        central.append(u16le(flags))
        central.append(u16le(method))
        central.append(u16le(0))
        central.append(u16le(0x21))
        central.append(u32le(crc))
        central.append(u32le(UInt32(payload.count)))
        central.append(u32le(UInt32(data.count)))
        central.append(u16le(UInt16(nameData.count)))
        central.append(u16le(0))            // extra
        central.append(u16le(0))            // comment
        central.append(u16le(0))            // disk
        central.append(u16le(0))            // internal attr
        central.append(u32le(extAttr))
        central.append(u32le(localOffset))
        central.append(nameData)

        count += 1
    }

    func write(to url: URL) throws {
        var out = buffer
        let cdStart = UInt32(out.count)
        out.append(central)
        let cdSize = UInt32(central.count)

        out.append(u32le(0x06054b50))
        out.append(u16le(0))
        out.append(u16le(0))
        out.append(u16le(count))
        out.append(u16le(count))
        out.append(u32le(cdSize))
        out.append(u32le(cdStart))
        out.append(u16le(0))

        try out.write(to: url, options: .atomic)
    }

    // MARK: 底层

    private func u16le(_ v: UInt16) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    private func u32le(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }

    static func deflate(_ data: Data) throws -> Data {
        if data.isEmpty { return Data() }
        let cap = data.count + 64
        var out = Data(count: cap)
        let written: Int = out.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                guard let d = dst.bindMemory(to: UInt8.self).baseAddress,
                      let s = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(d, cap, s, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { throw ZipError.badArchive("压缩失败") }
        return out.prefix(written)
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            for byte in buf {
                let idx = Int((crc ^ UInt32(byte)) & 0xFF)
                crc = (crc >> 8) ^ crcTable[idx]
            }
        }
        return crc ^ 0xFFFF_FFFF
    }

    private static let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
        }
        return c
    }
}
