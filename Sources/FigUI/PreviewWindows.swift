import AppKit
import AVFoundation
import AVKit
import SwiftUI

struct PreviewImageEntry {
    let url: URL
    let title: String
}

/// 以独立可缩放窗口展示图片/视频预览，窗口自带标准标题栏（含绿色最大化/全屏按钮）。
@MainActor
final class PreviewWindowManager {
    static let shared = PreviewWindowManager()
    private init() {}

    private final class WindowHandle: NSObject, NSWindowDelegate {
        var key = ""
        weak var manager: PreviewWindowManager?
        var window: NSWindow?

        func windowWillClose(_ notification: Notification) {
            manager?.handleClosed(key: key, handle: self)
        }
    }

    private var handles: [String: WindowHandle] = [:]

    func showImageGallery(entries: [PreviewImageEntry], startIndex: Int = 0, windowTitle: String = "图片预览") {
        guard !entries.isEmpty else { return }
        let start = max(0, min(startIndex, entries.count - 1))
        present(
            key: "image",
            title: windowTitle,
            initialSize: NSSize(width: 960, height: 720),
            minSize: NSSize(width: 480, height: 360)
        ) { window in
            AnyView(ImageGalleryWindowView(
                entries: entries,
                initialIndex: start,
                onToggleZoom: { [weak window] in window?.zoom(nil) },
                onClose: { [weak window] in window?.close() }
            ))
        }
    }

    func showAudio(url: URL, windowTitle: String = "语音播放") {
        present(
            key: "audio",
            title: windowTitle,
            initialSize: NSSize(width: 620, height: 360),
            minSize: NSSize(width: 420, height: 240)
        ) { window in
            AnyView(AudioPlayerWindowView(
                url: url,
                onToggleZoom: { [weak window] in window?.zoom(nil) },
                onClose: { [weak window] in window?.close() }
            ))
        }
    }

    func showVideo(url: URL, windowTitle: String = "视频播放") {
        present(
            key: "video",
            title: windowTitle,
            initialSize: NSSize(width: 960, height: 700),
            minSize: NSSize(width: 480, height: 320)
        ) { window in
            AnyView(VideoPlayerWindowView(
                url: url,
                onToggleZoom: { [weak window] in window?.zoom(nil) },
                onClose: { [weak window] in window?.close() }
            ))
        }
    }

    func closeAll() {
        let current = Array(handles.values)
        handles.removeAll()
        for handle in current { handle.window?.close() }
    }

    private func handleClosed(key: String, handle: WindowHandle) {
        if handles[key] === handle { handles[key] = nil }
    }

    private func present(
        key: String,
        title: String,
        initialSize: NSSize,
        minSize: NSSize,
        makeContent: @escaping (NSWindow) -> AnyView
    ) {
        if let existing = handles[key] {
            handles[key] = nil
            existing.window?.close()
        }
        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let width = min(initialSize.width, max(minSize.width, screenFrame.width * 0.92))
        let height = min(initialSize.height, max(minSize.height, screenFrame.height * 0.92))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.minSize = minSize
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.center()
        let handle = WindowHandle()
        handle.key = key
        handle.manager = self
        handle.window = window
        window.delegate = handle
        window.contentView = NSHostingView(rootView: makeContent(window))
        handles[key] = handle
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

// MARK: - 图片预览（缩放 + 拖拽平移 + 旋转 + 上一张/下一张）

private final class PreviewImageCache {
    static let shared: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 6
        cache.totalCostLimit = 256 * 1024 * 1024
        return cache
    }()
}

private struct ImageGalleryWindowView: View {
    let entries: [PreviewImageEntry]
    let onToggleZoom: () -> Void
    let onClose: () -> Void

    @State private var index: Int
    @State private var image: NSImage?
    @State private var loadFailed = false
    @State private var zoom: CGFloat = 1
    @State private var rotationDegrees: Int = 0
    @State private var offset: CGSize = .zero
    @State private var dragStartOffset: CGSize?
    @State private var viewportSize: CGSize = .zero
    @State private var loadToken: Int = 0

    init(entries: [PreviewImageEntry], initialIndex: Int, onToggleZoom: @escaping () -> Void, onClose: @escaping () -> Void) {
        self.entries = entries
        self.onToggleZoom = onToggleZoom
        self.onClose = onClose
        _index = State(initialValue: max(0, min(initialIndex, max(0, entries.count - 1))))
    }

    private var current: PreviewImageEntry? {
        entries.indices.contains(index) ? entries[index] : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            GeometryReader { geo in
                ZStack {
                    Color.black
                    if let image {
                        let rotated = rotatedSize(image.size, degrees: rotationDegrees)
                        let fit = min(geo.size.width / max(rotated.width, 1), geo.size.height / max(rotated.height, 1))
                        let displayWidth = max(1, rotated.width * fit * zoom)
                        let displayHeight = max(1, rotated.height * fit * zoom)
                        let baseWidth = max(1, image.size.width * fit * zoom)
                        let baseHeight = max(1, image.size.height * fit * zoom)
                        ZStack {
                            Image(nsImage: image)
                                .resizable()
                                .interpolation(.high)
                                .frame(width: baseWidth, height: baseHeight)
                                .rotationEffect(.degrees(Double(rotationDegrees)))
                        }
                        .frame(width: displayWidth, height: displayHeight)
                        .offset(offset)
                        .gesture(dragGesture(viewport: geo.size, image: image))
                    } else if loadFailed {
                        Text("无法加载图片").foregroundStyle(.secondary)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
                .contentShape(Rectangle())
                .onAppear { updateViewport(geo.size) }
                .onChange(of: geo.size) { _, newSize in updateViewport(newSize) }
            }
        }
        .frame(minWidth: 480, minHeight: 360)
        .background(ImagePreviewKeyMonitor(
            onPrevious: { step(-1) },
            onNext: { step(1) }
        ))
        .onAppear { load(at: index) }
        .onChange(of: index) { _, newIndex in load(at: newIndex) }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Text(current?.title ?? "图片预览")
                .font(.headline)
                .lineLimit(1)
            if entries.count > 1 {
                Text("\(index + 1) / \(entries.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button("上一张") { step(-1) }
                .disabled(index <= 0)
                .help("上一张图片")
            Button("下一张") { step(1) }
                .disabled(index >= entries.count - 1)
                .help("下一张图片")
            Spacer()
            Button("缩小") { setZoom(zoom - 0.25) }
            Button("100%") { setZoom(1) }
            Button("放大") { setZoom(zoom + 0.25) }
            Button {
                rotate(by: -90)
            } label: {
                Label("左转", systemImage: "rotate.left")
            }
            .labelStyle(.titleAndIcon)
            .help("向左旋转 90°")
            Button {
                rotate(by: 90)
            } label: {
                Label("右转", systemImage: "rotate.right")
            }
            .labelStyle(.titleAndIcon)
            .help("向右旋转 90°")
            Button {
                onToggleZoom()
            } label: {
                Label("最大化/还原", systemImage: "arrow.up.left.and.arrow.down.right")
            }
            .labelStyle(.titleAndIcon)
            .help("最大化 / 还原窗口（也可使用窗口左上角绿色按钮）")
            Button("关闭") { onClose() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func step(_ delta: Int) {
        let next = index + delta
        guard entries.indices.contains(next) else { return }
        index = next
    }

    private func load(at newIndex: Int) {
        guard entries.indices.contains(newIndex) else { return }
        let url = entries[newIndex].url
        loadToken += 1
        let token = loadToken
        image = nil
        loadFailed = false
        zoom = 1
        rotationDegrees = 0
        offset = .zero
        dragStartOffset = nil
        let key = ("preview:" + url.path) as NSString
        if let cached = PreviewImageCache.shared.object(forKey: key) {
            image = cached
            preloadNeighbors(of: newIndex)
            return
        }
        Task {
            let loaded = await Task.detached(priority: .userInitiated) {
                FigImageLoader.loadDownsampled(url: url, maxPixel: 4096)
            }.value
            guard token == loadToken else { return }
            if let loaded {
                let cost = Int(max(1, loaded.size.width * loaded.size.height * 4))
                PreviewImageCache.shared.setObject(loaded, forKey: key, cost: cost)
                image = loaded
            } else {
                loadFailed = true
            }
        }
        preloadNeighbors(of: newIndex)
    }

    private func preloadNeighbors(of index: Int) {
        for delta in [-1, 1] {
            let neighborIndex = index + delta
            guard entries.indices.contains(neighborIndex) else { continue }
            let neighborURL = entries[neighborIndex].url
            let key = ("preview:" + neighborURL.path) as NSString
            if PreviewImageCache.shared.object(forKey: key) != nil { continue }
            Task.detached(priority: .utility) {
                guard let loaded = FigImageLoader.loadDownsampled(url: neighborURL, maxPixel: 4096) else { return }
                let cost = Int(max(1, loaded.size.width * loaded.size.height * 4))
                PreviewImageCache.shared.setObject(loaded, forKey: key, cost: cost)
            }
        }
    }

    private func setZoom(_ newZoom: CGFloat) {
        zoom = min(6, max(0.25, newZoom))
        offset = clampOffset(offset, zoom: zoom)
    }

    private func rotate(by delta: Int) {
        rotationDegrees = ((rotationDegrees + delta) % 360 + 360) % 360
        offset = .zero
        offset = clampOffset(.zero, zoom: zoom)
        dragStartOffset = nil
    }

    private func rotatedSize(_ size: CGSize, degrees: Int) -> CGSize {
        let normalized = ((degrees % 360) + 360) % 360
        if normalized == 90 || normalized == 270 {
            return CGSize(width: size.height, height: size.width)
        }
        return size
    }

    private func updateViewport(_ size: CGSize) {
        viewportSize = size
        offset = clampOffset(offset, zoom: zoom)
    }

    private func dragGesture(viewport: CGSize, image: NSImage) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                if dragStartOffset == nil { dragStartOffset = offset }
                let start = dragStartOffset ?? .zero
                let proposed = CGSize(
                    width: start.width + value.translation.width,
                    height: start.height + value.translation.height
                )
                offset = clampOffset(proposed, zoom: zoom, viewport: viewport, image: image)
            }
            .onEnded { _ in
                dragStartOffset = nil
            }
    }

    private func clampOffset(_ proposed: CGSize, zoom: CGFloat? = nil, viewport: CGSize? = nil, image: NSImage? = nil) -> CGSize {
        let z = zoom ?? self.zoom
        let vp = viewport ?? viewportSize
        guard let img = image ?? self.image, vp.width > 0, vp.height > 0, img.size.width > 0, img.size.height > 0 else {
            return .zero
        }
        let rotated = rotatedSize(img.size, degrees: rotationDegrees)
        let fit = min(vp.width / max(rotated.width, 1), vp.height / max(rotated.height, 1))
        let displayWidth = rotated.width * fit * z
        let displayHeight = rotated.height * fit * z
        let maxX = max(0, (displayWidth - vp.width) / 2)
        let maxY = max(0, (displayHeight - vp.height) / 2)
        return CGSize(
            width: min(max(proposed.width, -maxX), maxX),
            height: min(max(proposed.height, -maxY), maxY)
        )
    }
}

// MARK: - 图片预览键盘事件（← / → 切换上一张/下一张）

private struct ImagePreviewKeyMonitor: NSViewRepresentable {
    let onPrevious: () -> Void
    let onNext: () -> Void

    func makeNSView(context: Context) -> ImagePreviewKeyMonitorView {
        let view = ImagePreviewKeyMonitorView()
        view.onPrevious = onPrevious
        view.onNext = onNext
        return view
    }

    func updateNSView(_ nsView: ImagePreviewKeyMonitorView, context: Context) {
        nsView.onPrevious = onPrevious
        nsView.onNext = onNext
    }
}

final class ImagePreviewKeyMonitorView: NSView {
    var onPrevious: (() -> Void)?
    var onNext: (() -> Void)?
    private var monitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeMonitor()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return event }
            // 仅处理纯方向键（不带 Command/Option/Control 等修饰键）
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if modifiers.isEmpty {
                switch event.keyCode {
                case 123: // ←
                    self.onPrevious?()
                    return nil
                case 124: // →
                    self.onNext?()
                    return nil
                default:
                    break
                }
            }
            return event
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { removeMonitor() }
        super.viewWillMove(toWindow: newWindow)
    }

    deinit {
        removeMonitor()
    }

    private func removeMonitor() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}

// MARK: - 语音/视频播放（独立可缩放窗口）

private struct AudioPlayerWindowView: View {
    let url: URL
    let onToggleZoom: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("语音播放").font(.headline)
                Spacer()
                Button {
                    onToggleZoom()
                } label: {
                    Label("最大化/还原", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                .labelStyle(.titleAndIcon)
                .help("最大化 / 还原窗口")
                Button("关闭") { onClose() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Divider()
            InlineVideoPlayerView(url: url, autoplay: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
        }
        .frame(minWidth: 420, minHeight: 240)
    }
}

private struct VideoPlayerWindowView: View {
    let url: URL
    let onToggleZoom: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("视频播放").font(.headline)
                Spacer()
                Button {
                    onToggleZoom()
                } label: {
                    Label("最大化/还原", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                .labelStyle(.titleAndIcon)
                .help("最大化 / 还原窗口（也可使用窗口左上角绿色按钮）")
                Button("关闭") { onClose() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Divider()
            InlineVideoPlayerView(url: url, autoplay: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
        }
        .frame(minWidth: 480, minHeight: 320)
    }
}

/// 用 AppKit AVPlayerView 替代 SwiftUI 的 VideoPlayer（_AVKit_SwiftUI 在部分 macOS 版本上初始化泛型元数据会导致崩溃）。
struct InlineVideoPlayerView: NSViewRepresentable {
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
