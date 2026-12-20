import CryptoKit
import Foundation

extension ArchiveStore {
    /// 从媒体 CAS 恢复丢失的已归档文件/视频。
    /// 微信端删除聊天记录并重新迁移后，旧消息重新解析可能找不到源文件，但 fig 的 CAS 仍保留之前归档的内容。
    /// 文件和视频在 extra_json 中带有原始 MD5（文件 md5；视频 md5/newmd5/rawmd5/originsourcemd5），
    /// 用 CAS 文件内容 MD5 可无歧义恢复；无 MD5 的文件仅在 CAS 中同大小文件唯一时按大小恢复。
    @discardableResult
    public func recoverFileAndVideoAttachmentsFromCAS(log: (String) -> Void = { _ in }) throws -> Int {
        let rows = try db.query(
            """
            SELECT id, kind, size, extra_json FROM attachment
            WHERE kind IN ('file', 'video') AND status IN ('missing', 'error', 'pending')
              AND (stored_rel_path IS NULL OR stored_rel_path = '')
            ORDER BY id ASC
            """
        )
        guard !rows.isEmpty else { return 0 }

        struct Candidate {
            let id: Int64
            let kind: String
            let size: Int64
            let md5s: [String]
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
            if let data = row.stringValue(3).data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let attrs = (obj["attrs"] as? [String: Any]) ?? [:]
                for key in ["md5", "newmd5", "rawmd5", "originsourcemd5"] {
                    if let s = obj[key] as? String, let m = normalizeMD5(s) { md5s.append(m) }
                    if let s = attrs[key] as? String, let m = normalizeMD5(s) { md5s.append(m) }
                }
            }
            let uniqueMD5 = Array(Set(md5s)).sorted()
            candidates.append(Candidate(id: row.int64(0), kind: row.stringValue(1), size: row.int64(2), md5s: uniqueMD5))
        }
        let wantedSizes = Set(candidates.map { $0.size }.filter { $0 > 0 })
        let fm = FileManager.default
        let mediaBasePath = media.mediaDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        guard let enumerator = fm.enumerator(
            at: media.mediaDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var byMd5: [String: CasFile] = [:]
        var bySize: [Int64: [CasFile]] = [:]
        let resourceKeys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: resourceKeys),
                  values.isRegularFile == true,
                  let size = values.fileSize.map({ Int64($0) }),
                  wantedSizes.contains(size) else { continue }
            guard let hashes = Self.hashFile(url) else { continue }
            let filePath = url.standardizedFileURL.resolvingSymlinksInPath().path
            let rel = filePath.hasPrefix(mediaBasePath + "/")
                ? "media/" + String(filePath.dropFirst(mediaBasePath.count + 1))
                : url.lastPathComponent
            let file = CasFile(relativePath: rel, size: size, md5: hashes.md5, sha256: hashes.sha256)
            if byMd5[file.md5] == nil { byMd5[file.md5] = file }
            bySize[size, default: []].append(file)
        }
        var recovered = 0
        let now = Int64(Date().timeIntervalSince1970)
        for candidate in candidates {
            var hit: CasFile?
            for md5 in candidate.md5s {
                if let file = byMd5[md5] { hit = file; break }
            }
            if hit == nil, candidate.kind == "file", candidate.md5s.isEmpty, candidate.size > 0,
               let files = bySize[candidate.size], files.count == 1 {
                hit = files[0]
            }
            guard let file = hit else { continue }
            try db.execute(
                "UPDATE attachment SET status = 'present', sha256 = ?, stored_rel_path = ?, size = ?, updated_at = ? WHERE id = ?",
                [.text(file.sha256), .text(file.relativePath), .integer(file.size), .integer(now), .integer(candidate.id)]
            )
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
            let chunk = (try? handle.read(upToCount: 1024 * 1024)) ?? Data()
            if chunk.isEmpty { break }
            md5.update(data: chunk)
            sha.update(data: chunk)
        }
        let md5Hex = md5.finalize().map { String(format: "%02x", $0) }.joined()
        let shaHex = sha.finalize().map { String(format: "%02x", $0) }.joined()
        return (md5Hex, shaHex)
    }
}
