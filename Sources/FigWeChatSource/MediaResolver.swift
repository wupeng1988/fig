import CryptoKit
import Foundation
import ImageIO
import FigCore

public final class MediaResolver {
    public let account: WeChatAccount
    public let sourceRoot: URL
    public let wxCli: WxCliTool?
    private let fileManager: FileManager
    private let media: MediaStore
    private var fileNameIndexCache: [String: [URL]]?
    private var allIndexedFiles: [URL] = []
    private var fileMetaCache: [String: (size: Int64, mtime: Int64)] = [:]
    private var filesBySize: [Int64: [URL]] = [:]
    private var sortedFileSizes: [Int64] = []
    private var filePoolIndex: FilePoolIndex?
    private var fallbackPoolIndex: FilePoolIndex?
    private var videoFilesCache: [URL]?
    private var hardlinkDB: SQLiteDatabase?
    private var dir2Names: [Int64: String]?
    private var voiceDatabaseCache: [(url: URL, db: SQLiteDatabase, nameMap: [String: Int64])]?

    private struct FilePoolIndex {
        let all: [URL]
        let byName: [String: [URL]]
        let bySizeExt: [String: [URL]]
        let bySize: [Int64: [URL]]
    }

    public init(account: WeChatAccount, sourceRoot: URL, mediaStore: MediaStore, wxCli: WxCliTool? = WxCliTool(), fileManager: FileManager = .default) {
        self.account = account
        self.sourceRoot = sourceRoot
        self.media = mediaStore
        self.wxCli = wxCli
        self.fileManager = fileManager
    }

    deinit {
        hardlinkDB?.close()
        voiceDatabaseCache?.forEach { $0.db.close() }
    }

    /// 解析并归档一批附件；不抛错，无法解析的附件标记为 missing/error。
    public func resolve(attachments: [Attachment], message: SourceMessageRow) -> [Attachment] {
        var result: [Attachment] = []
        let tmpDir = fileManager.temporaryDirectory.appendingPathComponent("fig-media-\(UUID().uuidString)", isDirectory: true)
        try? fileManager.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: tmpDir) }
        let media = self.media
        for var attachment in attachments {
            do {
                switch attachment.kind {
                case "image":
                    try resolveImage(&attachment, message: message, media: media, tmpDir: tmpDir)
                    result.append(attachment)
                case "video":
                    var extras: [Attachment] = []
                    try resolveVideo(&attachment, message: message, media: media, extras: &extras)
                    result.append(attachment)
                    result.append(contentsOf: extras)
                case "voice":
                    try resolveVoice(&attachment, serverID: message.serverID, message: message, media: media, tmpDir: tmpDir)
                    result.append(attachment)
                case "file":
                    try resolveFile(&attachment, message: message, media: media)
                    result.append(attachment)
                case "sticker":
                    try resolveSticker(&attachment, message: message, media: media)
                    result.append(attachment)
                default:
                    attachment.status = "missing"
                    result.append(attachment)
                }
            } catch {
                attachment.status = "error"
                result.append(attachment)
            }
        }
        return result
    }

    /// 清空媒体文件索引缓存（重试缺失附件前调用，以便发现新下载的文件）。
    public func refreshIndexes() {
        fileNameIndexCache = nil
        allIndexedFiles = []
        fileMetaCache = [:]
        filesBySize = [:]
        sortedFileSizes = []
        filePoolIndex = nil
        fallbackPoolIndex = nil
        videoFilesCache = nil
        dir2Names = nil
        hardlinkDB?.close()
        hardlinkDB = nil
        if let voiceDatabaseCache {
            voiceDatabaseCache.forEach { $0.db.close() }
            self.voiceDatabaseCache = nil
        }
    }

    // MARK: - Candidate helpers

    /// 从附件 extraJSON（顶层或 attrs）提取可用的 MD5 候选（含 originsourcemd5/newmd5/rawmd5）。
    private func md5Candidates(_ json: String) -> [String] {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let attrs = (obj["attrs"] as? [String: Any]) ?? [:]
        var result: [String] = []
        for key in ["md5", "originsourcemd5", "newmd5", "rawmd5"] {
            for source in [obj, attrs] {
                guard let raw = source[key] as? String else { continue }
                let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !value.isEmpty, value != "0", !result.contains(value) else { continue }
                result.append(value)
            }
        }
        return result
    }

    private func monthKey(for timestamp: Int64) -> String? {
        guard timestamp > 0 else { return nil }
        let comps = Calendar.current.dateComponents([.year, .month], from: Date(timeIntervalSince1970: TimeInterval(timestamp)))
        guard let year = comps.year, let month = comps.month else { return nil }
        return String(format: "%04d-%02d", year, month)
    }

    private func isMonthComponent(_ component: String) -> Bool {
        let parts = component.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count == 4, parts[1].count == 2,
              Int(parts[0]) != nil, Int(parts[1]) != nil else { return false }
        return true
    }

    /// 消息所在年月目录优先（微信按年月分目录存放媒体）。
    private func monthRank(_ url: URL, expectedMonth: String?) -> Int {
        guard let expectedMonth else { return 0 }
        if url.pathComponents.contains(expectedMonth) { return 2 }
        if url.pathComponents.contains(where: isMonthComponent) { return -1 }
        return 0
    }

    private func timeDiff(_ url: URL, _ createTime: Int64) -> Int64 {
        guard createTime > 0 else { return 0 }
        return abs(modificationTime(url) - createTime)
    }

    private func md5Candidates(from attachment: Attachment) -> [String] {
        md5Candidates(attachment.extraJSON)
    }

    private func datSizeTargets(for length: Int64) -> [Int64] {
        [length + 31, length, length + 15]
    }

    // MARK: - Image

    private struct HardlinkRow {
        let fileName: String
        let dir1: Int64
        let dir2: Int64
        let fileSize: Int64
    }

    private func hardlinkRows(table: String, md5s: [String]) -> [HardlinkRow] {
        guard let db = hardlinkDatabase() else { return [] }
        var result: [HardlinkRow] = []
        var seen = Set<String>()
        for md5 in md5s {
            var queryRows: [SQLiteRow]? = try? db.query(
                "SELECT file_name, dir1, dir2, file_size FROM \(table) WHERE md5 = ? COLLATE NOCASE",
                [.text(md5)]
            )
            if queryRows == nil {
                // 兼容旧 schema（没有 file_size 列）
                queryRows = try? db.query(
                    "SELECT file_name, dir1, dir2, 0 AS file_size FROM \(table) WHERE md5 = ? COLLATE NOCASE",
                    [.text(md5)]
                )
            }
            guard let rows = queryRows else { continue }
            for row in rows {
                let fileName = row.stringValue(0)
                guard !fileName.isEmpty else { continue }
                let key = "\(fileName.lowercased())|\(row.int64(1))|\(row.int64(2))|\(row.int64(3))"
                guard seen.insert(key).inserted else { continue }
                result.append(HardlinkRow(
                    fileName: fileName,
                    dir1: row.int64(1),
                    dir2: row.int64(2),
                    fileSize: row.int64(3)
                ))
            }
        }
        return result
    }

    private func resolveImage(_ attachment: inout Attachment, message: SourceMessageRow, media: MediaStore, tmpDir: URL) throws {
        let md5s = md5Candidates(from: attachment)
        guard !md5s.isEmpty else {
            markMissing(&attachment)
            return
        }
        let lengths = expectedImageLengths(attachment)
        let thumbLengths = expectedImageThumbLengths(attachment)
        let expectedDims = expectedImageDimensions(attachment, media: media)
        let existingThumbValid: Bool = {
            guard attachment.status == "thumb", let rel = attachment.storedRelPath else { return false }
            return Self.isDecodableImageFile(media.url(for: rel))
        }()

        let fullCandidates = findImageFullCandidates(
            md5s: md5s,
            lengths: lengths,
            thumbLengths: thumbLengths,
            createTime: message.createTime,
            conversationUsername: message.conversationUsername
        )
        for source in fullCandidates {
            var candidate = attachment
            candidate.sourceRelPath = relativeToAccount(source)
            if (try? decodeAndStoreImage(
                source: source,
                attachment: &candidate,
                media: media,
                tmpDir: tmpDir,
                expectedWidth: expectedDims?.width,
                expectedHeight: expectedDims?.height
            )) == true {
                candidate.status = "present"
                attachment = candidate
                return
            }
        }
        // 已有有效缩略图时，本轮找不到完整图就保持原缩略图，避免每次同步重复解码缩略图
        if existingThumbValid {
            return
        }
        // 完整图片不可用/解码失败时，尝试使用微信本地缩略图（*_t.dat）
        let thumbCandidates = findImageThumbCandidates(
            md5s: md5s,
            thumbLengths: thumbLengths,
            fullLengths: lengths,
            createTime: message.createTime,
            conversationUsername: message.conversationUsername
        )
        for thumb in thumbCandidates {
            var candidate = attachment
            candidate.sourceRelPath = relativeToAccount(thumb)
            if (try? decodeAndStoreImage(
                source: thumb,
                attachment: &candidate,
                media: media,
                tmpDir: tmpDir,
                expectedWidth: expectedDims?.width,
                expectedHeight: expectedDims?.height
            )) == true {
                candidate.status = "thumb"
                attachment = candidate
                return
            }
        }
        markMissing(&attachment)
    }

    private func markMissing(_ attachment: inout Attachment) {
        attachment.status = "missing"
        attachment.sha256 = nil
        attachment.storedRelPath = nil
    }

    private func decodeAndStoreImage(
        source: URL,
        attachment: inout Attachment,
        media: MediaStore,
        tmpDir: URL,
        expectedWidth: Int? = nil,
        expectedHeight: Int? = nil
    ) throws -> Bool {
        var decoded = source
        if source.pathExtension.lowercased() == "dat" {
            guard let tool = wxCli else { return false }
            let outBase = tmpDir.appendingPathComponent(UUID().uuidString)
            guard let out = try tool.decodeImage(input: source, accountDirectory: account.accountDirectory, output: outBase) else {
                return false
            }
            let sniffed = Self.sniffImageMime(url: out)
            if sniffed != nil, Self.isDecodableImageFile(out) {
                decoded = out
            } else if let converted = convertRawHEVCToImage(out, tmpDir: tmpDir) {
                decoded = converted
            } else if sniffed != nil {
                // 交给下方 isDecodableImageFile 统一校验（小文件/测试占位图仍可通过）
                decoded = out
            } else {
                return false
            }
        }
        // 大于 1KB 的图片必须是真正可解析的图片（避免把损坏的 JPEG 头当成功）；小文件用于测试/极端小图跳过。
        guard Self.isDecodableImageFile(decoded) else { return false }
        // 用缩略图宽高比校验候选是否属于这条消息，拒绝大小相近但内容不同的文件
        if let expectedWidth, let expectedHeight, expectedWidth > 0, expectedHeight > 0,
           let actual = Self.imageDimensions(at: decoded), actual.width > 0, actual.height > 0,
           !Self.aspectRatioCompatible(
               actualWidth: actual.width, actualHeight: actual.height,
               expectedWidth: expectedWidth, expectedHeight: expectedHeight
           ) {
            return false
        }
        let stored = try media.storeFile(at: decoded)
        attachment.sha256 = stored.sha256
        attachment.storedRelPath = stored.relativePath
        attachment.size = stored.size
        let ext = decoded.pathExtension.lowercased()
        attachment.mime = Self.sniffImageMime(url: decoded) ?? Self.mimeType(for: ext, defaultKind: "image")
        return true
    }

    private static func aspectRatioCompatible(actualWidth: Int, actualHeight: Int, expectedWidth: Int, expectedHeight: Int, tolerance: Double = 0.15) -> Bool {
        let actual = Double(actualWidth) / Double(actualHeight)
        let expected = Double(expectedWidth) / Double(expectedHeight)
        let direct = abs(actual - expected) / max(expected, 0.0001)
        let inverse = abs(actual - 1.0 / expected) / max(1.0 / expected, 0.0001)
        return min(direct, inverse) <= tolerance
    }

    private func convertRawHEVCToImage(_ input: URL, tmpDir: URL) -> URL? {
        let env = ProcessRunner.augmentedEnvironment()
        var ffmpegPath = env["FFMPEG_PATH"]
        if ffmpegPath == nil || ffmpegPath?.isEmpty == true {
            let candidates = [
                "\(NSHomeDirectory())/.local/bin/ffmpeg",
                "/opt/homebrew/bin/ffmpeg",
                "/usr/local/bin/ffmpeg",
                "\(NSHomeDirectory())/anaconda3/bin/ffmpeg",
            ]
            ffmpegPath = candidates.first { fileManager.isExecutableFile(atPath: $0) }
        }
        guard let ffmpegPath else { return nil }
        let out = tmpDir.appendingPathComponent("\(UUID().uuidString).png")
        let executable = URL(fileURLWithPath: ffmpegPath)
        let argumentSets: [[String]] = [
            // 先自动探测（兼容 MP4 封装的 HEVC），失败再按裸 HEVC 流尝试
            ["-y", "-i", input.path, "-frames:v", "1", "-update", "1", out.path],
            ["-y", "-f", "hevc", "-i", input.path, "-frames:v", "1", "-update", "1", out.path],
        ]
        for arguments in argumentSets {
            try? FileManager.default.removeItem(at: out)
            guard let result = try? ProcessRunner.run(executable: executable, arguments: arguments, timeout: 120),
                  result.succeeded,
                  Self.sniffImageMime(url: out) != nil else { continue }
            return out
        }
        return nil
    }

    private func findImageFullCandidates(
        md5s: [String],
        lengths: [Int64],
        thumbLengths: [Int64],
        createTime: Int64,
        conversationUsername: String
    ) -> [URL] {
        var result: [URL] = []
        var seen = Set<String>()
        func add(_ url: URL) {
            guard fileManager.fileExists(atPath: url.path),
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return }
            let key = url.standardizedFileURL.path
            guard seen.insert(key).inserted else { return }
            result.append(url)
        }

        // 1) hardlink.db 映射（可能有多条，全部尝试；跳过缩略图 _t.dat）
        let names = dir2NameMap()
        for row in hardlinkRows(table: "image_hardlink_info_v4", md5s: md5s) {
            let lowerName = row.fileName.lowercased()
            // hardlink 行可能指向缩略图 `_t.dat`：反推同 stem 的完整图 `stem.dat` / `stem_h.dat`。
            let fullNames: [String]
            if lowerName.hasSuffix("_t.dat") {
                let stem = String(row.fileName.dropLast(6))
                fullNames = [stem + ".dat", stem + "_h.dat"]
            } else {
                fullNames = [row.fileName]
            }
            for fullName in fullNames {
                if let dir1 = names[row.dir1], let dir2 = names[row.dir2] {
                    let candidate = account.msgDirectory
                        .appendingPathComponent("attach")
                        .appendingPathComponent(dir1)
                        .appendingPathComponent(dir2)
                        .appendingPathComponent("Img")
                        .appendingPathComponent(fullName)
                    add(candidate)
                }
                for url in findInFileIndexes(fileName: fullName, createTime: createTime)
                    where !url.lastPathComponent.lowercased().hasSuffix("_t.dat")
                    && (row.fileSize <= 0 || fileSize(url) == row.fileSize || fullName != row.fileName) {
                    add(url)
                }
            }
        }

        // 2) 以 md5 命名的文件（不使用 _t.dat 作为完整图）
        for md5 in md5s {
            for name in ["\(md5).dat", "\(md5)_h.dat", "\(md5).jpg", "\(md5).jpeg", "\(md5).png", "\(md5).webp"] {
                for url in findInFileIndexes(fileName: name, createTime: createTime) {
                    if !url.lastPathComponent.lowercased().hasSuffix("_t.dat") {
                        add(url)
                    }
                }
            }
        }

        // 3) 按 XML 中可能的明文大小匹配同会话 attach/Img/*.dat
        //    length（原图）、tplength、hdlength、tphdlength、hevc_mid_size 都可能对应实际 .dat 的明文大小
        guard !lengths.isEmpty else { return result }
        let (exact, approx) = attachDatCandidates(
            conversationUsername: conversationUsername,
            lengths: lengths,
            thumb: false
        )
        let expectedMonth = monthKey(for: createTime)
        func fullSignature(_ url: URL) -> [Int] {
            let sibling = hasMatchingThumbSibling(url, thumbLengths: thumbLengths) ? 1 : 0
            let base = url.lastPathComponent.lowercased().hasSuffix("_h.dat") ? 0 : 1
            let month = monthRank(url, expectedMonth: expectedMonth)
            let size = fileSize(url)
            let priority = lengths.firstIndex(where: { datSizeTargets(for: $0).contains(size) }) ?? (lengths.count + 1)
            return [sibling, base, month, -priority]
        }
        if !exact.isEmpty {
            let ranked = rankImageFullCandidates(exact, lengths: lengths, thumbLengths: thumbLengths, createTime: createTime)
            if let chosen = selectUniqueImageCandidate(ranked, signature: fullSignature) {
                add(chosen)
            }
        } else {
            let ranked = rankImageFullCandidates(approx, lengths: lengths, thumbLengths: thumbLengths, createTime: createTime)
            let corroborated = ranked.filter { hasMatchingThumbSibling($0, thumbLengths: thumbLengths) }
            if corroborated.count == 1 {
                add(corroborated[0])
            } else if corroborated.count > 1 {
                if let chosen = selectUniqueImageCandidate(corroborated, signature: fullSignature) { add(chosen) }
            } else if ranked.count == 1 {
                add(ranked[0])
            }
        }
        return result
    }

    private func hasMatchingThumbSibling(_ fullURL: URL, thumbLengths: [Int64]) -> Bool {
        guard !thumbLengths.isEmpty else { return false }
        var stem = fullURL.deletingPathExtension().lastPathComponent
        if stem.lowercased().hasSuffix("_h") { stem = String(stem.dropLast(2)) }
        let sibling = fullURL.deletingLastPathComponent().appendingPathComponent(stem + "_t.dat")
        guard fileManager.fileExists(atPath: sibling.path) else { return false }
        let size = fileSize(sibling)
        return thumbLengths.contains { len in
            datSizeTargets(for: len).contains(size) || abs(size - len) <= 32
        }
    }

    private func rankImageFullCandidates(_ urls: [URL], lengths: [Int64], thumbLengths: [Int64], createTime: Int64) -> [URL] {
        let expectedMonth = monthKey(for: createTime)
        func lengthPriority(_ url: URL) -> Int {
            let size = fileSize(url)
            for (index, len) in lengths.enumerated() where datSizeTargets(for: len).contains(size) {
                return index
            }
            var best = lengths.count + 1
            for (index, len) in lengths.enumerated() where abs(size - len) <= 128 {
                best = min(best, index + lengths.count)
            }
            return best
        }
        return urls.sorted { a, b in
            let ta = hasMatchingThumbSibling(a, thumbLengths: thumbLengths)
            let tb = hasMatchingThumbSibling(b, thumbLengths: thumbLengths)
            if ta != tb { return ta && !tb }
            let baseA = a.lastPathComponent.lowercased().hasSuffix("_h.dat") ? 0 : 1
            let baseB = b.lastPathComponent.lowercased().hasSuffix("_h.dat") ? 0 : 1
            if baseA != baseB { return baseA > baseB }
            let ma = monthRank(a, expectedMonth: expectedMonth)
            let mb = monthRank(b, expectedMonth: expectedMonth)
            if ma != mb { return ma > mb }
            let pa = lengthPriority(a)
            let pb = lengthPriority(b)
            if pa != pb { return pa < pb }
            let da = timeDiff(a, createTime)
            let db = timeDiff(b, createTime)
            if da != db { return da < db }
            return a.path < b.path
        }
    }

    /// 只有在候选存在唯一明显优势时才选它；无法区分时宁可回退缩略图，也不猜错图片。
    private func selectUniqueImageCandidate(_ ranked: [URL], signature: (URL) -> [Int]) -> URL? {
        guard let first = ranked.first else { return nil }
        if ranked.count == 1 { return first }
        let firstSig = signature(first)
        let secondSig = signature(ranked[1])
        for (a, b) in zip(firstSig, secondSig) where a != b {
            return a > b ? first : nil
        }
        return nil
    }

    private func findImageThumbCandidates(
        md5s: [String],
        thumbLengths: [Int64],
        fullLengths: [Int64],
        createTime: Int64,
        conversationUsername: String
    ) -> [URL] {
        var result: [URL] = []
        var seen = Set<String>()
        func add(_ url: URL) {
            guard fileManager.fileExists(atPath: url.path),
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return }
            let key = url.standardizedFileURL.path
            guard seen.insert(key).inserted else { return }
            result.append(url)
        }

        let names = dir2NameMap()
        for row in hardlinkRows(table: "image_hardlink_info_v4", md5s: md5s) {
            let lowerRow = row.fileName.lowercased()
            let thumbName: String
            if lowerRow.hasSuffix("_t.dat") {
                thumbName = row.fileName
            } else if lowerRow.hasSuffix("_h.dat") {
                thumbName = String(row.fileName.dropLast(6)) + "_t.dat"
            } else {
                let stem = (row.fileName as NSString).deletingPathExtension
                thumbName = stem + "_t.dat"
            }
            if let dir1 = names[row.dir1], let dir2 = names[row.dir2] {
                let candidate = account.msgDirectory
                    .appendingPathComponent("attach")
                    .appendingPathComponent(dir1)
                    .appendingPathComponent(dir2)
                    .appendingPathComponent("Img")
                    .appendingPathComponent(thumbName)
                add(candidate)
            }
            for url in findInFileIndexes(fileName: thumbName, createTime: createTime) { add(url) }
        }
        for md5 in md5s {
            for name in ["\(md5)_t.dat", "\(md5)_thumb.dat"] {
                for url in findInFileIndexes(fileName: name, createTime: createTime) { add(url) }
            }
        }
        guard !thumbLengths.isEmpty else { return result }
        let (exact, approx) = attachDatCandidates(
            conversationUsername: conversationUsername,
            lengths: thumbLengths,
            thumb: true
        )
        let expectedMonth = monthKey(for: createTime)
        func thumbSignature(_ url: URL) -> [Int] {
            let sibling = hasMatchingFullSibling(url, fullLengths: fullLengths) ? 1 : 0
            let month = monthRank(url, expectedMonth: expectedMonth)
            let size = fileSize(url)
            let priority = thumbLengths.firstIndex(where: { datSizeTargets(for: $0).contains(size) }) ?? (thumbLengths.count + 1)
            return [sibling, month, -priority]
        }
        if !exact.isEmpty {
            let ranked = rankImageThumbCandidates(exact, thumbLengths: thumbLengths, fullLengths: fullLengths, createTime: createTime)
            if let chosen = selectUniqueImageCandidate(ranked, signature: thumbSignature) {
                add(chosen)
            }
        } else {
            let ranked = rankImageThumbCandidates(approx, thumbLengths: thumbLengths, fullLengths: fullLengths, createTime: createTime)
            let corroborated = ranked.filter { hasMatchingFullSibling($0, fullLengths: fullLengths) }
            if corroborated.count == 1 {
                add(corroborated[0])
            } else if corroborated.count > 1 {
                if let chosen = selectUniqueImageCandidate(corroborated, signature: thumbSignature) { add(chosen) }
            } else if ranked.count == 1 {
                add(ranked[0])
            }
        }
        return result
    }

    private func hasMatchingFullSibling(_ thumbURL: URL, fullLengths: [Int64]) -> Bool {
        guard !fullLengths.isEmpty else { return false }
        let name = thumbURL.lastPathComponent
        guard name.lowercased().hasSuffix("_t.dat") else { return false }
        let stem = String(name.dropLast(6))
        let dir = thumbURL.deletingLastPathComponent()
        for suffix in [".dat", "_h.dat"] {
            let full = dir.appendingPathComponent(stem + suffix)
            guard fileManager.fileExists(atPath: full.path) else { continue }
            let size = fileSize(full)
            if fullLengths.contains(where: { datSizeTargets(for: $0).contains(size) || abs(size - $0) <= 128 }) {
                return true
            }
        }
        return false
    }

    private func rankImageThumbCandidates(_ urls: [URL], thumbLengths: [Int64], fullLengths: [Int64], createTime: Int64) -> [URL] {
        let expectedMonth = monthKey(for: createTime)
        func lengthPriority(_ url: URL) -> Int {
            let size = fileSize(url)
            for (index, len) in thumbLengths.enumerated() where datSizeTargets(for: len).contains(size) {
                return index
            }
            var best = thumbLengths.count + 1
            for (index, len) in thumbLengths.enumerated() where abs(size - len) <= 128 {
                best = min(best, index + thumbLengths.count)
            }
            return best
        }
        return urls.sorted { a, b in
            let fa = hasMatchingFullSibling(a, fullLengths: fullLengths)
            let fb = hasMatchingFullSibling(b, fullLengths: fullLengths)
            if fa != fb { return fa && !fb }
            let ma = monthRank(a, expectedMonth: expectedMonth)
            let mb = monthRank(b, expectedMonth: expectedMonth)
            if ma != mb { return ma > mb }
            let pa = lengthPriority(a)
            let pb = lengthPriority(b)
            if pa != pb { return pa < pb }
            let da = timeDiff(a, createTime)
            let db = timeDiff(b, createTime)
            if da != db { return da < db }
            return a.path < b.path
        }
    }

    private func attachmentAttrs(_ attachment: Attachment) -> (top: [String: Any], attrs: [String: Any]) {
        guard let data = attachment.extraJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ([:], [:]) }
        let attrs = (obj["attrs"] as? [String: Any]) ?? [:]
        return (obj, attrs)
    }

    private func positiveInt(_ value: Any?) -> Int64? {
        if let s = value as? String, let v = Int64(s), v > 0 { return v }
        if let n = value as? NSNumber, n.int64Value > 0 { return n.int64Value }
        return nil
    }

    /// 所有可能对应本地完整图片 .dat 明文的长度（原图 / 模板 / 高清 / HEVC 中间质量）。
    private func expectedImageLengths(_ attachment: Attachment) -> [Int64] {
        let (top, attrs) = attachmentAttrs(attachment)
        var result: [Int64] = []
        func add(_ value: Any?) {
            guard let v = positiveInt(value), !result.contains(v) else { return }
            result.append(v)
        }
        for key in ["length", "tplength", "hdlength", "tphdlength", "hevc_mid_size"] {
            add(attrs[key])
            add(top[key])
        }
        if result.isEmpty, attachment.size > 0 {
            result.append(attachment.size)
        }
        return result
    }

    private func expectedImageThumbLengths(_ attachment: Attachment) -> [Int64] {
        let (top, attrs) = attachmentAttrs(attachment)
        var result: [Int64] = []
        func add(_ value: Any?) {
            guard let v = positiveInt(value), !result.contains(v) else { return }
            result.append(v)
        }
        for key in ["cdnthumblength", "tpthumblength"] {
            add(attrs[key])
            add(top[key])
        }
        return result
    }

    /// 用于校验候选完整图比例：只信任已经归档到本地的真实缩略图尺寸
    /// （XML 中的 cdnthumbwidth/height 有时与实际缩略图/完整图比例不一致，不能作为强校验依据）。
    private func expectedImageDimensions(_ attachment: Attachment, media: MediaStore) -> (width: Int, height: Int)? {
        guard attachment.status == "thumb", let rel = attachment.storedRelPath, !rel.isEmpty else { return nil }
        guard let dims = Self.imageDimensions(at: media.url(for: rel)), dims.width > 0, dims.height > 0 else { return nil }
        return (dims.width, dims.height)
    }

    private func expectedImageThumbLength(_ attachment: Attachment) -> Int64? {
        expectedImageThumbLengths(attachment).first
    }

    /// 按索引缓存的 size→files 映射筛选会话 attach/Img 下的 .dat，避免每次遍历并 stat 整个目录。
    /// 返回 (exact 命中 datSizeTargets 的文件, approx 仅落在 ±128 字节范围的文件)。
    private func attachDatCandidates(
        conversationUsername: String,
        lengths: [Int64],
        thumb: Bool
    ) -> (exact: [URL], approx: [URL]) {
        _ = fileIndex()
        let attachRoot = account.msgDirectory.appendingPathComponent("attach", isDirectory: true).standardizedFileURL.path
        var convRoot: String?
        if !conversationUsername.isEmpty {
            let digest = Insecure.MD5.hash(data: Data(conversationUsername.utf8)).map { String(format: "%02x", $0) }.joined()
            let dir = URL(fileURLWithPath: attachRoot).appendingPathComponent(digest, isDirectory: true)
            if fileManager.fileExists(atPath: dir.path) {
                convRoot = dir.standardizedFileURL.path + "/"
            }
        }
        func matches(_ url: URL) -> Bool {
            let lower = url.lastPathComponent.lowercased()
            let path = url.standardizedFileURL.path
            guard path.lowercased().contains("/img/") else { return false }
            guard path.hasPrefix(attachRoot + "/") else { return false }
            if let convRoot, !path.hasPrefix(convRoot) { return false }
            if thumb {
                return lower.hasSuffix("_t.dat")
            } else {
                return lower.hasSuffix(".dat") && !lower.hasSuffix("_t.dat")
            }
        }
        var exactSizes = Set<Int64>()
        for len in lengths {
            for target in datSizeTargets(for: len) where target > 0 {
                exactSizes.insert(target)
            }
        }
        var approxSizes = Set<Int64>()
        for len in lengths {
            let lo = max(0, len - 128)
            let hi = len + 128
            for size in sizesInRange(lo...hi) where !exactSizes.contains(size) {
                approxSizes.insert(size)
            }
        }
        func collect(_ sizes: Set<Int64>) -> [URL] {
            var urls: [URL] = []
            for size in sizes {
                guard let candidates = filesBySize[size] else { continue }
                for url in candidates where matches(url) {
                    urls.append(url)
                }
            }
            return urls.sorted { $0.path < $1.path }
        }
        return (collect(exactSizes), collect(approxSizes))
    }

    private func sizesInRange(_ range: ClosedRange<Int64>) -> [Int64] {
        guard !sortedFileSizes.isEmpty, range.lowerBound <= range.upperBound else { return [] }
        // 二分找到第一个 >= lowerBound 的位置
        var lo = 0
        var hi = sortedFileSizes.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if sortedFileSizes[mid] < range.lowerBound { lo = mid + 1 } else { hi = mid }
        }
        var result: [Int64] = []
        var idx = lo
        while idx < sortedFileSizes.count, sortedFileSizes[idx] <= range.upperBound {
            result.append(sortedFileSizes[idx])
            idx += 1
        }
        return result
    }

    private func pickBestByTime(_ urls: [URL], createTime: Int64) -> URL? {
        guard !urls.isEmpty else { return nil }
        let expectedMonth = monthKey(for: createTime)
        return urls.sorted { a, b in
            let ma = monthRank(a, expectedMonth: expectedMonth)
            let mb = monthRank(b, expectedMonth: expectedMonth)
            if ma != mb { return ma > mb }
            let da = timeDiff(a, createTime)
            let db = timeDiff(b, createTime)
            if da != db { return da < db }
            return a.path < b.path
        }.first
    }

    private func fileMeta(_ url: URL) -> (size: Int64, mtime: Int64) {
        let key = url.standardizedFileURL.path
        if let cached = fileMetaCache[key] { return cached }
        let attrs = try? fileManager.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs?[.modificationDate] as? Date).map { Int64($0.timeIntervalSince1970) } ?? 0
        let meta = (size, mtime)
        fileMetaCache[key] = meta
        return meta
    }

    private func fileSize(_ url: URL) -> Int64 {
        fileMeta(url).size
    }

    private func modificationTime(_ url: URL) -> Int64 {
        fileMeta(url).mtime
    }

    private func hardlinkDatabase() -> SQLiteDatabase? {
        if let hardlinkDB { return hardlinkDB }
        let candidates = [
            sourceRoot.appendingPathComponent("hardlink/hardlink.db"),
            account.dbStorageDirectory.appendingPathComponent("hardlink/hardlink.db"),
        ]
        for url in candidates where fileManager.fileExists(atPath: url.path) {
            if let db = try? SQLiteDatabase(path: url, readOnly: true, create: false) {
                hardlinkDB = db
                return db
            }
        }
        return nil
    }

    private func dir2NameMap() -> [Int64: String] {
        if let dir2Names { return dir2Names }
        var map: [Int64: String] = [:]
        if let db = hardlinkDatabase(),
           let rows = try? db.query("SELECT rowid, username FROM dir2id") {
            for row in rows {
                map[row.int64(0)] = row.stringValue(1)
            }
        }
        dir2Names = map
        return map
    }

    // MARK: - Video

    private func resolveVideo(_ attachment: inout Attachment, message: SourceMessageRow, media: MediaStore, extras: inout [Attachment]) throws {
        let md5s = md5Candidates(from: attachment)
        let expectedLengths = expectedVideoLengths(attachment)
        let expectedThumbLength = expectedVideoThumbLength(attachment)
        let candidates = findVideoCandidates(
            md5s: md5s,
            expectedLengths: expectedLengths,
            expectedThumbLength: expectedThumbLength,
            createTime: message.createTime
        )
        let existingValid: Bool = {
            guard attachment.status == "present", let rel = attachment.storedRelPath, !rel.isEmpty else { return false }
            let url = media.url(for: rel)
            return fileManager.fileExists(atPath: url.path) && Self.isDecodableVideoFile(url)
        }()
        var chosenSource: URL?
        var chosenThumb: URL?
        for candidate in candidates {
            if !Self.isDecodableVideoFile(candidate.url) { continue }
            let sourceRel = relativeToAccount(candidate.url)
            // 已归档且就是同一源文件、同一大小：无需整文件重新复制/哈希
            if existingValid,
               attachment.sourceRelPath == sourceRel,
               let rel = attachment.storedRelPath,
               fileSize(media.url(for: rel)) == fileSize(candidate.url) {
                chosenSource = candidate.url
                chosenThumb = candidate.thumb
                break
            }
            do {
                let stored = try media.storeFile(at: candidate.url)
                attachment.sourceRelPath = sourceRel
                attachment.sha256 = stored.sha256
                attachment.storedRelPath = stored.relativePath
                attachment.size = stored.size
                attachment.mime = Self.sniffVideoMime(url: candidate.url) ?? "video/mp4"
                attachment.status = "present"
                chosenSource = candidate.url
                chosenThumb = candidate.thumb
                break
            } catch {
                continue
            }
        }
        guard let source = chosenSource else {
            if existingValid {
                // 源文件已不可用但 CAS 中仍有有效视频：保留 present，不能降级为 missing。
                attachment.status = "present"
                return
            }
            attachment.status = "missing"
            attachment.sha256 = nil
            attachment.storedRelPath = nil
            return
        }
        var thumbURL = chosenThumb ?? findVideoThumbFile(
            videoURL: source,
            md5s: md5s,
            expectedThumbLength: expectedThumbLength,
            createTime: message.createTime
        )
        if let candidateThumb = thumbURL, !Self.isUsableVideoThumb(candidateThumb) {
            thumbURL = nil
        }
        if let thumb = thumbURL, let thumbStored = try? media.storeFile(at: thumb) {
            var thumbAttachment = Attachment(
                role: "thumb", kind: "image", sha256: thumbStored.sha256,
                storedRelPath: thumbStored.relativePath, size: thumbStored.size,
                mime: Self.sniffImageMime(url: thumb) ?? Self.mimeType(for: thumb.pathExtension.lowercased(), defaultKind: "image"),
                originalName: thumb.lastPathComponent,
                sourceRelPath: relativeToAccount(thumb),
                status: "present",
                extraJSON: "{\"parent\":\"video\"}"
            )
            if let dims = Self.imageDimensions(at: thumb) {
                thumbAttachment.width = dims.width
                thumbAttachment.height = dims.height
            }
            extras.append(thumbAttachment)
        }
    }

    /// 视频缩略图必须是可解码图片（>1KB 需完整可解析），避免把损坏/占位 jpg 当成功。
    private static func isUsableVideoThumb(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path) && isDecodableImageFile(url)
    }

    private func videoFiles() -> [URL] {
        if let videoFilesCache { return videoFilesCache }
        _ = fileIndex()
        let root = account.msgDirectory.appendingPathComponent("video", isDirectory: true).standardizedFileURL.path + "/"
        let files = allIndexedFiles.filter {
            $0.standardizedFileURL.path.hasPrefix(root) && $0.pathExtension.lowercased() == "mp4"
        }.sorted { $0.path < $1.path }
        videoFilesCache = files
        return files
    }

    private func allVideoCandidates() -> [URL] {
        _ = fileIndex()
        return allIndexedFiles.filter { $0.pathExtension.lowercased() == "mp4" }.sorted { $0.path < $1.path }
    }

    private func videoStem(forThumb thumb: URL) -> String {
        var name = thumb.deletingPathExtension().lastPathComponent
        if name.lowercased().hasSuffix("_thumb") {
            name = String(name.dropLast(6))
        }
        return name
    }

    private func videoSiblingThumb(forVideo url: URL) -> URL? {
        let dir = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent
        for name in ["\(stem)_thumb.jpg", "\(stem).jpg", "\(stem)_thumb.jpeg", "\(stem).jpeg"] {
            let candidate = dir.appendingPathComponent(name)
            if fileManager.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    private func videoThumbMatchesLength(_ url: URL, _ expectedLength: Int64) -> Bool {
        let size = fileSize(url)
        return size == expectedLength || abs(size - expectedLength) <= 8
    }

    private func videoThumbCandidates(matchingLength expectedLength: Int64, createTime: Int64) -> [URL] {
        guard expectedLength > 0 else { return [] }
        _ = fileIndex()
        func matches(_ url: URL) -> Bool {
            let lower = url.lastPathComponent.lowercased()
            guard lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") else { return false }
            return url.path.contains("/video/") || lower.hasSuffix("_thumb.jpg") || lower.hasSuffix("_thumb.jpeg")
        }
        var exact: [URL] = []
        if let exactFiles = filesBySize[expectedLength] {
            exact = exactFiles.filter(matches)
        }
        var candidates = exact
        if candidates.isEmpty {
            let lo = max(0, expectedLength - 64)
            let hi = expectedLength + 64
            var approx: [URL] = []
            for size in sizesInRange(lo...hi) {
                guard let files = filesBySize[size] else { continue }
                approx.append(contentsOf: files.filter(matches))
            }
            candidates = approx
        }
        let expectedMonth = monthKey(for: createTime)
        return candidates.sorted { a, b in
            let ma = monthRank(a, expectedMonth: expectedMonth)
            let mb = monthRank(b, expectedMonth: expectedMonth)
            if ma != mb { return ma > mb }
            let da = timeDiff(a, createTime)
            let db = timeDiff(b, createTime)
            if da != db { return da < db }
            return a.path < b.path
        }
    }

    private func findVideoCandidates(
        md5s: [String],
        expectedLengths: [Int64],
        expectedThumbLength: Int64?,
        createTime: Int64
    ) -> [(url: URL, thumb: URL?)] {
        _ = fileIndex()
        let expectedMonth = monthKey(for: createTime)
        let lengths = expectedLengths.filter { $0 > 0 }
        let maxExpectedLength = lengths.max() ?? 0

        struct CandidateInfo {
            var url: URL
            var thumb: URL?
            var score: Int
            var diff: Int64
            var strong: Bool
        }
        var infos: [String: CandidateInfo] = [:]

        func nearestDiff(_ url: URL) -> Int64 {
            guard !lengths.isEmpty else { return 0 }
            let size = fileSize(url)
            return lengths.map { abs(size - $0) }.min() ?? 0
        }
        func isSizePlausible(_ url: URL) -> Bool {
            guard !lengths.isEmpty else { return true }
            // 完整视频大小应在期望值附近；分片/未下完的视频允许小于最大期望大小，但拒绝明显更大的无关文件。
            let size = fileSize(url)
            if lengths.contains(where: { size == $0 || size == $0 + 31 || size == $0 - 31 }) { return true }
            return size <= maxExpectedLength
        }

        // 分数分层：硬链接/哈希强匹配 > 缩略图推导 > 大小精确/近似；缩略图配对只做 +20 佐证。
        func add(_ url: URL, thumb: URL? = nil, baseScore: Int, checkSize: Bool = false) {
            guard fileManager.fileExists(atPath: url.path), fileSize(url) > 0 else { return }
            if checkSize, !isSizePlausible(url) { return }
            let key = url.standardizedFileURL.path
            var score = baseScore + monthRank(url, expectedMonth: expectedMonth) * 10
            var matchedThumb = thumb
            if matchedThumb == nil, let expectedThumbLength,
               let sibling = videoSiblingThumb(forVideo: url),
               videoThumbMatchesLength(sibling, expectedThumbLength) {
                matchedThumb = sibling
            }
            if let t = matchedThumb, Self.isUsableVideoThumb(t) {
                matchedThumb = t
                score += 20
            } else {
                matchedThumb = nil
            }
            let diff = nearestDiff(url)
            let strong = baseScore >= 900
            if var existing = infos[key] {
                if score > existing.score {
                    existing.score = score
                    existing.diff = diff
                    existing.thumb = matchedThumb ?? existing.thumb
                } else if existing.thumb == nil, let t = matchedThumb {
                    existing.thumb = t
                }
                existing.strong = existing.strong || strong
                infos[key] = existing
            } else {
                infos[key] = CandidateInfo(url: url, thumb: matchedThumb, score: score, diff: diff, strong: strong)
            }
        }

        // 0) video_hardlink_info_v4 映射（若存在）
        let names = dir2NameMap()
        for row in hardlinkRows(table: "video_hardlink_info_v4", md5s: md5s) {
            if let dir2 = names[row.dir2] {
                let candidate = account.msgDirectory
                    .appendingPathComponent("video")
                    .appendingPathComponent(dir2)
                    .appendingPathComponent(row.fileName)
                if row.fileSize <= 0 || fileSize(candidate) == row.fileSize {
                    add(candidate, baseScore: 1000)
                }
            }
            for url in findInFileIndexes(fileName: row.fileName, createTime: createTime) {
                if row.fileSize <= 0 || fileSize(url) == row.fileSize {
                    add(url, baseScore: 950)
                }
            }
        }

        // 1) 通过视频缩略图大小（cdnthumblength）反查同名前缀视频
        if let thumbLength = expectedThumbLength, thumbLength > 0 {
            for thumb in videoThumbCandidates(matchingLength: thumbLength, createTime: createTime)
                where Self.isUsableVideoThumb(thumb) {
                let stem = videoStem(forThumb: thumb)
                let dir = thumb.deletingLastPathComponent()
                for suffix in [".mp4", "_raw.mp4"] {
                    let direct = dir.appendingPathComponent(stem + suffix)
                    if fileManager.fileExists(atPath: direct.path) {
                        add(direct, thumb: thumb, baseScore: 600, checkSize: true)
                    }
                    for url in findInFileIndexes(fileName: stem + suffix, createTime: createTime) {
                        add(url, thumb: thumb, baseScore: 550, checkSize: true)
                    }
                }
            }
        }

        // 2) 以消息 md5/newmd5/rawmd5 命名的文件
        for md5 in md5s {
            for name in ["\(md5).mp4", "\(md5)_raw.mp4"] {
                for url in findInFileIndexes(fileName: name, createTime: createTime) {
                    add(url, baseScore: 900)
                }
            }
        }

        // 3) 按大小匹配（精确 + 近似；近似仅在无明显歧义时采用）
        func sortedCandidates() -> [CandidateInfo] {
            infos.values.sorted { a, b in
                if a.score != b.score { return a.score > b.score }
                if a.diff != b.diff { return a.diff < b.diff }
                let da = timeDiff(a.url, createTime)
                let db = timeDiff(b.url, createTime)
                if da != db { return da < db }
                return a.url.path < b.url.path
            }
        }
        func hasAmbiguousTop(_ sorted: [CandidateInfo]) -> Bool {
            guard sorted.count >= 2 else { return false }
            let a = sorted[0], b = sorted[1]
            guard a.score == b.score, a.diff == b.diff else { return false }
            // 两个硬链接/哈希强匹配（可能同一内容的多个候选）允许依次尝试
            if a.strong && b.strong { return false }
            return true
        }
        guard !lengths.isEmpty else {
            let sorted = sortedCandidates()
            if hasAmbiguousTop(sorted) { return [] }
            return sorted.map { ($0.url, $0.thumb) }
        }
        let all = allVideoCandidates()
        var exact: [URL] = []
        var approx: [URL] = []
        for url in all {
            let size = fileSize(url)
            guard size > 0 else { continue }
            if lengths.contains(where: { size == $0 || size == $0 + 31 || size == $0 - 31 }) {
                exact.append(url)
            } else if lengths.contains(where: { abs(size - $0) <= 128 }) {
                approx.append(url)
            }
        }
        for url in exact {
            let isRaw = url.lastPathComponent.lowercased().hasSuffix("_raw.mp4")
            add(url, baseScore: isRaw ? 80 : 100)
        }
        if exact.isEmpty {
            let rankedApprox = approx.sorted { a, b in
                let da = nearestDiff(a)
                let db = nearestDiff(b)
                if da != db { return da < db }
                let ma = monthRank(a, expectedMonth: expectedMonth)
                let mb = monthRank(b, expectedMonth: expectedMonth)
                if ma != mb { return ma > mb }
                return a.path < b.path
            }
            let corroborated = rankedApprox.filter { url in
                guard let expectedThumbLength, let sibling = videoSiblingThumb(forVideo: url) else { return false }
                return videoThumbMatchesLength(sibling, expectedThumbLength) && Self.isUsableVideoThumb(sibling)
            }
            if !corroborated.isEmpty {
                for url in corroborated { add(url, baseScore: 60) }
            } else if rankedApprox.count == 1 {
                add(rankedApprox[0], baseScore: 40)
            }
        }

        let sorted = sortedCandidates()
        if hasAmbiguousTop(sorted) { return [] }
        return sorted.map { ($0.url, $0.thumb) }
    }

    private func findVideoThumbFile(videoURL: URL, md5s: [String], expectedThumbLength: Int64?, createTime: Int64) -> URL? {
        let dir = videoURL.deletingLastPathComponent()
        let stem = videoURL.deletingPathExtension().lastPathComponent
        for name in ["\(stem)_thumb.jpg", "\(stem).jpg", "\(stem)_thumb.jpeg", "\(stem).jpeg"] {
            let candidate = dir.appendingPathComponent(name)
            if fileManager.fileExists(atPath: candidate.path), Self.isUsableVideoThumb(candidate) { return candidate }
        }
        for md5 in md5s {
            for name in ["\(md5).jpg", "\(md5)_thumb.jpg", "\(md5).jpeg", "\(md5)_thumb.jpeg"] {
                if let found = findInFileIndex(fileName: name, createTime: createTime), Self.isUsableVideoThumb(found) {
                    return found
                }
            }
        }
        guard let expectedThumbLength, expectedThumbLength > 0 else { return nil }
        let candidates = videoThumbCandidates(matchingLength: expectedThumbLength, createTime: createTime)
            .filter { Self.isUsableVideoThumb($0) }
        // 同目录唯一匹配优先；否则仅在同月唯一匹配时采用，避免把别的视频缩略图配错
        let sameDir = candidates.filter { $0.deletingLastPathComponent().path == dir.path }
        if sameDir.count == 1 { return sameDir[0] }
        let expectedMonth = monthKey(for: createTime)
        let sameMonth = candidates.filter { monthRank($0, expectedMonth: expectedMonth) > 0 }
        if sameMonth.count == 1 { return sameMonth[0] }
        return nil
    }

    private func expectedVideoLengths(_ attachment: Attachment) -> [Int64] {
        let (top, attrs) = attachmentAttrs(attachment)
        var result: [Int64] = []
        for value in [attrs["length"], top["length"], attrs["rawlength"], top["rawlength"]] {
            if let v = positiveInt(value), !result.contains(v) { result.append(v) }
        }
        if attachment.size > 0, !result.contains(attachment.size) { result.append(attachment.size) }
        return result
    }

    private func expectedVideoThumbLength(_ attachment: Attachment) -> Int64? {
        let (top, attrs) = attachmentAttrs(attachment)
        if let v = positiveInt(attrs["cdnthumblength"]) { return v }
        if let v = positiveInt(top["cdnthumblength"]) { return v }
        return nil
    }

    /// 视频文件存在且非空；大于 1KB 时要求具备 mp4 ftyp 头，避免把损坏/错配文件当作视频。
    public static func isDecodableVideoFile(_ url: URL) -> Bool {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value, size > 0 else { return false }
        if size > 1024 {
            return sniffVideoMime(url: url) != nil
        }
        return true
    }

    private static func sniffVideoMime(url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: 12)) ?? Data()
        if data.count >= 8, data[4] == 0x66, data[5] == 0x74, data[6] == 0x79, data[7] == 0x70 { return "video/mp4" }
        return nil
    }

    private func voiceDatabases() -> [(url: URL, db: SQLiteDatabase, nameMap: [String: Int64])] {
        if let cached = voiceDatabaseCache { return cached }
        let mediaDir = sourceRoot.appendingPathComponent("message", isDirectory: true)
        let files = ((try? fileManager.contentsOfDirectory(at: mediaDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("media_") && $0.pathExtension == "db" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var result: [(url: URL, db: SQLiteDatabase, nameMap: [String: Int64])] = []
        for url in files {
            guard let db = try? SQLiteDatabase(path: url, readOnly: true, create: false) else { continue }
            var map: [String: Int64] = [:]
            if (try? db.tableExists("Name2Id")) == true,
               let rows = try? db.query("SELECT rowid, user_name FROM Name2Id") {
                for row in rows {
                    let name = row.stringValue(1)
                    if !name.isEmpty { map[name] = row.int64(0) }
                }
            }
            result.append((url, db, map))
        }
        voiceDatabaseCache = result
        return result
    }

    private func findVoiceServerID(
        mediaDBs: [(url: URL, db: SQLiteDatabase, nameMap: [String: Int64])],
        message: SourceMessageRow
    ) -> String? {
        for entry in mediaDBs {
            let db = entry.db
            guard (try? db.tableExists("VoiceInfo")) == true else { continue }
            /// 只有 DISTINCT svr_id 唯一时才采用，避免同一秒多条语音/多个会话配错。
            func uniqueServerID(_ whereClause: String, _ params: [SQLiteValue]) -> String? {
                let rows = try? db.query(
                    "SELECT DISTINCT svr_id FROM VoiceInfo WHERE \(whereClause) AND svr_id <> 0 LIMIT 2",
                    params
                )
                guard let rows, rows.count == 1 else { return nil }
                let id = rows[0].int64(0)
                return id != 0 ? String(id) : nil
            }
            let chatNameID = message.conversationUsername.isEmpty ? nil : entry.nameMap[message.conversationUsername]
            if let chatNameID {
                // 优先同会话 + local_id + create_time；回退同会话 create_time 唯一
                if let id = uniqueServerID(
                    "chat_name_id = ? AND local_id = ? AND create_time = ?",
                    [.integer(chatNameID), .integer(message.localID), .integer(message.createTime)]
                ) { return id }
                if let id = uniqueServerID(
                    "chat_name_id = ? AND create_time = ?",
                    [.integer(chatNameID), .integer(message.createTime)]
                ) { return id }
            } else {
                // 旧库/测试库缺少 Name2Id 时：仅在整库唯一时采用，避免跨会话误配
                if let id = uniqueServerID(
                    "local_id = ? AND create_time = ?",
                    [.integer(message.localID), .integer(message.createTime)]
                ) { return id }
                if let id = uniqueServerID(
                    "create_time = ?",
                    [.integer(message.createTime)]
                ) { return id }
            }
        }
        return nil
    }

    // MARK: - Voice

    private func resolveVoice(_ attachment: inout Attachment, serverID: String, message: SourceMessageRow, media: MediaStore, tmpDir: URL) throws {
        guard let tool = wxCli else {
            markMissing(&attachment)
            return
        }
        let mediaDir = sourceRoot.appendingPathComponent("message", isDirectory: true)
        let mediaDBs = voiceDatabases()
        guard !mediaDBs.isEmpty else {
            markMissing(&attachment)
            return
        }
        let out = tmpDir.appendingPathComponent("\(UUID().uuidString).mp3")
        var effectiveServerID = serverID
        var extracted = false
        if !serverID.isEmpty {
            extracted = try tool.extractVoice(mediaDir: mediaDir, serverID: serverID, output: out)
        }
        if !extracted {
            // 回退：按会话 + local_id / create_time 从 media_*.db 的 VoiceInfo 查询 svr_id
            if let resolvedID = findVoiceServerID(mediaDBs: mediaDBs, message: message), resolvedID != serverID {
                effectiveServerID = resolvedID
                extracted = try tool.extractVoice(mediaDir: mediaDir, serverID: resolvedID, output: out)
            }
        }
        guard extracted, fileSize(out) > 0 else {
            markMissing(&attachment)
            return
        }
        let mime = Self.sniffAudioMime(url: out) ?? "audio/mpeg"
        let ext = mime == "audio/wav" ? "wav" : (mime == "audio/flac" ? "flac" : "mp3")
        let stored = try media.storeFile(at: out, ext: ext)
        attachment.sha256 = stored.sha256
        attachment.storedRelPath = stored.relativePath
        attachment.size = stored.size
        attachment.mime = mime
        attachment.status = "present"
        attachment.sourceRelPath = "voice:\(effectiveServerID)"
    }

    private static func sniffAudioMime(url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: 16)) ?? Data()
        let b = [UInt8](data)
        if b.count >= 12, b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46,
           b[8] == 0x57, b[9] == 0x41, b[10] == 0x56, b[11] == 0x45 { return "audio/wav" }
        if b.count >= 3, b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 { return "audio/mpeg" }
        if b.count >= 2, b[0] == 0xFF, (b[1] & 0xE0) == 0xE0 { return "audio/mpeg" }
        if b.count >= 4, b[0] == 0x66, b[1] == 0x4C, b[2] == 0x61, b[3] == 0x43 { return "audio/flac" }
        return nil
    }

    // MARK: - File / sticker

    private func resolveFile(_ attachment: inout Attachment, message: SourceMessageRow, media: MediaStore) throws {
        let name = attachment.originalName
        let md5s = md5Candidates(from: attachment)
        var ordered: [URL] = []
        var seen = Set<String>()
        func add(_ url: URL?) {
            guard let url, fileManager.fileExists(atPath: url.path),
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return }
            let key = url.standardizedFileURL.path
            guard seen.insert(key).inserted else { return }
            ordered.append(url)
        }

        // 1) file_hardlink_info_v4（若微信写入了映射）
        for url in hardlinkFileCandidates(
            table: "file_hardlink_info_v4",
            md5s: md5s,
            createTime: message.createTime,
            expectedSize: attachment.size
        ) {
            add(url)
        }
        // 2) 以消息 md5 命名的文件（排除 attach/video 等媒体目录；扩展名不符时跳过）
        let expectedExt = (name as NSString).pathExtension.lowercased()
        for md5 in md5s {
            for url in findInFileIndexes(
                fileName: md5,
                createTime: message.createTime,
                expectedSize: attachment.size > 0 ? attachment.size : nil
            ) {
                guard !isMediaDirectoryURL(url) else { continue }
                let urlExt = url.pathExtension.lowercased()
                if !expectedExt.isEmpty, !urlExt.isEmpty, urlExt != expectedExt { continue }
                add(url)
            }
        }
        // 3) 原文件名 / 重名副本 / 前缀 / 大小匹配
        if let source = findFileForAttachment(name: name, size: attachment.size, createTime: message.createTime) {
            add(source)
        }
        guard let source = ordered.first else {
            markMissing(&attachment)
            return
        }
        attachment.sourceRelPath = relativeToAccount(source)
        let stored = try media.storeFile(at: source)
        attachment.sha256 = stored.sha256
        attachment.storedRelPath = stored.relativePath
        attachment.size = stored.size
        attachment.mime = Self.mimeType(for: source.pathExtension.lowercased(), defaultKind: "file")
        attachment.status = "present"
    }

    private func resolveSticker(_ attachment: inout Attachment, message: SourceMessageRow, media: MediaStore) throws {
        let md5s = md5Candidates(from: attachment)
        guard !md5s.isEmpty else {
            markMissing(&attachment)
            return
        }
        var candidates: [URL] = []
        for md5 in md5s {
            for ext in ["gif", "png", "jpg", "jpeg", "webp"] {
                candidates.append(contentsOf: findInFileIndexes(fileName: "\(md5).\(ext)", createTime: message.createTime))
            }
            candidates.append(contentsOf: findInFileIndexes(fileName: md5, createTime: message.createTime))
        }
        let expectedMonth = monthKey(for: message.createTime)
        candidates.sort { a, b in
            let ma = monthRank(a, expectedMonth: expectedMonth)
            let mb = monthRank(b, expectedMonth: expectedMonth)
            if ma != mb { return ma > mb }
            return a.path < b.path
        }
        // 只接受真正的图片文件，避免把同名 md5 的 .dat 等媒体文件当成表情
        guard let source = candidates.first(where: { Self.isDecodableImageFile($0) }) else {
            markMissing(&attachment)
            return
        }
        attachment.sourceRelPath = relativeToAccount(source)
        let stored = try media.storeFile(at: source)
        attachment.sha256 = stored.sha256
        attachment.storedRelPath = stored.relativePath
        attachment.size = stored.size
        attachment.mime = Self.mimeType(for: source.pathExtension.lowercased(), defaultKind: "image")
        attachment.status = "present"
    }

    private func hardlinkFileCandidates(table: String, md5s: [String], createTime: Int64, expectedSize: Int64) -> [URL] {
        guard !md5s.isEmpty else { return [] }
        let rows = hardlinkRows(table: table, md5s: md5s)
        guard !rows.isEmpty else { return [] }
        let names = dir2NameMap()
        var result: [URL] = []
        var seen = Set<String>()
        func add(_ url: URL) {
            let key = url.standardizedFileURL.path
            guard seen.insert(key).inserted else { return }
            result.append(url)
        }
        for row in rows {
            // hardlink 的 md5 映射比 attachment.size 更可信（totallen 可能过期/不准确），不再因大小不同直接丢弃
            _ = expectedSize
            if let dir2 = names[row.dir2] {
                for sub in ["file", "video"] {
                    let candidate = account.msgDirectory
                        .appendingPathComponent(sub)
                        .appendingPathComponent(dir2)
                        .appendingPathComponent(row.fileName)
                    if fileManager.fileExists(atPath: candidate.path),
                       row.fileSize <= 0 || fileSize(candidate) == row.fileSize {
                        add(candidate)
                    }
                }
            }
            for url in findInFileIndexes(fileName: row.fileName, createTime: createTime) {
                if row.fileSize <= 0 || fileSize(url) == row.fileSize {
                    add(url)
                }
            }
        }
        return result
    }

    // MARK: - File index

    private func findInFileIndex(fileName: String, createTime: Int64 = 0, expectedSize: Int64? = nil) -> URL? {
        findInFileIndexes(fileName: fileName, createTime: createTime, expectedSize: expectedSize).first
    }

    /// 返回所有同名/同 stem 候选，按时代顺序确定性排序（大小匹配 > msg/file 目录 > 消息年月 > mtime > 路径）。
    private func findInFileIndexes(fileName: String, createTime: Int64 = 0, expectedSize: Int64? = nil) -> [URL] {
        let key = fileName.lowercased()
        guard let urls = fileIndex()[key], !urls.isEmpty else { return [] }
        let expectedMonth = monthKey(for: createTime)
        return urls.sorted { a, b in
            let exactA = a.lastPathComponent.lowercased() == key
            let exactB = b.lastPathComponent.lowercased() == key
            if exactA != exactB { return exactA && !exactB }
            if let expectedSize, expectedSize > 0 {
                let sizeA = fileSize(a) == expectedSize
                let sizeB = fileSize(b) == expectedSize
                if sizeA != sizeB { return sizeA && !sizeB }
            }
            let fileDirA = isFileDirectoryURL(a)
            let fileDirB = isFileDirectoryURL(b)
            if fileDirA != fileDirB { return fileDirA && !fileDirB }
            let ma = monthRank(a, expectedMonth: expectedMonth)
            let mb = monthRank(b, expectedMonth: expectedMonth)
            if ma != mb { return ma > mb }
            let da = timeDiff(a, createTime)
            let db = timeDiff(b, createTime)
            if da != db { return da < db }
            return a.path < b.path
        }
    }

    private func fileIndex() -> [String: [URL]] {
        if let fileNameIndexCache { return fileNameIndexCache }
        var index: [String: [URL]] = [:]
        var files: [URL] = []
        var sizes: [Int64: [URL]] = [:]
        let msgDir = account.msgDirectory
        guard fileManager.fileExists(atPath: msgDir.path),
              let enumerator = fileManager.enumerator(
                  at: msgDir,
                  includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                  options: [.skipsHiddenFiles]
              ) else {
            fileNameIndexCache = index
            return index
        }
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  values.isRegularFile == true else { continue }
            files.append(url)
            let size = Int64(values.fileSize ?? 0)
            let mtime = Int64((values.contentModificationDate ?? Date(timeIntervalSince1970: 0)).timeIntervalSince1970)
            fileMetaCache[url.standardizedFileURL.path] = (size, mtime)
            sizes[size, default: []].append(url)
        }
        files.sort { $0.path < $1.path }
        for url in files {
            let lower = url.lastPathComponent.lowercased()
            index[lower, default: []].append(url)
            let stem = url.deletingPathExtension().lastPathComponent.lowercased()
            if stem != lower, index[stem]?.contains(url) != true {
                index[stem, default: []].append(url)
            }
        }
        for key in sizes.keys {
            sizes[key]?.sort { $0.path < $1.path }
        }
        fileNameIndexCache = index
        allIndexedFiles = files
        filesBySize = sizes
        sortedFileSizes = sizes.keys.sorted()
        filePoolIndex = nil
        fallbackPoolIndex = nil
        return index
    }

    private func makeFilePoolIndex(_ pool: [URL]) -> FilePoolIndex {
        var byName: [String: [URL]] = [:]
        var bySizeExt: [String: [URL]] = [:]
        var bySize: [Int64: [URL]] = [:]
        for url in pool {
            let lowerName = url.lastPathComponent.lowercased()
            let lowerExt = url.pathExtension.lowercased()
            let size = fileSize(url)
            byName[lowerName, default: []].append(url)
            bySizeExt["\(size)|\(lowerExt)", default: []].append(url)
            bySize[size, default: []].append(url)
        }
        return FilePoolIndex(all: pool, byName: byName, bySizeExt: bySizeExt, bySize: bySize)
    }

    private func filePoolURL() -> FilePoolIndex {
        _ = fileIndex()
        if let filePoolIndex { return filePoolIndex }
        let pool = allIndexedFiles.filter { isFileDirectoryURL($0) }
        let built = makeFilePoolIndex(pool)
        filePoolIndex = built
        return built
    }

    private func fallbackPoolURL() -> FilePoolIndex {
        _ = fileIndex()
        if let fallbackPoolIndex { return fallbackPoolIndex }
        let pool = allIndexedFiles.filter { !isMediaDirectoryURL($0) }
        let built = makeFilePoolIndex(pool)
        fallbackPoolIndex = built
        return built
    }

    private func isFileDirectoryURL(_ url: URL) -> Bool {
        let fileRoot = account.msgDirectory.appendingPathComponent("file", isDirectory: true).standardizedFileURL.path
        return url.standardizedFileURL.path.hasPrefix(fileRoot + "/")
    }

    private func isMediaDirectoryURL(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        let attachRoot = account.msgDirectory.appendingPathComponent("attach", isDirectory: true).standardizedFileURL.path
        let videoRoot = account.msgDirectory.appendingPathComponent("video", isDirectory: true).standardizedFileURL.path
        return path.hasPrefix(attachRoot + "/") || path.hasPrefix(videoRoot + "/")
    }

    /// 按原始文件名 + 大小匹配文件；处理微信重复下载产生的 "name(1).ext" 重名文件。
    private func findFileForAttachment(name: String, size: Int64, createTime: Int64) -> URL? {
        guard !name.isEmpty || size > 0 else { return nil }
        let filePool = filePoolURL()
        if !filePool.all.isEmpty, let found = findFileForAttachment(name: name, size: size, createTime: createTime, index: filePool) {
            return found
        }
        let fallbackPool = fallbackPoolURL()
        if fallbackPool.all.count != filePool.all.count {
            return findFileForAttachment(name: name, size: size, createTime: createTime, index: fallbackPool)
        }
        return nil
    }

    private func findFileForAttachment(name: String, size: Int64, createTime: Int64, index: FilePoolIndex) -> URL? {
        let expectedMonth = monthKey(for: createTime)
        func sortPool(_ urls: [URL]) -> [URL] {
            urls.sorted { a, b in
                let ma = monthRank(a, expectedMonth: expectedMonth)
                let mb = monthRank(b, expectedMonth: expectedMonth)
                if ma != mb { return ma > mb }
                let da = timeDiff(a, createTime)
                let db = timeDiff(b, createTime)
                if da != db { return da < db }
                return a.path < b.path
            }
        }

        let ns = name as NSString
        let stem = ns.deletingPathExtension.lowercased()
        let ext = ns.pathExtension.lowercased()
        let prefix = String(stem.prefix(max(6, min(stem.count, 16))))

        func candidatesMatchingSizeExt() -> [URL] {
            if ext.isEmpty { return index.bySize[size] ?? [] }
            return index.bySizeExt["\(size)|\(ext)"] ?? []
        }

        if !name.isEmpty {
            let exactMatches = index.byName[name.lowercased()] ?? []
            if !exactMatches.isEmpty {
                if size > 0 {
                    let sized = exactMatches.filter { fileSize($0) == size }
                    if let best = sortPool(sized).first { return best }
                } else {
                    if let best = sortPool(exactMatches).first { return best }
                }
            }
        }

        // 1) 重名副本（name(1).ext / name (1).ext / name_1.ext / name-1.ext）且大小匹配
        if size > 0, !stem.isEmpty {
            let same = candidatesMatchingSizeExt()
            let dupMatches = same.filter { url in
                guard fileSize(url) == size else { return false }
                let fname = url.lastPathComponent
                let fstem = (fname as NSString).deletingPathExtension.lowercased()
                return fstem == stem || isDuplicateSuffixName(fstem, stem: stem)
            }
            if let best = sortPool(dupMatches).first { return best }
        }
        // 2) 文件名不匹配时：同扩展名 + 同大小 + 名称前缀相似（部分微信文件被重命名/截断）
        if size > 0 {
            let same = candidatesMatchingSizeExt()
            if stem.count >= 4, !prefix.isEmpty {
                let prefixMatches = same.filter { url in
                    guard fileSize(url) == size else { return false }
                    let lower = url.lastPathComponent.lowercased()
                    return lower.hasPrefix(prefix) || lower.contains(prefix)
                }
                if let best = sortPool(prefixMatches).first { return best }
            }
            // 3) 大小兜底：仅在唯一候选或同月唯一候选时采用，避免同大小文件配错
            let sizeMatches = same.filter { fileSize($0) == size }
            if sizeMatches.count == 1 { return sizeMatches[0] }
            if sizeMatches.count > 1 {
                let sameMonth = sizeMatches.filter { monthRank($0, expectedMonth: expectedMonth) > 0 }
                if sameMonth.count == 1 { return sameMonth[0] }
            }
        }
        // 4) 仅在无大小信息时按原文件名/副本名匹配；有大小却对不上时宁可缺失也不能配到旧版本同名文件
        if size <= 0, !stem.isEmpty {
            let nameMatches = index.all.filter { url in
                if !ext.isEmpty, url.pathExtension.lowercased() != ext { return false }
                let fstem = (url.lastPathComponent as NSString).deletingPathExtension.lowercased()
                return fstem == stem || isDuplicateSuffixName(fstem, stem: stem)
            }
            if let best = sortPool(nameMatches).first { return best }
        }
        return nil
    }

    private func isDuplicateSuffixName(_ candidateStem: String, stem: String) -> Bool {
        guard candidateStem.hasPrefix(stem) else { return false }
        let suffix = String(candidateStem.dropFirst(stem.count)).trimmingCharacters(in: .whitespaces)
        if suffix.hasPrefix("("), suffix.hasSuffix(")") {
            return Int(suffix.dropFirst().dropLast()) != nil
        }
        if suffix.hasPrefix("_") || suffix.hasPrefix("-") {
            return Int(suffix.dropFirst()) != nil
        }
        return false
    }

    private func relativeToAccount(_ url: URL) -> String {
        let prefix = account.accountDirectory.path + "/"
        if url.path.hasPrefix(prefix) {
            return String(url.path.dropFirst(prefix.count))
        }
        return url.path
    }

    private func extraString(_ json: String, key: String) -> String? {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let s = obj[key] as? String { return s }
        if let n = obj[key] as? NSNumber { return n.stringValue }
        return nil
    }

    public static func mimeType(for ext: String, defaultKind: String) -> String {
        switch ext.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic": return "image/heic"
        case "mp4": return "video/mp4"
        case "mov": return "video/quicktime"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "silk": return "audio/silk"
        case "pdf": return "application/pdf"
        case "zip": return "application/zip"
        case "txt": return "text/plain"
        case "json": return "application/json"
        case "html", "htm": return "text/html"
        default:
            switch defaultKind {
            case "image": return "application/octet-stream"
            case "video": return "video/mp4"
            case "voice": return "audio/mpeg"
            default: return "application/octet-stream"
            }
        }
    }

    /// 图片魔数有效；大于 1KB 时进一步要求 ImageIO 能解析出尺寸且数据完整，避免损坏/截断图片被当作有效图片。
    public static func isDecodableImageFile(_ url: URL) -> Bool {
        guard sniffImageMime(url: url) != nil else { return false }
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
        if size > 1024 {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
            guard CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return false }
            guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return false }
            let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
            let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
            return w > 0 && h > 0
        }
        return true
    }

    public static func sniffImageMime(url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: 16)) ?? Data()
        return sniffImageMime(data: data)
    }

    public static func sniffImageMime(data: Data) -> String? {
        let b = [UInt8](data)
        if b.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if b.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if b.count >= 6 && b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46 { return "image/gif" }
        if b.count >= 12, b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46,
           b[8] == 0x57, b[9] == 0x45, b[10] == 0x42, b[11] == 0x50 { return "image/webp" }
        if b.count >= 12, b[4] == 0x66, b[5] == 0x74, b[6] == 0x79, b[7] == 0x70 {
            let brandBytes = Data(b[8..<12])
            let brand = String(data: brandBytes, encoding: .ascii)?.lowercased() ?? ""
            if ["heic", "heix", "hevc", "hevx", "mif1", "msf1"].contains(brand) { return "image/heic" }
            if ["avif", "avis"].contains(brand) { return "image/avif" }
            // 其它 ISO BMFF（如 MP4/HEVC 视频）不是图片。
            return nil
        }
        if b.starts(with: [0x42, 0x4D]) { return "image/bmp" }
        return nil
    }

    public static func imageDimensions(at url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        func intValue(_ value: Any?) -> Int? {
            if let n = value as? NSNumber { return n.intValue }
            if let s = value as? String { return Int(s) }
            if let i = value as? Int { return i }
            return nil
        }
        guard let w = intValue(props[kCGImagePropertyPixelWidth]),
              let h = intValue(props[kCGImagePropertyPixelHeight]),
              w > 0, h > 0 else { return nil }
        return (w, h)
    }
}
