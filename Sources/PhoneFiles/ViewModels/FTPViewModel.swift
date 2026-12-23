import Foundation
import SwiftUI
import UniformTypeIdentifiers
import AppKit

enum SidebarSelection: Hashable {
    case connections
    case bookmark(UUID)
    case history(UUID)
}

/// 上传遇到重名文件时的处理方式
enum UploadConflictDecision: Sendable {
    case replace      // 替换远端同名文件
    case keepBoth     // 保留两者，自动重命名为「文件名 (1).扩展名」
    case skip         // 跳过本次上传
}

@MainActor
final class FTPViewModel: ObservableObject {

    @Published var items: [FTPItem] = []
    @Published var currentPath: String = "/"
    @Published var hostLabel: String = "未连接"
    @Published var isConnected: Bool = false
    @Published var isBusy: Bool = false
    @Published var statusMessage: String = "准备就绪"
    @Published var errorMessage: String?
    @Published var showConnectionSheet: Bool = false
    @Published var sidebarSelection: SidebarSelection = .connections
    @Published var connectedBookmarkID: UUID?   // 当前连接对应的书签，用于判断"点击已连接标签=刷新"
    @Published var connectedHistoryID: UUID?    // 当前连接对应的历史记录
    @Published var selectedItemIDs: Set<FTPItem.ID> = []
    @Published var bookmarks: [SavedConnection] = []
    @Published var connectionHistory: [SavedConnection] = []
    @Published var transfers: [Transfer] = []
    @Published var deleteProgress: DeleteProgress?
    @Published var downloadFolder: URL

    private let client = FTPClient()
    private var history: [String] = []   // 目录导航后退栈（与连接历史无关）
    private let bookmarksKey = "PhoneFiles.Bookmarks"
    private let connectionHistoryKey = "PhoneFiles.ConnectionHistory"
    private let downloadFolderKey = "PhoneFiles.DownloadFolder"
    private let maxHistoryCount = 12
    private var lastDeleteProgressUpdate = Date.distantPast
    /// 重名冲突决策回调；正常运行时为 nil（弹出系统对话框），自动化测试可注入固定决策
    var uploadConflictResolver: ((String) async -> (UploadConflictDecision, Bool))?

    var selectedItems: [FTPItem] {
        items.filter { selectedItemIDs.contains($0.id) }
    }

    var canGoBack: Bool { !history.isEmpty }

    init() {
        if let data = UserDefaults.standard.data(forKey: bookmarksKey),
           let decoded = try? JSONDecoder().decode([SavedConnection].self, from: data) {
            bookmarks = decoded
        }
        if let data = UserDefaults.standard.data(forKey: connectionHistoryKey),
           let decoded = try? JSONDecoder().decode([SavedConnection].self, from: data) {
            connectionHistory = decoded
        }
        if let path = UserDefaults.standard.string(forKey: downloadFolderKey),
           FileManager.default.fileExists(atPath: path) {
            downloadFolder = URL(fileURLWithPath: path)
        } else {
            downloadFolder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        AppLog.info("app", "PhoneBridge \(version) 启动，macOS \(ProcessInfo.processInfo.operatingSystemVersionString)，日志文件 \(AppLog.logFileURL.path)")
    }

    // MARK: - 操作串行化
    // FTP 只有一条控制通道，同一时刻只能有一个命令在途；多个操作并发会报「FTP 通道正在处理上一个命令」。
    // 所有对外入口统一排队（FIFO），内部实现用 perform* 方法、不再重复加锁。
    private var isOperationRunning = false
    private var operationWaiters: [CheckedContinuation<Void, Never>] = []

    private func acquireOperation() async {
        if !isOperationRunning {
            isOperationRunning = true
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            operationWaiters.append(continuation)
        }
    }

    private func releaseOperation() {
        if operationWaiters.isEmpty {
            isOperationRunning = false
        } else {
            let next = operationWaiters.removeFirst()
            next.resume()
        }
    }

    private func serialized<T>(_ body: () async throws -> T) async rethrows -> T {
        await acquireOperation()
        defer { releaseOperation() }
        return try await body()
    }

    // MARK: - Connection

    func connect(address: String, username: String, password: String, port: Int, save: Bool, bookmarkName: String?) async {
        await serialized {
            await performConnect(address: address, username: username, password: password, port: port, save: save, bookmarkName: bookmarkName)
        }
    }

    private func performConnect(address: String, username: String, password: String, port: Int, save: Bool, bookmarkName: String?) async {
        guard let parsed = parseAddress(address, fallbackPort: port) else {
            AppLog.error("vm", "连接地址无效: \(address)")
            errorMessage = FTPError.invalidAddress.localizedDescription
            return
        }
        AppLog.info("vm", "请求连接 \(parsed.host):\(parsed.port)（用户 \(username)）")

        isBusy = true
        defer { isBusy = false }
        connectedBookmarkID = nil   // 直连不对应任何书签，连接项点击刷新由 isConnected 判断
        connectedHistoryID = nil
        do {
            try await client.connect(host: parsed.host, port: parsed.port, username: username, password: password)
            isConnected = true
            hostLabel = parsed.host
            currentPath = await client.currentPath()
            history.removeAll()
            statusMessage = "已连接到 \(parsed.host):\(parsed.port)"
            AppLog.info("vm", "连接成功 \(parsed.host):\(parsed.port)")
            connectedHistoryID = recordConnection(
                name: "\(parsed.host):\(parsed.port)",
                address: address,
                username: username,
                password: password,
                port: parsed.port
            )
            if save {
                let name = bookmarkName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? bookmarkName! : "\(parsed.host):\(parsed.port)"
                let bookmark = SavedConnection(
                    name: name,
                    address: address,
                    username: username,
                    password: password,
                    port: parsed.port
                )
                if !bookmarks.contains(bookmark) {
                    bookmarks.append(bookmark)
                    persistBookmarks()
                }
            }
            await performRefresh()
        } catch {
            AppLog.error("vm", "连接失败 \(parsed.host):\(parsed.port): \(error.localizedDescription)")
            errorMessage = error.localizedDescription
            statusMessage = "连接失败"
        }
    }

    func connectBookmark(_ id: UUID) async {
        await serialized { await performConnectBookmark(id) }
    }

    private func performConnectBookmark(_ id: UUID) async {
        guard let bookmark = bookmarks.first(where: { $0.id == id }) else { return }
        await performConnect(
            address: bookmark.address,
            username: bookmark.username,
            password: bookmark.password,
            port: bookmark.port,
            save: false,
            bookmarkName: nil
        )
        if isConnected { connectedBookmarkID = id }
    }

    func connectHistory(_ id: UUID) async {
        await serialized { await performConnectHistory(id) }
    }

    private func performConnectHistory(_ id: UUID) async {
        guard let entry = connectionHistory.first(where: { $0.id == id }) else { return }
        await performConnect(
            address: entry.address,
            username: entry.username,
            password: entry.password,
            port: entry.port,
            save: false,
            bookmarkName: nil
        )
        if isConnected {
            connectedBookmarkID = bookmarks.first(where: { $0.address == entry.address })?.id
        }
    }

    /// 点击侧边栏标签：已连接的标签再次点击=刷新当前目录；未连接=建立连接。
    /// 整个判断+执行放进同一个串行块，连点两次时第二次会等第一次完成后再判断（走刷新），不会并发重连。
    func activateSidebar(_ selection: SidebarSelection) async {
        await serialized {
            switch selection {
            case .connections:
                if isConnected {
                    await performRefresh()
                } else {
                    showConnectionSheet = true
                }
            case .bookmark(let id):
                if isConnected && connectedBookmarkID == id {
                    await performRefresh()
                } else {
                    sidebarSelection = .bookmark(id)
                    await performConnectBookmark(id)
                }
            case .history(let id):
                if isConnected && connectedHistoryID == id {
                    await performRefresh()
                } else {
                    sidebarSelection = .history(id)
                    await performConnectHistory(id)
                }
            }
        }
    }

    func disconnect() async {
        await serialized { await performDisconnect() }
    }

    private func performDisconnect() async {
        AppLog.info("vm", "断开连接")
        await client.disconnect()
        isConnected = false
        connectedBookmarkID = nil
        connectedHistoryID = nil
        items = []
        currentPath = "/"
        hostLabel = "未连接"
        statusMessage = "已断开连接"
        selectedItemIDs.removeAll()
        history.removeAll()
    }

    func removeBookmark(_ id: UUID) {
        bookmarks.removeAll { $0.id == id }
        persistBookmarks()
    }

    func removeHistory(_ id: UUID) {
        connectionHistory.removeAll { $0.id == id }
        if connectedHistoryID == id { connectedHistoryID = nil }
        if sidebarSelection == .history(id) { sidebarSelection = .connections }
        persistConnectionHistory()
    }

    func clearHistory() {
        connectionHistory.removeAll()
        connectedHistoryID = nil
        if case .history = sidebarSelection { sidebarSelection = .connections }
        persistConnectionHistory()
    }

    // MARK: - Navigation

    func refresh() async {
        await serialized { await performRefresh() }
    }

    private func performRefresh() async {
        guard isConnected else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            items = try await client.list().filter { $0.name != "." && $0.name != ".." }
            currentPath = await client.currentPath()
            statusMessage = "\(items.count) 个项目"
            AppLog.debug("vm", "刷新目录 \(currentPath): \(items.count) 项")
        } catch {
            AppLog.error("vm", "刷新目录失败: \(error.localizedDescription)")
            errorMessage = error.localizedDescription
        }
    }

    func enter(_ item: FTPItem) async {
        await serialized { await performEnter(item) }
    }

    private func performEnter(_ item: FTPItem) async {
        guard item.isDirectory else {
            await performDownload(item)
            return
        }
        history.append(currentPath)
        AppLog.info("vm", "进入目录 \(item.path)")
        do {
            try await client.changeDirectory(item.path)
            currentPath = await client.currentPath()
            selectedItemIDs.removeAll()
            await performRefresh()
        } catch {
            AppLog.error("vm", "进入目录失败 \(item.path): \(error.localizedDescription)")
            errorMessage = error.localizedDescription
        }
    }

    func goUp() async {
        await serialized { await performGoUp() }
    }

    private func performGoUp() async {
        guard isConnected else { return }
        history.append(currentPath)
        do {
            try await client.goUp()
            currentPath = await client.currentPath()
            selectedItemIDs.removeAll()
            await performRefresh()
        } catch {
            AppLog.error("vm", "返回上一级失败: \(error.localizedDescription)")
            errorMessage = error.localizedDescription
        }
    }

    func goBack() async {
        await serialized { await performGoBack() }
    }

    private func performGoBack() async {
        guard let previous = history.popLast() else { return }
        do {
            try await client.changeDirectory(previous)
            currentPath = await client.currentPath()
            selectedItemIDs.removeAll()
            await performRefresh()
        } catch {
            AppLog.error("vm", "后退到 \(previous) 失败: \(error.localizedDescription)")
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - File operations

    func download(_ item: FTPItem) async {
        await serialized { await performDownload(item) }
    }

    private func performDownload(_ item: FTPItem) async {
        guard isConnected, !item.isDirectory else { return }
        let destination = downloadFolder.appendingPathComponent(item.name)
        let transfer = Transfer(id: UUID(), name: item.name, direction: "下载", received: 0, total: nil, state: .running)
        transfers.append(transfer)
        statusMessage = "正在下载 \(item.name)"
        AppLog.info("vm", "开始下载 \(item.path) -> \(destination.path)")

        let handler: @Sendable (Int64, Int64?) -> Void = { [weak self] received, total in
            Task { @MainActor in self?.updateTransfer(id: transfer.id, received: received, total: total) }
        }

        do {
            try await client.download(remotePath: item.path, localURL: destination, progress: handler)
            finishTransfer(id: transfer.id, state: .done)
            statusMessage = "已下载到 \(destination.path)"
        } catch {
            if isCancelled(error) {
                AppLog.info("vm", "下载已取消 \(item.name)")
            } else {
                AppLog.error("vm", "下载失败 \(item.path): \(error.localizedDescription)")
            }
            updateTransfer(id: transfer.id, received: 0, total: nil, state: error is FTPError && isCancelled(error) ? .cancelled : .failed)
            errorMessage = error.localizedDescription
        }
    }

    /// 下载到指定本地路径，供「拖出到访达」使用；不占用传输进度条。
    func download(_ item: FTPItem, to destination: URL) async throws {
        try await serialized { try await performDownloadTo(item, destination: destination) }
    }

    private func performDownloadTo(_ item: FTPItem, destination: URL) async throws {
        guard isConnected, !item.isDirectory else { throw FTPError.notConnected }
        AppLog.info("vm", "拖出下载 \(item.path) -> \(destination.path)")
        try await client.download(remotePath: item.path, localURL: destination, progress: { _, _ in })
    }

    /// FTP 只有一条控制连接，拖出多个文件时用链条串行执行，避免命令交错报 busy。
    private var dragDownloadChain: Task<Void, Never>?

    func downloadForDrag(_ item: FTPItem, to destination: URL, completion: @escaping (Error?) -> Void) {
        let previous = dragDownloadChain
        let task = Task { @MainActor in
            await previous?.value
            do {
                try await self.download(item, to: destination)
                AppLog.info("vm", "拖出下载完成 \(item.name) -> \(destination.path)")
                completion(nil)
            } catch {
                AppLog.error("vm", "拖出下载失败 \(item.name) -> \(destination.path): \(error.localizedDescription)")
                completion(error)
            }
        }
        dragDownloadChain = task
    }

    func uploadFiles(_ urls: [URL]) async {
        await serialized { await performUploadFiles(urls) }
    }

    private func performUploadFiles(_ urls: [URL]) async {
        guard isConnected else { return }
        AppLog.info("vm", "拖入上传 \(urls.count) 项到 \(currentPath)")

        // 展开拖入项：文件夹递归收集为「待建目录 + 待传文件」
        var files: [(url: URL, remote: String, size: Int64)] = []
        var directories: [String] = []
        for url in urls {
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            if isDir.boolValue {
                let base = remotePath(for: url.lastPathComponent)
                directories.append(base)
                collectUploadFiles(in: url, remoteDir: base, files: &files, directories: &directories)
            } else {
                files.append((url, remotePath(for: url.lastPathComponent), fileSize(of: url)))
            }
        }

        AppLog.debug("vm", "上传展开：待建目录 \(directories.count) 个，待传文件 \(files.count) 个")

        guard !files.isEmpty else {
            AppLog.info("vm", "没有可上传的文件（空文件夹或空选择）")
            await performRefresh()
            statusMessage = directories.isEmpty ? "没有可上传的文件" : "已创建空文件夹"
            return
        }

        // 整批上传共用一个进度条：按总字节数汇总，避免逐个文件重置导致进度看起来不准确
        let batchName: String
        if urls.count == 1 {
            batchName = urls[0].lastPathComponent
        } else {
            batchName = "\(urls.count) 个项目"
        }
        let grandTotal: Int64 = files.reduce(0) { $0 + $1.size }
        let batch = Transfer(id: UUID(), name: batchName, direction: "上传", received: 0, total: grandTotal, state: .running)
        transfers.append(batch)
        statusMessage = "正在上传 \(batchName)"

        // 先建目录（浅层优先），再传文件
        directories.sort { $0.count < $1.count }
        for dir in directories {
            do {
                try await client.makeDirectory(dir)
            } catch {
                AppLog.warn("vm", "预建目录失败 \(dir): \(error.localizedDescription)")
            }
        }

        // 预取各目标目录的现有文件名用于检测重名；读取失败则不缓存，后续回退到 SIZE 逐个探测
        var dirCache: [String: Set<String>] = [:]
        var uploadedNames: [String: Set<String>] = [:]
        let targetDirs = Set(files.map { ($0.remote as NSString).deletingLastPathComponent })
        for dir in targetDirs {
            if let names = await client.remoteNames(inDirectory: dir) {
                dirCache[dir] = names
            }
        }

        var completedBytes: Int64 = 0
        var succeeded = 0
        var skipped = 0
        var failed: [(name: String, error: Error)] = []
        var wasCancelled = false
        var batchPolicy: UploadConflictDecision?

        for (index, file) in files.enumerated() {
            // 用户点了取消：状态已被 cancelTransfer 改为 .cancelled，不再继续后续文件
            if transfers.first(where: { $0.id == batch.id })?.state != .running {
                wasCancelled = true
                break
            }

            let url = file.url
            let didStart = url.startAccessingSecurityScopedResource()
            defer { if didStart { url.stopAccessingSecurityScopedResource() } }

            // 重名检测与处理
            let originalName = (file.remote as NSString).lastPathComponent
            let dir = (file.remote as NSString).deletingLastPathComponent
            var targetRemote = file.remote
            if await remotePathExists(file.remote, dirCache: dirCache, uploadedNames: uploadedNames) {
                statusMessage = "「\(originalName)」已存在，等待选择处理方式…"
                let decision: UploadConflictDecision
                if let policy = batchPolicy {
                    decision = policy
                } else {
                    let answer: (UploadConflictDecision, Bool)
                    if let resolver = uploadConflictResolver {
                        answer = await resolver(originalName)
                    } else {
                        answer = await askUploadConflict(fileName: originalName)
                    }
                    decision = answer.0
                    if answer.1 { batchPolicy = decision }
                }
                switch decision {
                case .replace:
                    AppLog.info("vm", "重名文件 \(targetRemote)：替换")
                case .keepBoth:
                    targetRemote = await uniqueRemotePath(for: file.remote, dirCache: dirCache, uploadedNames: uploadedNames)
                    AppLog.info("vm", "重名文件 \(file.remote)：保留两者，改名为 \(targetRemote)")
                case .skip:
                    AppLog.info("vm", "重名文件 \(targetRemote)：跳过")
                    skipped += 1
                    completedBytes += file.size
                    updateTransfer(id: batch.id, received: completedBytes, total: grandTotal)
                    continue
                }
            }
            uploadedNames[dir, default: []].insert((targetRemote as NSString).lastPathComponent)

            if files.count > 1 {
                statusMessage = "正在上传（\(index + 1)/\(files.count)）\(url.lastPathComponent)"
            } else {
                statusMessage = "正在上传 \(url.lastPathComponent)"
            }

            let base = completedBytes
            let handler: @Sendable (Int64, Int64?) -> Void = { [weak self] received, _ in
                let overall = base + received
                Task { @MainActor in self?.updateTransfer(id: batch.id, received: overall, total: grandTotal) }
            }

            do {
                try await client.upload(localURL: url, remotePath: targetRemote, progress: handler)
                succeeded += 1
                completedBytes += file.size
                updateTransfer(id: batch.id, received: completedBytes, total: grandTotal)
            } catch {
                if isCancelled(error) {
                    AppLog.info("vm", "上传已取消 \(url.path)")
                    wasCancelled = true
                    if transfers.first(where: { $0.id == batch.id })?.state == .running {
                        updateTransfer(id: batch.id, received: completedBytes, total: grandTotal, state: .cancelled)
                    }
                    break
                }
                AppLog.error("vm", "上传失败 \(url.path) -> \(targetRemote): \(error.localizedDescription)")
                failed.append((url.lastPathComponent, error))
            }
        }

        let finalMessage: String
        if wasCancelled {
            updateTransfer(id: batch.id, received: completedBytes, total: grandTotal, state: .cancelled)
            finalMessage = "已取消上传"
        } else if failed.isEmpty {
            finishTransfer(id: batch.id, state: .done)
            if skipped == 0 {
                finalMessage = files.count == 1 ? "已上传 \(files[0].url.lastPathComponent)" : "已上传 \(files.count) 个项目"
            } else if succeeded == 0 {
                finalMessage = files.count == 1 ? "已跳过 \(files[0].url.lastPathComponent)" : "已跳过 \(skipped) 个项目"
            } else {
                finalMessage = "已上传 \(succeeded) 个项目，跳过 \(skipped) 个"
            }
        } else if succeeded == 0 && skipped == 0 {
            updateTransfer(id: batch.id, received: completedBytes, total: grandTotal, state: .failed)
            finalMessage = files.count == 1 ? "上传失败" : "上传失败（\(failed.count) 项）"
            errorMessage = failed.map { "\($0.name)（\($0.error.localizedDescription)）" }.joined(separator: "\n")
        } else {
            updateTransfer(id: batch.id, received: completedBytes, total: grandTotal, state: .failed)
            let skippedPart = skipped > 0 ? "，跳过 \(skipped) 个" : ""
            finalMessage = "已上传 \(succeeded) 个\(skippedPart)，\(failed.count) 个失败"
            let detail = failed.map { "\($0.name)（\($0.error.localizedDescription)）" }.joined(separator: "\n")
            errorMessage = "以下 \(failed.count) 项上传失败：\n\(detail)"
        }

        await performRefresh()
        // performRefresh 会把状态栏改成「N 个项目」，上传结果要放在其后写入才不会被覆盖
        statusMessage = finalMessage
    }

    /// 判断远端文件是否已存在：优先查预先拉取的目录列表，未缓存时回退到 SIZE 探测
    private func remotePathExists(_ remote: String, dirCache: [String: Set<String>], uploadedNames: [String: Set<String>]) async -> Bool {
        let ns = remote as NSString
        let dir = ns.deletingLastPathComponent
        let name = ns.lastPathComponent
        if uploadedNames[dir]?.contains(name) == true { return true }
        if let names = dirCache[dir] { return names.contains(name) }
        return await client.remoteFileExists(remote) == true
    }

    /// 生成「保留两者」的不重名远端路径：name.ext -> name (1).ext，依次递增直到不冲突
    private func uniqueRemotePath(for remote: String, dirCache: [String: Set<String>], uploadedNames: [String: Set<String>]) async -> String {
        let ns = remote as NSString
        let dir = ns.deletingLastPathComponent
        let fileName = ns.lastPathComponent
        let ext = (fileName as NSString).pathExtension
        let base = ext.isEmpty ? fileName : (fileName as NSString).deletingPathExtension
        var index = 1
        while true {
            let candidate = ext.isEmpty ? "\(base) (\(index))" : "\(base) (\(index)).\(ext)"
            let full = dir == "/" ? "/\(candidate)" : "\(dir)/\(candidate)"
            let taken: Bool
            if uploadedNames[dir]?.contains(candidate) == true {
                taken = true
            } else if let names = dirCache[dir] {
                taken = names.contains(candidate)
            } else {
                taken = await client.remoteFileExists(full) == true
            }
            if !taken { return full }
            index += 1
        }
    }

    /// 重名冲突对话框：替换 / 保留两者 / 跳过，并可勾选「本次其余冲突同样处理」
    private func askUploadConflict(fileName: String) async -> (UploadConflictDecision, Bool) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "「\(fileName)」已存在"
        alert.informativeText = "当前目录已有同名文件，请选择处理方式。"
        alert.addButton(withTitle: "替换")
        alert.addButton(withTitle: "保留两者")
        alert.addButton(withTitle: "跳过")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "本次其余冲突同样处理"

        let response: NSApplication.ModalResponse
        if let window = NSApp.keyWindow ?? NSApp.windows.first(where: { $0.isVisible }) {
            response = await withCheckedContinuation { (continuation: CheckedContinuation<NSApplication.ModalResponse, Never>) in
                alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            }
        } else {
            response = alert.runModal()
        }
        let applyToRest = alert.suppressionButton?.state == .on
        switch response {
        case .alertFirstButtonReturn:
            return (.replace, applyToRest)
        case .alertSecondButtonReturn:
            return (.keepBoth, applyToRest)
        default:
            return (.skip, applyToRest)
        }
    }

    private func fileSize(of url: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func collectUploadFiles(in directory: URL, remoteDir: String,
                                    files: inout [(url: URL, remote: String, size: Int64)],
                                    directories: inout [String]) {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for child in children {
            let isDir = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let remote = remoteDir + "/" + child.lastPathComponent
            if isDir {
                directories.append(remote)
                collectUploadFiles(in: child, remoteDir: remote, files: &files, directories: &directories)
            } else {
                files.append((child, remote, fileSize(of: child)))
            }
        }
    }

    func rename(_ item: FTPItem, to newName: String) async {
        await serialized { await performRename(item, to: newName) }
    }

    private func performRename(_ item: FTPItem, to newName: String) async {
        guard isConnected else { return }
        do {
            try await client.rename(from: item, to: newName)
            statusMessage = "已重命名为 \(newName)"
            await performRefresh()
        } catch {
            AppLog.error("vm", "重命名失败 \(item.path) -> \(newName): \(error.localizedDescription)")
            errorMessage = error.localizedDescription
        }
    }

    func delete(_ items: [FTPItem]) async {
        await serialized { await performDelete(items) }
    }

    private func performDelete(_ items: [FTPItem]) async {
        guard isConnected, !items.isEmpty else { return }
        AppLog.info("vm", "删除 \(items.count) 项: \(items.map(\.name).joined(separator: ", "))")
        let total = items.count
        var succeeded = 0
        var failed: [(item: FTPItem, error: Error)] = []
        lastDeleteProgressUpdate = .distantPast

        for (index, item) in items.enumerated() {
            deleteProgress = DeleteProgress(name: item.name, processed: 0, batchIndex: index + 1, batchTotal: total)
            if total > 1 {
                statusMessage = "正在删除（\(index + 1)/\(total)）：\(item.name)"
            } else {
                statusMessage = "正在删除 \(item.name)…"
            }
            do {
                let handler: @Sendable (Int) -> Void = { [weak self] count in
                    Task { @MainActor [weak self] in
                        guard let self, self.deleteProgress != nil else { return }
                        // 递归删除会产生大量进度回调，节流到约 10 次/秒，避免高频刷新拖慢界面
                        let now = Date()
                        if count > 1, now.timeIntervalSince(self.lastDeleteProgressUpdate) < 0.1 { return }
                        self.lastDeleteProgressUpdate = now
                        self.deleteProgress?.processed = count
                    }
                }
                try await client.delete(item, onProgress: handler)
                succeeded += 1
            } catch {
                AppLog.error("vm", "删除失败 \(item.path): \(error.localizedDescription)")
                failed.append((item, error))
            }
        }
        deleteProgress = nil

        selectedItemIDs.subtract(items.map(\.id))
        var finalMessage: String
        if failed.isEmpty {
            finalMessage = total == 1 ? "已删除 \(items[0].name)" : "已删除 \(total) 项"
        } else if succeeded == 0, total == 1 {
            finalMessage = "删除失败"
            errorMessage = failed[0].error.localizedDescription
        } else {
            finalMessage = "已删除 \(succeeded) 项，\(failed.count) 项失败"
            let detail = failed.map { "\($0.item.name)（\($0.error.localizedDescription)）" }.joined(separator: "\n")
            errorMessage = "以下 \(failed.count) 项删除失败：\n\(detail)"
        }
        await performRefresh()
        // performRefresh 会把状态栏改成「N 个项目」，删除结果要放在其后写入才不会被覆盖
        statusMessage = finalMessage
    }

    /// 批量下载所选文件（跳过文件夹）
    func download(_ items: [FTPItem]) async {
        await serialized {
            for item in items where !item.isDirectory {
                await performDownload(item)
            }
        }
    }

    func newFolder(named name: String) async {
        await serialized { await performNewFolder(named: name) }
    }

    private func performNewFolder(named name: String) async {
        guard isConnected else { return }
        do {
            try await client.makeDirectory(name)
            statusMessage = "已新建文件夹 \(name)"
            await performRefresh()
        } catch {
            AppLog.error("vm", "新建文件夹失败 \(name): \(error.localizedDescription)")
            errorMessage = error.localizedDescription
        }
    }

    func cancelTransfer(id: UUID) {
        guard let transfer = transfers.first(where: { $0.id == id }), transfer.state == .running else { return }
        AppLog.info("vm", "取消传输 \(transfer.name)")
        awaitTransferCancel()
        updateTransfer(id: id, received: transfer.received, total: transfer.total, state: .cancelled)
    }

    private func awaitTransferCancel() {
        Task { await client.cancelTransfer() }
    }

    func chooseDownloadFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "选择"
        if panel.runModal() == .OK, let url = panel.url {
            downloadFolder = url
            UserDefaults.standard.set(url.path, forKey: downloadFolderKey)
        }
    }

    func clearFinishedTransfers() {
        transfers.removeAll { $0.state != .running }
    }

    // MARK: - Helpers

    private func updateTransfer(id: UUID, received: Int64, total: Int64?, state: Transfer.State? = nil) {
        guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
        // 进度回调经异步 Task 派发，可能晚于完成/取消到达；此时忽略，避免把 100% 改回 99%。
        if state == nil, transfers[index].state != .running { return }
        // 进度只增不减：迟到的旧回调不会让进度条倒退
        transfers[index].received = max(transfers[index].received, received)
        if let total, total > 0 { transfers[index].total = total }
        if let state { transfers[index].state = state }
    }

    /// 完成时用数组里的最新进度（局部 transfer 快照的 total 恒为 nil，不能用来更新），
    /// 并把 received 拉满到 total，确保进度条到 100% 而不是停在 99%。
    private func finishTransfer(id: UUID, state: Transfer.State) {
        guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
        if let total = transfers[index].total, total > 0 {
            transfers[index].received = total
        }
        transfers[index].state = state
    }

    private func remotePath(for name: String) -> String {
        currentPath == "/" ? "/\(name)" : "\(currentPath)/\(name)"
    }

    private func isCancelled(_ error: Error) -> Bool {
        if let ftpError = error as? FTPError, case .cancelled = ftpError { return true }
        return false
    }

    private func parseAddress(_ raw: String, fallbackPort: Int) -> (host: String, port: Int)? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        if !text.contains("://") { text = "ftp://" + text }
        guard let url = URL(string: text), let host = url.host else { return nil }
        return (host, url.port ?? fallbackPort)
    }

    private func persistBookmarks() {
        guard let data = try? JSONEncoder().encode(bookmarks) else { return }
        UserDefaults.standard.set(data, forKey: bookmarksKey)
    }

    private func persistConnectionHistory() {
        guard let data = try? JSONEncoder().encode(connectionHistory) else { return }
        UserDefaults.standard.set(data, forKey: connectionHistoryKey)
    }

    /// 连接成功后记录历史：按 host:port 去重，命中则复用原 UUID（避免重连后 id 变化导致刷新判断失效），
    /// 并更新凭据、移到最前；最多保留 maxHistoryCount 条。
    @discardableResult
    private func recordConnection(name: String, address: String, username: String, password: String, port: Int) -> UUID {
        let id: UUID
        if let index = connectionHistory.firstIndex(where: { $0.name == name }) {
            id = connectionHistory[index].id
            connectionHistory.remove(at: index)
        } else {
            id = UUID()
        }
        connectionHistory.insert(
            SavedConnection(id: id, name: name, address: address,
                            username: username, password: password, port: port),
            at: 0
        )
        if connectionHistory.count > maxHistoryCount {
            connectionHistory = Array(connectionHistory.prefix(maxHistoryCount))
        }
        persistConnectionHistory()
        return id
    }

}
