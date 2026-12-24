import CryptoKit
import Foundation

public struct StoredMedia: Equatable, Sendable {
    public let sha256: String
    public let relativePath: String
    public let size: Int64

    public init(sha256: String, relativePath: String, size: Int64) {
        self.sha256 = sha256
        self.relativePath = relativePath
        self.size = size
    }
}

public final class MediaStore: Sendable {
    public let accountDirectory: URL
    public let mediaDirectory: URL

    public init(accountDirectory: URL) {
        self.accountDirectory = accountDirectory
        self.mediaDirectory = FigPaths.mediaDirectory(accountDirectory: accountDirectory)
    }

    public func ensureDirectories() throws {
        do {
            try FileManager.default.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)
        } catch {
            throw FigError.io("无法创建媒体目录: \(error.localizedDescription)")
        }
    }

    public func url(for relativePath: String) -> URL {
        accountDirectory.appendingPathComponent(relativePath)
    }

    public func exists(_ relativePath: String) -> Bool {
        FileManager.default.fileExists(atPath: url(for: relativePath).path)
    }

    /// 将数据以内容寻址方式写入 CAS，返回相对账号目录的路径。
    public func storeData(_ data: Data, ext: String = "") throws -> StoredMedia {
        let hash = Self.sha256Hex(data)
        let rel = Self.relativePath(hash: hash, ext: ext)
        let destination = url(for: rel)
        try ensureDirectories()
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let existingSize = ((try? FileManager.default.attributesOfItem(atPath: destination.path)[.size]) as? NSNumber)?.int64Value ?? -1
        if existingSize != Int64(data.count) {
            let tmp = destination.deletingLastPathComponent().appendingPathComponent(".tmp-\(UUID().uuidString)")
            do {
                try data.write(to: tmp, options: .atomic)
                if FileManager.default.fileExists(atPath: destination.path) {
                    try? FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.moveItem(at: tmp, to: destination)
            } catch {
                try? FileManager.default.removeItem(at: tmp)
                throw FigError.io("写入媒体失败: \(error.localizedDescription)")
            }
        }
        return StoredMedia(sha256: hash, relativePath: rel, size: Int64(data.count))
    }

    /// 流式/克隆复制文件到 CAS，避免大文件整体读入内存。
    /// 同一卷上优先使用 APFS clone（copyItem 内部走 clonefile），目标已存在时不会做无谓的数据写盘。
    public func storeFile(at source: URL, ext: String? = nil) throws -> StoredMedia {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else {
            throw FigError.notFound("媒体源文件不存在: \(source.path)")
        }
        try ensureDirectories()
        let tmpDir = mediaDirectory.appendingPathComponent(".incoming", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let tmp = tmpDir.appendingPathComponent("\(UUID().uuidString).part")
        do {
            var copied = false
            do {
                try fm.copyItem(at: source, to: tmp)
                copied = true
            } catch {
                copied = false
            }
            if !copied {
                // 跨卷/特殊文件回退到流式复制
                fm.createFile(atPath: tmp.path, contents: nil)
                let input = try FileHandle(forReadingFrom: source)
                defer { try? input.close() }
                let output = try FileHandle(forWritingTo: tmp)
                defer { try? output.close() }
                while true {
                    let chunk = try input.read(upToCount: 1024 * 1024) ?? Data()
                    if chunk.isEmpty { break }
                    try output.write(contentsOf: chunk)
                }
            }
            let hashed = try Self.hashFile(at: tmp)
            let extToUse = ext ?? source.pathExtension
            let rel = Self.relativePath(hash: hashed.sha256, ext: extToUse)
            let destination = url(for: rel)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let existingSize = ((try? fm.attributesOfItem(atPath: destination.path)[.size]) as? NSNumber)?.int64Value ?? -1
            if fm.fileExists(atPath: destination.path), existingSize == hashed.size {
                try? fm.removeItem(at: tmp)
            } else {
                if fm.fileExists(atPath: destination.path) {
                    try? fm.removeItem(at: destination)
                }
                try fm.moveItem(at: tmp, to: destination)
            }
            return StoredMedia(sha256: hashed.sha256, relativePath: rel, size: hashed.size)
        } catch {
            try? fm.removeItem(at: tmp)
            throw FigError.io("复制媒体失败: \(error.localizedDescription)")
        }
    }

    private static func hashFile(at url: URL) throws -> (sha256: String, size: Int64) {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var hasher = SHA256()
        var total: Int64 = 0
        while true {
            let chunk = try input.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            total += Int64(chunk.count)
        }
        let hash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (hash, total)
    }

    public static func relativePath(hash: String, ext: String) -> String {
        let prefix = String(hash.prefix(2))
        let cleanExt = ext.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        let filename = cleanExt.isEmpty ? hash : "\(hash).\(cleanExt)"
        return "media/\(prefix)/\(filename)"
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
