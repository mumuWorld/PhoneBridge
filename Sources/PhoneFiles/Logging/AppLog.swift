import Foundation
import os

/// 统一日志：同时写系统统一日志（Console.app / `log stream` 可见）与本地文件（便于回传排查）。
///
/// 日志文件：`~/Library/Logs/PhoneBridge/phonebridge.log`（超过 5MB 轮转为 `phonebridge.old.log`）
/// 级别控制：环境变量 `PHONEBRIDGE_LOG_LEVEL` = DEBUG（默认）| INFO | WARN | ERROR
/// 注意：调用方负责脱敏，绝不把密码等凭据传入（`FTPClient` 已对 `PASS` 命令打码）。
enum AppLog {

    enum Level: String {
        case debug = "DEBUG"
        case info = "INFO"
        case warn = "WARN"
        case error = "ERROR"

        var priority: Int {
            switch self {
            case .debug: return 0
            case .info: return 1
            case .warn: return 2
            case .error: return 3
            }
        }
    }

    private static let subsystem = "com.workbuddy.phonefiles"
    private static let logger = Logger(subsystem: subsystem, category: "PhoneBridge")

    private static let lock = NSLock()
    private static var fileHandle: FileHandle?
    private static let maxLogFileSize: UInt64 = 5 * 1024 * 1024

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    /// 最低输出级别（默认 DEBUG，即全部输出）。
    private static let minLevel: Level = {
        let raw = ProcessInfo.processInfo.environment["PHONEBRIDGE_LOG_LEVEL"]?.uppercased()
        switch raw {
        case "INFO": return .info
        case "WARN": return .warn
        case "ERROR": return .error
        default: return .debug
        }
    }()

    /// 日志目录：`~/Library/Logs/PhoneBridge`
    static var logDirectoryURL: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/PhoneBridge", isDirectory: true)
    }

    /// 日志文件：`~/Library/Logs/PhoneBridge/phonebridge.log`
    static var logFileURL: URL {
        logDirectoryURL.appendingPathComponent("phonebridge.log")
    }

    // MARK: - Convenience

    static func debug(_ category: String, _ message: String) { log(.debug, category, message) }
    static func info(_ category: String, _ message: String) { log(.info, category, message) }
    static func warn(_ category: String, _ message: String) { log(.warn, category, message) }
    static func error(_ category: String, _ message: String) { log(.error, category, message) }

    static func log(_ level: Level, _ category: String, _ message: String) {
        switch level {
        case .debug: logger.debug("\(message, privacy: .public)")
        case .info: logger.info("\(message, privacy: .public)")
        case .warn: logger.warning("\(message, privacy: .public)")
        case .error: logger.error("\(message, privacy: .public)")
        }
        guard level.priority >= minLevel.priority else { return }
        writeToFile(level: level, category: category, message: message)
    }

    /// 截断过长文本，避免单行日志刷爆文件。
    static func short(_ text: String, limit: Int = 600) -> String {
        let single = text
            .replacingOccurrences(of: "\r\n", with: " | ")
            .replacingOccurrences(of: "\n", with: " | ")
            .replacingOccurrences(of: "\r", with: " | ")
        if single.count <= limit { return single }
        return String(single.prefix(limit)) + "…(truncated \(single.count - limit) chars)"
    }

    // MARK: - File sink

    private static func writeToFile(level: Level, category: String, message: String) {
        lock.lock()
        defer { lock.unlock() }

        if fileHandle == nil { openFileIfNeeded() }
        guard let handle = fileHandle else { return }

        let timestamp = timestampFormatter.string(from: Date())
        var text = ""
        for line in message.split(separator: "\n", omittingEmptySubsequences: false) {
            text += "\(timestamp) [\(level.rawValue)] [\(category)] \(line)\n"
        }
        guard let data = text.data(using: .utf8) else { return }
        do {
            try handle.write(contentsOf: data)
        } catch {
            // 写失败则关闭句柄，下次调用再尝试重开（不递归打日志，避免死循环）
            fileHandle = nil
        }
    }

    private static func openFileIfNeeded() {
        let fm = FileManager.default
        let dir = logDirectoryURL
        let file = logFileURL
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            // 简单大小轮转：超过上限就改名为 .old.log（只保留一份旧的）
            if let attrs = try? fm.attributesOfItem(atPath: file.path),
               let size = attrs[.size] as? UInt64, size > maxLogFileSize {
                let old = dir.appendingPathComponent("phonebridge.old.log")
                try? fm.removeItem(at: old)
                try? fm.moveItem(at: file, to: old)
            }
            if !fm.fileExists(atPath: file.path) {
                fm.createFile(atPath: file.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            fileHandle = handle
        } catch {
            fileHandle = nil
        }
    }
}
