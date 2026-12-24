import CryptoKit
import Foundation

extension ArchiveStore {
    /// 从媒体 CAS 恢复丢失的已归档文件/视频。
    /// 微信端删除聊天记录并重新迁移后，旧消息重新解析可能找不到源文件，但 fig 的 CAS 仍保留之前归档的内容。
    /// 文件和视频在 extra_json 中可能带有原始 MD5（文件 md5；视频 md5/newmd5/rawmd5/originsourcemd5），
    /// 用 CAS 文件内容 MD5 可无歧义恢复；无 MD5 的文件/视频仅在 CAS 中同大小同扩展名且未被其它附件引用、
    /// 且缺失候选中 size+ext 唯一时按大小恢复。
    @discardableResult
    public func recoverFileAndVideoAttachmentsFromCAS(log: (String) -> Void = { _ in }) throws -> Int {
        let rows = try db.query(
            """
            SELECT id, kind, size, extra_json, original_name FROM attachment
            WHERE kind IN ('file', 'video') AND status IN ('missing', 'error', 'pending')
            ORDER BY id ASC
            """
        )
        guard !rows.isEmpty else { return 0 }

        struct Candidate {
            let id: Int64
            let kind: String
            let size: Int64
            let md5s: [String]
            let ext: String
            let hadRawMD5: Bool
        }
        struct CasFile {
            let relativePath: String
            let size: Int64
            let md5: String
            let sha256: String
        }
        let hexSet = Set("0123456789abcdef")
        func normalizeMD5(_ raw: String) -> String? {
            let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard s.count == 32, s.allSatisfy({ hexSet.contains($0) }) else { return nil }
            return s
        }
        var candidates: [Candidate] = []
        for row in rows {
            var md5s: [String] = []
            var extraExt = ""
            var hadRawMD5 = false
            if let data = row.stringValue(3).data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let attrs = (obj["attrs"] as? [String: Any]) ?? [:]
                for key in ["md5", "newmd5", "rawmd5", "originsourcemd5"] {
                    for source in [obj, attrs] {
                        guard let s = source[key] as? String else { continue }
                        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty, trimmed != "0" else { continue }
                        hadRawMD5 = true
                        if let m = normalizeMD5(s) { md5s.append(m) }
                    }
                }
                if let ext = obj["fileext"] as? String { extraExt = ext.lowercased() }
            }
            let kind = row.stringValue(1)
            let uniqueMD5 = Array(Set(md5s)).sorted()
            var originalExt = (row.stringValue(4) as NSString).pathExtension.lowercased()
            if originalExt.isEmpty { originalExt = extraExt }
            // 视频在消息里通常没有 originalName/fileext，但 CAS 中始终是 mp4。
            if originalExt.isEmpty && kind == "video" { originalExt = "mp4" }
            candidates.append(Candidate(id: row.int64(0), kind: kind, size: row.int64(2), md5s: uniqueMD5, ext: originalExt, hadRawMD5: hadRawMD5))
        }

        // 无 MD5 的大小回退：要求候选缺失行在 (size, ext) 上唯一，且候选行没有任何 MD5 字段。
        var fallbackKeyCounts: [String: Int] = [:]
        for candidate in candidates where candidate.size > 0 && !candidate.ext.isEmpty {
            fallbackKeyCounts["\(candidate.size)|\(candidate.ext)", default: 0] += 1
        }
        let wantedSizes = Set(candidates.map { $0.size }.filter { $0 > 0 })
        let fm = FileManager.default
        let mediaBasePath = media.mediaDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        guard let enumerator = fm.enumerator(
            at: media.mediaDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        // 已落地附件引用的 CAS 文件不再参与大小回退（避免把别的附件正在用的文件配给无 MD5 候选）。
        var referencedPaths = Set<String>()
        let referencedRows = try db.query(
            "SELECT stored_rel_path FROM attachment WHERE stored_rel_path IS NOT NULL AND stored_rel_path <> '' AND status IN ('present', 'thumb')"
        )
        for row in referencedRows { referencedPaths.insert(row.stringValue(0)) }

        // CAS 哈希缓存：避免每次同步重新读取/哈希大文件。
        struct CacheEntry {
            let size: Int64
            let mtimeUs: Int64
            let md5: String
            let sha256: String
        }
        var hashCache: [String: CacheEntry] = [:]
        if let cachedRows = try? db.query("SELECT relative_path, size, mtime_us, md5, sha256 FROM media_hash_cache") {
            for row in cachedRows {
                hashCache[row.stringValue(0)] = CacheEntry(
                    size: row.int64(1), mtimeUs: row.int64(2),
                    md5: row.stringValue(3), sha256: row.stringValue(4)
                )
            }
        }
        var cacheWrites: [(rel: String, entry: CacheEntry)] = []

        var byMd5: [String: [CasFile]] = [:]
        var bySize: [Int64: [CasFile]] = [:]
        let resourceKeys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: resourceKeys),
                  values.isRegularFile == true,
                  let size = values.fileSize.map({ Int64($0) }),
                  wantedSizes.contains(size) else { continue }
            let filePath = url.standardizedFileURL.resolvingSymlinksInPath().path
            let rel = filePath.hasPrefix(mediaBasePath + "/")
                ? "media/" + String(filePath.dropFirst(mediaBasePath.count + 1))
                : url.lastPathComponent
            let mtimeUs = Int64(((values.contentModificationDate ?? Date(timeIntervalSince1970: 0)).timeIntervalSince1970 * 1_000_000).rounded())
            let hashes: (md5: String, sha256: String)
            if let cached = hashCache[rel], cached.size == size, cached.mtimeUs == mtimeUs {
                hashes = (cached.md5, cached.sha256)
            } else {
                guard let computed = Self.hashFile(url) else { continue }
                hashes = computed
                let entry = CacheEntry(size: size, mtimeUs: mtimeUs, md5: computed.md5, sha256: computed.sha256)
                hashCache[rel] = entry
                cacheWrites.append((rel, entry))
            }
            let file = CasFile(relativePath: rel, size: size, md5: hashes.md5, sha256: hashes.sha256)
            byMd5[file.md5, default: []].append(file)
            bySize[size, default: []].append(file)
        }
        if !cacheWrites.isEmpty {
            try? db.transaction {
                for write in cacheWrites {
                    try db.execute(
                        """
                        INSERT INTO media_hash_cache(relative_path, size, mtime_us, md5, sha256)
                        VALUES (?, ?, ?, ?, ?)
                        ON CONFLICT(relative_path) DO UPDATE SET
                          size = excluded.size, mtime_us = excluded.mtime_us,
                          md5 = excluded.md5, sha256 = excluded.sha256
                        """,
                        [
                            .text(write.rel), .integer(write.entry.size), .integer(write.entry.mtimeUs),
                            .text(write.entry.md5), .text(write.entry.sha256),
                        ]
                    )
                }
            }
        }

        // MD5 可命中的 CAS 文件全部标记为不可用于大小回退。
        var claimedByMD5 = Set<String>()
        for candidate in candidates {
            for md5 in candidate.md5s {
                if let files = byMd5[md5] {
                    for file in files { claimedByMD5.insert(file.relativePath) }
                }
            }
        }
        let claimedForFallback = claimedByMD5.union(referencedPaths)

        var recovered = 0
        let now = Int64(Date().timeIntervalSince1970)
        for candidate in candidates {
            var hit: CasFile?
            for md5 in candidate.md5s {
                guard let files = byMd5[md5], !files.isEmpty else { continue }
                // 同内容可能有多份不同扩展名的 CAS 副本，优先扩展名与消息文件一致的
                hit = files.first(where: { !candidate.ext.isEmpty && ($0.relativePath as NSString).pathExtension.lowercased() == candidate.ext }) ?? files[0]
                break
            }
            if hit == nil,
               candidate.md5s.isEmpty, !candidate.hadRawMD5,
               candidate.kind == "file" || candidate.kind == "video",
               candidate.size > 0, !candidate.ext.isEmpty {
                let key = "\(candidate.size)|\(candidate.ext)"
                if fallbackKeyCounts[key] == 1, let files = bySize[candidate.size] {
                    let matching = files.filter {
                        ($0.relativePath as NSString).pathExtension.lowercased() == candidate.ext
                            && !claimedForFallback.contains($0.relativePath)
                    }
                    if matching.count == 1 { hit = matching[0] }
                }
            }
            guard let file = hit else { continue }
            let mime: String?
            if candidate.kind == "video" {
                mime = file.relativePath.lowercased().hasSuffix(".mov") ? "video/quicktime" : "video/mp4"
            } else {
                mime = nil
            }
            if let mime {
                try db.execute(
                    "UPDATE attachment SET status = 'present', sha256 = ?, stored_rel_path = ?, size = ?, mime = ?, updated_at = ? WHERE id = ?",
                    [.text(file.sha256), .text(file.relativePath), .integer(file.size), .text(mime), .integer(now), .integer(candidate.id)]
                )
            } else {
                try db.execute(
                    "UPDATE attachment SET status = 'present', sha256 = ?, stored_rel_path = ?, size = ?, updated_at = ? WHERE id = ?",
                    [.text(file.sha256), .text(file.relativePath), .integer(file.size), .integer(now), .integer(candidate.id)]
                )
            }
            try? clearAttachmentRetry(attachmentID: candidate.id)
            recovered += 1
        }
        if recovered > 0 { log("已从本地媒体库恢复 \(recovered) 个缺失的文件/视频") }
        return recovered
    }

    private static func hashFile(_ url: URL) -> (md5: String, sha256: String)? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var md5 = Insecure.MD5()
        var sha = SHA256()
        while true {
            let chunk: Data
            do {
                chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            } catch {
                return nil
            }
            if chunk.isEmpty { break }
            md5.update(data: chunk)
            sha.update(data: chunk)
        }
        let md5Hex = md5.finalize().map { String(format: "%02x", $0) }.joined()
        let shaHex = sha.finalize().map { String(format: "%02x", $0) }.joined()
        return (md5Hex, shaHex)
    }
}
