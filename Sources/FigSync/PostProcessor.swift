import Foundation
import ImageIO
import Vision
import FigCore
import FigWeChatSource

public struct PostProcessReport: Equatable, Sendable {
    public var transcribedVoices = 0
    public var ocrImages = 0
    public var skipped = 0
    public var errors: [String] = []
}

public struct VoiceTranscriberStatus: Sendable {
    public let whisperCli: URL?
    public let model: URL?
    public var ready: Bool { whisperCli != nil && model != nil }
    public var detail: String {
        "whisper: \(whisperCli?.path ?? "未找到") · 模型: \(model?.path ?? "未找到")"
    }
}

public enum VoiceTranscriptionService {
    public static func locateTool() -> VoiceTranscriberStatus {
        let env = ProcessInfo.processInfo.environment
        var cli: URL?
        let cliCandidates = [env["FIG_WHISPER_CLI"] ?? "", "\(NSHomeDirectory())/.local/bin/whisper-cli", "/opt/homebrew/bin/whisper-cli", "/usr/local/bin/whisper-cli", "\(NSHomeDirectory())/.local/share/WeChatExporter/whisper-cli"]
        for p in cliCandidates where !p.isEmpty && FileManager.default.isExecutableFile(atPath: p) {
            cli = URL(fileURLWithPath: p)
            break
        }
        if cli == nil {
            let path = env["PATH"] ?? ""
            for dir in path.split(separator: ":") {
                let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent("whisper-cli")
                if FileManager.default.isExecutableFile(atPath: candidate.path) { cli = candidate; break }
            }
        }
        var model: URL?
        let modelCandidates = [env["FIG_WHISPER_MODEL"] ?? ""].filter { !$0.isEmpty }
        if let explicit = modelCandidates.first, FileManager.default.fileExists(atPath: explicit) {
            model = URL(fileURLWithPath: explicit)
        } else {
            let dirs = [
                "\(NSHomeDirectory())/.cache/whisper-cpp",
                "\(NSHomeDirectory())/.local/share/WeChatExporter/whisper-models",
            ]
            let preferred = ["ggml-base-multi.bin", "ggml-small-multi.bin", "ggml-small.bin", "ggml-base.bin", "ggml-medium.bin"]
            outer: for dir in dirs {
                for name in preferred {
                    let url = URL(fileURLWithPath: dir).appendingPathComponent(name)
                    if FileManager.default.fileExists(atPath: url.path) { model = url; break outer }
                }
            }
        }
        return VoiceTranscriberStatus(whisperCli: cli, model: model)
    }

    /// 尽力转写，不破坏已有数据；不可用时返回 nil。
    public static func transcribe(audioURL: URL) -> String? {
        let status = locateTool()
        guard let cli = status.whisperCli, let model = status.model else { return nil }
        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("fig-whisper-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outDir) }
        let outPrefix = outDir.appendingPathComponent("transcript").path
        let result: ProcessResult
        do {
            result = try ProcessRunner.run(executable: cli, arguments: [
                "-m", model.path, "-f", audioURL.path, "-otxt", "-of", outPrefix, "-np",
            ], timeout: 300)
        } catch {
            return nil
        }
        guard result.succeeded else { return nil }
        let txtURL = URL(fileURLWithPath: outPrefix + ".txt")
        guard let text = try? String(contentsOf: txtURL, encoding: .utf8) else { return nil }
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }
}

public enum ImageOCRService {
    public static func recognizeText(in imageURL: URL) -> String? {
        guard let handlerImage = CGImageSourceCreateWithURL(imageURL as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(handlerImage, 0, nil) else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

public enum PostProcessor {
    /// 处理待转写语音与待 OCR 图片（同步后调用；可关闭）。
    public static func run(
        store: ArchiveStore,
        voiceEnabled: Bool = true,
        ocrEnabled: Bool = true,
        limit: Int = 100,
        retryIntervalSeconds: Int64 = 6 * 3600,
        log: (String) -> Void = { _ in },
        progress: (_ message: String, _ index: Int, _ total: Int) -> Void = { _, _, _ in }
    ) -> PostProcessReport {
        var report = PostProcessReport()
        let now = Int64(Date().timeIntervalSince1970)
        let retryCutoff = now - retryIntervalSeconds
        if voiceEnabled {
            if !VoiceTranscriptionService.locateTool().ready {
                log("未检测到 whisper-cli 或模型，跳过语音转文字（可在设置中配置 FIG_WHISPER_MODEL）")
            } else {
                // 已尝试且未到重试时间的记录让位给后续条目，避免前 LIMIT 条失败/无结果时永远饿死后面的数据
                let rows = (try? store.db.query(
                    """
                    SELECT id, stored_rel_path FROM attachment
                    WHERE kind = 'voice' AND status = 'present' AND transcription = ''
                      AND stored_rel_path IS NOT NULL AND stored_rel_path <> ''
                      AND (transcription_attempts = 0 OR transcription_attempted_at <= ?)
                    ORDER BY id ASC LIMIT ?
                    """,
                    [.integer(retryCutoff), .integer(Int64(limit))]
                )) ?? []
                if !rows.isEmpty {
                    progress("正在语音转文字（0/\(rows.count)）…", 0, rows.count)
                }
                for (index, row) in rows.enumerated() {
                    let id = row.int64(0)
                    let rel = row.stringValue(1)
                    let url = store.media.url(for: rel)
                    let text = VoiceTranscriptionService.transcribe(audioURL: url)
                    try? store.db.transaction {
                        try store.recordPostProcessAttempt(attachmentID: id, isOCR: false, text: text)
                    }
                    if let text {
                        report.transcribedVoices += 1
                        _ = text
                    } else {
                        report.skipped += 1
                    }
                    progress("正在语音转文字（\(index + 1)/\(rows.count)）…", index + 1, rows.count)
                }
            }
        }
        if ocrEnabled {
            // 仅 OCR 主图片附件，排除视频缩略图（role = thumb, kind = image）
            let rows = (try? store.db.query(
                """
                SELECT id, stored_rel_path FROM attachment
                WHERE kind = 'image' AND role = 'main' AND status = 'present' AND ocr_text = ''
                  AND stored_rel_path IS NOT NULL AND stored_rel_path <> ''
                  AND (ocr_attempts = 0 OR ocr_attempted_at <= ?)
                ORDER BY id ASC LIMIT ?
                """,
                [.integer(retryCutoff), .integer(Int64(limit))]
            )) ?? []
            if !rows.isEmpty {
                progress("正在图片文字识别（0/\(rows.count)）…", 0, rows.count)
            }
            for (index, row) in rows.enumerated() {
                let id = row.int64(0)
                let rel = row.stringValue(1)
                let url = store.media.url(for: rel)
                let text = ImageOCRService.recognizeText(in: url)
                try? store.db.transaction {
                    try store.recordPostProcessAttempt(attachmentID: id, isOCR: true, text: text)
                }
                if text != nil {
                    report.ocrImages += 1
                } else {
                    report.skipped += 1
                }
                progress("正在图片文字识别（\(index + 1)/\(rows.count)）…", index + 1, rows.count)
            }
        }
        return report
    }
}
