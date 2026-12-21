import AppKit
import FigCore
import FigExport
import SwiftUI

struct ExportSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var format: ExportFormat = .html
    @State private var messagesPerPage: Int = 100
    @State private var pageBreakMode: HTMLPageBreakMode = .messageCount
    @State private var exportTitle: String = ""
    @State private var includeMedia = true
    @State private var includeImages = true
    @State private var includeVoice = true
    @State private var includeVideos = true
    @State private var includeFiles = true
    @State private var embedImages = false
    @State private var inlineAssets = false
    @State private var filterByDate = false
    @State private var startDate = Calendar.current.date(byAdding: .month, value: -1, to: Date()) ?? Date()
    @State private var endDate = Date()
    @State private var revealInFinder = true
    @State private var outputPath: String = ""

    private var selectedConversations: [Conversation] {
        if model.selectedConversationIDs.isEmpty {
            if let c = model.selectedConversation { return [c] }
            return []
        }
        return model.conversations.filter { model.selectedConversationIDs.contains($0.id) }
    }

    private var startTimestamp: Int64? {
        guard format == .html, filterByDate else { return nil }
        let cal = Calendar.current
        let earlier = min(startDate, endDate)
        return Int64(cal.startOfDay(for: earlier).timeIntervalSince1970)
    }

    private var endTimestamp: Int64? {
        guard format == .html, filterByDate else { return nil }
        let cal = Calendar.current
        let later = max(startDate, endDate)
        let dayStart = cal.startOfDay(for: later)
        let next = cal.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(86_400)
        return Int64(next.timeIntervalSince1970) - 1
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("导出聊天记录").font(.title2).fontWeight(.semibold)
            Text("将导出 \(selectedConversations.count) 个会话：\(selectedConversations.map(\.displayName).prefix(4).joined(separator: "、"))\(selectedConversations.count > 4 ? " 等" : "")")
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("导出格式", selection: $format) {
                ForEach(ExportFormat.allCases, id: \.self) { f in
                    Text(f.displayName).tag(f)
                }
            }

            if format == .html {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Text("分页方式")
                        Picker("分页方式", selection: $pageBreakMode) {
                            ForEach(HTMLPageBreakMode.allCases, id: \.self) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 140)
                        Spacer()
                    }
                    HStack {
                        Text(pageBreakMode == .messageCount ? "每页消息条数" : (pageBreakMode == .day ? "每天最多消息条数" : "每月最多消息条数"))
                        TextField("100", value: $messagesPerPage, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 70)
                        Text("条（单条消息不拆分）").foregroundStyle(.secondary)
                    }
                    .font(.callout)

                    HStack {
                        Text("导出标题")
                        TextField("微信聊天记录导出", text: $exportTitle)
                            .textFieldStyle(.roundedBorder)
                    }
                    .font(.callout)

                    Toggle("包含媒体与文件", isOn: $includeMedia)
                    if includeMedia {
                        HStack(spacing: 14) {
                            Toggle("图片", isOn: $includeImages)
                            Toggle("语音", isOn: $includeVoice)
                            Toggle("视频", isOn: $includeVideos)
                            Toggle("文件", isOn: $includeFiles)
                        }
                        .toggleStyle(.checkbox)
                        .font(.callout)
                        .padding(.leading, 18)
                        Toggle("图片内嵌到 HTML（默认外置到 media/ 并按内容去重，体积更小）", isOn: $embedImages)
                            .disabled(!includeImages)
                            .font(.callout)
                    }
                    Toggle("内联样式与脚本（便于把单个 HTML 拷走独立打开；全导出搜索不可用）", isOn: $inlineAssets)
                        .font(.callout)

                    Toggle("按日期范围筛选消息", isOn: $filterByDate)
                        .font(.callout)
                    if filterByDate {
                        HStack(spacing: 8) {
                            DatePicker("从", selection: $startDate, displayedComponents: .date)
                                .labelsHidden()
                            Text("至")
                            DatePicker("至", selection: $endDate, displayedComponents: .date)
                                .labelsHidden()
                            Text("（按本地日期，含首尾两天）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.leading, 18)
                    }
                }
                .padding(10)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                Text(format == .txt ? "每个会话导出为 chat.txt。" : "每个会话导出为 chat.json。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("输出目录").font(.callout)
                HStack {
                    TextField("选择输出目录", text: $outputPath)
                        .textFieldStyle(.roundedBorder)
                    Button("选择…") { chooseDirectory() }
                }
            }

            Toggle("导出完成后在 Finder 中打开输出目录", isOn: $revealInFinder)
                .font(.callout)

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button {
                    let url = URL(fileURLWithPath: (outputPath as NSString).expandingTildeInPath, isDirectory: true)
                    let trimmedTitle = exportTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    model.exportSelected(
                        format: format,
                        messagesPerPage: max(1, messagesPerPage),
                        outputDirectory: url,
                        includeMedia: includeMedia,
                        embedImages: embedImages,
                        includeImages: includeImages,
                        includeVoice: includeVoice,
                        includeVideos: includeVideos,
                        includeFiles: includeFiles,
                        inlineAssets: inlineAssets,
                        pageBreakMode: pageBreakMode,
                        exportTitle: trimmedTitle.isEmpty ? nil : trimmedTitle,
                        startTimestamp: startTimestamp,
                        endTimestamp: endTimestamp,
                        revealInFinder: revealInFinder
                    )
                    dismiss()
                } label: {
                    Label("开始导出", systemImage: "square.and.arrow.up")
                }
                .labelStyle(.titleAndIcon)
                .buttonStyle(.borderedProminent)
                .disabled(selectedConversations.isEmpty || outputPath.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 600)
        .onAppear {
            messagesPerPage = model.exportMessagesPerPage
            if outputPath.isEmpty {
                let f = DateFormatter()
                f.dateFormat = "yyyyMMdd-HHmmss"
                outputPath = NSHomeDirectory() + "/Downloads/fig-export-" + f.string(from: Date())
            }
        }
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "选择输出目录"
        if panel.runModal() == .OK, let url = panel.url {
            outputPath = url.path
        }
    }
}
