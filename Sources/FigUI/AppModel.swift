import AppKit
import Combine
import Foundation
import FigCloud
import FigCore
import FigExport
import FigSync
import FigWeChatSource

private final class SyncCancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func cancel() { lock.lock(); value = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

/// 一次搜索结果定位请求：点击左侧搜索结果后，让对应消息背景闪烁提示。
public struct MessageFlashRequest: Equatable, Sendable {
    public let messageID: Int64
    public let token: UUID

    public init(messageID: Int64, token: UUID = UUID()) {
        self.messageID = messageID
        self.token = token
    }
}

@MainActor
public final class AppModel: ObservableObject {
    public let paths = FigPaths()
    public private(set) var config: ConfigStore?
    public private(set) var wxCli: WxCliTool?
    public private(set) var store: ArchiveStore?
    private var sessionPasswords: [String: String] = [:]
    private var conversationsGeneration = 0
    private var messagesGeneration = 0
    private var searchGeneration = 0

    private func invalidateBackgroundLoads() {
        conversationsGeneration += 1
        messagesGeneration += 1
        searchGeneration += 1
    }

    // 账号
    @Published public var accounts: [AccountInfo] = []
    @Published public var selectedAccountID: String = ""
    @Published public var pendingPasswordAccountID: String?
    @Published public var needsPassword = false
    @Published public var storageUnavailableMessage: String?
    @Published public var passwordErrorMessage: String?

    // 会话与消息
    @Published public var conversations: [Conversation] = []
    @Published public var filterText: String = ""
    @Published public var showingOfficialGroup = false
    @Published public var selectedConversationID: Int64?
    @Published public var messages: [StoredMessage] = []
    @Published public var hasMoreOlder = false
    @Published public var selectedConversationIDs: Set<Int64> = []
    @Published public var scrollToMessageID: Int64?

    // 搜索
    @Published public var searchQuery = ""
    @Published public var searchInCurrentConversation = false
    @Published public var searchCategory = "all"
    @Published public var searchResults: [ArchiveStore.SearchHit] = []
    @Published public var showSearchResults = false
    @Published public var activeSearchHitMessageID: Int64?
    @Published public var flashRequest: MessageFlashRequest?

    // 任务状态
    @Published public var isBusy = false
    @Published public var isSyncing = false
    @Published public var busyMessage = ""
    @Published public var syncProgress: SyncProgress?
    @Published public var logLines: [String] = []
    @Published public var isBackingUp = false
    @Published public var backupProgressText = ""
    @Published public var cloudRecords: [CloudBackupRecord] = []

    // 弹窗
    @Published public var alertMessage = ""
    @Published public var showAlert = false

    // 设置镜像
    @Published public var syncOfficialAccounts = false
    @Published public var syncWeComUsers = true
    @Published public var autoBackupAfterSync = false
    @Published public var aliyunBackupEnabled = false
    @Published public var aliyunTokenValid = false
    @Published public var aliyunAccountName = ""
    @Published public var showAliyunLogin = false
    @Published public var aliyunQRCodeLink = ""
    @Published public var aliyunLoginStatus = ""
    private var aliyunLoginSession: AliyunQRLoginSession?
    private var aliyunCheckInFlight = false
    private var syncCancelToken: SyncCancelToken?
    @Published public var cloudBackupMode: BackupMode = .full
    @Published public var cloudRetentionCount = 7
    @Published public var cloudRemoteRoot = ConfigStore.defaultRemoteRoot
    @Published public var cloudTempDir = ""
    @Published public var exportPageSizeMB = 10
    @Published public var exportMessagesPerPage = 100
    @Published public var dataProtectionEnabled = false
    @Published public var voiceTranscriptionEnabled = true
    @Published public var imageOCREnabled = true
    @Published public var storageRootPath = ""
    @Published public var showOnboarding = false
    @Published public var diagnosticsText = ""
    @Published public var showDiagnostics = false
    @Published public var storageFreeText = ""

    public func isOfficialAccount(_ c: Conversation) -> Bool {
        c.kind == "official" || c.username.hasPrefix("gh_")
    }

    /// 企业微信联系人（微信与企微互通会话）。
    public func isWeComUser(_ c: Conversation) -> Bool {
        c.kind == "openim" || c.username.contains("@openim")
    }

    public func isGroupConversation(_ c: Conversation) -> Bool {
        c.kind == "group" || c.username.hasSuffix("@chatroom")
    }

    private func matchesFilter(_ c: Conversation, query lower: String) -> Bool {
        c.displayName.lowercased().contains(lower)
            || c.summary.lowercased().contains(lower)
            || c.username.lowercased().contains(lower)
            || c.remark.lowercased().contains(lower)
            || c.nickName.lowercased().contains(lower)
    }

    public var officialConversations: [Conversation] {
        conversations.filter { isOfficialAccount($0) }
    }

    public var filteredNormalConversations: [Conversation] {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return conversations.filter { c in
            !isOfficialAccount(c) && (q.isEmpty || matchesFilter(c, query: q))
        }
    }

    public var filteredOfficialConversations: [Conversation] {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return officialConversations.filter { c in
            q.isEmpty || matchesFilter(c, query: q)
                || "公众号/服务号消息".lowercased().contains(q)
        }
    }

    /// 当前侧栏显示的会话列表（普通会话或公众号组内会话）。
    public var filteredConversations: [Conversation] {
        showingOfficialGroup ? filteredOfficialConversations : filteredNormalConversations
    }

    public var shouldShowOfficialGroupEntry: Bool {
        guard !showingOfficialGroup, !officialConversations.isEmpty else { return false }
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return true }
        return !filteredOfficialConversations.isEmpty || "公众号/服务号消息".contains(q)
    }

    public func enterOfficialGroup() {
        showingOfficialGroup = true
    }

    public func leaveOfficialGroup() {
        showingOfficialGroup = false
    }

    public var selectedConversation: Conversation? {
        guard let id = selectedConversationID else { return nil }
        return conversations.first { $0.id == id }
    }

    public var currentAccountDirectory: URL? {
        guard let config, !selectedAccountID.isEmpty else { return nil }
        let root = config.storageRoot(for: selectedAccountID)
        return FigPaths.accountDirectory(root: root, accountID: selectedAccountID)
    }

    public init() {}

    // MARK: - Bootstrap

    public func bootstrap() async {
        do {
            config = try ConfigStore(paths: paths)
        } catch {
            presentError("无法初始化配置：\(error.localizedDescription)")
            return
        }
        wxCli = WxCliTool()
        loadSettings()
        refreshAccounts()
        if let last = config?.string(for: SettingsKey.lastSelectedAccount), accounts.contains(where: { $0.accountID == last }) {
            selectedAccountID = last
        } else if let first = accounts.first {
            selectedAccountID = first.accountID
        }
        if !selectedAccountID.isEmpty {
            openSelectedAccount()
        }
        updateStorageInfo()
        if let config, !config.bool(for: SettingsKey.onboardingCompleted, default: false) {
            showOnboarding = true
        }
        clearInitialSearchFocus(after: 0.15)
    }

    /// 避免窗口显示后输入焦点自动落在顶部搜索框。
    public func clearInitialSearchFocus(after delay: TimeInterval = 0) {
        let clear = {
            guard let window = NSApp.keyWindow ?? NSApp.windows.first(where: { $0.isVisible }) else { return }
            window.initialFirstResponder = nil
            if let textView = window.firstResponder as? NSTextView, textView.isFieldEditor {
                window.makeFirstResponder(nil)
            }
        }
        if delay <= 0 {
            DispatchQueue.main.async(execute: clear)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: clear)
        }
    }

    public func completeOnboarding() {
        try? config?.setBool(true, for: SettingsKey.onboardingCompleted)
        showOnboarding = false
        clearInitialSearchFocus(after: 0.25)
    }

    public func updateStorageInfo() {
        guard let config else { return }
        let root = config.storageRoot
        let url = root.path.isEmpty ? URL(fileURLWithPath: "/") : root
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: url.path),
           let free = attrs[.systemFreeSize] as? NSNumber,
           let total = attrs[.systemSize] as? NSNumber {
            storageFreeText = "可用 \(FigFormat.bytes(free.int64Value)) / 总计 \(FigFormat.bytes(total.int64Value))"
        } else {
            storageFreeText = ""
        }
    }

    public func runDiagnostics() {
        let paths = self.paths
        let accountID = self.selectedAccountID
        let storageRoot = config?.storageRoot ?? paths.defaultDataRoot
        let wx = wxCli
        let hasStore = store != nil
        let storeDB = store?.db
        Task.detached(priority: .userInitiated) { [weak self] in
            var lines: [String] = []
            lines.append("fig 诊断报告 \(FigFormat.time(Int64(Date().timeIntervalSince1970)))")
            lines.append("")
            let fm = FileManager.default
            let wechatRoot = WeChatAccountLocator.weChatFilesRoot()
            lines.append("[微信数据]")
            lines.append("目录：\(wechatRoot.path)")
            lines.append(fm.fileExists(atPath: wechatRoot.path) ? "状态：存在" : "状态：未找到")
            let accounts = WeChatAccountLocator.locateAccounts()
            lines.append("发现账号：\(accounts.count) 个" + (accounts.isEmpty ? "" : "（" + accounts.map(\.accountID).joined(separator: ", ") + "）"))
            lines.append("")
            lines.append("[当前账号/存储]")
            lines.append("账号：\(accountID.isEmpty ? "未选择" : accountID)")
            let accountDir = FigPaths.accountDirectory(root: storageRoot, accountID: accountID.isEmpty ? "_" : accountID)
            lines.append("数据目录：\(accountDir.path)")
            let dbURL = FigPaths.databaseURL(accountDirectory: accountDir)
            lines.append("fig.db：" + (fm.fileExists(atPath: dbURL.path) ? (AccountEncryption.isEncrypted(databaseURL: dbURL) ? "存在（已加密）" : "存在（明文）") : "不存在（尚未同步）"))
            if let attrs = try? fm.attributesOfFileSystem(forPath: storageRoot.path),
               let free = attrs[.systemFreeSize] as? NSNumber, let total = attrs[.systemSize] as? NSNumber {
                lines.append("磁盘：可用 \(FigFormat.bytes(free.int64Value)) / 总计 \(FigFormat.bytes(total.int64Value))")
            }
            lines.append("")
            lines.append("[运行工具]")
            if let wx {
                lines.append("wx-cli：\(wx.executable.path)")
                let status = wx.status()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "无输出"
                lines.append("wx-cli status：" + status.replacingOccurrences(of: "\n", with: " | "))
            } else {
                lines.append("wx-cli：未找到")
            }
            let bundledFF = Bundle.main.resourceURL?.appendingPathComponent("ffmpeg").path
            if let bundledFF, fm.isExecutableFile(atPath: bundledFF) {
                lines.append("ffmpeg（内置）：\(bundledFF)")
            } else if let ff = ProcessRunner.augmentedEnvironment()["FFMPEG_PATH"], !ff.isEmpty {
                lines.append("ffmpeg（系统）：\(ff)")
            } else {
                lines.append("ffmpeg：未找到")
            }
            let whisper = VoiceTranscriptionService.locateTool()
            lines.append("语音转文字：\(whisper.ready ? "就绪" : "未配置") · \(whisper.detail)")
            lines.append("阿里云盘 helper：\(AliyunDriveClient.locateDefault() == nil ? "未就绪（需 Python + aligo）" : "就绪")")
            lines.append("")
            lines.append("[数据库]")
            if hasStore, let storeDB {
                if let row = try? storeDB.queryOne("PRAGMA quick_check") {
                    lines.append("quick_check：\(row.stringValue(0))")
                }
                if let conv = try? storeDB.queryOne("SELECT COUNT(*) FROM conversation")?.int64(0) {
                    lines.append("会话数：\(conv)")
                }
                if let msgs = try? storeDB.queryOne("SELECT COUNT(*) FROM message")?.int64(0) {
                    lines.append("消息数：\(msgs)")
                }
                if let missing = try? storeDB.queryOne("SELECT COUNT(*) FROM attachment WHERE status='missing'")?.int64(0) {
                    lines.append("缺失附件：\(missing)")
                }
            } else {
                lines.append("数据库尚未打开（未解锁或不可用）")
            }
            let report = lines.joined(separator: "\n")
            await MainActor.run { [weak self] in
                self?.diagnosticsText = report
                self?.showDiagnostics = true
            }
        }
    }

    public func flushCloudDeleteQueueIfPossible() {
        guard aliyunBackupEnabled, let cloud = AliyunDriveClient.locateDefault() else { return }
        let paths = self.paths
        Task.detached(priority: .utility) {
            guard let bgConfig = try? ConfigStore(paths: paths) else { return }
            defer { bgConfig.db.close() }
            let service = BackupService(config: bgConfig)
            for account in bgConfig.accounts() {
                _ = service.flushDeleteQueue(accountID: account.accountID, cloud: cloud)
            }
        }
    }

    private func loadSettings() {
        guard let config else { return }
        syncOfficialAccounts = config.bool(for: SettingsKey.syncOfficialAccounts, default: false)
        syncWeComUsers = config.bool(for: SettingsKey.syncWeComUsers, default: true)
        autoBackupAfterSync = config.bool(for: SettingsKey.autoBackupAfterSync, default: false)
        aliyunBackupEnabled = config.bool(for: SettingsKey.aliyunBackupEnabled, default: false)
        aliyunTokenValid = false
        aliyunAccountName = ""
        cloudBackupMode = BackupMode(rawValue: config.string(for: SettingsKey.cloudBackupMode) ?? "full") ?? .full
        cloudRetentionCount = max(1, config.int(for: SettingsKey.cloudRetentionCount, default: 7))
        cloudRemoteRoot = config.string(for: SettingsKey.cloudRemoteRoot).flatMap { $0.isEmpty ? nil : $0 } ?? ConfigStore.defaultRemoteRoot
        cloudTempDir = config.string(for: SettingsKey.cloudTempDir) ?? ""
        exportPageSizeMB = max(1, config.int(for: SettingsKey.exportPageSizeMB, default: 10))
        exportMessagesPerPage = max(1, config.int(for: SettingsKey.exportMessagesPerPage, default: 100))
        dataProtectionEnabled = config.bool(for: SettingsKey.dataProtectionEnabled, default: false)
        voiceTranscriptionEnabled = config.bool(for: SettingsKey.voiceTranscriptionEnabled, default: true)
        imageOCREnabled = config.bool(for: SettingsKey.imageOCREnabled, default: true)
        storageRootPath = config.storageRoot.path
        cloudRecords = config.cloudBackupRecords()
    }

    public func refreshAccounts() {
        guard let config else { return }
        let discovered = WeChatAccountLocator.locateAccounts().map(\.accountID)
        var ids = Set(config.accounts().map(\.accountID))
        for id in discovered {
            ids.insert(id)
            if config.account(id) == nil {
                try? config.upsertAccount(AccountInfo(accountID: id, displayName: id))
            }
        }
        for id in ids {
            if let nickname = resolveSelfNickname(accountID: id), !nickname.isEmpty {
                try? config.updateAccountDisplayName(accountID: id, displayName: nickname)
            }
        }
        accounts = ids.sorted().map { id in
            config.account(id) ?? AccountInfo(accountID: id, displayName: id)
        }
    }

    public func accountDisplayName(_ account: AccountInfo) -> String {
        let name = account.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty && name != account.accountID { return name }
        return account.accountID
    }

    /// 从 fig.db 或解密后的 contact.db 查询当前账号自己的昵称。
    private func resolveSelfNickname(accountID: String) -> String? {
        let selfUsername = WeChatAccountLocator.selfUsername(accountID: accountID)
        guard !selfUsername.isEmpty else { return nil }

        func queryFigDB(_ db: SQLiteDatabase) -> String? {
            guard let row = try? db.queryOne(
                "SELECT remark, nick_name, display_name FROM contact WHERE username = ?",
                [.text(selfUsername)]
            ) else { return nil }
            for idx in 0..<3 {
                if let v = row.string(idx)?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty, v != selfUsername {
                    return v
                }
            }
            return nil
        }
        func queryWeChatContactDB(_ url: URL) -> String? {
            WeChatAccountLocator.selfNickname(accountID: accountID, contactDBURL: url)
        }

        if selectedAccountID == accountID, let store, let name = queryFigDB(store.db) { return name }
        let cacheContact = WeChatAccountLocator.decryptedCacheRoot(accountID: accountID)
            .appendingPathComponent("contact/contact.db")
        if let name = queryWeChatContactDB(cacheContact) { return name }
        if let config, let account = config.account(accountID) {
            let root = config.storageRoot(for: accountID)
            let figDB = FigPaths.databaseURL(accountDirectory: FigPaths.accountDirectory(root: root, accountID: accountID))
            if FileManager.default.fileExists(atPath: figDB.path),
               !AccountEncryption.isEncrypted(databaseURL: figDB),
               let db = try? SQLiteDatabase(path: figDB, readOnly: true, create: false) {
                defer { db.close() }
                if let name = queryFigDB(db) { return name }
            }
        }
        if let account = WeChatAccountLocator.account(accountID: accountID) {
            if let name = queryWeChatContactDB(account.dbStorageDirectory.appendingPathComponent("contact/contact.db")) { return name }
        }

        // 跨账号回退：其他账号的联系人里可能存有该 wxid 的昵称（仅取 nick_name，不用 remark）
        func queryNickOnlyFig(_ db: SQLiteDatabase) -> String? {
            guard let row = try? db.queryOne(
                "SELECT nick_name FROM contact WHERE username = ?",
                [.text(selfUsername)]
            ) else { return nil }
            let v = row.string(0)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return (!v.isEmpty && v != selfUsername) ? v : nil
        }
        if let store, let name = queryNickOnlyFig(store.db) { return name }
        let fm = FileManager.default
        let cachesRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/wx-cli", isDirectory: true)
        if let dirs = try? fm.contentsOfDirectory(at: cachesRoot, includingPropertiesForKeys: nil) {
            for dir in dirs {
                let contactURL = dir.appendingPathComponent("db_storage/contact/contact.db")
                if let name = WeChatAccountLocator.nicknameFromContactDB(contactDBURL: contactURL, username: selfUsername) {
                    return name
                }
            }
        }
        if let config {
            for other in config.accounts() where other.accountID != accountID {
                let root = config.storageRoot(for: other.accountID)
                let figDB = FigPaths.databaseURL(accountDirectory: FigPaths.accountDirectory(root: root, accountID: other.accountID))
                if FileManager.default.fileExists(atPath: figDB.path),
                   !AccountEncryption.isEncrypted(databaseURL: figDB),
                   let db = try? SQLiteDatabase(path: figDB, readOnly: true, create: false) {
                    defer { db.close() }
                    if let name = queryNickOnlyFig(db) { return name }
                }
            }
        }
        for other in WeChatAccountLocator.locateAccounts() where other.accountID != accountID {
            let contactURL = other.dbStorageDirectory.appendingPathComponent("contact/contact.db")
            if let name = WeChatAccountLocator.nicknameFromContactDB(contactDBURL: contactURL, username: selfUsername) {
                return name
            }
        }
        return nil
    }

    public func accountChanged() {
        guard !selectedAccountID.isEmpty else { return }
        try? config?.setString(selectedAccountID, for: SettingsKey.lastSelectedAccount)
        selectedConversationID = nil
        selectedConversationIDs = []
        messages = []
        conversations = []
        showSearchResults = false
        showingOfficialGroup = false
        openSelectedAccount()
    }

    public func openSelectedAccount() {
        guard let config, !selectedAccountID.isEmpty else { return }
        invalidateBackgroundLoads()
        store?.db.close()
        store = nil
        needsPassword = false
        passwordErrorMessage = nil

        let root = config.storageRoot(for: selectedAccountID)
        let isCustomRoot = root.standardizedFileURL.path != paths.defaultDataRoot.standardizedFileURL.path
        if isCustomRoot && !FileManager.default.fileExists(atPath: root.path) {
            storageUnavailableMessage = "无法访问数据存储位置：\(root.path)\n请连接外置硬盘，或在设置中修改存储位置。"
            conversations = []
            messages = []
            return
        }
        storageUnavailableMessage = nil
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            storageUnavailableMessage = "数据存储位置不可写：\(root.path)\n\(error.localizedDescription)"
            return
        }
        let accountDir = FigPaths.accountDirectory(root: root, accountID: selectedAccountID)
        let dbURL = FigPaths.databaseURL(accountDirectory: accountDir)
        let encryptionEnabled = config.bool(for: SettingsKey.dataProtectionEnabled, default: false)
        let fileExists = FileManager.default.fileExists(atPath: dbURL.path)
        let isEncrypted = fileExists && AccountEncryption.isEncrypted(databaseURL: dbURL)
        // 开启密码保护时，即使已有数据库是明文，也需要先输入密码以便加密封装；
        // 未开启保护但文件是密文（例如其他账号遗留/关闭保护失败）时仍要求解锁。
        let requiresPassword = isEncrypted || encryptionEnabled

        guard !requiresPassword else {
            if let pwd = sessionPasswords[selectedAccountID], !pwd.isEmpty {
                if fileExists && !isEncrypted {
                    do {
                        try AccountEncryption.encryptDatabase(at: dbURL, password: pwd)
                    } catch {
                        presentError("加密账号数据库失败：\(error.localizedDescription)")
                        return
                    }
                }
                do {
                    let archive = try ArchiveStore(accountID: selectedAccountID, accountDirectory: accountDir, password: pwd)
                    self.store = archive
                    needsPassword = false
                    loadConversations()
                    refreshAccounts()
                } catch {
                    sessionPasswords[selectedAccountID] = nil
                    needsPassword = true
                    pendingPasswordAccountID = selectedAccountID
                }
            } else {
                needsPassword = true
                pendingPasswordAccountID = selectedAccountID
            }
            return
        }

        do {
            let archive = try ArchiveStore(accountID: selectedAccountID, accountDirectory: accountDir)
            self.store = archive
            needsPassword = false
            loadConversations()
            refreshAccounts()
        } catch {
            presentError("无法打开账号数据：\(error.localizedDescription)")
        }
    }

    public func unlock(password: String) async -> Bool {
        guard let config, let accountID = pendingPasswordAccountID ?? Optional(selectedAccountID) else { return false }
        do {
            let root = config.storageRoot(for: accountID)
            let accountDir = FigPaths.accountDirectory(root: root, accountID: accountID)
            let dbURL = FigPaths.databaseURL(accountDirectory: accountDir)
            if FileManager.default.fileExists(atPath: dbURL.path),
               !AccountEncryption.isEncrypted(databaseURL: dbURL),
               config.bool(for: SettingsKey.dataProtectionEnabled, default: false) {
                try AccountEncryption.encryptDatabase(at: dbURL, password: password)
            }
            let archive = try ArchiveStore(accountID: accountID, accountDirectory: accountDir, password: password)
            sessionPasswords[accountID] = password
            store = archive
            needsPassword = false
            passwordErrorMessage = nil
            loadConversations()
            return true
        } catch {
            passwordErrorMessage = "密码错误或无法解密数据库，请重试。"
            return false
        }
    }

    // MARK: - Conversations & messages

    public func loadConversations() {
        guard let store else {
            conversations = []
            messages = []
            return
        }
        conversationsGeneration += 1
        let gen = conversationsGeneration
        let preferredID = selectedConversationID
        Task.detached(priority: .userInitiated) {
            do {
                let loaded = try store.conversations()
                await MainActor.run { [weak self] in
                    guard let self, self.conversationsGeneration == gen else { return }
                    self.conversations = loaded
                    if let preferredID, loaded.contains(where: { $0.id == preferredID }) {
                        self.loadMessages(conversationID: preferredID, reset: true)
                    } else if let first = loaded.first {
                        self.selectConversation(first.id)
                    } else {
                        self.selectedConversationID = nil
                        self.messages = []
                        self.hasMoreOlder = false
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.conversationsGeneration == gen else { return }
                    self.presentError("读取会话列表失败：\(error.localizedDescription)")
                }
            }
        }
    }

    public func selectConversation(_ id: Int64?) {
        selectedConversationID = id
        showSearchResults = false
        if let id, let conv = conversations.first(where: { $0.id == id }) {
            showingOfficialGroup = isOfficialAccount(conv)
        }
        guard let id else {
            messagesGeneration += 1
            messages = []
            hasMoreOlder = false
            return
        }
        messages = []
        hasMoreOlder = false
        loadMessages(conversationID: id, reset: true)
    }

    public func loadMessages(conversationID: Int64, reset: Bool) {
        guard let store else { return }
        messagesGeneration += 1
        let gen = messagesGeneration
        let firstCursor: (sortSeq: Int64, localID: Int64)? = reset ? nil : messages.first.map { ($0.sortSeq, $0.localId) }
        if reset {
            // 清理与新会话无关的旧消息，避免异步加载期间显示上一会话内容
            if selectedConversationID != conversationID || messages.first?.conversationId != conversationID {
                messages = []
            }
        }
        Task.detached(priority: .userInitiated) {
            do {
                if reset {
                    let loaded = try store.messages(conversationID: conversationID, limit: 200)
                    await MainActor.run { [weak self] in
                        guard let self, self.messagesGeneration == gen, self.selectedConversationID == conversationID else { return }
                        self.messages = loaded
                        self.hasMoreOlder = loaded.count >= 200
                    }
                } else {
                    guard let firstCursor else { return }
                    let older = try store.messages(
                        conversationID: conversationID, limit: 200,
                        beforeSortSeq: firstCursor.sortSeq, beforeLocalID: firstCursor.localID
                    )
                    await MainActor.run { [weak self] in
                        guard let self, self.messagesGeneration == gen, self.selectedConversationID == conversationID else { return }
                        if older.isEmpty {
                            self.hasMoreOlder = false
                        } else {
                            let existing = Set(self.messages.map(\.id))
                            self.messages = older.filter { !existing.contains($0.id) } + self.messages
                            self.hasMoreOlder = older.count >= 200
                        }
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.messagesGeneration == gen else { return }
                    self.presentError("读取消息失败：\(error.localizedDescription)")
                }
            }
        }
    }

    public func loadOlderMessages() {
        guard let id = selectedConversationID else { return }
        loadMessages(conversationID: id, reset: false)
    }

    public func toggleSelection(_ id: Int64) {
        if selectedConversationIDs.contains(id) {
            selectedConversationIDs.remove(id)
        } else {
            selectedConversationIDs.insert(id)
        }
    }

    public func clearSelection() {
        selectedConversationIDs.removeAll()
    }

    public func refreshCurrentConversation() {
        guard store != nil, selectedConversationID != nil else { return }
        loadConversations()
    }

    // MARK: - Search

    public func performSearch() {
        guard let store else { return }
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        searchGeneration += 1
        let gen = searchGeneration
        guard !q.isEmpty else {
            searchResults = []
            showSearchResults = false
            activeSearchHitMessageID = nil
            return
        }
        let scope = searchInCurrentConversation ? selectedConversationID : nil
        let category = searchCategory == "all" ? nil : searchCategory
        Task.detached(priority: .userInitiated) {
            do {
                let hits = try store.search(query: q, conversationID: scope, category: category, limit: 200)
                await MainActor.run { [weak self] in
                    guard let self, self.searchGeneration == gen else { return }
                    self.searchResults = hits
                    self.showSearchResults = true
                    self.activeSearchHitMessageID = nil
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.searchGeneration == gen else { return }
                    self.presentError("搜索失败：\(error.localizedDescription)")
                }
            }
        }
    }

    public func jumpToSearchHit(_ hit: ArchiveStore.SearchHit) {
        guard let store else { return }
        selectedConversationID = hit.conversationID
        // 保持左侧搜索结果显示，方便继续点击其他结果；右侧切换并定位到匹配消息。
        if let conv = conversations.first(where: { $0.id == hit.conversationID }) {
            showingOfficialGroup = isOfficialAccount(conv)
        }
        activeSearchHitMessageID = hit.messageID
        let flash = MessageFlashRequest(messageID: hit.messageID)
        flashRequest = flash
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if self?.flashRequest == flash { self?.flashRequest = nil }
        }
        messagesGeneration += 1
        let gen = messagesGeneration
        messages = []
        scrollToMessageID = nil
        let conversationID = hit.conversationID
        let messageID = hit.messageID
        Task.detached(priority: .userInitiated) {
            do {
                if let target = try store.message(id: messageID) {
                    let loaded = try store.messages(
                        conversationID: conversationID,
                        aroundSortSeq: target.sortSeq, aroundLocalID: target.localId,
                        beforeCount: 80, afterCount: 80
                    )
                    await MainActor.run { [weak self] in
                        guard let self, self.messagesGeneration == gen, self.selectedConversationID == conversationID else { return }
                        self.messages = loaded
                        self.hasMoreOlder = true
                        self.scrollToMessageID = messageID
                    }
                } else {
                    await MainActor.run { [weak self] in
                        guard let self, self.messagesGeneration == gen, self.selectedConversationID == conversationID else { return }
                        self.loadMessages(conversationID: conversationID, reset: true)
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.messagesGeneration == gen else { return }
                    self.presentError("跳转消息失败：\(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Sync

    public func syncCurrentAccount(forceAttachmentRetry: Bool = false) {
        guard !isBusy, !isBackingUp else { return }
        guard let config, !selectedAccountID.isEmpty else {
            presentError("请先选择或发现微信账号。")
            return
        }
        guard storageUnavailableMessage == nil else {
            presentError(storageUnavailableMessage ?? "数据存储不可用")
            return
        }
        guard store != nil else {
            presentError(needsPassword ? "请先解锁当前账号数据。" : "当前账号数据尚不可用。")
            return
        }
        guard let wechatAccount = WeChatAccountLocator.account(accountID: selectedAccountID) ?? WeChatAccountLocator.locateAccounts().first(where: { $0.accountID == selectedAccountID }) else {
            presentError("未找到该账号的微信本地数据目录。请确认微信已登录并完成聊天记录迁移。")
            return
        }
        let accountDir = FigPaths.accountDirectory(root: config.storageRoot(for: selectedAccountID), accountID: selectedAccountID)
        let includeOfficial = syncOfficialAccounts
        let includeWeCom = syncWeComUsers
        let overlap: Int64 = 24 * 3600
        let wx = wxCli
        let accountID = selectedAccountID
        let dbPassword = sessionPasswords[accountID]
        let voiceEnabled = voiceTranscriptionEnabled
        let ocrEnabled = imageOCREnabled

        isBusy = true
        isSyncing = true
        let cancelToken = SyncCancelToken()
        syncCancelToken = cancelToken
        busyMessage = "准备同步…"
        syncProgress = SyncProgress(phase: "prepare", message: "准备同步…")
        appendLog("===== 开始同步账号 \(accountID) =====")

        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let log: (String) -> Void = { line in
                    Task { @MainActor [weak self] in self?.appendLog(line) }
                }
                let progress: (SyncProgress) -> Void = { p in
                    Task { @MainActor [weak self] in
                        self?.syncProgress = p
                        self?.busyMessage = p.message
                    }
                }
                let sourceRoot = try await SourcePreparer.prepareSourceRoot(for: wechatAccount, wxCli: wx, log: log)
                log("数据源：\(sourceRoot.path)")
                let engine = try SyncEngine(account: wechatAccount, archiveDirectory: accountDir, sourceRoot: sourceRoot, wxCli: wx, password: dbPassword)
                defer { engine.store.db.close() }
                let report = try engine.sync(
                    options: SyncOptions(includeOfficialAccounts: includeOfficial, includeWeComUsers: includeWeCom, rescanOverlapSeconds: overlap, resolveMedia: true, forceAttachmentRetry: forceAttachmentRetry),
                    log: log, progress: progress,
                    isCancelled: { cancelToken.isCancelled }
                )
                if voiceEnabled || ocrEnabled {
                    progress(SyncProgress(phase: "post", message: "正在处理语音转写与图片 OCR…"))
                    let post = PostProcessor.run(
                        store: engine.store, voiceEnabled: voiceEnabled, ocrEnabled: ocrEnabled, log: log,
                        progress: { message, index, total in
                            progress(SyncProgress(phase: "post", message: message, itemIndex: index, itemTotal: total))
                        }
                    )
                    log("后处理：语音转写 \(post.transcribedVoices)，图片 OCR \(post.ocrImages)")
                }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.appendLog("同步完成：会话 \(report.conversationsSynced)/\(report.conversationsTotal)，消息 \(report.messagesSeen)，新增 \(report.messagesInserted)，更新 \(report.messagesUpdated)，附件 \(report.attachmentsStored)，缺失 \(report.attachmentsMissing)")
                    try? self.config?.touchAccountSync(accountID)
                    self.isBusy = false
                    self.isSyncing = false
                    self.syncCancelToken = nil
                    self.busyMessage = ""
                    self.syncProgress = nil
                    self.refreshAccounts()
                    self.openSelectedAccount()
                    if self.autoBackupAfterSync && self.aliyunBackupEnabled {
                        self.runCloudBackup(accountIDs: [accountID], automatic: true)
                    }
                }
            } catch let figError as FigError where figError == .cancelled {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.appendLog("同步已取消（已完成的部分已保存）")
                    self.isBusy = false
                    self.isSyncing = false
                    self.syncCancelToken = nil
                    self.busyMessage = ""
                    self.syncProgress = nil
                    self.refreshAccounts()
                    self.openSelectedAccount()
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.appendLog("同步失败：\(error.localizedDescription)")
                    self.isBusy = false
                    self.isSyncing = false
                    self.syncCancelToken = nil
                    self.busyMessage = ""
                    self.syncProgress = nil
                    self.presentError("同步失败：\(error.localizedDescription)")
                }
            }
        }
    }

    public func cancelSync() {
        guard isSyncing else { return }
        syncCancelToken?.cancel()
        busyMessage = "正在取消同步…"
        appendLog("正在取消同步…")
    }

    public func retryMissingAttachments() {
        guard !isBusy, !isBackingUp else { return }
        syncCurrentAccount(forceAttachmentRetry: true)
    }

    public func appendLog(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        logLines.append("[\(formatter.string(from: Date()))] \(trimmed)")
        if logLines.count > 600 { logLines.removeFirst(logLines.count - 600) }
    }

    // MARK: - Export

    public func exportSelected(
        format: ExportFormat,
        messagesPerPage: Int,
        outputDirectory: URL,
        includeMedia: Bool,
        embedImages: Bool = false,
        includeImages: Bool = true,
        includeVoice: Bool = true,
        includeVideos: Bool = true,
        includeFiles: Bool = true,
        inlineAssets: Bool = false,
        pageBreakMode: HTMLPageBreakMode = .messageCount,
        exportTitle: String? = nil,
        startTimestamp: Int64? = nil,
        endTimestamp: Int64? = nil,
        revealInFinder: Bool = false
    ) {
        guard !isBusy else { return }
        guard let config, !selectedAccountID.isEmpty else { return }
        var ids = selectedConversationIDs
        if ids.isEmpty, let current = selectedConversationID { ids = [current] }
        guard !ids.isEmpty else {
            presentError("请先勾选要导出的会话，或打开一个会话。")
            return
        }
        let root = config.storageRoot(for: selectedAccountID)
        let accountDir = FigPaths.accountDirectory(root: root, accountID: selectedAccountID)
        let pwd: String? = sessionPasswords[selectedAccountID]
        let accountID = selectedAccountID
        let messagesPerPage = max(1, messagesPerPage)

        isBusy = true
        busyMessage = "正在导出…"
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let archive = try ArchiveStore(accountID: accountID, accountDirectory: accountDir, password: pwd)
                defer { archive.db.close() }
                let convs = try archive.conversations().filter { ids.contains($0.id) }
                guard !convs.isEmpty else { throw FigError.notFound("没有可导出的会话") }
                var summary = ""
                switch format {
                case .html:
                    let result = try HTMLExporter(store: archive).export(
                        conversations: convs,
                        to: outputDirectory,
                        options: HTMLExportOptions(
                            messagesPerPage: messagesPerPage,
                            embedImages: embedImages,
                            includeMedia: includeMedia,
                            includeImages: includeImages,
                            includeVoice: includeVoice,
                            includeVideos: includeVideos,
                            includeFiles: includeFiles,
                            inlineAssets: inlineAssets,
                            pageBreakMode: pageBreakMode,
                            startTimestamp: startTimestamp,
                            endTimestamp: endTimestamp,
                            exportTitle: exportTitle
                        ),
                        progress: { processed, total, label in
                            Task { @MainActor [weak self] in
                                self?.busyMessage = "正在导出：\(processed)/\(max(total, 1)) · \(label)"
                            }
                        }
                    )
                    let sizeText = ByteCountFormatter.string(fromByteCount: Int64(result.totalBytes), countStyle: .file)
                    summary = "已导出 \(convs.count) 个会话，共 \(result.totalMessages) 条消息，\(result.pages.count) 个 HTML 页面（\(sizeText)）。\n索引文件：\(outputDirectory.appendingPathComponent("index.html").path)"
                    if !result.warnings.isEmpty { summary += "\n提示：\(result.warnings.prefix(3).joined(separator: "；"))" }
                case .txt:
                    let exporter = PlainTextExporter(store: archive)
                    for c in convs { _ = try exporter.exportTXT(conversation: c, to: outputDirectory) }
                    summary = "已导出 \(convs.count) 个会话的 TXT 到：\(outputDirectory.path)"
                case .json:
                    let exporter = PlainTextExporter(store: archive)
                    for c in convs { _ = try exporter.exportJSON(conversation: c, to: outputDirectory) }
                    summary = "已导出 \(convs.count) 个会话的 JSON 到：\(outputDirectory.path)"
                }
                let finalSummary = summary
                await MainActor.run { [weak self] in
                    self?.isBusy = false
                    self?.busyMessage = ""
                    self?.appendLog("导出完成：\(finalSummary)")
                    self?.alertMessage = "导出完成\n\n\(finalSummary)"
                    self?.showAlert = true
                }
                if revealInFinder {
                    await MainActor.run {
                        NSWorkspace.shared.open(outputDirectory)
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.isBusy = false
                    self?.busyMessage = ""
                    self?.presentError("导出失败：\(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Cloud backup

    public func runCloudBackup(accountIDs: [String]? = nil, automatic: Bool = false) {
        guard !isBackingUp else { return }
        guard let config else { return }
        guard aliyunBackupEnabled else {
            if !automatic { presentError("请先在设置中开启阿里云盘备份并完成授权。") }
            return
        }
        let ids = accountIDs ?? accounts.map(\.accountID).filter { !$0.isEmpty }
        guard !ids.isEmpty else {
            if !automatic { presentError("没有可备份的账号。") }
            return
        }
        guard let cloud = AliyunDriveClient.locateDefault() else {
            if !automatic {
                presentError("未找到阿里云盘辅助环境（需要带 aligo 的 Python 或脚本 scripts/aliyun_helper.py）。\n可设置环境变量 FIG_ALIYUN_PYTHON 和 FIG_ALIYUN_HELPER。")
            }
            return
        }
        let requireEncryption = config.bool(for: SettingsKey.dataProtectionEnabled, default: false)
        if requireEncryption {
            let missing = ids.filter { (sessionPasswords[$0] ?? "").isEmpty }
            if !missing.isEmpty {
                if !automatic { presentError("数据目录已开启密码保护，请先解锁对应账号后再备份。") }
                return
            }
        }
        let passwords = sessionPasswords
        let paths = self.paths
        isBackingUp = true
        backupProgressText = "准备备份…"
        appendLog("===== 开始阿里云盘备份（\(ids.count) 个账号）=====")

        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let bgConfig = try ConfigStore(paths: paths)
                defer { bgConfig.db.close() }
                let service = BackupService(config: bgConfig)
                var summaryLines: [String] = []
                for accountID in ids {
                    let root = bgConfig.storageRoot(for: accountID)
                    let accountDir = FigPaths.accountDirectory(root: root, accountID: accountID)
                    guard FileManager.default.fileExists(atPath: accountDir.appendingPathComponent("fig.db").path) else {
                        summaryLines.append("• \(accountID)：无本地数据，跳过")
                        continue
                    }
                    let cfg = service.defaultConfiguration()
                    let pwd = requireEncryption ? passwords[accountID] : nil
                    let outcome = try service.backup(
                        accountID: accountID,
                        accountDirectory: accountDir,
                        zipPassword: pwd,
                        databasePassword: pwd,
                        cloud: cloud,
                        configuration: cfg,
                        progress: { progress in
                            let text: String
                            switch progress {
                            case .packing(let processed, let total, let file):
                                text = "打包 \(accountID)：\(FigFormat.bytes(processed)) / \(FigFormat.bytes(total)) · \(file)"
                            case .uploading(let sent, let total, let file):
                                text = "上传 \(accountID)：\(FigFormat.bytes(sent)) / \(FigFormat.bytes(total)) · \(file)"
                            case .cleaning:
                                text = "清理旧备份：\(accountID)"
                            case .done:
                                text = "完成：\(accountID)"
                            }
                            Task { @MainActor [weak self] in self?.backupProgressText = text }
                        },
                        log: { line in
                            Task { @MainActor [weak self] in self?.appendLog(line) }
                        }
                    )
                    let warn = outcome.warnings.isEmpty ? "" : "（警告：\(outcome.warnings.joined(separator: "；"))）"
                    summaryLines.append("• \(accountID)：\(outcome.build.fileName)，删除旧包 \(outcome.deletedOldCount) 个\(warn)")
                }
                let summary = summaryLines.joined(separator: "\n")
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isBackingUp = false
                    self.backupProgressText = ""
                    self.cloudRecords = self.config?.cloudBackupRecords() ?? []
                    self.appendLog("云盘备份完成：\n\(summary)")
                    if !automatic {
                        self.alertMessage = "云盘备份完成\n\n\(summary)"
                        self.showAlert = true
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isBackingUp = false
                    self.backupProgressText = ""
                    self.appendLog("云盘备份失败：\(error.localizedDescription)")
                    if !automatic { self.presentError("云盘备份失败：\(error.localizedDescription)") }
                }
            }
        }
    }

    // MARK: - Settings mutations

    public func setSyncOfficialAccounts(_ value: Bool) {
        syncOfficialAccounts = value
        try? config?.setBool(value, for: SettingsKey.syncOfficialAccounts)
    }

    public func setSyncWeComUsers(_ value: Bool) {
        syncWeComUsers = value
        try? config?.setBool(value, for: SettingsKey.syncWeComUsers)
    }

    public func setAutoBackupAfterSync(_ value: Bool) {
        autoBackupAfterSync = value
        try? config?.setBool(value, for: SettingsKey.autoBackupAfterSync)
    }

    public func setAliyunBackupEnabled(_ value: Bool) {
        aliyunBackupEnabled = value
        try? config?.setBool(value, for: SettingsKey.aliyunBackupEnabled)
        if !value {
            cancelAliyunLogin(revertSwitch: false)
            aliyunTokenValid = false
            aliyunAccountName = ""
            return
        }
        checkAliyunTokenAndPrompt()
    }

    public func onSettingsAppeared() {
        updateStorageInfo()
        if aliyunBackupEnabled && !aliyunTokenValid && !showAliyunLogin {
            checkAliyunTokenAndPrompt()
        }
        flushCloudDeleteQueueIfPossible()
    }

    /// 检查 token 是否存在且有效；无效时直接弹出二维码登录界面。
    public func checkAliyunTokenAndPrompt() {
        guard aliyunBackupEnabled else { return }
        guard !aliyunCheckInFlight else { return }
        guard let cloud = AliyunDriveClient.locateDefault() else {
            aliyunTokenValid = false
            aliyunBackupEnabled = false
            try? config?.setBool(false, for: SettingsKey.aliyunBackupEnabled)
            presentError("未找到阿里云盘辅助环境（需要带 aligo 的 Python 与 scripts/aliyun_helper.py）。")
            return
        }
        aliyunCheckInFlight = true
        aliyunLoginStatus = "正在检查阿里云盘授权状态…"
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let info = try cloud.checkToken()
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.aliyunCheckInFlight = false
                    self.aliyunTokenValid = true
                    self.aliyunAccountName = info.displayName
                    if self.showAliyunLogin { self.cancelAliyunLogin(revertSwitch: false) }
                    self.appendLog("阿里云盘授权有效：\(info.displayName)")
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.aliyunCheckInFlight = false
                    self.aliyunTokenValid = false
                    self.aliyunAccountName = ""
                    self.appendLog("阿里云盘授权检查未通过：\(error.localizedDescription)")
                    if self.aliyunBackupEnabled {
                        self.startAliyunLogin()
                    }
                }
            }
        }
    }

    public func startAliyunLogin() {
        guard let cloud = AliyunDriveClient.locateDefault() else {
            presentError("未找到阿里云盘辅助环境（需要带 aligo 的 Python 与 scripts/aliyun_helper.py）。")
            return
        }
        aliyunLoginSession?.cancel()
        aliyunQRCodeLink = ""
        aliyunLoginStatus = "正在获取登录二维码…"
        showAliyunLogin = true
        let session = cloud.makeQRLoginSession()
        aliyunLoginSession = session
        do {
            try session.start { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.handleAliyunLoginEvent(event)
                }
            }
        } catch {
            aliyunLoginStatus = "启动登录失败：\(error.localizedDescription)"
            showAliyunLogin = false
            presentError("启动阿里云盘登录失败：\(error.localizedDescription)")
        }
    }

    private func handleAliyunLoginEvent(_ event: AliyunLoginEvent) {
        switch event {
        case .qr(let link):
            aliyunQRCodeLink = link
            aliyunLoginStatus = "请使用阿里云盘 App 扫码登录"
        case .waiting:
            if aliyunQRCodeLink.isEmpty { aliyunLoginStatus = "等待二维码…" }
        case .scanned:
            aliyunLoginStatus = "已扫描，请在手机上确认登录"
        case .confirmed(let userName, let nickName):
            aliyunLoginSession?.cancel()
            aliyunLoginSession = nil
            aliyunTokenValid = true
            aliyunAccountName = !nickName.isEmpty ? nickName : (!userName.isEmpty ? userName : "阿里云盘")
            aliyunQRCodeLink = ""
            aliyunLoginStatus = ""
            showAliyunLogin = false
            appendLog("阿里云盘扫码授权成功：\(aliyunAccountName)")
        case .expired(let message):
            aliyunQRCodeLink = ""
            aliyunLoginStatus = message
            aliyunLoginSession?.cancel()
            aliyunLoginSession = nil
        case .error(let message):
            aliyunLoginStatus = message
            aliyunLoginSession?.cancel()
            aliyunLoginSession = nil
        }
    }

    public func cancelAliyunLogin(revertSwitch: Bool = true) {
        aliyunLoginSession?.cancel()
        aliyunLoginSession = nil
        showAliyunLogin = false
        aliyunQRCodeLink = ""
        aliyunLoginStatus = ""
        if revertSwitch && !aliyunTokenValid {
            aliyunBackupEnabled = false
            try? config?.setBool(false, for: SettingsKey.aliyunBackupEnabled)
        }
    }

    public func setCloudBackupMode(_ mode: BackupMode) {
        cloudBackupMode = mode
        try? config?.setString(mode.rawValue, for: SettingsKey.cloudBackupMode)
    }

    public func setCloudRetentionCount(_ value: Int) {
        let v = max(1, value)
        cloudRetentionCount = v
        try? config?.setInt(v, for: SettingsKey.cloudRetentionCount)
    }

    public func setCloudRemoteRoot(_ value: String) {
        cloudRemoteRoot = value
        try? config?.setString(value, for: SettingsKey.cloudRemoteRoot)
    }

    public func setCloudTempDir(_ value: String) {
        cloudTempDir = value
        try? config?.setString(value.isEmpty ? nil : value, for: SettingsKey.cloudTempDir)
    }

    public func setExportPageSizeMB(_ value: Int) {
        let v = max(1, value)
        exportPageSizeMB = v
        try? config?.setInt(v, for: SettingsKey.exportPageSizeMB)
    }

    public func setExportMessagesPerPage(_ value: Int) {
        let v = max(1, value)
        exportMessagesPerPage = v
        try? config?.setInt(v, for: SettingsKey.exportMessagesPerPage)
    }

    public func setVoiceTranscriptionEnabled(_ value: Bool) {
        voiceTranscriptionEnabled = value
        try? config?.setBool(value, for: SettingsKey.voiceTranscriptionEnabled)
    }

    public func setImageOCREnabled(_ value: Bool) {
        imageOCREnabled = value
        try? config?.setBool(value, for: SettingsKey.imageOCREnabled)
    }

    public func setStorageRoot(_ url: URL) {
        guard let config else { return }
        store?.db.close()
        store = nil
        try? config.setString(url.path, for: SettingsKey.storageRoot)
        storageRootPath = url.path
        updateStorageInfo()
        selectedConversationID = nil
        selectedConversationIDs = []
        messages = []
        conversations = []
        openSelectedAccount()
    }

    public func enablePassword(_ password: String) {
        guard let config, !selectedAccountID.isEmpty, let accountDir = currentAccountDirectory else { return }
        guard password.count >= 4 else {
            presentError("密码至少需要 4 位。")
            return
        }
        store?.db.close()
        store = nil
        let dbURL = FigPaths.databaseURL(accountDirectory: accountDir)
        do {
            if FileManager.default.fileExists(atPath: dbURL.path), !AccountEncryption.isEncrypted(databaseURL: dbURL) {
                try AccountEncryption.encryptDatabase(at: dbURL, password: password)
            }
            try config.setBool(true, for: SettingsKey.dataProtectionEnabled)
            dataProtectionEnabled = true
            sessionPasswords[selectedAccountID] = password
            let archive = try ArchiveStore(accountID: selectedAccountID, accountDirectory: accountDir, password: password)
            store = archive
            needsPassword = false
            loadConversations()
            alertMessage = "已开启数据库密码保护（媒体文件仍为明文，符合当前设定）。"
            showAlert = true
        } catch {
            presentError("开启密码保护失败：\(error.localizedDescription)")
            openSelectedAccount()
        }
    }

    public func disablePassword() {
        guard let config, !selectedAccountID.isEmpty, let accountDir = currentAccountDirectory else { return }
        guard let pwd = sessionPasswords[selectedAccountID] else {
            presentError("请先解锁账号后再关闭密码保护。")
            return
        }
        store?.db.close()
        store = nil
        let dbURL = FigPaths.databaseURL(accountDirectory: accountDir)
        do {
            if FileManager.default.fileExists(atPath: dbURL.path), AccountEncryption.isEncrypted(databaseURL: dbURL) {
                try AccountEncryption.decryptDatabase(at: dbURL, password: pwd)
            }
            try config.setBool(false, for: SettingsKey.dataProtectionEnabled)
            dataProtectionEnabled = false
            sessionPasswords[selectedAccountID] = nil
            let archive = try ArchiveStore(accountID: selectedAccountID, accountDirectory: accountDir)
            store = archive
            loadConversations()
            alertMessage = "已关闭密码保护，数据库已恢复明文。"
            showAlert = true
        } catch {
            presentError("关闭密码保护失败：\(error.localizedDescription)")
            openSelectedAccount()
        }
    }

    // MARK: - Avatars & sender names

    private static let avatarCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 500
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    public func avatarImage(sha: String?) -> NSImage? {
        guard let sha, !sha.isEmpty, let store else { return nil }
        let key = sha as NSString
        if let cached = Self.avatarCache.object(forKey: key) { return cached }
        let url = store.media.url(for: MediaStore.relativePath(hash: sha, ext: "jpg"))
        guard let image = FigImageLoader.loadDownsampled(url: url, maxPixel: 128) else { return nil }
        Self.avatarCache.setObject(image, forKey: key, cost: 128 * 128 * 4)
        return image
    }

    public func avatarSha(for username: String, conversation: Conversation) -> String? {
        if username.isEmpty { return nil }
        if username == conversation.username { return conversation.avatarSha256 }
        if let store, let row = try? store.db.queryOne(
            "SELECT avatar_sha256 FROM contact WHERE username = ?",
            [.text(username)]
        ), let sha = row.string(0), !sha.isEmpty {
            return sha
        }
        if let store, let sha = try? store.avatarSha(for: username), !sha.isEmpty {
            return sha
        }
        return nil
    }

    public func senderDisplayName(for username: String, conversation: Conversation) -> String {
        if username.isEmpty { return "系统" }
        if username == conversation.username { return conversation.displayName }
        if let store, let row = try? store.db.queryOne(
            "SELECT remark, nick_name, display_name FROM contact WHERE username = ?",
            [.text(username)]
        ) {
            for idx in 0..<3 {
                if let value = row.string(idx)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !value.isEmpty, value != username {
                    return value
                }
            }
        }
        return username
    }

    /// 清空 fig 的全部归档数据：所有账号的聊天记录数据库、媒体文件、云备份历史与队列。
    /// 不删除微信原始数据，保留 fig 偏好设置（存储位置、同步/导出开关、阿里云授权）和微信解密密钥。
    @discardableResult
    public func clearAllData() -> String {
        guard !isBusy, !isBackingUp else {
            return "当前有同步或备份任务正在进行，请等待任务结束后再清空数据。"
        }
        guard let config else {
            return "配置尚未加载，无法清空数据。"
        }
        PreviewWindowManager.shared.closeAll()
        store?.db.close()
        store = nil
        sessionPasswords.removeAll()
        let cleanup = FigDataCleaner.removeAllArchiveDirectories(config: config, paths: paths)
        do {
            try config.clearAllData()
        } catch {
            return "清空配置记录失败：\(error.localizedDescription)"
        }
        // 重置内存中的界面状态
        selectedConversationID = nil
        selectedConversationIDs = []
        messages = []
        conversations = []
        showSearchResults = false
        showingOfficialGroup = false
        searchQuery = ""
        filterText = ""
        searchResults = []
        activeSearchHitMessageID = nil
        flashRequest = nil
        scrollToMessageID = nil
        diagnosticsText = ""
        pendingPasswordAccountID = nil
        needsPassword = false
        passwordErrorMessage = nil
        storageUnavailableMessage = nil
        cloudRecords = []
        dataProtectionEnabled = false
        selectedAccountID = ""

        refreshAccounts()
        if let first = accounts.first {
            selectedAccountID = first.accountID
            openSelectedAccount()
        }
        updateStorageInfo()

        let message: String
        if cleanup.errors.isEmpty {
            message = "已清空全部数据。"
        } else {
            message = "配置与已能删除的数据已清空，但以下文件未能删除：\n" + cleanup.errors.joined(separator: "\n")
        }
        appendLog(message)
        return message
    }

    public func cleanupOrphanMedia() {
        guard !isBusy, !isBackingUp else {
            presentError("当前有同步或备份任务正在进行，请等待任务结束后再清理媒体。")
            return
        }
        guard let store else {
            presentError("当前账号数据尚未打开。")
            return
        }
        do {
            let result = try store.cleanupOrphanMedia()
            let msg = "清理完成：删除 \(result.removedFiles) 个未引用媒体文件，释放 \(FigFormat.bytes(result.removedBytes))。"
            appendLog(msg)
            alertMessage = msg
            showAlert = true
        } catch {
            presentError("清理媒体失败：\(error.localizedDescription)")
        }
    }

    public func changePassword(_ newPassword: String) {
        guard let config, !selectedAccountID.isEmpty, let accountDir = currentAccountDirectory else { return }
        guard newPassword.count >= 4 else {
            presentError("新密码至少需要 4 位。")
            return
        }
        guard let oldPassword = sessionPasswords[selectedAccountID], !oldPassword.isEmpty else {
            presentError("请先解锁账号后再修改密码。")
            return
        }
        store?.db.close()
        store = nil
        let dbURL = FigPaths.databaseURL(accountDirectory: accountDir)
        do {
            try AccountEncryption.rekeyDatabase(at: dbURL, oldPassword: oldPassword, newPassword: newPassword)
            sessionPasswords[selectedAccountID] = newPassword
            try config.setBool(true, for: SettingsKey.dataProtectionEnabled)
            dataProtectionEnabled = true
            let archive = try ArchiveStore(accountID: selectedAccountID, accountDirectory: accountDir, password: newPassword)
            store = archive
            loadConversations()
            alertMessage = "数据库密码已修改。"
            showAlert = true
        } catch {
            presentError("修改密码失败：\(error.localizedDescription)")
            openSelectedAccount()
        }
    }

    public func presentError(_ message: String) {
        alertMessage = message
        showAlert = true
    }

    public func openURLInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    public func showImagePreview(
        url: URL,
        title: String = "图片预览",
        conversationID: Int64? = nil,
        attachmentKind: String = "image"
    ) {
        let fallbackEntries = [PreviewImageEntry(url: url, title: title)]
        guard let store, let conversationID else {
            PreviewWindowManager.shared.showImageGallery(entries: fallbackEntries, startIndex: 0, windowTitle: title)
            return
        }
        let targetPath = url.standardizedFileURL.path
        let kind = attachmentKind
        Task.detached(priority: .userInitiated) {
            // 分页加载整个会话的该类型附件（排除视频缩略图 role=thumb），按时间正序构建图库
            let pageSize = 1000
            let maxItems = 20000
            var ascending: [PreviewImageEntry] = []
            var offset = 0
            while offset < maxItems {
                let page = (try? store.attachments(
                    conversationID: conversationID, kind: kind,
                    limit: pageSize, offset: offset, excludeRole: "thumb"
                )) ?? []
                if page.isEmpty { break }
                var pageEntries: [PreviewImageEntry] = []
                for item in page {
                    let att = item.attachment
                    guard att.status == "present" || att.status == "thumb",
                          let rel = att.storedRelPath, !rel.isEmpty else { continue }
                    pageEntries.append(PreviewImageEntry(url: store.media.url(for: rel), title: title))
                }
                // page 是 create_time DESC，反转后与已有旧页拼接得到时间正序
                ascending.insert(contentsOf: pageEntries.reversed(), at: 0)
                offset += page.count
                if page.count < pageSize { break }
            }
            var entries = ascending
            var startIndex = entries.firstIndex(where: { $0.url.standardizedFileURL.path == targetPath }) ?? -1
            if startIndex < 0 {
                entries.insert(PreviewImageEntry(url: url, title: title), at: 0)
                startIndex = 0
            }
            let finalEntries = entries
            let finalStartIndex = startIndex
            await MainActor.run {
                PreviewWindowManager.shared.showImageGallery(
                    entries: finalEntries, startIndex: finalStartIndex, windowTitle: title
                )
            }
        }
    }

    public func showVideoPreview(url: URL) {
        PreviewWindowManager.shared.showVideo(url: url)
    }

    public func showAudioPreview(url: URL) {
        PreviewWindowManager.shared.showAudio(url: url)
    }

    public func openFile(_ url: URL) {
        NSWorkspace.shared.open(url)
    }
}
