import AppKit
import AVFoundation
import AVKit
import FigCore
import SwiftUI

struct AvatarView: View {
    @EnvironmentObject private var model: AppModel
    let username: String
    let name: String
    let size: CGFloat
    var avatarSha256: String? = nil

    var body: some View {
        Group {
            if let sha = avatarSha256, let image = model.avatarImage(sha: sha) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Circle().fill(Color(nsColor: FigFormat.avatarColor(for: username)))
                    Text(String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).isEmpty ? "?" : String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)))
                        .font(.system(size: size * 0.42, weight: .semibold))
                        .foregroundColor(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

/// 用 AppKit AVPlayerView 替代 SwiftUI 的 VideoPlayer（_AVKit_SwiftUI 在部分 macOS 版本上初始化泛型元数据会导致崩溃）。
private struct InlineVideoPlayerView: NSViewRepresentable {
    let url: URL
    var autoplay: Bool = false

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        let player = AVPlayer(url: url)
        view.player = player
        if autoplay { player.play() }
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if let asset = nsView.player?.currentItem?.asset as? AVURLAsset, asset.url != url {
            nsView.player = AVPlayer(url: url)
        }
    }

    static func dismantleNSView(_ nsView: AVPlayerView, coordinator: ()) {
        nsView.player?.pause()
        nsView.player = nil
    }
}

/// 视频弹窗：使用 AppKit AVPlayerView 在大窗口中播放，关闭时自动暂停。
private struct VideoPlayerSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("视频播放").font(.headline)
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Divider()
            InlineVideoPlayerView(url: url, autoplay: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
        }
        .frame(width: 900, height: 640)
    }
}

private final class BubbleImageCache {
    static let shared = NSCache<NSString, NSImage>()
}

private struct BubbleImageView: View {
    let url: URL
    let maxWidth: CGFloat
    let maxHeight: CGFloat
    let onTap: () -> Void
    @State private var image: NSImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: maxWidth, maxHeight: maxHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onTap)
            } else if failed {
                Text("[图片无法读取]").foregroundStyle(.secondary).frame(height: 80)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.12))
                    ProgressView().controlSize(.small)
                }
                .frame(width: min(160, maxWidth), height: min(maxHeight, 120))
            }
        }
        .task(id: url.path) {
            let key = url.path as NSString
            if let cached = BubbleImageCache.shared.object(forKey: key) {
                image = cached
                return
            }
            let loaded = await Task.detached(priority: .utility) { NSImage(contentsOf: url) }.value
            if let loaded {
                BubbleImageCache.shared.setObject(loaded, forKey: key)
                image = loaded
            } else {
                failed = true
            }
        }
    }
}

struct MessageBubbleView: View {
    @EnvironmentObject private var model: AppModel
    let message: StoredMessage
    let conversation: Conversation
    @StateObject private var audioPlayer = AudioPlayerModel()
    @State private var showRaw = false
    @State private var showVideoPlayer = false

    private var payload: [String: Any] { FigFormat.payload(message.payloadJSON) }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if message.direction == "outgoing" { Spacer(minLength: 40) }
            if message.direction != "outgoing" && message.direction != "system" {
                AvatarView(
                    username: message.senderUsername,
                    name: senderName,
                    size: 30,
                    avatarSha256: model.avatarSha(for: message.senderUsername, conversation: conversation)
                )
            }
            VStack(alignment: message.direction == "outgoing" ? .trailing : .leading, spacing: 3) {
                if message.direction != "system" {
                    HStack(spacing: 6) {
                        if message.direction != "outgoing" {
                            Text(senderName).font(.caption).foregroundStyle(.secondary)
                        }
                        Text(FigFormat.time(message.createTime)).font(.caption2).foregroundStyle(.tertiary)
                    }
                } else {
                    Text(FigFormat.time(message.createTime)).font(.caption2).foregroundStyle(.tertiary)
                }
                content
            }
            if message.direction == "outgoing" {
                AvatarView(
                    username: message.senderUsername,
                    name: "我",
                    size: 30,
                    avatarSha256: model.avatarSha(for: message.senderUsername, conversation: conversation)
                )
            }
            if message.direction != "outgoing" { Spacer(minLength: 40) }
        }
        .frame(maxWidth: .infinity, alignment: message.direction == "outgoing" ? .trailing : (message.direction == "system" ? .center : .leading))
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(model.highlightedMessageID == message.id ? Color.yellow.opacity(0.22) : Color.clear)
        )
        .id(message.id)
        .sheet(isPresented: $showVideoPlayer) {
            if let url = mainVideoURL {
                VideoPlayerSheet(url: url)
            }
        }
    }

    private var mainVideoURL: URL? {
        guard let att = message.attachments.first(where: { $0.kind == "video" && $0.status == "present" }) else { return nil }
        return mediaURL(att)
    }

    private var senderName: String {
        if message.direction == "outgoing" { return "我" }
        if message.senderUsername.isEmpty { return "系统" }
        return model.senderDisplayName(for: message.senderUsername, conversation: conversation)
    }

    private var bubbleBackground: Color {
        switch message.direction {
        case "outgoing": return Color.accentColor.opacity(0.18)
        case "system": return Color.clear
        default: return Color(nsColor: .controlBackgroundColor)
        }
    }

    @ViewBuilder private var content: some View {
        Group {
            switch message.category {
            case MessageCategory.text:
                Text((payload["text"] as? String) ?? message.searchText)
                    .textSelection(.enabled)
            case MessageCategory.image:
                imageView
            case MessageCategory.voice:
                voiceView
            case MessageCategory.video:
                videoView
            case MessageCategory.file:
                fileView
            case MessageCategory.sticker:
                stickerView
            case MessageCategory.link:
                linkView
            case MessageCategory.card:
                cardView
            case MessageCategory.call:
                Text("📞 通话").foregroundStyle(.secondary)
            case MessageCategory.revoke:
                Text((payload["text"] as? String) ?? "撤回了一条消息").foregroundStyle(.secondary)
            case MessageCategory.system:
                Text((payload["text"] as? String) ?? message.searchText).foregroundStyle(.secondary).font(.callout)
            default:
                VStack(alignment: .leading, spacing: 4) {
                    Text("[未知消息类型 \(message.typeRaw)]").foregroundStyle(.secondary)
                    if let preview = payload["raw_preview"] as? String, !preview.isEmpty {
                        Text(preview).font(.caption2).foregroundStyle(.tertiary).lineLimit(3)
                    }
                }
            }
        }
        .padding(message.direction == "system" ? 2 : 8)
        .background(bubbleBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Media views

    private func mediaURL(_ attachment: FigCore.Attachment) -> URL? {
        guard let rel = attachment.storedRelPath else { return nil }
        return model.store?.media.url(for: rel)
    }

    @ViewBuilder private var imageView: some View {
        if let att = message.attachments.first(where: { $0.kind == "image" }), (att.status == "present" || att.status == "thumb"), let url = mediaURL(att) {
            BubbleImageView(url: url, maxWidth: 280, maxHeight: 300) {
                model.showImagePreview(url: url, title: "图片预览")
            }
        } else if let att = message.attachments.first(where: { $0.kind == "image" }), att.status == "error" {
            Text("[图片解码失败]").foregroundStyle(.secondary)
        } else {
            Text("[图片不可用（微信本地未下载）]").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var stickerView: some View {
        if let att = message.attachments.first(where: { $0.kind == "sticker" }), (att.status == "present" || att.status == "thumb"), let url = mediaURL(att) {
            BubbleImageView(url: url, maxWidth: 140, maxHeight: 140) {
                model.showImagePreview(url: url, title: "表情预览")
            }
        } else {
            Text("[动画表情不可用]").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var voiceView: some View {
        if let att = message.attachments.first(where: { $0.kind == "voice" }), att.status == "present", let url = mediaURL(att) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Button {
                        audioPlayer.toggle(attachmentID: att.id ?? message.id, url: url)
                    } label: {
                        Image(systemName: audioPlayer.playingAttachmentID == (att.id ?? message.id) ? "pause.circle.fill" : "play.circle.fill")
                            .font(.title2)
                    }
                    .buttonStyle(.plain)
                    if let ms = att.durationMs, ms > 0 {
                        Text("\(max(1, ms / 1000))″").font(.caption).foregroundStyle(.secondary)
                    }
                    Text("语音").font(.caption).foregroundStyle(.secondary)
                }
                if !att.transcription.isEmpty {
                    Text(att.transcription).textSelection(.enabled).font(.callout)
                } else {
                    Text("（未转写）").font(.caption2).foregroundStyle(.tertiary)
                }
            }
        } else {
            Text("[语音不可用]").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var videoView: some View {
        if let att = message.attachments.first(where: { $0.kind == "video" }), att.status == "present", let url = mediaURL(att) {
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    showVideoPlayer = true
                } label: {
                    ZStack {
                        if let thumb = message.attachments.first(where: { $0.role == "thumb" && $0.status == "present" && $0.storedRelPath != nil }), let thumbURL = mediaURL(thumb), let image = NSImage(contentsOf: thumbURL) {
                            Image(nsImage: image).resizable().scaledToFill().frame(width: 300, height: 180).clipped()
                        } else {
                            RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.15)).frame(width: 300, height: 180)
                        }
                        Image(systemName: "play.circle.fill").font(.system(size: 46)).foregroundStyle(.white.opacity(0.9))
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .help("点击弹出窗口播放视频")
                HStack(spacing: 10) {
                    if let ms = att.durationMs, ms > 0 { Text("时长约 \(max(1, ms))s").font(.caption2).foregroundStyle(.secondary) }
                    if let attrs = payload["attrs"] as? [String: Any], let lenStr = attrs["length"] as? String, let expected = Int64(lenStr), expected > 0, att.size < expected {
                        Text("文件可能未完整下载（\(FigFormat.bytes(att.size)) / \(FigFormat.bytes(expected))）").font(.caption2).foregroundStyle(.orange)
                    }
                    Button("用默认播放器打开") { model.openFile(url) }
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
        } else {
            Text("[视频不可用]").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var fileView: some View {
        let title = (payload["title"] as? String) ?? message.attachments.first?.originalName ?? "文件"
        if let att = message.attachments.first(where: { $0.kind == "file" }), att.status == "present", let url = mediaURL(att) {
            HStack(spacing: 8) {
                Image(systemName: "doc.fill").font(.title2).foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text(att.originalName.isEmpty ? title : att.originalName).lineLimit(2)
                    Text(FigFormat.bytes(att.size)).font(.caption).foregroundStyle(.secondary)
                }
                Button("打开") { model.openFile(url) }
                Button("在 Finder 中显示") { model.openURLInFinder(url) }
                    .buttonStyle(.link)
            }
        } else {
            HStack(spacing: 6) {
                Image(systemName: "doc").foregroundStyle(.secondary)
                Text("\(title)（文件不可用）").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var linkView: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text((payload["title"] as? String) ?? "链接").font(.headline)
            let des = (payload["des"] as? String) ?? ""
            if !des.isEmpty { Text(des).font(.callout).foregroundStyle(.secondary) }
            if let urlString = payload["url"] as? String, let url = URL(string: urlString),
               let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) {
                Link(urlString, destination: url).font(.caption).lineLimit(2)
            }
        }
    }

    @ViewBuilder private var cardView: some View {
        VStack(alignment: .leading, spacing: 4) {
            let parts = [
                payload["title"] as? String, payload["des"] as? String,
                payload["nickname"] as? String, payload["label"] as? String,
                payload["poiname"] as? String,
            ].compactMap { $0 }.filter { !$0.isEmpty }
            if parts.isEmpty {
                Text("[卡片消息]").foregroundStyle(.secondary)
            } else {
                ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                    Text(part).textSelection(.enabled)
                }
            }
        }
    }
}
