import Foundation

public enum ParserVersion {
    /// 4: 视频支持通过 cdnthumblength 缩略图反查部分下载的视频，并支持未完整视频后续更新
    /// 3: 视频消息按 XML length 回退匹配本地 video/*.mp4，并关联同名缩略图
    /// 2: 群聊媒体 XML 前缀、图片 length 优先与缩略图回退
    public static let current = 4
}
