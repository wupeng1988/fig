import AppKit
import FigCloud
import FigCore
import FigSync
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var newPassword = ""
    @State private var confirmPassword = ""
    @State private var changePassword = ""
    @State private var changeConfirm = ""
    @State private var retentionText = "7"
    @State private var exportSizeText = "10"
    @State private var remoteRootText = ConfigStore.defaultRemoteRoot
    @State private var tempDirText = ""
    @State private var voiceStatus = VoiceTranscriptionService.locateTool()
    @State private var showClearDataConfirm = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("设置").font(.title2).fontWeight(.semibold)
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(14)
            Divider()
            Form {
                Section("存储") {
                    HStack {
                        Text("数据存储位置")
                        Text(model.storageRootPath)
                            .textSelection(.enabled)
                            .lineLimit(2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("选择目录…") { chooseStorageRoot() }
                        Button("恢复默认") {
                            model.setStorageRoot(model.paths.defaultDataRoot)
                        }
                    }
                    if !model.storageFreeText.isEmpty {
                        Text("磁盘空间：\(model.storageFreeText)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text("修改存储位置后，需要重新同步到新位置（已有归档不会自动迁移）。外置硬盘未连接时可在本页改回本机位置。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Toggle("同步后自动备份到阿里云盘", isOn: Binding(
                        get: { model.autoBackupAfterSync },
                        set: { model.setAutoBackupAfterSync($0) }
                    ))
                    .disabled(!model.aliyunBackupEnabled)
                }

                Section("同步") {
                    Toggle("同步公众号 / 服务号等非普通会话（默认关闭）", isOn: Binding(
                        get: { model.syncOfficialAccounts },
                        set: { model.setSyncOfficialAccounts($0) }
                    ))
                    Toggle("同步企业微信用户会话（默认开启）", isOn: Binding(
                        get: { model.syncWeComUsers },
                        set: { model.setSyncWeComUsers($0) }
                    ))
                    Toggle("语音消息转文字（需要 whisper-cli 与模型）", isOn: Binding(
                        get: { model.voiceTranscriptionEnabled },
                        set: { model.setVoiceTranscriptionEnabled($0) }
                    ))
                    Text("whisper 状态：\(voiceStatus.ready ? "就绪" : "未找到 whisper-cli 或模型") · \(voiceStatus.detail)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Toggle("图片 OCR（本地 Vision，用于搜索图片文字）", isOn: Binding(
                        get: { model.imageOCREnabled },
                        set: { model.setImageOCREnabled($0) }
                    ))
                    HStack {
                        Button {
                            model.retryMissingAttachments()
                        } label: {
                            Label("立即重试缺失/失败附件", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .labelStyle(.titleAndIcon)
                        .disabled(model.isBusy || model.isBackingUp)
                        Text("每次同步会自动重试；多次失败后进入短暂退避窗口（此按钮强制立即重试）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("导出") {
                    HStack {
                        Text("HTML 每页消息条数")
                        TextField("100", text: $exportSizeText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 60)
                        Button("应用") {
                            if let v = Int(exportSizeText) { model.setExportMessagesPerPage(v) }
                            exportSizeText = String(model.exportMessagesPerPage)
                        }
                    }
                    Text("默认每 100 条消息一页；图片会适度压缩后内嵌，避免单页只有两三条记录就过大。单条消息不拆分。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("密码保护（仅加密数据库，媒体文件保持明文）") {
                    if model.dataProtectionEnabled {
                        Text("当前已开启数据库密码保护。")
                            .foregroundStyle(.secondary)
                        SecureField("新密码（至少 4 位）", text: $changePassword)
                        SecureField("确认新密码", text: $changeConfirm)
                        HStack {
                            Button("修改密码") {
                                guard changePassword == changeConfirm else {
                                    model.presentError("两次输入的新密码不一致。")
                                    return
                                }
                                model.changePassword(changePassword)
                                changePassword = ""
                                changeConfirm = ""
                            }
                            .disabled(changePassword.isEmpty)
                            Button("关闭密码保护") {
                                model.disablePassword()
                            }
                        }
                    } else {
                        SecureField("新密码（至少 4 位）", text: $newPassword)
                        SecureField("确认密码", text: $confirmPassword)
                        Button("开启密码保护") {
                            guard newPassword == confirmPassword else {
                                model.presentError("两次输入的密码不一致。")
                                return
                            }
                            model.enablePassword(newPassword)
                            newPassword = ""
                            confirmPassword = ""
                        }
                        .disabled(newPassword.isEmpty)
                    }
                }

                Section("阿里云盘备份") {
                    Toggle("启用阿里云盘备份", isOn: Binding(
                        get: { model.aliyunBackupEnabled },
                        set: { model.setAliyunBackupEnabled($0) }
                    ))
                    if model.aliyunBackupEnabled {
                        HStack(spacing: 10) {
                            if model.aliyunTokenValid {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                Text("已授权：\(model.aliyunAccountName)")
                                    .foregroundStyle(.secondary)
                            } else {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                Text("未授权或授权已失效")
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let _ = AliyunDriveClient.locateDefault() {
                                Button("扫码授权") { model.startAliyunLogin() }
                                    .labelStyle(.titleAndIcon)
                                Button("检查授权") { model.checkAliyunTokenAndPrompt() }
                                    .labelStyle(.titleAndIcon)
                            }
                        }
                    } else {
                        Text("开启后可配置并执行阿里云盘备份。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if AliyunDriveClient.locateDefault() == nil {
                        Text("未检测到可用的阿里云盘辅助环境：需要带 aligo 的 Python（podcast_sync 环境）及 scripts/aliyun_helper.py。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if model.aliyunBackupEnabled {
                    Picker("备份内容", selection: Binding(
                        get: { model.cloudBackupMode },
                        set: { model.setCloudBackupMode($0) }
                    )) {
                        ForEach(BackupMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    HStack {
                        Text("保留最近份数（每账号）")
                        TextField("7", text: $retentionText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 60)
                        Button("应用") {
                            if let v = Int(retentionText) { model.setCloudRetentionCount(v) }
                            retentionText = String(model.cloudRetentionCount)
                        }
                    }
                    HStack {
                        Text("远端目录")
                        TextField("/fig-backups", text: $remoteRootText)
                            .textFieldStyle(.roundedBorder)
                        Button("应用") { model.setCloudRemoteRoot(remoteRootText) }
                    }
                    HStack {
                        Text("临时包目录（留空=数据目录所在卷）")
                        TextField("默认", text: $tempDirText)
                            .textFieldStyle(.roundedBorder)
                        Button("应用") { model.setCloudTempDir(tempDirText) }
                    }
                    Text("压缩包命名：fig-<账号>-YYYYMMDD-HHmmss.zip。开启密码保护时必须使用 zip 密码（AES-256，可用 bsdtar --passphrase / 7-Zip / unar 解压）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        Button {
                            model.runCloudBackup()
                        } label: {
                            Label("立即备份全部账号", systemImage: "icloud.and.arrow.up")
                        }
                        .labelStyle(.titleAndIcon)
                        .disabled(model.isBackingUp || !model.aliyunTokenValid)
                        if model.isBackingUp {
                            ProgressView().controlSize(.small)
                            Text(model.backupProgressText).font(.caption).lineLimit(1)
                        }
                    }
                    let records = model.cloudRecords.prefix(8)
                    if !records.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("最近备份记录").font(.caption).fontWeight(.medium)
                            ForEach(Array(records), id: \.id) { r in
                                Text("\(r.fileName) · \(r.mode == "db" ? "仅数据库" : "完整") · \(FigFormat.time(r.uploadedAt))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    }
                }
                Section("账号与诊断") {
                    HStack {
                        Button {
                            model.refreshAccounts()
                            model.cloudRecords = model.config?.cloudBackupRecords() ?? []
                        } label: {
                            Label("刷新账号列表", systemImage: "arrow.clockwise")
                        }
                        .labelStyle(.titleAndIcon)
                        Button {
                            model.runDiagnostics()
                        } label: {
                            Label("运行诊断", systemImage: "stethoscope")
                        }
                        .labelStyle(.titleAndIcon)
                        Button("引导页") {
                            dismiss()
                            model.showOnboarding = true
                        }
                        Button("清理未引用媒体") { model.cleanupOrphanMedia() }
                    }
                }
                Section("危险操作") {
                    HStack {
                        Button(role: .destructive) {
                            showClearDataConfirm = true
                        } label: {
                            Label("清空全部数据…", systemImage: "trash")
                        }
                        .labelStyle(.titleAndIcon)
                        .disabled(model.isBusy || model.isBackingUp)
                        Text("删除所有账号已同步的聊天记录、媒体文件和云备份记录；不会删除微信原始数据或 fig 设置。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 640, height: 640)
        .sheet(isPresented: $model.showAliyunLogin) {
            AliyunLoginSheet().environmentObject(model)
        }
        .sheet(isPresented: $model.showDiagnostics) {
            DiagnosticsView().environmentObject(model)
        }
        .sheet(isPresented: $showClearDataConfirm) {
            ClearAllDataConfirmSheet().environmentObject(model)
        }
        .onAppear {
            retentionText = String(model.cloudRetentionCount)
            exportSizeText = String(model.exportMessagesPerPage)
            remoteRootText = model.cloudRemoteRoot
            tempDirText = model.cloudTempDir
            voiceStatus = VoiceTranscriptionService.locateTool()
            model.cloudRecords = model.config?.cloudBackupRecords() ?? []
            model.onSettingsAppeared()
        }
    }

    private func chooseStorageRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "选择 fig 数据存储位置"
        if panel.runModal() == .OK, let url = panel.url {
            model.setStorageRoot(url)
        }
    }
}


/// 清空全部数据的二次确认：第一步说明影响范围，第二步再次确认不可恢复。
private struct ClearAllDataConfirmSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var step = 1
    @State private var completionMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: completionMessage == nil ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(.title)
                    .foregroundStyle(completionMessage == nil ? .red : .green)
                Text(completionMessage == nil ? (step == 1 ? "清空全部数据？" : "再次确认：清空全部数据") : "操作完成")
                    .font(.title3)
                    .fontWeight(.semibold)
            }
            if let completionMessage {
                Text(completionMessage)
                    .textSelection(.enabled)
            } else if step == 1 {
                VStack(alignment: .leading, spacing: 8) {
                    Text("将删除 fig 中所有账号的归档数据，包括：")
                    Label("所有聊天记录数据库、搜索索引与附件记录", systemImage: "trash")
                    Label("已归档的图片、视频、语音、文件等媒体文件", systemImage: "photo.on.rectangle")
                    Label("云盘备份历史记录与待删除队列", systemImage: "icloud")
                    Label("账号同步状态与已选会话", systemImage: "person.crop.circle")
                    Divider()
                    Text("不会删除：微信原始聊天记录、fig 的偏好设置（存储位置、同步/导出开关、阿里云授权）和微信解密密钥。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("此操作不可撤销。清空后，fig 中已同步的聊天记录、图片、视频、语音和文件将无法从 fig 恢复（除非你有单独的导出文件或云盘备份）。")
                        .foregroundStyle(.red)
                    Text("如仍需继续，请点击下方「确认清空全部数据」。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if completionMessage != nil {
                    Button("完成") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                } else if step == 1 {
                    Button("继续清空…", role: .destructive) {
                        step = 2
                    }
                } else {
                    Button("确认清空全部数据", role: .destructive) {
                        completionMessage = model.clearAllData()
                    }
                }
            }
        }
        .padding(22)
        .frame(width: 520)
    }
}
