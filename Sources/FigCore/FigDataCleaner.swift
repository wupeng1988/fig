import Foundation

public struct ClearAllDataResult: Equatable, Sendable {
    public var removedPaths: Int = 0
    public var errors: [String] = []

    public init(removedPaths: Int = 0, errors: [String] = []) {
        self.removedPaths = removedPaths
        self.errors = errors
    }
}

/// 清空 fig 归档数据的文件清理工具。
public enum FigDataCleaner {
    /// 删除所有已知存储位置下的 `accounts` 归档目录（各账号的 fig.db、媒体 CAS 等），
    /// 以及 fig 自身的缓存/日志目录。不会触碰微信原始数据，也不会删除存储根目录下的其他无关文件。
    public static func removeAllArchiveDirectories(config: ConfigStore, paths: FigPaths) -> ClearAllDataResult {
        let fm = FileManager.default
        var roots = Set<URL>()
        roots.insert(paths.defaultDataRoot.standardizedFileURL)
        roots.insert(config.storageRoot.standardizedFileURL)
        for account in config.accounts() {
            roots.insert(config.storageRoot(for: account.accountID).standardizedFileURL)
        }
        var result = ClearAllDataResult()
        func remove(_ url: URL) {
            guard fm.fileExists(atPath: url.path) else { return }
            do {
                try fm.removeItem(at: url)
                result.removedPaths += 1
            } catch {
                result.errors.append("无法删除 \(url.path)：\(error.localizedDescription)")
            }
        }
        for root in roots.sorted(by: { $0.path < $1.path }) {
            remove(root.appendingPathComponent("accounts", isDirectory: true))
        }
        remove(paths.cacheRoot)
        remove(paths.logsDir)
        return result
    }
}

extension ConfigStore {
    /// 清空配置库中属于归档数据的记录：账号列表、云盘备份记录与待删除队列、当前选中账号、密码保护开关。
    /// 保留存储位置、同步/导出/阿里云盘等偏好设置和引导完成标记。
    public func clearAllData() throws {
        try db.transaction {
            try db.execute("DELETE FROM account")
            try db.execute("DELETE FROM cloud_backup_record")
            try db.execute("DELETE FROM cloud_delete_queue")
            try db.execute("DELETE FROM settings WHERE key = ?", [.text(SettingsKey.lastSelectedAccount)])
            try db.execute("DELETE FROM settings WHERE key = ?", [.text(SettingsKey.dataProtectionEnabled)])
        }
    }
}
