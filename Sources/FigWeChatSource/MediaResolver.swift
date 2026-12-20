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
    private var fileNameIndexCache: [String: URL]?
    private var allIndexedFiles: [URL] = []
    private var attachDatFilesCache: [String: [URL]] = [:]
    private var videoFilesCache: [URL]?
    private var hardlinkDB: SQLiteDatabase?
    private var dir2Names: [Int64: String]?

    public init(account: WeChatAccount, sourceRoot: URL, mediaStore: MediaStore, wxCli: WxCliTool? = WxCliTool(), fileManager: FileManager = .default) {
        self.account = account
        self.sourceRoot = sourceRoot
        self.media = mediaStore
        self.wxCli = wxCli
        self.fileManager = fileManager
    }

    deinit {
        hardlinkDB?.close()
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
                    try resolveSticker(&attachment, media: media)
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
        attachDatFilesCache = [:]
        videoFilesCache = nil
        dir2Names = nil
        hardlinkDB?.close()
        hardlinkDB = nil
    }

    // MARK: - Image

    private func resolveImage(_ attachment: inout Attachment, message: SourceMessageRow, media: MediaStore, tmpDir: URL) throws {
        guard let md5 = extraString(attachment.extraJSON, key: "md5"), !md5.isEmpty else {
            attachment.status = "missing"
            return
        }
        let expectedLength = expectedImageLength(attachment)
        let existingThumbValid: Bool = {
            guard attachment.status == "thumb", let rel = attachment.storedRelPath else { return false }
            return Self.sniffImageMime(url: media.url(for: rel)) != nil
        }()
        let hiResLength = expectedImageHiResLength(attachment)
        if let source = findImageFile(md5: md5, expectedLength: expectedLength, hiResLength: hiResLength, createTime: message.createTime, conversationUsername: message.conversationUsername) {
            var candidate = attachment
            candidate.sourceRelPath = relativeToAccount(source)
            if try decodeAndStoreImage(source: source, attachment: &candidate, media: media, tmpDir: tmpDir) {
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
        let thumbLength = expectedImageThumbLength(attachment)
        if let thumb = findImageThumbFile(md5: md5, expectedLength: thumbLength, createTime: message.createTime, conversationUsername: message.conversationUsername) {
            var candidate = attachment
            candidate.sourceRelPath = relativeToAccount(thumb)
            if try decodeAndStoreImage(source: thumb, attachment: &candidate, media: media, tmpDir: tmpDir) {
                candidate.status = "thumb"
                attachment = candidate
                return
            }
        }
        attachment.status = "missing"
    }

    private func decodeAndStoreImage(source: URL, attachment: inout Attachment, media: MediaStore, tmpDir: URL) throws -> Bool {
        var decoded = source
        if source.pathExtension.lowercased() == "dat" {
            guard let tool = wxCli else { return false }
            let outBase = tmpDir.appendingPathComponent(UUID().uuidString)
            guard let out = try tool.decodeImage(input: source, accountDirectory: account.accountDirectory, output: outBase) else {
                return false
            }
            if Self.sniffImageMime(url: out) != nil {
                decoded = out
            } else if let converted = convertRawHEVCToImage(out, tmpDir: tmpDir) {
                decoded = converted
            } else {
                return false
            }
        }
        guard Self.sniffImageMime(url: decoded) != nil else { return false }
        let stored = try media.storeFile(at: decoded)
        attachment.sha256 = stored.sha256
        attachment.storedRelPath = stored.relativePath
        attachment.size = stored.size
        let ext = decoded.pathExtension.lowercased()
        attachment.mime = Self.sniffImageMime(url: decoded) ?? Self.mimeType(for: ext, defaultKind: "image")
        return true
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
        guard let result = try? ProcessRunner.run(
            executable: URL(fileURLWithPath: ffmpegPath),
            arguments: ["-y", "-f", "hevc", "-i", input.path, "-frames:v", "1", "-update", "1", out.path],
            timeout: 120
        ), result.succeeded, Self.sniffImageMime(url: out) != nil else {
            return nil
        }
        return out
    }

    private func findImageFile(md5: String, expectedLength: Int64? = nil, hiResLength: Int64? = nil, createTime: Int64 = 0, conversationUsername: String = "") -> URL? {
        if let db = hardlinkDatabase(),
           let row = try? db.queryOne(
               "SELECT file_name, dir1, dir2 FROM image_hardlink_info_v4 WHERE md5 = ? COLLATE NOCASE LIMIT 1",
               [.text(md5)]
           ) {
            let fileName = row.stringValue(0)
            let dir1 = row.int64(1)
            let dir2 = row.int64(2)
            let names = dir2NameMap()
            if let dir1Name = names[dir1], let dir2Name = names[dir2] {
                // 微信目录结构：msg/attach/<dir1(会话hash)>/<dir2(年月)>/Img/<file_name>
                let candidate = account.msgDirectory
                    .appendingPathComponent("attach")
                    .appendingPathComponent(dir1Name)
                    .appendingPathComponent(dir2Name)
                    .appendingPathComponent("Img")
                    .appendingPathComponent(fileName)
                if fileManager.fileExists(atPath: candidate.path) { return candidate }
            }
            if let found = findInFileIndex(fileName: fileName) { return found }
        }
        if let found = findInFileIndex(fileName: "\(md5).dat") { return found }
        if let found = findInFileIndex(fileName: "\(md5)_h.dat") ?? findInFileIndex(fileName: "\(md5)_t.dat") { return found }

        // 回退：部分已下载图片未写入 hardlink.db，文件名也不是 md5；
        // 微信 V2 .dat 文件大小 = 明文 length + 31，可据此在会话 attach 目录中匹配。
        let baseLength = (expectedLength.flatMap { $0 > 0 ? $0 : nil }) ?? (hiResLength.flatMap { $0 > 0 ? $0 : nil })
        if let baseLength {
            let files = fullDatFiles(conversationUsername: conversationUsername)
            var targetSizes: [Int64] = [baseLength + 31, baseLength, baseLength + 15]
            if let expectedLength, expectedLength > 0, expectedLength != baseLength {
                targetSizes.append(contentsOf: [expectedLength + 31, expectedLength])
            }
            if let hiResLength, hiResLength > 0 {
                targetSizes.append(contentsOf: [hiResLength + 31, hiResLength])
            }
            for target in targetSizes {
                let matches = files.filter { fileSize($0) == target }
                if !matches.isEmpty {
                    return pickBestByTime(matches, createTime: createTime)
                }
            }
            // 宽松匹配：允许加密头/格式差异带来的 0~128 字节偏差
            let approx = files.filter { abs(fileSize($0) - baseLength) <= 128 }
            if let best = approx.min(by: { abs(fileSize($0) - baseLength) < abs(fileSize($1) - baseLength) }) {
                return best
            }
        }
        return nil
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

    private func expectedImageLength(_ attachment: Attachment) -> Int64? {
        let (top, attrs) = attachmentAttrs(attachment)
        // 优先使用消息 XML 中的 length（旧数据 attachment.size 可能是此前错误解析出的裸 HEVC 大小）
        if let v = positiveInt(attrs["length"]) { return v }
        if let v = positiveInt(top["length"]) { return v }
        if let v = positiveInt(attrs["tplength"]) { return v }
        if let v = positiveInt(top["tplength"]) { return v }
        if attachment.size > 0 { return attachment.size }
        return nil
    }

    private func expectedImageHiResLength(_ attachment: Attachment) -> Int64? {
        let (top, attrs) = attachmentAttrs(attachment)
        if let v = positiveInt(attrs["hdlength"]) { return v }
        if let v = positiveInt(top["hdlength"]) { return v }
        if let v = positiveInt(attrs["tphdlength"]) { return v }
        if let v = positiveInt(top["tphdlength"]) { return v }
        return nil
    }

    private func pickBestByTime(_ urls: [URL], createTime: Int64) -> URL? {
        if urls.isEmpty { return nil }
        if createTime > 0 {
            return urls.min { abs(modificationTime($0) - createTime) < abs(modificationTime($1) - createTime) }
        }
        return urls.sorted { modificationTime($0) > modificationTime($1) }.first
    }

    private func expectedImageThumbLength(_ attachment: Attachment) -> Int64? {
        let (top, attrs) = attachmentAttrs(attachment)
        if let v = positiveInt(attrs["cdnthumblength"]) { return v }
        if let v = positiveInt(top["cdnthumblength"]) { return v }
        if let v = positiveInt(attrs["tpthumblength"]) { return v }
        if let v = positiveInt(top["tpthumblength"]) { return v }
        return nil
    }

    private func findImageThumbFile(md5: String, expectedLength: Int64?, createTime: Int64, conversationUsername: String) -> URL? {
        if let hardlink = hardlinkDatabase(),
           let row = try? hardlink.queryOne("SELECT file_name, dir1, dir2 FROM image_hardlink_info_v4 WHERE md5 = ? COLLATE NOCASE LIMIT 1", [.text(md5)]) {
            let fileName = row.stringValue(0)
            let stem = (fileName as NSString).deletingPathExtension
            let thumbName = stem + "_t.dat"
            let names = dir2NameMap()
            if let dir1Name = names[row.int64(1)], let dir2Name = names[row.int64(2)] {
                let candidate = account.msgDirectory
                    .appendingPathComponent("attach")
                    .appendingPathComponent(dir1Name)
                    .appendingPathComponent(dir2Name)
                    .appendingPathComponent("Img")
                    .appendingPathComponent(thumbName)
                if fileManager.fileExists(atPath: candidate.path) { return candidate }
            }
            if let found = findInFileIndex(fileName: thumbName) { return found }
        }
        if let found = findInFileIndex(fileName: "\(md5)_t.dat") { return found }
        guard let expectedLength, expectedLength > 0 else { return nil }
        let thumbs = thumbDatFiles(conversationUsername: conversationUsername)
        let targetSizes: [Int64] = [expectedLength + 31, expectedLength, expectedLength + 15]
        for target in targetSizes {
            let matches = thumbs.filter { fileSize($0) == target }
            if !matches.isEmpty { return pickBestByTime(matches, createTime: createTime) }
        }
        let approx = thumbs.filter { abs(fileSize($0) - expectedLength) <= 128 }
        if let best = approx.min(by: { abs(fileSize($0) - expectedLength) < abs(fileSize($1) - expectedLength) }) {
            return best
        }
        return nil
    }

    private func thumbDatFiles(conversationUsername: String) -> [URL] {
        var key = "thumb:all"
        var root = account.msgDirectory.appendingPathComponent("attach", isDirectory: true)
        if !conversationUsername.isEmpty {
            let digest = Insecure.MD5.hash(data: Data(conversationUsername.utf8)).map { String(format: "%02x", $0) }.joined()
            let dir = root.appendingPathComponent(digest, isDirectory: true)
            if fileManager.fileExists(atPath: dir.path) {
                key = "thumb:\(digest)"
                root = dir
            }
        }
        if let cached = attachDatFilesCache[key] { return cached }
        var files: [URL] = []
        if let enumerator = fileManager.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
            for case let url as URL in enumerator {
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let name = url.lastPathComponent.lowercased()
                guard name.hasSuffix("_t.dat") else { continue }
                if url.path.contains("/Img/") || url.path.lowercased().contains("/img/") {
                    files.append(url)
                }
            }
        }
        attachDatFilesCache[key] = files
        return files
    }

    private func fullDatFiles(conversationUsername: String) -> [URL] {
        var key = "all"
        var root = account.msgDirectory.appendingPathComponent("attach", isDirectory: true)
        if !conversationUsername.isEmpty {
            let digest = Insecure.MD5.hash(data: Data(conversationUsername.utf8)).map { String(format: "%02x", $0) }.joined()
            let dir = root.appendingPathComponent(digest, isDirectory: true)
            if fileManager.fileExists(atPath: dir.path) {
                key = digest
                root = dir
            }
        }
        if let cached = attachDatFilesCache[key] { return cached }
        var files: [URL] = []
        if let enumerator = fileManager.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
            for case let url as URL in enumerator {
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let name = url.lastPathComponent.lowercased()
                guard name.hasSuffix(".dat"), !name.hasSuffix("_t.dat") else { continue }
                if url.path.contains("/Img/") || url.path.lowercased().contains("/img/") {
                    files.append(url)
                }
            }
        }
        attachDatFilesCache[key] = files
        return files
    }

    private func fileSize(_ url: URL) -> Int64 {
        ((try? fileManager.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
    }

    private func modificationTime(_ url: URL) -> Int64 {
        ((try? fileManager.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date).map { Int64($0.timeIntervalSince1970) } ?? 0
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
        let md5 = extraString(attachment.extraJSON, key: "md5") ?? ""
        let expectedLengths = expectedVideoLengths(attachment)
        let expectedThumbLength = expectedVideoThumbLength(attachment)
        var source = findVideoFile(md5: md5, expectedLengths: expectedLengths, createTime: message.createTime)
        var matchedThumb: URL?
        if source == nil, let thumbLength = expectedThumbLength {
            // 回退：通过视频缩略图 *-thumb.jpg 的精确大小（cdnthumblength）反查同名前缀的视频文件
            if let thumb = findVideoThumbBySize(expectedThumbLength: thumbLength, createTime: message.createTime) {
                let stem = thumb.lastPathComponent
                    .replacingOccurrences(of: "_thumb.jpg", with: "")
                    .replacingOccurrences(of: ".jpg", with: "")
                if let video = findInFileIndex(fileName: "\(stem).mp4") ?? findInFileIndex(fileName: "\(stem)_raw.mp4") {
                    source = video
                    matchedThumb = thumb
                }
            }
        }
        guard let source else {
            attachment.status = "missing"
            return
        }
        attachment.sourceRelPath = relativeToAccount(source)
        let stored = try media.storeFile(at: source)
        attachment.sha256 = stored.sha256
        attachment.storedRelPath = stored.relativePath
        attachment.size = stored.size
        attachment.mime = Self.sniffVideoMime(url: source) ?? "video/mp4"
        attachment.status = "present"
        if let thumb = matchedThumb ?? findVideoThumbFile(videoURL: source, md5: md5, expectedThumbLength: expectedThumbLength, createTime: message.createTime) {
            let thumbStored = try media.storeFile(at: thumb)
            var thumbAttachment = Attachment(
                role: "thumb", kind: "image", sha256: thumbStored.sha256,
                storedRelPath: thumbStored.relativePath, size: thumbStored.size,
                mime: Self.mimeType(for: thumb.pathExtension.lowercased(), defaultKind: "image"),
                originalName: thumb.lastPathComponent,
                sourceRelPath: relativeToAccount(thumb),
                status: "present"
            )
            if let dims = Self.imageDimensions(at: thumb) {
                thumbAttachment.width = dims.width
                thumbAttachment.height = dims.height
            }
            extras.append(thumbAttachment)
        }
    }

    private func videoFiles() -> [URL] {
        if let videoFilesCache { return videoFilesCache }
        var files: [URL] = []
        let root = account.msgDirectory.appendingPathComponent("video", isDirectory: true)
        if let enumerator = fileManager.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
            for case let url as URL in enumerator {
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                if url.pathExtension.lowercased() == "mp4" { files.append(url) }
            }
        }
        videoFilesCache = files
        return files
    }

    private func findVideoFile(md5: String, expectedLengths: [Int64], createTime: Int64) -> URL? {
        if !md5.isEmpty {
            if let direct = findInFileIndex(fileName: "\(md5).mp4") ?? findInFileIndex(fileName: "\(md5)_raw.mp4") {
                return direct
            }
        }
        let lengths = expectedLengths.filter { $0 > 0 }
        guard !lengths.isEmpty else { return nil }
        var all = videoFiles()
        // 也把 msg 其他目录下（如 attach）的 mp4 纳入候选
        _ = fileIndex()
        for url in allIndexedFiles where url.pathExtension.lowercased() == "mp4" && !all.contains(url) {
            all.append(url)
        }
        let normal = all.filter { !$0.lastPathComponent.lowercased().hasSuffix("_raw.mp4") }
        let raw = all.filter { $0.lastPathComponent.lowercased().hasSuffix("_raw.mp4") }
        for len in lengths {
            for target in [len, len + 31, len - 31] {
                for pool in [normal, raw] {
                    let matches = pool.filter { fileSize($0) == target }
                    if !matches.isEmpty { return pickBestByTime(matches, createTime: createTime) }
                }
            }
        }
        // 最后按大小近似匹配（偏差 <= 128），普通 mp4 优先
        for len in lengths {
            for pool in [normal, raw] {
                let approx = pool.filter { abs(fileSize($0) - len) <= 128 }
                if let best = approx.min(by: { abs(fileSize($0) - len) < abs(fileSize($1) - len) }) {
                    return best
                }
            }
        }
        return nil
    }

    private func findVideoThumbBySize(expectedThumbLength: Int64, createTime: Int64) -> URL? {
        guard expectedThumbLength > 0 else { return nil }
        _ = fileIndex()
        var thumbs: [URL] = []
        for url in allIndexedFiles {
            let lower = url.lastPathComponent.lowercased()
            guard lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") else { continue }
            if url.path.contains("/video/") || lower.hasSuffix("_thumb.jpg") { thumbs.append(url) }
        }
        let exact = thumbs.filter { fileSize($0) == expectedThumbLength }
        if !exact.isEmpty { return pickBestByTime(exact, createTime: createTime) }
        let approx = thumbs.filter { abs(fileSize($0) - expectedThumbLength) <= 64 }
        return pickBestByTime(approx, createTime: createTime)
    }

    private func findVideoThumbFile(videoURL: URL, md5: String, expectedThumbLength: Int64?, createTime: Int64) -> URL? {
        let stem = videoURL.deletingPathExtension().lastPathComponent
        if let t = findInFileIndex(fileName: "\(stem).jpg") ?? findInFileIndex(fileName: "\(stem)_thumb.jpg") { return t }
        if !md5.isEmpty, let t = findInFileIndex(fileName: "\(md5).jpg") ?? findInFileIndex(fileName: "\(md5)_thumb.jpg") { return t }
        // 同目录下的 jpg
        let dir = videoURL.deletingLastPathComponent()
        for name in ["\(stem).jpg", "\(stem)_thumb.jpg"] {
            let url = dir.appendingPathComponent(name)
            if fileManager.fileExists(atPath: url.path) { return url }
        }
        guard let expectedThumbLength, expectedThumbLength > 0 else { return nil }
        let jpgs = videoFiles().filter { $0.pathExtension.lowercased() == "jpg" || $0.lastPathComponent.lowercased().hasSuffix(".jpeg") }
        let matches = jpgs.filter { abs(fileSize($0) - expectedThumbLength) <= 64 }
        return pickBestByTime(matches, createTime: createTime)
    }

    private func findVoiceServerID(mediaDBs: [URL], message: SourceMessageRow) -> String? {
        for url in mediaDBs {
            guard let db = try? SQLiteDatabase(path: url, readOnly: true, create: false) else { continue }
            defer { db.close() }
            guard (try? db.tableExists("VoiceInfo")) == true else { continue }
            var row = try? db.queryOne(
                "SELECT svr_id FROM VoiceInfo WHERE local_id = ? AND create_time = ? LIMIT 1",
                [.integer(message.localID), .integer(message.createTime)]
            )
            if row == nil {
                row = try? db.queryOne(
                    "SELECT svr_id FROM VoiceInfo WHERE create_time = ? LIMIT 1",
                    [.integer(message.createTime)]
                )
            }
            if let id = row?.int64(0), id != 0 { return String(id) }
        }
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

    private static func sniffVideoMime(url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: 12)) ?? Data()
        if data.count >= 8, data[4] == 0x66, data[5] == 0x74, data[6] == 0x79, data[7] == 0x70 { return "video/mp4" }
        return nil
    }

    // MARK: - Voice

    private func resolveVoice(_ attachment: inout Attachment, serverID: String, message: SourceMessageRow, media: MediaStore, tmpDir: URL) throws {
        guard let tool = wxCli else {
            attachment.status = "missing"
            return
        }
        let mediaDir = sourceRoot.appendingPathComponent("message", isDirectory: true)
        let mediaDBs = ((try? fileManager.contentsOfDirectory(at: mediaDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("media_") && $0.pathExtension == "db" }
        guard !mediaDBs.isEmpty else {
            attachment.status = "missing"
            return
        }
        let out = tmpDir.appendingPathComponent("\(UUID().uuidString).mp3")
        var effectiveServerID = serverID
        var extracted = false
        if !serverID.isEmpty {
            extracted = try tool.extractVoice(mediaDir: mediaDir, serverID: serverID, output: out)
        }
        if !extracted {
            // 回退：按消息 local_id / create_time 从 media_*.db 的 VoiceInfo 查询 svr_id
            if let resolvedID = findVoiceServerID(mediaDBs: mediaDBs, message: message), resolvedID != serverID {
                effectiveServerID = resolvedID
                extracted = try tool.extractVoice(mediaDir: mediaDir, serverID: resolvedID, output: out)
            }
        }
        guard extracted else {
            attachment.status = "missing"
            return
        }
        let stored = try media.storeFile(at: out)
        attachment.sha256 = stored.sha256
        attachment.storedRelPath = stored.relativePath
        attachment.size = stored.size
        attachment.mime = "audio/mpeg"
        attachment.status = "present"
        attachment.sourceRelPath = "voice:\(effectiveServerID)"
    }

    // MARK: - File / sticker

    private func resolveFile(_ attachment: inout Attachment, message: SourceMessageRow, media: MediaStore) throws {
        let name = attachment.originalName
        var source: URL?
        if !name.isEmpty {
            source = findFileForAttachment(name: name, size: attachment.size, createTime: message.createTime)
        }
        if source == nil, let md5 = extraString(attachment.extraJSON, key: "md5"), !md5.isEmpty {
            source = findInFileIndex(fileName: md5)
        }
        guard let source else {
            attachment.status = "missing"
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

    private func resolveSticker(_ attachment: inout Attachment, media: MediaStore) throws {
        guard let md5 = extraString(attachment.extraJSON, key: "md5"), !md5.isEmpty else {
            attachment.status = "missing"
            return
        }
        guard let source = findInFileIndex(fileName: "\(md5).gif")
            ?? findInFileIndex(fileName: "\(md5).png")
            ?? findInFileIndex(fileName: "\(md5).jpg")
            ?? findInFileIndex(fileName: md5) else {
            attachment.status = "missing"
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

    // MARK: - File index

    private func findInFileIndex(fileName: String) -> URL? {
        let key = fileName.lowercased()
        return fileIndex()[key]
    }

    private func fileIndex() -> [String: URL] {
        if let fileNameIndexCache { return fileNameIndexCache }
        var index: [String: URL] = [:]
        var files: [URL] = []
        let msgDir = account.msgDirectory
        guard fileManager.fileExists(atPath: msgDir.path),
              let enumerator = fileManager.enumerator(
                  at: msgDir,
                  includingPropertiesForKeys: [.isRegularFileKey],
                  options: [.skipsHiddenFiles]
              ) else {
            fileNameIndexCache = index
            return index
        }
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            files.append(url)
            let lower = url.lastPathComponent.lowercased()
            if lower.hasSuffix(".dat") || lower.hasSuffix(".db") || lower.hasSuffix(".db-wal") || lower.hasSuffix(".db-shm") {
                // 仍然索引文件名，便于按 md5.dat 查找
            }
            if index[lower] == nil {
                index[lower] = url
            }
            let stem = url.deletingPathExtension().lastPathComponent.lowercased()
            if index[stem] == nil {
                index[stem] = url
            }
        }
        fileNameIndexCache = index
        allIndexedFiles = files
        return index
    }

    /// 按原始文件名 + 大小匹配文件；处理微信重复下载产生的 "name(1).ext" 重名文件。
    private func findFileForAttachment(name: String, size: Int64, createTime: Int64) -> URL? {
        _ = fileIndex()
        if let exact = findInFileIndex(fileName: name) {
            if size <= 0 || fileSize(exact) == size { return exact }
        }
        let ns = name as NSString
        let stem = ns.deletingPathExtension.lowercased()
        let ext = ns.pathExtension.lowercased()
        let prefix = String(stem.prefix(max(6, min(stem.count, 16))))

        func sameExtension(_ url: URL) -> Bool {
            if ext.isEmpty { return true }
            return url.pathExtension.lowercased() == ext
        }
        // 1) 重名副本（name(1).ext / name (1).ext / name_1.ext / name-1.ext）且大小匹配
        if size > 0 {
            let dupMatches = allIndexedFiles.filter { url in
                guard sameExtension(url), fileSize(url) == size else { return false }
                let fname = url.lastPathComponent
                let fstem = (fname as NSString).deletingPathExtension.lowercased()
                return fstem == stem || isDuplicateSuffixName(fstem, stem: stem) || fstem.hasPrefix(stem)
            }
            if let best = pickBestByTime(dupMatches, createTime: createTime) { return best }
        }
        // 2) 文件名不匹配时：同扩展名 + 同大小 + 名称前缀相似（部分微信文件被重命名/截断）
        if size > 0 {
            let prefixMatches = allIndexedFiles.filter { url in
                guard sameExtension(url), fileSize(url) == size else { return false }
                let lower = url.lastPathComponent.lowercased()
                return lower.hasPrefix(prefix) || lower.contains(prefix)
            }
            if let best = pickBestByTime(prefixMatches, createTime: createTime) { return best }
            // 3) 兜底：同扩展名中大小唯一匹配（宁可多找一份，避免文件缺失）
            let sizeMatches = allIndexedFiles.filter { sameExtension($0) && fileSize($0) == size }
            if sizeMatches.count == 1 { return sizeMatches[0] }
            if !sizeMatches.isEmpty { return pickBestByTime(sizeMatches, createTime: createTime) }
        }
        // 4) 无大小信息时按原文件名/副本名匹配
        let nameMatches = allIndexedFiles.filter { url in
            guard sameExtension(url) else { return false }
            let fstem = (url.lastPathComponent as NSString).deletingPathExtension.lowercased()
            return fstem == stem || isDuplicateSuffixName(fstem, stem: stem)
        }
        return pickBestByTime(nameMatches, createTime: createTime)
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
        if b.count >= 8, b[4] == 0x66, b[5] == 0x74, b[6] == 0x79, b[7] == 0x70 { return "image/heic" }
        if b.starts(with: [0x42, 0x4D]) { return "image/bmp" }
        return nil
    }

    public static func imageDimensions(at url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (w, h)
    }
}
