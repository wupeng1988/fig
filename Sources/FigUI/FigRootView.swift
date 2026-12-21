import FigCore
import FigSync
import SwiftUI

public struct FigRootView: View {
    @StateObject private var model = AppModel()
    @State private var showSettings = false
    @State private var showExport = false
    @State private var showAttachments = false

    public init() {}

    public var body: some View {
        Group {
            if model.needsPassword {
                UnlockView()
            } else {
                mainView
            }
        }
        .environmentObject(model)
        .frame(minWidth: 1000, minHeight: 640)
        .background(WindowFocusResetter())
        .task { await model.bootstrap() }
        .sheet(isPresented: $showSettings) {
            SettingsView().environmentObject(model)
        }
        .sheet(isPresented: $showExport) {
            ExportSheet().environmentObject(model)
        }
        .sheet(isPresented: $showAttachments) {
            AttachmentBrowserView().environmentObject(model)
        }
        .sheet(isPresented: $model.showOnboarding) {
            OnboardingView()
                .environmentObject(model)
        }
        .alert("提示", isPresented: $model.showAlert) {
            Button("好", role: .cancel) {}
        } message: {
            Text(model.alertMessage)
        }
    }

    private var mainView: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 320, ideal: 360, max: 420)
        } detail: {
            if let unavailable = model.storageUnavailableMessage {
                StorageUnavailableView(message: unavailable)
            } else if let conversation = model.selectedConversation {
                detail(for: conversation)
            } else {
                ContentUnavailableView(
                    "选择一个会话",
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text(model.conversations.isEmpty ? "点击左侧「同步」从电脑微信增量同步聊天记录。" : "在左侧列表中选择一个会话查看消息。")
                )
            }
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            sidebarHeader
            Divider()
            if let unavailable = model.storageUnavailableMessage {
                VStack(spacing: 12) {
                    Image(systemName: "externaldrive.badge.exclamationmark").font(.largeTitle).foregroundStyle(.orange)
                    Text(unavailable).multilineTextAlignment(.center).foregroundStyle(.secondary)
                    Button {
                        showSettings = true
                    } label: {
                        Label("打开设置", systemImage: "gearshape")
                    }
                    .labelStyle(.titleAndIcon)
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.showSearchResults {
                searchResultsList
            } else {
                conversationList
            }
            Divider()
            sidebarFooter
        }
    }

    private var sidebarHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Picker("账号", selection: $model.selectedAccountID) {
                    ForEach(model.accounts, id: \.accountID) { account in
                        Text(model.accountDisplayName(account))
                            .tag(account.accountID)
                            .help(account.accountID)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)
                .disabled(model.isBusy || model.isBackingUp)
                .onChange(of: model.selectedAccountID) { _, _ in
                    model.accountChanged()
                }
                Button {
                    showSettings = true
                } label: {
                    Label("设置", systemImage: "gearshape.fill")
                }
                .labelStyle(.titleAndIcon)
                .help("设置")
            }
            HStack(spacing: 8) {
                Button {
                    model.syncCurrentAccount()
                } label: {
                    Label("同步", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .labelStyle(.titleAndIcon)
                .disabled(model.isBusy || model.isBackingUp || model.storageUnavailableMessage != nil)

                Button {
                    model.clearSelection()
                } label: {
                    Label("清空选择", systemImage: "xmark.circle")
                }
                .labelStyle(.titleAndIcon)
                .disabled(model.selectedConversationIDs.isEmpty)
            }
            if model.isBusy {
                syncProgressSection
            }
            TextField("筛选会话（名称 / 摘要）", text: $model.filterText)
                .textFieldStyle(.roundedBorder)
            HStack(spacing: 6) {
                TextField("搜索聊天记录…", text: $model.searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        model.searchInCurrentConversation = false
                        model.performSearch()
                    }
                Button {
                    model.searchInCurrentConversation = false
                    model.performSearch()
                } label: {
                    Label("搜索", systemImage: "magnifyingglass")
                }
                .labelStyle(.titleAndIcon)
                Picker("类型", selection: $model.searchCategory) {
                    Text("全部").tag("all")
                    Text("文本").tag("text")
                    Text("图片").tag("image")
                    Text("语音").tag("voice")
                    Text("视频").tag("video")
                    Text("文件").tag("file")
                    Text("链接").tag("link")
                    Text("卡片").tag("card")
                    Text("系统").tag("system")
                }
                .labelsHidden()
                .frame(width: 70)
            }
        }
        .padding(12)
    }

    private var emptyConversationListTitle: String {
        if model.showingOfficialGroup {
            return model.officialConversations.isEmpty ? "暂无公众号/服务号会话" : "没有匹配的会话"
        }
        if model.showingWeComGroup {
            return model.weComConversations.isEmpty ? "暂无企业微信用户会话" : "没有匹配的会话"
        }
        return model.conversations.isEmpty ? "暂无会话" : "没有匹配的会话"
    }

    private var conversationList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if model.showingOfficialGroup {
                    HStack(spacing: 8) {
                        Button {
                            model.leaveOfficialGroup()
                        } label: {
                            Label("返回", systemImage: "chevron.left")
                        }
                        .labelStyle(.titleAndIcon)
                        .buttonStyle(.link)
                        Text("公众号/服务号消息")
                            .font(.callout)
                            .fontWeight(.semibold)
                        Spacer()
                        Text("\(model.filteredOfficialConversations.count) 个")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    Divider()
                } else if model.showingWeComGroup {
                    HStack(spacing: 8) {
                        Button {
                            model.leaveWeComGroup()
                        } label: {
                            Label("返回", systemImage: "chevron.left")
                        }
                        .labelStyle(.titleAndIcon)
                        .buttonStyle(.link)
                        Text("企业微信用户")
                            .font(.callout)
                            .fontWeight(.semibold)
                        Spacer()
                        Text("\(model.filteredWeComConversations.count) 个")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    Divider()
                } else {
                    if model.shouldShowWeComGroupEntry {
                        WeComGroupRow(
                            count: model.filteredWeComConversations.count,
                            latest: model.weComConversations.first,
                            onSelect: { model.enterWeComGroup() }
                        )
                        Divider()
                    }
                    if model.shouldShowOfficialGroupEntry {
                        OfficialGroupRow(
                            count: model.filteredOfficialConversations.count,
                            latest: model.officialConversations.first,
                            onSelect: { model.enterOfficialGroup() }
                        )
                        Divider()
                    }
                }

                if model.filteredConversations.isEmpty {
                    VStack(spacing: 8) {
                        Text(emptyConversationListTitle)
                            .foregroundStyle(.secondary)
                        if model.showingOfficialGroup && model.officialConversations.isEmpty {
                            Text("如未同步公众号/服务号，可在设置中开启「同步公众号 / 服务号等非普通会话」。")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .multilineTextAlignment(.center)
                        } else if model.showingWeComGroup && model.weComConversations.isEmpty {
                            Text("如未同步企业微信用户会话，可在设置中开启「同步企业微信用户会话」。")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .multilineTextAlignment(.center)
                        } else if !model.showingOfficialGroup && !model.showingWeComGroup && model.conversations.isEmpty {
                            Text("首次使用请点击「同步」。若为外部存储，请确认硬盘已连接。")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .multilineTextAlignment(.center)
                        }
                    }
                    .padding(24)
                } else {
                    ForEach(model.filteredConversations, id: \.id) { conv in
                        ConversationRow(
                            conversation: conv,
                            isSelected: model.selectedConversationID == conv.id,
                            isChecked: model.selectedConversationIDs.contains(conv.id),
                            onSelect: { model.selectConversation(conv.id) },
                            onToggleCheck: { model.toggleSelection(conv.id) }
                        )
                        Divider()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var searchResultsList: some View {
        VStack(spacing: 0) {
            HStack {
                Text("搜索结果：\(model.searchResults.count) 条")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("返回会话列表") {
                    model.showSearchResults = false
                }
                .buttonStyle(.link)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    if model.searchResults.isEmpty {
                        Text("没有找到匹配的消息").foregroundStyle(.secondary).padding(24)
                    }
                    ForEach(Array(model.searchResults.enumerated()), id: \.offset) { _, hit in
                        Button {
                            model.jumpToSearchHit(hit)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(hit.conversationName).font(.callout).fontWeight(.medium)
                                    Spacer()
                                    Text(FigFormat.shortTime(hit.createTime)).font(.caption2).foregroundStyle(.tertiary)
                                }
                                Text(hit.snippet).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Divider()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var syncProgressSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let p = model.syncProgress, let fraction = p.overallProgress {
                ProgressView(value: min(1, max(0, fraction)), total: 1)
                    .progressViewStyle(.linear)
                HStack(spacing: 8) {
                    Text(model.busyMessage.isEmpty ? "同步中…" : model.busyMessage)
                        .font(.caption)
                        .lineLimit(1)
                    Spacer()
                    Text("\(Int((fraction * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if model.isSyncing {
                        Button("取消同步") { model.cancelSync() }
                            .buttonStyle(.link)
                            .font(.caption)
                    }
                }
                let detail = progressDetailText(p)
                if !detail.isEmpty {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(model.busyMessage.isEmpty ? "处理中…" : model.busyMessage)
                        .font(.caption)
                        .lineLimit(1)
                    Spacer()
                    if model.isSyncing {
                        Button("取消同步") { model.cancelSync() }
                            .buttonStyle(.link)
                            .font(.caption)
                    }
                }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))
    }

    private func progressDetailText(_ p: SyncProgress) -> String {
        if p.conversationTotal > 0 && (p.phase == "sync" || p.phase == "done") {
            var parts = ["会话 \(p.conversationIndex)/\(p.conversationTotal)"]
            if p.itemTotal > 0 { parts.append("当前消息 \(p.itemIndex)/\(p.itemTotal)") }
            parts.append("已处理消息 \(p.messagesProcessed)")
            if p.attachmentsStored > 0 { parts.append("附件 \(p.attachmentsStored)") }
            if p.attachmentsMissing > 0 { parts.append("缺失 \(p.attachmentsMissing)") }
            return parts.joined(separator: " · ")
        }
        if p.itemTotal > 0 {
            return "进度 \(p.itemIndex)/\(p.itemTotal)"
        }
        return ""
    }

    private var sidebarFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.isBackingUp {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(model.backupProgressText.isEmpty ? "云盘备份中…" : model.backupProgressText)
                        .font(.caption)
                        .lineLimit(1)
                }
            }
            HStack(spacing: 8) {
                Text("已选 \(model.selectedConversationIDs.count) 个会话")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    showAttachments = true
                } label: {
                    Label("附件", systemImage: "paperclip")
                }
                .labelStyle(.titleAndIcon)
                .disabled(model.store == nil)
                Button {
                    showExport = true
                } label: {
                    Label("导出选中", systemImage: "square.and.arrow.up")
                }
                .labelStyle(.titleAndIcon)
                .buttonStyle(.borderedProminent)
                .disabled(model.store == nil || (model.selectedConversationIDs.isEmpty && model.selectedConversationID == nil))
            }
            DisclosureGroup("日志（\(model.logLines.count)）") {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(model.logLines.suffix(120).enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 10, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(6)
                }
                .frame(height: 120)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .font(.caption)
        }
        .padding(10)
    }

    // MARK: - Detail

    private func detail(for conversation: Conversation) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 10) {
                    AvatarView(username: conversation.username, name: conversation.displayName, size: 36, avatarSha256: conversation.avatarSha256)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(conversation.displayName).font(.title3).fontWeight(.semibold)
                            if model.isGroupConversation(conversation) {
                                TagView(text: "群组", color: .blue)
                            }
                            if model.isOfficialAccount(conversation) {
                                TagView(text: "公众号", color: .orange)
                            }
                            if model.isWeComUser(conversation) {
                                TagView(text: "企业微信", color: .teal)
                            }
                        }
                        Text("\(conversation.username) · 已加载 \(model.messages.count) 条")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    HStack(spacing: 8) {
                        TextField("搜索当前会话…", text: $model.searchQuery)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 170)
                            .onSubmit {
                                model.searchInCurrentConversation = true
                                model.performSearch()
                            }
                        Button {
                            model.searchInCurrentConversation = true
                            model.performSearch()
                        } label: {
                            Label("搜索", systemImage: "magnifyingglass")
                        }
                        .labelStyle(.titleAndIcon)
                        Button {
                            showAttachments = true
                        } label: {
                            Label("附件", systemImage: "paperclip")
                        }
                        .labelStyle(.titleAndIcon)
                        Button {
                            showExport = true
                        } label: {
                            Label("导出", systemImage: "square.and.arrow.up")
                        }
                        .labelStyle(.titleAndIcon)
                        Button {
                            model.refreshCurrentConversation()
                        } label: {
                            Label("刷新", systemImage: "arrow.clockwise")
                        }
                        .labelStyle(.titleAndIcon)
                    }
                }
            }
            .padding(12)
            Divider()
            if model.messages.isEmpty {
                ContentUnavailableView("暂无消息", systemImage: "tray", description: Text("该会话还没有同步到消息，或消息为空。"))
            } else {
                messageList
            }
        }
    }

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if model.hasMoreOlder {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("加载更早消息…").font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .onAppear { model.loadOlderMessages() }
                    }
                    ForEach(Array(model.messages.enumerated()), id: \.element.id) { index, message in
                        if index == 0 || !FigFormat.isSameDay(model.messages[index - 1].createTime, message.createTime) {
                            Text(FigFormat.dayLabel(message.createTime))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(Color.secondary.opacity(0.12)))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                        }
                        MessageBubbleView(message: message, conversation: model.selectedConversation ?? Conversation(id: 0, username: "", kind: "friend"))
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(14)
            }
            .onChange(of: model.selectedConversationID) { _, _ in
                DispatchQueue.main.async {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .onChange(of: model.messages.count) { _, _ in
                if model.scrollToMessageID == nil {
                    DispatchQueue.main.async {
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
            }
            .onChange(of: model.scrollToMessageID) { _, newValue in
                guard let id = newValue else { return }
                DispatchQueue.main.async {
                    withAnimation { proxy.scrollTo(id, anchor: .center) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        model.scrollToMessageID = nil
                    }
                }
            }
        }
    }
}

struct ConversationRow: View {
    let conversation: Conversation
    let isSelected: Bool
    let isChecked: Bool
    let onSelect: () -> Void
    let onToggleCheck: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Button(action: onToggleCheck) {
                Image(systemName: isChecked ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isChecked ? Color.accentColor : Color.secondary)
                    .font(.system(size: 16))
            }
            .buttonStyle(.plain)
            .help("勾选以导出")
            AvatarView(username: conversation.username, name: conversation.displayName, size: 38, avatarSha256: conversation.avatarSha256)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(conversation.displayName)
                        .font(.callout)
                        .fontWeight(.medium)
                        .lineLimit(1)
                    if isGroup {
                        TagView(text: "群组", color: .blue)
                    }
                    if isOfficial {
                        TagView(text: "公众号", color: .orange)
                    }
                    if isWeCom {
                        TagView(text: "企业微信", color: .teal)
                    }
                    Spacer()
                    Text(FigFormat.shortTime(max(conversation.sortTimestamp, conversation.lastTimestamp)))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                Text(summaryText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
    }

    private var isGroup: Bool {
        conversation.kind == "group" || conversation.username.hasSuffix("@chatroom")
    }

    private var isOfficial: Bool {
        conversation.kind == "official" || conversation.username.hasPrefix("gh_")
    }

    private var isWeCom: Bool {
        conversation.kind == "openim" || conversation.username.contains("@openim")
    }

    private var summaryText: String {
        if !conversation.summary.isEmpty { return conversation.summary }
        if isOfficial && !conversation.included { return "未同步（可在设置中开启同步公众号/服务号）" }
        if isWeCom && !conversation.included { return "未同步（可在设置中开启同步企业微信用户会话）" }
        if isGroup { return "群聊" }
        return ""
    }
}

struct TagView: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.14)))
    }
}

struct OfficialGroupRow: View {
    let count: Int
    let latest: Conversation?
    let onSelect: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 9)
                    .fill(LinearGradient(colors: [Color.orange.opacity(0.85), Color.red.opacity(0.75)], startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "megaphone.fill")
                    .foregroundStyle(.white)
                    .font(.system(size: 17))
            }
            .frame(width: 38, height: 38)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("公众号/服务号消息")
                        .font(.callout)
                        .fontWeight(.medium)
                    Spacer()
                    if let latest {
                        Text(FigFormat.shortTime(max(latest.sortTimestamp, latest.lastTimestamp)))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                Text(count > 0 ? "\(count) 个会话" : "暂无会话")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
    }
}

struct WeComGroupRow: View {
    let count: Int
    let latest: Conversation?
    let onSelect: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 9)
                    .fill(LinearGradient(colors: [Color.teal.opacity(0.9), Color.blue.opacity(0.75)], startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "building.2.fill")
                    .foregroundStyle(.white)
                    .font(.system(size: 17))
            }
            .frame(width: 38, height: 38)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("企业微信用户")
                        .font(.callout)
                        .fontWeight(.medium)
                    Spacer()
                    if let latest {
                        Text(FigFormat.shortTime(max(latest.sortTimestamp, latest.lastTimestamp)))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                Text(count > 0 ? "\(count) 个会话" : "暂无会话")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
    }
}

struct StorageUnavailableView: View {
    let message: String
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "externaldrive.badge.exclamationmark").font(.system(size: 46)).foregroundStyle(.orange)
            Text("外部存储未连接").font(.title2).fontWeight(.semibold)
            Text(message).multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 520)
            Button("重试连接") { model.openSelectedAccount() }
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
