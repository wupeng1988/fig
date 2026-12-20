import AVFoundation
import Foundation

@MainActor
public final class AudioPlayerModel: NSObject, ObservableObject, AVAudioPlayerDelegate {
    public static let shared = AudioPlayerModel()
    @Published public private(set) var playingAttachmentID: Int64?
    @Published public private(set) var lastError: String?
    @Published public private(set) var lastErrorAttachmentID: Int64?
    private var player: AVAudioPlayer?

    public override init() {}

    public func toggle(attachmentID: Int64, url: URL) {
        lastError = nil
        lastErrorAttachmentID = nil
        if playingAttachmentID == attachmentID, let player {
            if player.isPlaying {
                player.pause()
            } else if !player.play() {
                fail(attachmentID, "无法继续播放语音文件，请尝试用默认播放器打开。")
            }
            return
        }
        stop()
        guard FileManager.default.fileExists(atPath: url.path) else {
            fail(attachmentID, "语音文件不存在，请重新同步后再试。")
            return
        }
        do {
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            p.volume = 1.0
            p.prepareToPlay()
            guard p.play() else {
                fail(attachmentID, "无法播放语音文件，请尝试用默认播放器打开。")
                return
            }
            player = p
            playingAttachmentID = attachmentID
        } catch {
            fail(attachmentID, "无法播放语音：\(error.localizedDescription)")
        }
    }

    private func fail(_ attachmentID: Int64, _ message: String) {
        playingAttachmentID = nil
        lastError = message
        lastErrorAttachmentID = attachmentID
    }

    public func stop() {
        player?.stop()
        player = nil
        playingAttachmentID = nil
    }

    public nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.playingAttachmentID = nil
            self.player = nil
        }
    }
}
