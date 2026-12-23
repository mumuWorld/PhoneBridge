import Foundation
import Network

actor FTPClient {

    private var control: NWConnection?
    private var host: String = ""
    private var port: Int = 21
    private var username: String = "anonymous"
    private var password: String = "anonymous@"
    private var currentDirectoryPath: String = "/"
    private var features: Set<String> = []
    private var isConnectedFlag = false
    private var lineBuffer = ""
    private var pendingResponse: PendingResponse?
    // 数据连接传输期间，服务器可能已把最终响应(226)发到控制通道，此时还没有等待者。
    // 暂存这些"无主"的单行响应，供随后的 readResponse 消费，避免丢失导致超时。
    private var bufferedResponses: [FTPResponse] = []
    private var currentDataConnection: NWConnection?
    private var cancelled = false

    private final class OnceGuard {
        private let lock = NSLock()
        private var fired = false

        func run(_ body: () -> Void) {
            lock.lock()
            defer { lock.unlock() }
            guard !fired else { return }
            fired = true
            body()
        }
    }

    private final class PendingResponse: @unchecked Sendable {
        let continuation: CheckedContinuation<FTPResponse, Error>
        var lines: [String] = []
        var expectedCode: Int?
        var timeoutTask: Task<Void, Never>?
        /// 等待当前命令响应时应忽略的游离响应码（如重复/迟到的 PASV 227）
        var skipCodes: Set<Int> = []

        init(continuation: CheckedContinuation<FTPResponse, Error>) {
            self.continuation = continuation
        }
    }

    // MARK: - Public

    func currentPath() async -> String { currentDirectoryPath }

    func isConnected() async -> Bool { isConnectedFlag }

    func connect(host: String, port: Int, username: String, password: String) async throws {
        AppLog.info("ftp", "开始连接 \(host):\(port)（用户 \(username)）")
        disconnectSync()

        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.currentDirectoryPath = "/"
        self.features = []
        self.lineBuffer = ""
        self.bufferedResponses = []
        self.cancelled = false

        let connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(integerLiteral: UInt16(port)),
            using: .tcp
        )
        self.control = connection
        // 关键修复：先等 TCP ready，再启动读循环，最后才登记 greeting 的等待者。
        // 旧代码先启动读循环，220 greeting 到达时还没有 pendingResponse，直接被丢弃，
        // 之后 readResponse 永远等不到响应，直到服务器空闲超时断开 -> "FTP 连接已断开"。
        do {
            try await waitReady(connection)
        } catch {
            AppLog.error("ftp", "TCP 连接 \(host):\(port) 失败: \(error)")
            throw error
        }
        AppLog.info("ftp", "TCP 已连接 \(host):\(port)")
        startControlReceiveLoop(on: connection)

        let greeting = try await readResponse()
        guard (200..<300).contains(greeting.code) else {
            AppLog.error("ftp", "服务器拒绝连接: \(greeting.code) \(AppLog.short(greeting.text))")
            throw FTPError.unexpected(greeting)
        }

        let userResponse = try await sendCommand("USER \(username)")
        if userResponse.code == 331 {
            let passResponse = try await sendCommand("PASS \(password)")
            guard (200..<300).contains(passResponse.code) else {
                AppLog.error("ftp", "登录失败（密码被拒）: \(AppLog.short(passResponse.text))")
                throw FTPError.loginFailed(passResponse.text)
            }
        } else if !(200..<300).contains(userResponse.code) {
            AppLog.error("ftp", "登录失败（用户名被拒）: \(AppLog.short(userResponse.text))")
            throw FTPError.loginFailed(userResponse.text)
        }

        _ = try? await sendCommand("TYPE I")
        await detectFeatures()
        currentDirectoryPath = await pwd()
        isConnectedFlag = true
        AppLog.info("ftp", "登录成功，当前目录 \(currentDirectoryPath)，特性 \(features.sorted().joined(separator: ","))")
    }

    func disconnect() {
        AppLog.info("ftp", "断开连接 \(host):\(port)")
        disconnectSync()
    }

    func list(path: String? = nil) async throws -> [FTPItem] {
        try ensureConnected()

        if let path, path != currentDirectoryPath {
            _ = try await sendCommand("CWD \(path)")
            currentDirectoryPath = await pwd()
        }

        if features.contains("MLSD") {
            do {
                let lines = try await fetchLines("MLSD")
                let result = lines.compactMap { parseLine($0, useMLSD: true, base: currentDirectoryPath) }
                AppLog.debug("ftp", "MLSD \(currentDirectoryPath): \(lines.count) 行，解析出 \(result.count) 项")
                return result
            } catch {
                AppLog.warn("ftp", "MLSD 失败，回退 LIST: \(error.localizedDescription)")
                let lines = try await fetchLines("LIST")
                let result = lines.compactMap { parseLine($0, useMLSD: false, base: currentDirectoryPath) }
                AppLog.debug("ftp", "LIST \(currentDirectoryPath): \(lines.count) 行，解析出 \(result.count) 项")
                return result
            }
        }

        let lines = try await fetchLines("LIST")
        let result = lines.compactMap { parseLine($0, useMLSD: false, base: currentDirectoryPath) }
        AppLog.debug("ftp", "LIST \(currentDirectoryPath): \(lines.count) 行，解析出 \(result.count) 项")
        return result
    }

    /// 列出指定目录下的全部名称（用于上传前检测重名），完成后切回原目录。
    /// 目录不存在或不可读时返回 nil，调用方回退到按文件名逐个探测。
    func remoteNames(inDirectory path: String) async -> Set<String>? {
        guard (try? ensureConnected()) != nil else { return nil }
        let original = currentDirectoryPath
        do {
            let items = try await list(path: path)
            if original != path {
                try? await changeDirectoryQuick(original)
            }
            return Set(items.filter { $0.name != "." && $0.name != ".." }.map(\.name))
        } catch {
            if original != path {
                try? await changeDirectoryQuick(original)
            }
            return nil
        }
    }

    /// 探测远端路径是否存在：true 存在、false 不存在（550）、nil 服务器不支持无法判断
    func remoteFileExists(_ path: String) async -> Bool? {
        guard (try? ensureConnected()) != nil else { return nil }
        guard let response = try? await sendCommand("SIZE \(path)") else { return nil }
        if response.code == 213 { return true }
        if response.code == 550 { return false }
        return nil
    }

    func changeDirectory(_ path: String) async throws {
        try ensureConnected()
        let response = try await sendCommand("CWD \(path)")
        guard (200..<300).contains(response.code) else { throw FTPError.unexpected(response) }
        currentDirectoryPath = await pwd()
    }

    func goUp() async throws {
        try ensureConnected()
        let response = try await sendCommand("CDUP")
        guard (200..<300).contains(response.code) else { throw FTPError.unexpected(response) }
        currentDirectoryPath = await pwd()
    }

    func makeDirectory(_ name: String) async throws {
        try ensureConnected()
        let response = try await sendCommand("MKD \(fullRemotePath(for: name))")
        guard (200..<300).contains(response.code) || response.code == 257 else { throw FTPError.unexpected(response) }
    }

    func rename(from item: FTPItem, to newName: String) async throws {
        try ensureConnected()
        let from = item.path
        let to = joining(base: currentDirectoryPath, name: newName)
        let first = try await sendCommand("RNFR \(from)")
        guard first.code == 350 else { throw FTPError.unexpected(first) }
        let second = try await sendCommand("RNTO \(to)")
        guard (200..<300).contains(second.code) else { throw FTPError.unexpected(second) }
    }

    /// 删除文件或文件夹。`onProgress` 每删除一项（文件/目录）回调一次，参数为累计已处理数量。
    func delete(_ item: FTPItem, onProgress: (@Sendable (Int) -> Void)? = nil) async throws {
        try ensureConnected()
        let counter = DeleteCounter()
        if item.isDirectory {
            try await removeDirectory(item.path, counter: counter, onProgress: onProgress)
        } else {
            try await removeFile(item.path)
            onProgress?(counter.increment())
        }
    }

    /// 删除是递归/多发命令的，进度计数需要跨回调共享
    private final class DeleteCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() -> Int {
            lock.lock()
            defer { lock.unlock() }
            value += 1
            return value
        }
    }

    private func removeFile(_ path: String) async throws {
        let response = try await sendCommand("DELE \(path)")
        guard (200..<300).contains(response.code) else { throw FTPError.unexpected(response) }
    }

    /// 删除文件夹：
    /// 1. 先直接尝试 RMD —— 部分手机 FTP（如 SwiFTP）的 RMD 本身递归，一条命令即可删掉整棵目录树，
    ///    比逐层遍历快几个数量级（node_modules 这类大目录差距是秒级 vs 数分钟）；
    /// 2. 普通服务器 RMD 删空目录成功、非空目录返回 550，则回退为逐层递归清空再删自身。
    /// 递归过程中每个子调用结束后都会回到其父目录（即当前层），确保能继续删除同级并最终 RMD。
    private func removeDirectory(_ path: String, counter: DeleteCounter, onProgress: (@Sendable (Int) -> Void)?) async throws {
        guard path != "/" else { throw FTPError.invalidAddress }
        let normalized = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path

        // 快路径：直接 RMD（成功 = 服务器已递归删除，或本来就是空目录）
        let quick = try await sendCommand("RMD \(normalized)")
        if (200..<300).contains(quick.code) {
            AppLog.debug("ftp", "RMD 直接成功 \(normalized)（\(quick.code)）")
            onProgress?(counter.increment())
            return
        }

        // 慢路径：严格服务器只能删空目录 → 递归清空内容后再删自身
        AppLog.debug("ftp", "直接 RMD 被拒 \(normalized)（\(quick.code) \(AppLog.short(quick.text))），改为递归删除")
        let parent = parentDirectory(of: normalized)
        try await changeDirectoryQuick(normalized)
        let children = try await list()
        let filtered = children.filter { $0.name != "." && $0.name != ".." }
        if filtered.isEmpty {
            // 目录为空但 RMD 仍失败（权限等），把原始失败原因抛给调用方
            throw FTPError.unexpected(quick)
        }
        for child in filtered {
            if child.isDirectory {
                try await removeDirectory(child.path, counter: counter, onProgress: onProgress)
            } else {
                try await removeFile(child.path)
                onProgress?(counter.increment())
            }
        }

        // 必须先离开待删目录，才能 RMD 它
        if parent != normalized {
            try await changeDirectoryQuick(parent)
        }
        let rmd = try await sendCommand("RMD \(normalized)")
        guard (200..<300).contains(rmd.code) else { throw FTPError.unexpected(rmd) }
        onProgress?(counter.increment())
    }

    /// 目录切换的轻量版：已知目标绝对路径时省掉一次 PWD 往返（递归删除时能省下约 1/3 的命令数）
    private func changeDirectoryQuick(_ path: String) async throws {
        let response = try await sendCommand("CWD \(path)")
        guard (200..<300).contains(response.code) else { throw FTPError.unexpected(response) }
        currentDirectoryPath = path
    }

    private func parentDirectory(of path: String) -> String {
        guard let index = path.lastIndex(of: "/") else { return currentDirectoryPath }
        if index == path.startIndex { return "/" }
        return String(path[..<index])
    }

    func download(remotePath: String, localURL: URL, progress: @Sendable (Int64, Int64?) -> Void) async throws {
        try ensureConnected()
        cancelled = false

        var total: Int64?
        if let sizeResponse = try? await sendCommand("SIZE \(remotePath)"), sizeResponse.code == 213 {
            total = sizeResponse.text
                .components(separatedBy: .whitespacesAndNewlines)
                .compactMap { Int64($0) }
                .last
        }

        FileManager.default.createFile(atPath: localURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: localURL)
        defer { try? handle.close() }

        AppLog.info("transfer", "下载开始 \(remotePath) -> \(localURL.path)，大小 \(total.map { "\($0)" } ?? "未知")")

        var received: Int64 = 0
        var lastReport = Date.distantPast
        progress(0, total)
        try await sendDataCommand("RETR \(remotePath)") { dataConnection in
            while true {
                if self.cancelled { throw FTPError.cancelled }
                let chunk = try await self.readOnce(from: dataConnection)
                if !chunk.data.isEmpty {
                    try handle.write(contentsOf: chunk.data)
                    received += Int64(chunk.data.count)
                    // 限制进度回调频率（约 12 次/秒）：每个数据块都回调会让主线程被刷新任务淹没
                    if Date().timeIntervalSince(lastReport) >= 0.08 {
                        lastReport = Date()
                        progress(received, total)
                    }
                }
                if chunk.isComplete { break }
            }
        }
        progress(received, total)
        AppLog.info("transfer", "下载完成 \(remotePath)，共 \(received) 字节")
    }

    func upload(localURL: URL, remotePath: String, progress: @Sendable (Int64, Int64?) -> Void) async throws {
        try ensureConnected()
        cancelled = false

        let attributes = try FileManager.default.attributesOfItem(atPath: localURL.path)
        let total = attributes[.size] as? Int64
        let handle = try FileHandle(forReadingFrom: localURL)
        defer { try? handle.close() }

        AppLog.info("transfer", "上传开始 \(localURL.path) -> \(remotePath)，大小 \(total.map { "\($0)" } ?? "未知")")

        var sent: Int64 = 0
        var lastReport = Date.distantPast
        progress(0, total)
        try await sendDataCommand("STOR \(remotePath)") { dataConnection in
            while true {
                if self.cancelled { throw FTPError.cancelled }
                guard let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty else { break }
                try await self.sendAll(chunk, on: dataConnection)
                sent += Int64(chunk.count)
                // 限制进度回调频率（约 12 次/秒）：大文件按 64KB 逐块回调会产生数百次/秒的
                // 主线程刷新任务，导致上传时界面卡顿
                if Date().timeIntervalSince(lastReport) >= 0.08 {
                    lastReport = Date()
                    progress(sent, total)
                }
            }
        }
        progress(sent, total)
        AppLog.info("transfer", "上传完成 \(remotePath)，共 \(sent) 字节")
    }

    func cancelTransfer() {
        AppLog.info("transfer", "取消当前传输")
        cancelled = true
        currentDataConnection?.cancel()
    }

    // MARK: - Connection plumbing

    private func ensureConnected() throws {
        guard isConnectedFlag, control != nil else { throw FTPError.notConnected }
    }

    private func disconnectSync() {
        control?.cancel()
        control = nil
        currentDataConnection?.cancel()
        currentDataConnection = nil
        // 先取出并清空，再 resume，避免重复回调造成二次 resume
        let pending = pendingResponse
        pending?.timeoutTask?.cancel()
        pendingResponse = nil
        pending?.continuation.resume(throwing: FTPError.disconnected)
        isConnectedFlag = false
        lineBuffer = ""
        features = []
    }

    private func waitReady(_ connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let guardOnce = OnceGuard()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guardOnce.run { continuation.resume() }
                case .failed(let error):
                    guardOnce.run { continuation.resume(throwing: error) }
                case .cancelled:
                    guardOnce.run { continuation.resume(throwing: FTPError.cancelled) }
                default:
                    break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))
        }
    }

    private func startControlReceiveLoop(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            Task { await self.handleControlReceive(data: data, isComplete: isComplete, error: error, connection: connection) }
        }
    }

    private func handleControlReceive(data: Data?, isComplete: Bool, error: Error?, connection: NWConnection) {
        // 忽略旧连接的迟到回调，避免污染重连后的状态
        guard connection === control else { return }
        if let data {
            lineBuffer += String(decoding: data, as: UTF8.self)
            processLines()
        }
        if let error {
            AppLog.error("ftp", "控制连接出错: \(error.localizedDescription)")
            failPending(error)
            isConnectedFlag = false
            return
        }
        if isComplete {
            AppLog.warn("ftp", "控制连接被对端关闭")
            failPending(FTPError.disconnected)
            isConnectedFlag = false
            return
        }
        startControlReceiveLoop(on: connection)
    }

    private func processLines() {
        // Swift 的 Character 把 "\r\n" 当作单个 grapheme cluster，
        // 用 firstIndex(of: "\n") 永远匹配不到 CRLF 行尾，导致所有响应被丢弃。
        // 改用 Unicode.Scalar 级别扫描，正确识别 \r\n / \n / \r。
        while let idx = lineBuffer.unicodeScalars.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
            let scalar = lineBuffer.unicodeScalars[idx]
            let charIndex = String.Index(idx, within: lineBuffer) ?? lineBuffer.endIndex
            let line = String(lineBuffer[..<charIndex])
            // 移除当前换行符；若为 \r 且紧跟 \n，一并吃掉，避免残留空行
            var after = lineBuffer.unicodeScalars.index(after: idx)
            if scalar == "\r", after < lineBuffer.unicodeScalars.endIndex,
               lineBuffer.unicodeScalars[after] == "\n" {
                after = lineBuffer.unicodeScalars.index(after: after)
            }
            let removeEnd = String.Index(after, within: lineBuffer) ?? lineBuffer.endIndex
            lineBuffer.removeSubrange(..<removeEnd)
            handleLine(line)
        }
    }

    private func handleLine(_ line: String) {
        AppLog.debug("ftp", "<<< \(AppLog.short(line))")
        guard let pending = pendingResponse else {
            // 无等待者：只暂存"可能是传输结束"的单行最终响应（226/250 或 4xx/5xx 错误），
            // 供后续 readResponse 消费。游离的 227/229 等（重复或迟到的 PASV 回复）
            // 绝不能进缓冲，否则会被后续传输当成最终响应，报「意外响应 227」。
            guard let code = Int(line.prefix(3)), isFinal(line, code: code) else { return }
            guard code == 226 || code == 250 || (400..<600).contains(code) else {
                AppLog.warn("ftp", "忽略无主响应 \(code): \(AppLog.short(line))")
                return
            }
            bufferedResponses.append(FTPResponse(code: code, text: line))
            return
        }
        if pending.lines.isEmpty {
            guard let code = Int(line.prefix(3)) else { return }
            // 跳过与当前命令无关的游离响应（例如重复/迟到的 PASV 227）
            if pending.skipCodes.contains(code) {
                AppLog.warn("ftp", "忽略与当前命令无关的响应 \(code): \(AppLog.short(line))")
                return
            }
            pending.expectedCode = code
            pending.lines.append(line)
            if isFinal(line, code: code) { finish(pending) }
        } else {
            pending.lines.append(line)
            if let code = pending.expectedCode, isFinal(line, code: code) { finish(pending) }
        }
    }

    private func isFinal(_ line: String, code: Int) -> Bool {
        guard line.count >= 4, let lineCode = Int(line.prefix(3)), lineCode == code else { return false }
        let index = line.index(line.startIndex, offsetBy: 3)
        return line[index] == " "
    }

    private func finish(_ pending: PendingResponse) {
        guard pendingResponse === pending else { return }
        pending.timeoutTask?.cancel()
        pendingResponse = nil
        let response = FTPResponse(code: pending.expectedCode ?? 0, text: pending.lines.joined(separator: "\n"))
        pending.continuation.resume(returning: response)
    }

    private func failPending(_ error: Error) {
        guard let pending = pendingResponse else { return }
        pending.timeoutTask?.cancel()
        pendingResponse = nil
        pending.continuation.resume(throwing: error)
    }

    private func failPending(_ error: Error, pending: PendingResponse) {
        guard pendingResponse === pending else { return }
        if case FTPError.timeout = error {
            AppLog.error("ftp", "等待服务器响应超时（30 秒）")
        } else {
            AppLog.error("ftp", "命令失败: \(error.localizedDescription)")
        }
        pending.timeoutTask?.cancel()
        pendingResponse = nil
        pending.continuation.resume(throwing: error)
    }

    private func readResponse(timeout: TimeInterval = 30, skipping skipCodes: Set<Int> = [227, 229]) async throws -> FTPResponse {
        // 优先消费数据连接传输期间提前到达并被暂存的最终响应
        while !bufferedResponses.isEmpty {
            let response = bufferedResponses.removeFirst()
            if skipCodes.contains(response.code) {
                AppLog.warn("ftp", "忽略过期缓冲响应 \(response.code): \(AppLog.short(response.text))")
                continue
            }
            return response
        }
        if pendingResponse != nil {
            AppLog.warn("ftp", "控制通道忙，无法登记新的响应等待")
            throw FTPError.busy
        }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<FTPResponse, Error>) in
            let pending = PendingResponse(continuation: continuation)
            pending.skipCodes = skipCodes
            pending.timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                // Task.sleep 被取消时会立刻抛出 CancellationError，被 try? 吞掉后仍会往下执行；
                // 必须显式检查取消，否则正常完成的命令也会在 30 秒后误触发超时。
                guard !Task.isCancelled else { return }
                await self?.failPending(FTPError.timeout, pending: pending)
            }
            self.pendingResponse = pending
        }
    }

    // 关键修复：在同一个同步执行段里先登记 pending，再发送命令。
    // 旧代码用 Task + Task.yield() 依赖调度顺序，响应可能早于 pending 登记而丢失。
    private func sendCommand(_ command: String, skipping skipCodes: Set<Int>? = nil) async throws -> FTPResponse {
        guard let control else { throw FTPError.notConnected }
        let upper = command.uppercased()
        // 只有 PASV/EPSV 能合法收到 227/229；其余命令一律跳过这类游离响应，
        // 防止重复或迟到的 PASV 回复被当成当前命令的结果。
        let effectiveSkip: Set<Int> = skipCodes
            ?? ((upper.hasPrefix("PASV") || upper.hasPrefix("EPSV")) ? [] : [227, 229])
        let shown = upper.hasPrefix("PASS ") ? "PASS ***" : command
        AppLog.debug("ftp", ">>> \(AppLog.short(shown))")
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<FTPResponse, Error>) in
            guard self.pendingResponse == nil else {
                AppLog.warn("ftp", "控制通道忙，拒绝发送: \(AppLog.short(shown))")
                continuation.resume(throwing: FTPError.busy)
                return
            }
            let pending = PendingResponse(continuation: continuation)
            pending.skipCodes = effectiveSkip
            pending.timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard !Task.isCancelled else { return }
                await self?.failPending(FTPError.timeout, pending: pending)
            }
            self.pendingResponse = pending
            control.send(content: Data("\(command)\r\n".utf8), completion: .contentProcessed { [weak self] error in
                if let error {
                    Task { await self?.failPending(error, pending: pending) }
                }
            })
        }
    }

    private func detectFeatures() async {
        guard let response = try? await sendCommand("FEAT"), (200..<300).contains(response.code) else { return }
        var result: Set<String> = []
        for line in response.text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            result.insert(trimmed.uppercased())
        }
        features = result
    }

    private func pwd() async -> String {
        guard let response = try? await sendCommand("PWD"), response.code == 257 else { return currentDirectoryPath }
        return quotedPath(in: response.text) ?? currentDirectoryPath
    }

    private func quotedPath(in text: String) -> String? {
        guard let first = text.firstIndex(of: "\""), let last = text.lastIndex(of: "\"") else { return nil }
        return String(text[text.index(after: first)..<last])
    }

    // MARK: - Data connection

    private func openPassive() async throws -> NWConnection {
        let response = try await sendCommand("PASV")
        var dataHost = host
        var dataPort: Int

        if response.code == 227 {
            guard let open = response.text.firstIndex(of: "("),
                  let close = response.text.firstIndex(of: ")") else {
                throw FTPError.invalidResponse(response.text)
            }
            let inside = String(response.text[response.text.index(after: open)..<close])
            let parts = inside.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 6,
                  let p1 = Int(parts[4]), let p2 = Int(parts[5]) else {
                throw FTPError.invalidResponse(response.text)
            }
            let candidate = "\(parts[0]).\(parts[1]).\(parts[2]).\(parts[3])"
            // 部分手机 FTP 服务在 PASV 里回 0.0.0.0 / 127.0.0.1，客户端应改用控制连接的主机
            if candidate == "0.0.0.0" || candidate == "127.0.0.1" {
                AppLog.debug("ftp", "PASV 返回 \(candidate)，改用控制主机 \(host)")
            }
            dataHost = (candidate == "0.0.0.0" || candidate == "127.0.0.1") ? host : candidate
            dataPort = p1 * 256 + p2
        } else if response.code == 229 {
            guard let open = response.text.firstIndex(of: "("),
                  let close = response.text.lastIndex(of: ")") else {
                throw FTPError.invalidResponse(response.text)
            }
            let inside = String(response.text[response.text.index(after: open)..<close])
            let pieces = inside.split(separator: "|").map(String.init)
            guard let portText = pieces.last, let parsed = Int(portText) else {
                throw FTPError.invalidResponse(response.text)
            }
            dataPort = parsed
        } else {
            throw FTPError.unexpected(response)
        }

        AppLog.debug("ftp", "被动模式数据连接 \(dataHost):\(dataPort)")

        let connection = NWConnection(
            host: NWEndpoint.Host(dataHost),
            port: NWEndpoint.Port(integerLiteral: UInt16(dataPort)),
            using: .tcp
        )
        do {
            try await waitReady(connection)
        } catch {
            AppLog.error("ftp", "数据连接 \(dataHost):\(dataPort) 建立失败: \(error)")
            throw error
        }
        return connection
    }

    private func sendDataCommand(_ command: String, transfer: (NWConnection) async throws -> Void) async throws {
        cancelled = false
        // 丢弃上一次操作遗留的过期缓冲响应，避免错配到本次传输
        if !bufferedResponses.isEmpty {
            AppLog.warn("ftp", "清理过期缓冲响应: \(bufferedResponses.map { "\($0.code)" }.joined(separator: ","))")
            bufferedResponses.removeAll()
        }
        let dataConnection = try await openPassive()
        currentDataConnection = dataConnection
        defer {
            dataConnection.cancel()
            if currentDataConnection === dataConnection { currentDataConnection = nil }
        }

        let preliminary = try await sendCommand(command, skipping: [227, 229])
        guard (100..<200).contains(preliminary.code) else {
            AppLog.error("ftp", "\(command) 预备响应异常: \(preliminary.code) \(AppLog.short(preliminary.text))")
            throw FTPError.unexpected(preliminary)
        }

        do {
            try await transfer(dataConnection)
        } catch {
            AppLog.error("ftp", "\(command) 数据传输中断: \(error.localizedDescription)")
            throw error
        }

        // 上传(STOR/APPE)必须主动关闭数据连接写端(FIN)，否则服务器一直等数据结束、不发 226，
        // 客户端卡在等最终响应 → 进度停在 99%。下载方向服务器自己关连接，这里发 FIN 也无副作用。
        try await finishDataWrite(on: dataConnection)
        AppLog.debug("ftp", "数据通道已发送 FIN (\(command))")

        let final = try await readResponse(skipping: [227, 229])
        guard final.code == 226 || final.code == 250 else {
            AppLog.error("ftp", "\(command) 最终响应异常: \(final.code) \(AppLog.short(final.text))")
            throw FTPError.unexpected(final)
        }
        AppLog.debug("ftp", "\(command) 完成（最终响应 \(final.code)）")
    }

    private func finishDataWrite(on connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private func readOnce(from connection: NWConnection) async throws -> (data: Data, isComplete: Bool) {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, Bool), Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: (data ?? Data(), isComplete)) }
            }
        }
    }

    private func readAllData(from connection: NWConnection) async throws -> Data {
        var result = Data()
        while true {
            let chunk = try await readOnce(from: connection)
            result.append(chunk.data)
            if chunk.isComplete { break }
        }
        return result
    }

    private func sendAll(_ data: Data, on connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    // MARK: - Listing

    private func fetchLines(_ command: String) async throws -> [String] {
        var buffer = Data()
        try await sendDataCommand(command) { dataConnection in
            buffer = try await self.readAllData(from: dataConnection)
        }
        // 按 UTF8 字节切分：Swift 把 "\r\n" 当作单个 Character，
        // split(separator: "\n") 无法拆开 CRLF 行尾，会导致多行黏成一行。
        var lines: [String] = []
        var current: [UInt8] = []
        for byte in buffer {
            if byte == 0x0A {
                if current.last == 0x0D { current.removeLast() }
                let text = String(decoding: current, as: UTF8.self)
                    .trimmingCharacters(in: .whitespaces)
                if !text.isEmpty { lines.append(text) }
                current.removeAll()
            } else {
                current.append(byte)
            }
        }
        if !current.isEmpty {
            if current.last == 0x0D { current.removeLast() }
            let text = String(decoding: current, as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { lines.append(text) }
        }
        return lines
    }

    private func parseLine(_ raw: String, useMLSD: Bool, base: String) -> FTPItem? {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if useMLSD {
            guard let separator = line.firstIndex(of: " ") else { return nil }
            let factText = String(line[..<separator])
            let name = String(line[line.index(after: separator)...]).trimmingCharacters(in: .whitespaces)
            var isDirectory = false
            var size: Int64?
            var modified: Date?
            for fact in factText.split(separator: ";") {
                let pair = fact.split(separator: "=", maxSplits: 1).map(String.init)
                guard pair.count == 2 else { continue }
                switch pair[0].lowercased() {
                case "type": isDirectory = pair[1].lowercased() == "dir"
                case "size": size = Int64(pair[1])
                case "modify": modified = parseMLSDDate(pair[1])
                default: break
                }
            }
            return makeItem(name: name, base: base, isDirectory: isDirectory, size: size, modified: modified)
        }

        let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 9 else { return nil }
        let permissions = parts[0]
        guard let first = permissions.first, first == "d" || first == "-" || first == "l" else { return nil }
        let isDirectory = first == "d"
        let size = Int64(parts[4])
        let dateText = parts[5..<min(8, parts.count)].joined(separator: " ")
        let name = parts[8...].joined(separator: " ")
        return makeItem(name: name, base: base, isDirectory: isDirectory, size: size, modified: parseLISTDate(dateText))
    }

    private func makeItem(name: String, base: String, isDirectory: Bool, size: Int64?, modified: Date?) -> FTPItem {
        let cleanName = name == "." || name == ".." ? name : name
        return FTPItem(
            id: "\(base)/\(cleanName)",
            name: cleanName,
            path: joining(base: base, name: cleanName),
            isDirectory: isDirectory,
            size: size,
            modified: modified
        )
    }

    private func fullRemotePath(for name: String) -> String {
        joining(base: currentDirectoryPath, name: name)
    }

    private func joining(base: String, name: String) -> String {
        if name.hasPrefix("/") { return name }
        if base == "/" { return "/\(name)" }
        return "\(base)/\(name)"
    }

    private func parseMLSDDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMddHHmmss"
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.date(from: text)
    }

    private func parseLISTDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMM d HH:mm"
        if let date = formatter.date(from: text) { return date }
        formatter.dateFormat = "MMM d yyyy"
        return formatter.date(from: text)
    }
}
