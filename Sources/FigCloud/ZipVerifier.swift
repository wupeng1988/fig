import CryptoKit
import Foundation
import FigCore

public enum ZipVerifier {
    /// 校验 ZIP 结构完整性（EOCD、中央目录起始签名、条目数），不校验加密条目内容。
    public static func verify(url: URL) throws -> Int {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) } catch {
            throw FigError.cloud("无法读取压缩包：\(error.localizedDescription)")
        }
        defer { try? handle.close() }
        return try verify(handle: handle)
    }

    /// 单次顺序读取同时计算整包 SHA256 并完成 ZIP 结构校验，避免备份后额外整包读盘。
    public static func verifyAndHash(url: URL) throws -> (entries: Int, sha256: String) {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) } catch {
            throw FigError.cloud("无法读取压缩包：\(error.localizedDescription)")
        }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        guard fileSize >= 22 else { throw FigError.cloud("ZIP 文件过小") }
        try handle.seek(toOffset: 0)
        var hasher = SHA256()
        var remaining = fileSize
        while remaining > 0 {
            let toRead = Int(min(remaining, 1024 * 1024))
            let chunk = try handle.read(upToCount: toRead) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            remaining -= UInt64(chunk.count)
            if chunk.count < toRead { break }
        }
        let sha = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let entries = try verify(handle: handle, fileSize: fileSize)
        return (entries, sha)
    }

    private static func verify(handle: FileHandle, fileSize: UInt64? = nil) throws -> Int {
        let fileSize = fileSize ?? ((try? handle.seekToEnd()) ?? 0)
        guard fileSize >= 22 else { throw FigError.cloud("ZIP 文件过小") }
        let tailSize = min(fileSize, 65557)
        try handle.seek(toOffset: fileSize - tailSize)
        let tail = try handle.read(upToCount: Int(tailSize)) ?? Data()
        guard let r = findEOCD(in: tail) else { throw FigError.cloud("ZIP 缺少中央目录结尾记录") }
        func u16(_ offset: Int) -> UInt16 {
            UInt16(tail[tail.startIndex + offset]) | (UInt16(tail[tail.startIndex + offset + 1]) << 8)
        }
        func u32(_ offset: Int) -> UInt32 {
            let b = tail.startIndex + offset
            return UInt32(tail[b]) | (UInt32(tail[b + 1]) << 8) | (UInt32(tail[b + 2]) << 16) | (UInt32(tail[b + 3]) << 24)
        }
        var entries = Int(u16(r + 10))
        var centralSize = UInt64(u32(r + 12))
        var centralStart = UInt64(u32(r + 16))
        let eocdFileOffset = fileSize - tailSize + UInt64(r)
        // ZIP64：当标准 EOCD 计数/偏移为哨兵值时读取 ZIP64 EOCD 记录
        if entries == 0xFFFF || centralSize == 0xFFFF_FFFF || centralStart == 0xFFFF_FFFF {
            let locatorOffset = eocdFileOffset >= 20 ? eocdFileOffset - 20 : 0
            if eocdFileOffset >= 20 {
                try handle.seek(toOffset: locatorOffset)
                let loc = try handle.read(upToCount: 20) ?? Data()
                let b = [UInt8](loc)
                if b.count == 20, b[0] == 0x50, b[1] == 0x4B, b[2] == 0x06, b[3] == 0x07 {
                    let zip64Offset = readUInt64(b, 8)
                    try handle.seek(toOffset: zip64Offset)
                    let rec = try handle.read(upToCount: 56) ?? Data()
                    let rb = [UInt8](rec)
                    guard rb.count >= 56, rb[0] == 0x50, rb[1] == 0x4B, rb[2] == 0x06, rb[3] == 0x06 else {
                        throw FigError.cloud("ZIP64 EOCD 记录损坏")
                    }
                    entries = Int(readUInt64(rb, 32))
                    centralSize = readUInt64(rb, 40)
                    centralStart = readUInt64(rb, 48)
                }
            }
        }
        guard centralStart + centralSize <= fileSize else {
            throw FigError.cloud("ZIP 中央目录越界")
        }
        if entries > 0, centralSize != 0xFFFF_FFFF {
            try handle.seek(toOffset: centralStart)
            let sig = try handle.read(upToCount: 4) ?? Data()
            let expected: [UInt8] = [0x50, 0x4B, 0x01, 0x02]
            guard Array(sig) == expected else { throw FigError.cloud("ZIP 中央目录签名损坏") }
        }
        return entries
    }

    private static func readUInt64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 { value |= UInt64(bytes[offset + i]) << (8 * UInt64(i)) }
        return value
    }

    private static func findEOCD(in data: Data) -> Int? {
        let bytes = [UInt8](data)
        guard bytes.count >= 22 else { return nil }
        var i = bytes.count - 22
        while i >= 0 {
            if bytes[i] == 0x50, bytes[i + 1] == 0x4B, bytes[i + 2] == 0x05, bytes[i + 3] == 0x06 {
                let commentLen = Int(bytes[i + 20]) | (Int(bytes[i + 21]) << 8)
                if i + 22 + commentLen == bytes.count { return i }
            }
            i -= 1
        }
        return nil
    }
}
