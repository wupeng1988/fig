import Foundation
import FigCore

public struct RemoteFile: Equatable, Sendable {
    public let fileID: String
    public let name: String
    public let size: Int64
    public let path: String?
    public let type: String?

    public init(fileID: String, name: String, size: Int64 = 0, path: String? = nil, type: String? = nil) {
        self.fileID = fileID
        self.name = name
        self.size = size
        self.path = path
        self.type = type
    }
}

public enum CloudClientError: LocalizedError, Equatable {
    case rateLimited(String)
    case unauthorized(String)
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .rateLimited(let m): return "云盘限流：\(m)"
        case .unauthorized(let m): return "云盘未授权或登录失效：\(m)"
        case .failed(let m): return "云盘操作失败：\(m)"
        }
    }
}

public struct AliyunUserInfo: Equatable, Sendable {
    public let userName: String
    public let nickName: String

    public init(userName: String, nickName: String) {
        self.userName = userName
        self.nickName = nickName
    }

    public var displayName: String {
        if !nickName.isEmpty { return nickName }
        if !userName.isEmpty { return userName }
        return "阿里云盘"
    }
}

public enum AliyunLoginEvent: Equatable, Sendable {
    case qr(link: String)
    case waiting
    case scanned
    case confirmed(userName: String, nickName: String)
    case expired(message: String)
    case error(message: String)
}

public protocol CloudDriveClient {
    func ensureFolder(_ remotePath: String) throws -> String
    func upload(localURL: URL, remotePath: String, fileName: String, progress: ((Int64, Int64) -> Void)?) throws -> RemoteFile
    func list(remotePath: String) throws -> [RemoteFile]
    func delete(fileID: String) throws
}

/// 通过 aligo Python 辅助脚本访问阿里云盘（参考 podcast_sync）。
public final class AliyunDriveClient: CloudDriveClient {
    public let executable: URL
    public let helper: URL
    public let timeout: TimeInterval

    public init(executable: URL, helper: URL, timeout: TimeInterval = 3600) {
        self.executable = executable
        self.helper = helper
        self.timeout = timeout
    }

    public static func locateDefault() -> AliyunDriveClient? {
        let env = ProcessInfo.processInfo.environment
        let helperCandidates: [String] = [
            env["FIG_ALIYUN_HELPER"] ?? "",
            Bundle.main.resourceURL?.appendingPathComponent("aliyun_helper.py").path ?? "",
            FileManager.default.currentDirectoryPath + "/scripts/aliyun_helper.py",
            "/Users/adam/devfolder/fig/fig-app/scripts/aliyun_helper.py",
        ].filter { !$0.isEmpty }
        guard let helperPath = helperCandidates.first(where: { FileManager.default.fileExists(atPath: $0) }) else { return nil }

        let pythonCandidates: [String] = [
            env["FIG_ALIYUN_PYTHON"] ?? "",
            NSHomeDirectory() + "/.fig-venv/bin/python",
            NSHomeDirectory() + "/Library/Application Support/fig/venv/bin/python",
            NSHomeDirectory() + "/anaconda3/envs/podcast_sync/bin/python",
            NSHomeDirectory() + "/miniconda3/envs/podcast_sync/bin/python",
            "/opt/homebrew/bin/python3",
            "/usr/bin/python3",
        ].filter { !$0.isEmpty }
        guard let pythonPath = pythonCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        return AliyunDriveClient(executable: URL(fileURLWithPath: pythonPath), helper: URL(fileURLWithPath: helperPath))
    }

    public func ensureFolder(_ remotePath: String) throws -> String {
        let json = try run(["ensure-folder", remotePath])
        guard let id = json["file_id"] as? String, !id.isEmpty else {
            throw CloudClientError.failed("ensure-folder 响应缺少 file_id")
        }
        return id
    }

    public func upload(localURL: URL, remotePath: String, fileName: String, progress: ((Int64, Int64) -> Void)? = nil) throws -> RemoteFile {
        let size = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        progress?(0, size)
        let json = try run(["upload", localURL.path, remotePath, fileName], timeout: max(timeout, 600))
        progress?(size, size)
        let id = (json["file_id"] as? String) ?? ""
        let name = (json["name"] as? String) ?? fileName
        let returnedSize = (json["size"] as? NSNumber)?.int64Value ?? size
        return RemoteFile(fileID: id, name: name, size: returnedSize, path: remotePath + "/" + fileName, type: "file")
    }

    public func list(remotePath: String) throws -> [RemoteFile] {
        let json = try run(["list", remotePath])
        let items = (json["items"] as? [[String: Any]]) ?? []
        return items.map { item in
            RemoteFile(
                fileID: (item["file_id"] as? String) ?? "",
                name: (item["name"] as? String) ?? "",
                size: (item["size"] as? NSNumber)?.int64Value ?? 0,
                path: nil,
                type: item["type"] as? String
            )
        }
    }

    public func delete(fileID: String) throws {
        _ = try run(["delete", fileID])
    }

    public func checkToken() throws -> AliyunUserInfo {
        let json = try run(["check-token"], timeout: 60)
        return AliyunUserInfo(
            userName: (json["user_name"] as? String) ?? "",
            nickName: (json["nick_name"] as? String) ?? ""
        )
    }

    public func makeQRLoginSession() -> AliyunQRLoginSession {
        AliyunQRLoginSession(executable: executable, helper: helper)
    }

    private func run(_ args: [String], timeout: TimeInterval? = nil) throws -> [String: Any] {
        let result: ProcessResult
        do {
            result = try ProcessRunner.run(
                executable: executable,
                arguments: [helper.path] + args,
                timeout: timeout ?? self.timeout
            )
        } catch {
            throw CloudClientError.failed("无法启动辅助脚本：\(error.localizedDescription)")
        }
        let stdout = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        var json: [String: Any]?
        if let data = stdout.data(using: .utf8) {
            json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        if let errorMessage = json?["error"] as? String {
            if errorMessage.contains("RATE_LIMIT") || errorMessage.contains("429") {
                throw CloudClientError.rateLimited(errorMessage)
            }
            if errorMessage.contains("token") || errorMessage.contains("授权") || errorMessage.contains("登录") {
                throw CloudClientError.unauthorized(errorMessage)
            }
            throw CloudClientError.failed(errorMessage)
        }
        guard result.succeeded, let json else {
            let detail = [result.stderr, stdout].filter { !$0.isEmpty }.joined(separator: " | ")
            throw CloudClientError.failed("辅助脚本失败（\(result.status)）：\(detail.prefix(400))")
        }
        return json
    }
}


/// 管理 aligo 二维码扫码登录子进程，逐行解析 JSON 事件。
public final class AliyunQRLoginSession {
    public let executable: URL
    public let helper: URL
    private var process: Process?
    private let queue = DispatchQueue(label: "com.local.fig.aliyun-qr")
    private var cancelled = false

    public init(executable: URL, helper: URL) {
        self.executable = executable
        self.helper = helper
    }

    deinit {
        cancel()
    }

    public func start(onEvent: @escaping (AliyunLoginEvent) -> Void) throws {
        let p = Process()
        p.executableURL = executable
        p.arguments = [helper.path, "login-qr"]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        p.environment = env
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        try p.run()
        process = p

        let handle = outPipe.fileHandleForReading
        queue.async { [weak self] in
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: buffer.startIndex..<newline)
                    buffer.removeSubrange(buffer.startIndex...newline)
                    guard let line = String(data: lineData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !line.isEmpty,
                          let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
                    if let event = Self.parse(obj) {
                        DispatchQueue.main.async {
                            if self?.cancelled == true { return }
                            onEvent(event)
                        }
                    }
                }
            }
            _ = errPipe.fileHandleForReading.readDataToEndOfFile()
        }
    }

    public func cancel() {
        cancelled = true
        process?.terminate()
        process = nil
    }

    private static func parse(_ obj: [String: Any]) -> AliyunLoginEvent? {
        let event = (obj["event"] as? String) ?? ""
        switch event {
        case "qr":
            return .qr(link: (obj["qr_link"] as? String) ?? "")
        case "waiting":
            return .waiting
        case "scanned":
            return .scanned
        case "confirmed":
            return .confirmed(userName: (obj["user_name"] as? String) ?? "", nickName: (obj["nick_name"] as? String) ?? "")
        case "expired":
            return .expired(message: (obj["message"] as? String) ?? "二维码已过期")
        case "error":
            return .error(message: (obj["message"] as? String) ?? "登录失败")
        default:
            if let err = obj["error"] as? String { return .error(message: err) }
            return nil
        }
    }
}
