import Foundation

public struct ProcessResult: Sendable {
    public let status: Int32
    public let stdout: String
    public let stderr: String
    public var succeeded: Bool { status == 0 }

    public init(status: Int32, stdout: String, stderr: String) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
    }
}

public enum ProcessRunner {
    private final class OutputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func set(_ value: Data) {
            lock.lock(); data = value; lock.unlock()
        }
        func get() -> Data {
            lock.lock(); defer { lock.unlock() }
            return data
        }
    }

    public static func run(executable: URL, arguments: [String], timeout: TimeInterval? = 120) throws -> ProcessResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = augmentedEnvironment()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()

        // 并发读取 stdout/stderr：否则子进程输出超过管道缓冲区（约 64KB）会阻塞在写入，
        // 父进程却等待其退出，直到超时才解除 -> 死锁。
        let outBox = OutputBox()
        let errBox = OutputBox()
        let readers = DispatchGroup()
        readers.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            outBox.set(data)
            readers.leave()
        }
        readers.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = errPipe.fileHandleForReading.readDataToEndOfFile()
            errBox.set(data)
            readers.leave()
        }

        var timedOut = false
        if let timeout {
            let deadline = Date().addingTimeInterval(timeout)
            while process.isRunning && Date() < deadline {
                usleep(50_000)
            }
            if process.isRunning {
                timedOut = true
                process.terminate()
                let termDeadline = Date().addingTimeInterval(1.0)
                while process.isRunning && Date() < termDeadline {
                    usleep(20_000)
                }
                if process.isRunning {
                    // SIGTERM 未生效：强杀，避免 waitUntilExit 永久挂起
                    kill(process.processIdentifier, SIGKILL)
                }
            }
            process.waitUntilExit()
        } else {
            process.waitUntilExit()
        }

        // 子进程已退出后管道通常会立即 EOF；等待读取线程收尾（超时场景只短暂等待，避免被遗留的后台子进程拖住）
        _ = readers.wait(timeout: .now() + (timedOut ? 0.5 : 3))

        let stdout = String(data: outBox.get(), encoding: .utf8) ?? ""
        var stderr = String(data: errBox.get(), encoding: .utf8) ?? ""
        if timedOut {
            stderr += "\n进程超时（\(Int(timeout ?? 0))s）"
        }
        return ProcessResult(
            status: timedOut ? -1 : process.terminationStatus,
            stdout: stdout,
            stderr: stderr
        )
    }
}


extension ProcessRunner {
    /// Finder 启动的 App PATH 很精简；补充常见用户工具目录，并自动定位 ffmpeg（wx-cli 解码 HEVC 图片时需要）。
    public static func augmentedEnvironment(base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base
        let home = NSHomeDirectory()
        let extraDirs = [
            "\(home)/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/anaconda3/bin",
            "\(home)/miniconda3/bin",
            "\(home)/bin",
        ]
        var parts = (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
            .split(separator: ":").map(String.init)
        // 优先使用 App 内置的 ffmpeg，不依赖用户机器上的安装
        let bundledFFmpeg = Bundle.main.resourceURL?.appendingPathComponent("ffmpeg")
        let bundledPath = bundledFFmpeg?.path
        let hasBundled = bundledPath.map { FileManager.default.isExecutableFile(atPath: $0) } ?? false
        if hasBundled, let bundledPath {
            let dir = (bundledPath as NSString).deletingLastPathComponent
            if !parts.contains(dir) { parts.insert(dir, at: 0) }
        }
        for dir in extraDirs where !parts.contains(dir) {
            parts.append(dir)
        }
        env["PATH"] = parts.joined(separator: ":")
        if env["FFMPEG_PATH"]?.isEmpty ?? true {
            if hasBundled, let bundledPath {
                env["FFMPEG_PATH"] = bundledPath
            } else {
                for dir in parts {
                    let candidate = dir + "/ffmpeg"
                    if FileManager.default.isExecutableFile(atPath: candidate) {
                        env["FFMPEG_PATH"] = candidate
                        break
                    }
                }
            }
        }
        return env
    }
}
