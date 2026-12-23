import Foundation

struct FTPResponse: Sendable {
    let code: Int
    let text: String
}

struct FTPItem: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let path: String
    let isDirectory: Bool
    let size: Int64?
    let modified: Date?

    var sizeText: String {
        guard let size, !isDirectory else { return "" }
        if size < 1024 { return "\(size) B" }
        if size < 1024 * 1024 { return String(format: "%.1f KB", Double(size) / 1024) }
        if size < 1024 * 1024 * 1024 { return String(format: "%.1f MB", Double(size) / (1024 * 1024)) }
        return String(format: "%.2f GB", Double(size) / (1024 * 1024 * 1024))
    }

    var modifiedText: String {
        guard let modified else { return "" }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: modified)
    }
}

struct SavedConnection: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    var name: String
    var address: String
    var username: String
    var password: String
    var port: Int

    init(id: UUID = UUID(), name: String, address: String, username: String, password: String, port: Int) {
        self.id = id
        self.name = name
        self.address = address
        self.username = username
        self.password = password
        self.port = port
    }
}

struct Transfer: Identifiable, Sendable {
    let id: UUID
    let name: String
    let direction: String
    var received: Int64
    var total: Int64?
    var state: State

    enum State: Sendable, Equatable {
        case running
        case done
        case failed
        case cancelled
    }

    var progress: Double {
        if state == .done { return 1 }
        guard let total, total > 0 else { return 0 }
        return min(1, max(0, Double(received) / Double(total)))
    }
}

/// 删除进度提示：文件夹递归删除时已处理项数未知总数，因此只展示已处理计数；
/// processed == 0 表示服务器正在执行（例如 SwiFTP 的 RMD 递归删除）或尚未开始回调。
struct DeleteProgress: Equatable, Sendable {
    let name: String
    var processed: Int
    let batchIndex: Int
    let batchTotal: Int
}

enum FTPError: LocalizedError {
    case notConnected
    case disconnected
    case cancelled
    case timeout
    case busy
    case loginFailed(String)
    case unexpected(FTPResponse)
    case invalidResponse(String)
    case invalidAddress
    case fileReadFailed

    var errorDescription: String? {
        switch self {
        case .notConnected: return "尚未连接到 FTP 服务器"
        case .disconnected: return "FTP 连接已断开"
        case .cancelled: return "传输已取消"
        case .timeout: return "操作超时"
        case .busy: return "FTP 通道正在处理上一个命令"
        case .loginFailed(let message): return "登录失败：\(message)"
        case .unexpected(let response): return "服务器返回意外响应 \(response.code)：\(response.text)"
        case .invalidResponse(let message): return "无法解析服务器响应：\(message)"
        case .invalidAddress: return "FTP 地址格式不正确，示例：ftp://192.168.1.10:2121"
        case .fileReadFailed: return "读取本地文件失败"
        }
    }
}
