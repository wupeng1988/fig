import AppKit
import SwiftUI

/// 防止窗口显示时自动把输入焦点放到顶部搜索框（macOS 默认会聚焦第一个 TextField）。
struct WindowFocusResetter: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { FocusResetView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

private final class FocusResetView: NSView {
    private var didSchedule = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        window.initialFirstResponder = nil
        guard !didSchedule else { return }
        didSchedule = true
        // SwiftUI 可能在窗口显示后稍晚才设置第一响应者，多做几次延迟清理
        for delay in [0.05, 0.25, 0.6] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak window] in
                guard let window, let textView = window.firstResponder as? NSTextView, textView.isFieldEditor else { return }
                window.makeFirstResponder(nil)
            }
        }
    }
}
