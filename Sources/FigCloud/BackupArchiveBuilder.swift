import CryptoKit
import Foundation
import FigCore

public enum BackupMode: String, CaseIterable, Sendable {
    case full
    case db

    public var displayName: String {
        switch self {
        case .full: return "完整数据（数据库 + 媒体）"
        case .db: return "仅数据库"
        }
    }
}

public struct BackupBuildResult: Equatable, Sendable {
    public let accountID: String
    public let fileName: String
    public let fileURL: URL
    public let mode: BackupMode
    public let size: Int64
    public let sha256: String
    public let entryCount: Int
    public let encrypted: Bool
    public let createdAt: Int64
}

public enum BackupNaming {
    public static func fileName(accountID: String, date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let safeAccount = sanitize(accountID)
        return "fig-\(safeAccount)-\(formatter.string(from: date)).zip"
    }

    public static func sanitize(_ accountID: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|\0\n\r\t ")
        return accountID.components(separatedBy: invalid).joined(separator: "_")
    }
}

public final class BackupArchiveBuilder {
    private let fileManager = FileManager.default

    public init() {}

    public func build(
        accountID: String,
        accountDirectory: URL,
        mode: BackupMode,
        zipPassword: String?,
        databasePassword: String? = nil,
        tempDirectory: URL? = nil,
        date: Date = Date(),
        progress: ((Int64, Int64, String) -> Void)? = nil
    ) throws -> BackupBuildResult {
        guard fileManager.fileExists(atPath: accountDirectory.path) else {
            throw FigError.cloud("账号数据目录不存在：\(accountDirectory.path)")
        }
        let workDir = tempDirectory ?? accountDirectory
        try fileManager.createDirectory(at: workDir, withIntermediateDirectories: true)
        var fileName = BackupNaming.fileName(accountID: accountID, date: date)
        var zipURL = workDir.appendingPathComponent(fileName)
        var counter = 2
        while fileManager.fileExists(atPath: zipURL.path) {
            let base = (fileName as NSString).deletingPathExtension
            fileName = "\(base)-\(counter).zip"
            zipURL = workDir.appendingPathComponent(fileName)
            counter += 1
        }

        // 先计算总大小用于进度
        let files = try collectFiles(accountDirectory: accountDirectory, mode: mode)
        let totalBytes = max(1, files.reduce(Int64(0)) { $0 + $1.size })
        var processed: Int64 = 0

        let snapshotURL = workDir.appendingPathComponent(".fig-snapshot-\(UUID().uuidString).db")
        defer { try? fileManager.removeItem(at: snapshotURL) }
        let dbURL = accountDirectory.appendingPathComponent("fig.db")
        if fileManager.fileExists(atPath: dbURL.path) {
            let encrypted = AccountEncryption.isEncrypted(databaseURL: dbURL)
            let dbPassword = encrypted ? databasePassword : nil
            if encrypted && (dbPassword?.isEmpty ?? true) {
                throw FigError.cloud("账号数据库已加密，需要提供数据库密码才能生成备份。")
            }
            let sourceDB = try SQLiteDatabase(path: dbURL, readOnly: false, create: true, password: dbPassword)
            defer { sourceDB.close() }
            if encrypted {
                // SQLCipher 不支持 sqlite3_backup API，使用 sqlcipher_export 生成一致性加密快照
                try? fileManager.removeItem(at: snapshotURL)
                let escapedTemp = snapshotURL.path.replacingOccurrences(of: "'", with: "''")
                let escapedPwd = (dbPassword ?? "").replacingOccurrences(of: "'", with: "''")
                try sourceDB.executeScript("""
                ATTACH DATABASE '\(escapedTemp)' AS snap KEY '\(escapedPwd)';
                SELECT sqlcipher_export('snap');
                DETACH DATABASE snap;
                """)
            } else {
                // 释放读写连接后使用 SQLite Backup API
                sourceDB.close()
                let readOnlyDB = try SQLiteDatabase(path: dbURL, readOnly: true, create: false)
                defer { readOnlyDB.close() }
                try readOnlyDB.backup(to: snapshotURL)
            }
        }

        let writer = try ZipWriter(outputURL: zipURL, password: zipPassword)
        do {
            if mode == .db {
                guard fileManager.fileExists(atPath: snapshotURL.path) else {
                    throw FigError.cloud("账号数据库不存在：\(dbURL.path)")
                }
                let size = fileSize(snapshotURL)
                try writer.addFile(relativePath: "fig.db", sourceURL: snapshotURL) { _ in }
                processed = size
                progress?(processed, totalBytes, "fig.db")
            } else {
                for file in files {
                    if file.relativePath == "fig.db" {
                        if fileManager.fileExists(atPath: snapshotURL.path) {
                            try writer.addFile(relativePath: "fig.db", sourceURL: snapshotURL) { _ in }
                        }
                        processed += file.size
                        progress?(processed, totalBytes, file.relativePath)
                        continue
                    }
                    try writer.addFile(relativePath: file.relativePath, sourceURL: file.url) { written in
                        progress?(processed + written, totalBytes, file.relativePath)
                    }
                    processed += file.size
                    progress?(processed, totalBytes, file.relativePath)
                }
            }
            try writer.finish()
        } catch {
            writer.abort()
            throw error
        }

        let verified: (entries: Int, sha256: String)
        do {
            verified = try ZipVerifier.verifyAndHash(url: zipURL)
        } catch {
            try? FileManager.default.removeItem(at: zipURL)
            throw error
        }
        guard verified.entries == writer.entries.count else {
            try? FileManager.default.removeItem(at: zipURL)
            throw FigError.cloud("压缩包校验失败：条目数不一致（\(verified.entries) != \(writer.entries.count)）")
        }
        let size = fileSize(zipURL)
        let sha = verified.sha256
        return BackupBuildResult(
            accountID: accountID,
            fileName: fileName,
            fileURL: zipURL,
            mode: mode,
            size: size,
            sha256: sha,
            entryCount: writer.entries.count,
            encrypted: !(zipPassword?.isEmpty ?? true),
            createdAt: Int64(date.timeIntervalSince1970)
        )
    }

    private struct SourceFile {
        let relativePath: String
        let url: URL
        let size: Int64
    }

    private static let excludedDirectoryNames: Set<String> = [
        "thumbs", "cache", "logs", "tmp", ".backup-tmp", ".incoming", "Locks", ".tmp",
    ]
    private static let excludedFileNames: Set<String> = [
        "fig.db-wal", "fig.db-shm", ".fig-lock", ".DS_Store",
    ]

    private func collectFiles(accountDirectory: URL, mode: BackupMode) throws -> [SourceFile] {
        guard let enumerator = fileManager.enumerator(
            at: accountDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var files: [SourceFile] = []
        let basePath = accountDirectory.standardizedFileURL.path + "/"
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
            let name = url.lastPathComponent
            if values?.isDirectory == true {
                if Self.excludedDirectoryNames.contains(name) {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values?.isRegularFile == true else { continue }
            if Self.excludedFileNames.contains(name) || name.hasPrefix(".fig-snapshot-") { continue }
            let standardized = url.standardizedFileURL.path
            guard standardized.hasPrefix(basePath) else { continue }
            let rel = String(standardized.dropFirst(basePath.count))
            if mode == .db {
                continue
            }
            if rel == "fig.db" {
                files.append(SourceFile(relativePath: rel, url: url, size: fileSize(url)))
            } else {
                files.append(SourceFile(relativePath: rel, url: url, size: fileSize(url)))
            }
        }
        // 排序保证可重现
        return files.sorted { $0.relativePath < $1.relativePath }
    }

    private func fileSize(_ url: URL) -> Int64 {
        ((try? fileManager.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
    }

    public static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
