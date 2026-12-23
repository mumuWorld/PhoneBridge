import SwiftUI
import UniformTypeIdentifiers
import AppKit

struct ContentView: View {
    @EnvironmentObject var viewModel: FTPViewModel
    @State private var renameTarget: FTPItem?
    @State private var renameText = ""
    @State private var isRenaming = false
    @State private var newFolderName = ""
    @State private var isCreatingFolder = false
    @State private var isChoosingUpload = false

    var body: some View {
        NavigationSplitView {
            SidebarView()
        } detail: {
            DetailView(
                renameTarget: $renameTarget,
                renameText: $renameText,
                isRenaming: $isRenaming,
                newFolderName: $newFolderName,
                isCreatingFolder: $isCreatingFolder,
                isChoosingUpload: $isChoosingUpload
            )
        }
        .navigationTitle("PhoneFiles")
        .sheet(isPresented: $viewModel.showConnectionSheet) {
            ConnectionView()
                .environmentObject(viewModel)
        }
        .fileImporter(
            isPresented: $isChoosingUpload,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                Task { await viewModel.uploadFiles(urls) }
            case .failure(let error):
                viewModel.errorMessage = error.localizedDescription
            }
        }
        .alert("错误", isPresented: Binding(
            get: { viewModel.errorMessage != nil },
            set: { if !$0 { viewModel.errorMessage = nil } }
        ), presenting: viewModel.errorMessage) { _ in
            Button("好", role: .cancel) {}
        } message: { message in
            Text(message)
        }
        .alert("重命名", isPresented: $isRenaming, presenting: renameTarget) { target in
            TextField("新名称", text: $renameText)
            Button("取消", role: .cancel) {}
            Button("重命名") {
                Task {
                    await viewModel.rename(target, to: renameText)
                    renameTarget = nil
                }
            }
        } message: { target in
            Text("将 \(target.name) 重命名为：")
        }
        .alert("新建文件夹", isPresented: $isCreatingFolder) {
            TextField("文件夹名称", text: $newFolderName)
            Button("取消", role: .cancel) {}
            Button("创建") {
                let name = newFolderName
                Task { await viewModel.newFolder(named: name) }
            }
        } message: {
            Text("在当前目录创建文件夹")
        }
    }
}

private struct SidebarView: View {
    @EnvironmentObject var viewModel: FTPViewModel

    var body: some View {
        List(selection: $viewModel.sidebarSelection) {
            Section("位置") {
                Button {
                    viewModel.showConnectionSheet = true
                } label: {
                    Label("新建连接", systemImage: "plus.circle")
                }
                .buttonStyle(.plain)

                if viewModel.isConnected {
                    HStack {
                        Label(viewModel.hostLabel, systemImage: "server.rack")
                            .contentShape(Rectangle())
                            .onTapGesture { Task { await viewModel.activateSidebar(.connections) } }
                        Spacer()
                        Button {
                            Task { await viewModel.disconnect() }
                        } label: {
                            Image(systemName: "rectangle.portrait.and.arrow.right")
                        }
                        .buttonStyle(.borderless)
                        .help("断开连接")
                    }
                    .tag(SidebarSelection.connections)
                }
            }

            Section("书签") {
                ForEach(viewModel.bookmarks) { bookmark in
                    HStack {
                        Label(bookmark.name, systemImage: "bookmark")
                            .contentShape(Rectangle())
                            .onTapGesture { Task { await viewModel.activateSidebar(.bookmark(bookmark.id)) } }
                        Spacer()
                        Button(role: .destructive) {
                            viewModel.removeBookmark(bookmark.id)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                    }
                    .tag(SidebarSelection.bookmark(bookmark.id))
                }
            }

            if !viewModel.connectionHistory.isEmpty {
                Section {
                    ForEach(viewModel.connectionHistory) { entry in
                        HStack {
                            Label(entry.name, systemImage: "clock.arrow.circlepath")
                                .contentShape(Rectangle())
                                .onTapGesture { Task { await viewModel.activateSidebar(.history(entry.id)) } }
                            Spacer()
                            Button(role: .destructive) {
                                viewModel.removeHistory(entry.id)
                            } label: {
                                Image(systemName: "xmark.circle")
                            }
                            .buttonStyle(.borderless)
                            .help("从历史中移除")
                        }
                        .tag(SidebarSelection.history(entry.id))
                    }
                } header: {
                    HStack {
                        Text("最近连接")
                        Spacer()
                        Button("清空") {
                            viewModel.clearHistory()
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .frame(minWidth: 210)
    }
}

private struct DetailView: View {
    @EnvironmentObject var viewModel: FTPViewModel
    @Binding var renameTarget: FTPItem?
    @Binding var renameText: String
    @Binding var isRenaming: Bool
    @Binding var newFolderName: String
    @Binding var isCreatingFolder: Bool
    @Binding var isChoosingUpload: Bool

    var body: some View {
        VStack(spacing: 0) {
            FileListView(
                renameTarget: $renameTarget,
                renameText: $renameText,
                isRenaming: $isRenaming
            )

            if let progress = viewModel.deleteProgress {
                DeleteProgressBar(progress: progress)
            }

            if let transfer = activeTransfer {
                TransferBar(transfer: transfer)
            }

            Divider()
            HStack {
                Text(viewModel.statusMessage)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Text(viewModel.currentPath)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .font(.caption)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    Task { await viewModel.goBack() }
                } label: {
                    Label("后退", systemImage: "chevron.left")
                }
                .disabled(!viewModel.canGoBack)
                .help("后退")
            }

            ToolbarItem(placement: .navigation) {
                Button {
                    Task { await viewModel.goUp() }
                } label: {
                    Label("上一级", systemImage: "arrow.up.to.line")
                }
                .disabled(!viewModel.isConnected)
                .help("上一级目录")
            }

            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await viewModel.refresh() }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .disabled(!viewModel.isConnected)
                .help("刷新")
            }

            ToolbarItem(placement: .primaryAction) {
                Button {
                    isCreatingFolder = true
                    newFolderName = ""
                } label: {
                    Label("新建文件夹", systemImage: "folder.badge.plus")
                }
                .disabled(!viewModel.isConnected)
                .help("新建文件夹")
            }

            ToolbarItem(placement: .primaryAction) {
                Button {
                    isChoosingUpload = true
                } label: {
                    Label("上传", systemImage: "square.and.arrow.up")
                }
                .disabled(!viewModel.isConnected)
                .help("上传文件到当前目录")
            }

            ToolbarItem(placement: .primaryAction) {
                Button {
                    viewModel.chooseDownloadFolder()
                } label: {
                    Label("下载位置", systemImage: "folder")
                }
                .help("选择下载文件夹")
            }
        }
        .navigationTitle(viewModel.isConnected ? (viewModel.currentPath == "/" ? "手机存储" : (viewModel.currentPath as NSString).lastPathComponent) : "PhoneFiles")
    }

    private var activeTransfer: Transfer? {
        viewModel.transfers.first { $0.state == .running } ?? viewModel.transfers.last
    }
}

private struct FileListView: View {
    @EnvironmentObject var viewModel: FTPViewModel
    @Binding var renameTarget: FTPItem?
    @Binding var renameText: String
    @Binding var isRenaming: Bool

    var body: some View {
        FileTable(
            items: viewModel.items,
            selection: $viewModel.selectedItemIDs,
            onOpen: { item in Task { await viewModel.enter(item) } },
            onDownload: { item in Task { await viewModel.download(item) } },
            onDownloadItems: { items in Task { await viewModel.download(items) } },
            onRename: { item in
                renameTarget = item
                renameText = item.name
                isRenaming = true
            },
            onDelete: { items in Task { await viewModel.delete(items) } },
            onDropFiles: { urls in Task { await viewModel.uploadFiles(urls) } },
            onDragOut: { item, url, completion in
                viewModel.downloadForDrag(item, to: url, completion: completion)
            }
        )
        .overlay {
            if !viewModel.isConnected {
                VStack(spacing: 12) {
                    Image(systemName: "server.rack")
                        .font(.system(size: 44))
                        .foregroundStyle(.secondary)
                    Text("连接手机 FTP 服务后即可管理文件")
                        .foregroundStyle(.secondary)
                    Button("新建连接") {
                        viewModel.showConnectionSheet = true
                    }
                }
            } else if viewModel.items.isEmpty && !viewModel.isBusy {
                Text("此文件夹为空")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// NSTableView 没有 tableView(_:menuFor:event:) 这个 delegate 方法（那是 NSOutlineView 的），
// 右键菜单必须重写 NSView 的 menu(for:)；用子类转发给 Coordinator 构造菜单。
private final class ContextMenuTableView: NSTableView {
    var menuProvider: ((NSEvent) -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        menuProvider?(event) ?? super.menu(for: event)
    }
}

// 用 AppKit NSTableView 实现文件列表：macOS 上 SwiftUI List + selection 会吞掉双击事件，
// 而 NSTableView 的 doubleAction 是系统级双击，稳定可靠。
private struct FileTable: NSViewRepresentable {
    let items: [FTPItem]
    @Binding var selection: Set<FTPItem.ID>
    let onOpen: (FTPItem) -> Void
    let onDownload: (FTPItem) -> Void
    let onDownloadItems: ([FTPItem]) -> Void
    let onRename: (FTPItem) -> Void
    let onDelete: ([FTPItem]) -> Void
    let onDropFiles: ([URL]) -> Void
    let onDragOut: (FTPItem, URL, @escaping (Error?) -> Void) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        let tableView = ContextMenuTableView()
        tableView.style = .inset
        tableView.rowHeight = 26
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        tableView.target = context.coordinator
        tableView.doubleAction = #selector(Coordinator.doubleClicked(_:))
        tableView.allowsMultipleSelection = true   // 支持 ⌘/Shift 多选
        context.coordinator.tableView = tableView
        tableView.menuProvider = { [weak coordinator = context.coordinator] event in
            coordinator?.menu(for: event) ?? nil
        }

        let nameCol = NSTableColumn(identifier: .init("name"))
        nameCol.title = "名称"
        nameCol.width = 300
        nameCol.resizingMask = .autoresizingMask
        tableView.addTableColumn(nameCol)

        let sizeCol = NSTableColumn(identifier: .init("size"))
        sizeCol.title = "大小"
        sizeCol.width = 90
        tableView.addTableColumn(sizeCol)

        let dateCol = NSTableColumn(identifier: .init("date"))
        dateCol.title = "修改日期"
        dateCol.width = 170
        tableView.addTableColumn(dateCol)

        // 注册为拖放目标：允许从访达把文件/文件夹拖入上传
        tableView.registerForDraggedTypes([.fileURL])
        // 允许作为拖拽源：把远程文件拖出到访达（通过文件承诺，松手时才下载）
        tableView.setDraggingSourceOperationMask(.copy, forLocal: false)
        tableView.dataSource = context.coordinator
        tableView.delegate = context.coordinator
        scrollView.documentView = tableView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let tableView = scrollView.documentView as? NSTableView else { return }
        context.coordinator.parent = self
        // 只有文件列表本身变化时才 reloadData。
        // 状态栏文字 / 传输进度等刷新也会走到这里，若无条件 reloadData，
        // 删除大文件夹或上传时的每次进度刷新都会整表重建，界面会明显卡顿。
        if context.coordinator.lastItems != items {
            context.coordinator.lastItems = items
            tableView.reloadData()
        }
        let desired = IndexSet(items.indices.filter { selection.contains(items[$0].id) })
        if tableView.selectedRowIndexes != desired {
            context.coordinator.isSyncingSelection = true
            tableView.selectRowIndexes(desired, byExtendingSelection: false)
            context.coordinator.isSyncingSelection = false
        }
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSFilePromiseProviderDelegate {
        var parent: FileTable
        weak var tableView: NSTableView?
        var isSyncingSelection = false
        var lastItems: [FTPItem]?

        init(_ parent: FileTable) { self.parent = parent }

        func numberOfRows(in tableView: NSTableView) -> Int { parent.items.count }

        // MARK: 拖出下载（列表 → 访达）
        // 远程文件此刻还在手机上，先用文件承诺占位；访达松手落到具体目录时才回调下载。
        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard row < parent.items.count else { return nil }
            let item = parent.items[row]
            guard !item.isDirectory else { return nil } // 文件夹拖出暂不支持，避免递归下载语义不清
            let ext = (item.name as NSString).pathExtension
            let fileType = UTType(filenameExtension: ext)?.identifier ?? UTType.data.identifier
            let provider = NSFilePromiseProvider(fileType: fileType, delegate: self)
            provider.userInfo = item
            return provider
        }

        func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider,
                                 fileNameForType fileType: String) -> String {
            (filePromiseProvider.userInfo as? FTPItem)?.name ?? "file"
        }

        func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider,
                                 writePromiseTo url: URL,
                                 completionHandler: @escaping (Error?) -> Void) {
            guard let item = filePromiseProvider.userInfo as? FTPItem else {
                completionHandler(FTPError.fileReadFailed)
                return
            }
            parent.onDragOut(item, url, completionHandler)
        }

        // MARK: 拖放上传（访达 → 列表）
        func tableView(_ tableView: NSTableView,
                       validateDrop info: NSDraggingInfo,
                       proposedRow row: Int,
                       proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
            guard info.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: nil) else { return [] }
            return .copy
        }

        func tableView(_ tableView: NSTableView,
                       acceptDrop info: NSDraggingInfo,
                       row: Int,
                       dropOperation: NSTableView.DropOperation) -> Bool {
            guard let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL],
                  !urls.isEmpty else { return false }
            parent.onDropFiles(urls)
            return true
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard row < parent.items.count else { return nil }
            let item = parent.items[row]
            let identifier = tableColumn?.identifier ?? NSUserInterfaceItemIdentifier("unknown")
            let cellID = identifier

            if identifier.rawValue == "name" {
                let cell = tableView.makeView(withIdentifier: cellID, owner: self) as? NSTableCellView
                    ?? createCell(identifier: cellID, withImage: true)
                cell.textField?.stringValue = item.name
                cell.imageView?.image = NSImage(
                    systemSymbolName: item.isDirectory ? "folder.fill" : "doc.text",
                    accessibilityDescription: nil
                )
                cell.imageView?.contentTintColor = item.isDirectory ? NSColor.systemBlue : NSColor.secondaryLabelColor
                return cell
            }

            let cell = tableView.makeView(withIdentifier: cellID, owner: self) as? NSTableCellView
                ?? createCell(identifier: cellID, withImage: false)
            cell.textField?.stringValue = identifier.rawValue == "size" ? item.sizeText : item.modifiedText
            cell.textField?.font = NSFont.systemFont(ofSize: 12)
            cell.textField?.textColor = NSColor.secondaryLabelColor
            return cell
        }

        private func createCell(identifier: NSUserInterfaceItemIdentifier, withImage: Bool) -> NSTableCellView {
            let cell = NSTableCellView()
            cell.identifier = identifier

            let text = NSTextField(labelWithString: "")
            text.translatesAutoresizingMaskIntoConstraints = false
            text.lineBreakMode = .byTruncatingTail
            cell.textField = text
            // 必须先把所有子视图加入 cell，再激活约束；否则跨层级约束会抛异常崩溃。
            cell.addSubview(text)

            var constraints: [NSLayoutConstraint] = [
                text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ]

            if withImage {
                let image = NSImageView()
                image.translatesAutoresizingMaskIntoConstraints = false
                image.imageScaling = .scaleProportionallyUpOrDown
                cell.imageView = image
                cell.addSubview(image)
                constraints += [
                    image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    image.widthAnchor.constraint(equalToConstant: 18),
                    image.heightAnchor.constraint(equalToConstant: 18),
                    text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 6),
                ]
            } else {
                constraints.append(text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4))
            }

            NSLayoutConstraint.activate(constraints)
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncingSelection, let tableView = tableView else { return }
            let ids = Set(tableView.selectedRowIndexes.compactMap { row in
                row < parent.items.count ? parent.items[row].id : nil
            })
            if parent.selection != ids {
                parent.selection = ids
            }
        }

        @objc func doubleClicked(_ tableView: NSTableView) {
            let row = tableView.clickedRow
            guard row >= 0, row < parent.items.count else { return }
            let item = parent.items[row]
            if item.isDirectory {
                parent.onOpen(item)
            } else {
                parent.onDownload(item)
            }
        }

        func menu(for event: NSEvent) -> NSMenu? {
            guard let tableView else { return nil }
            let point = tableView.convert(event.locationInWindow, from: nil)
            let row = tableView.row(at: point)
            guard row >= 0, row < parent.items.count else { return nil }

            // 右键已选中的行 → 作用于全部选中项；右键未选中的行 → 只选中并作用于该行
            let selectedRows = tableView.selectedRowIndexes
            var targets: [FTPItem]
            if selectedRows.contains(row) {
                targets = selectedRows.compactMap { $0 < parent.items.count ? parent.items[$0] : nil }
            } else {
                tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                targets = [parent.items[row]]
            }
            guard !targets.isEmpty else { return nil }

            let menu = NSMenu()
            if targets.count == 1 {
                let item = targets[0]
                if item.isDirectory {
                    let open = NSMenuItem(title: "打开", action: #selector(openAction(_:)), keyEquivalent: "")
                    open.target = self
                    open.representedObject = item
                    menu.addItem(open)
                } else {
                    let download = NSMenuItem(title: "下载", action: #selector(downloadAction(_:)), keyEquivalent: "")
                    download.target = self
                    download.representedObject = item
                    menu.addItem(download)
                }
                let rename = NSMenuItem(title: "重命名 / 移动", action: #selector(renameAction(_:)), keyEquivalent: "")
                rename.target = self
                rename.representedObject = item
                menu.addItem(rename)
                menu.addItem(NSMenuItem.separator())
                let delete = NSMenuItem(title: "删除", action: #selector(deleteAction(_:)), keyEquivalent: "")
                delete.target = self
                delete.representedObject = item
                menu.addItem(delete)
            } else {
                let files = targets.filter { !$0.isDirectory }
                if !files.isEmpty {
                    let download = NSMenuItem(title: "下载所选项（\(files.count) 项）", action: #selector(downloadItemsAction(_:)), keyEquivalent: "")
                    download.target = self
                    download.representedObject = files
                    menu.addItem(download)
                }
                let delete = NSMenuItem(title: "删除所选项（\(targets.count) 项）", action: #selector(deleteItemsAction(_:)), keyEquivalent: "")
                delete.target = self
                delete.representedObject = targets
                menu.addItem(delete)
            }
            return menu
        }

        private func item(from sender: Any?) -> FTPItem? {
            (sender as? NSMenuItem)?.representedObject as? FTPItem
        }

        @objc private func openAction(_ sender: Any?) {
            if let item = item(from: sender) { parent.onOpen(item) }
        }

        @objc private func downloadAction(_ sender: Any?) {
            if let item = item(from: sender) { parent.onDownload(item) }
        }

        @objc private func renameAction(_ sender: Any?) {
            if let item = item(from: sender) { parent.onRename(item) }
        }

        @objc private func downloadItemsAction(_ sender: Any?) {
            if let items = (sender as? NSMenuItem)?.representedObject as? [FTPItem] {
                parent.onDownloadItems(items)
            }
        }

        @objc private func deleteAction(_ sender: Any?) {
            guard let item = item(from: sender) else { return }
            confirmDelete([item])
        }

        @objc private func deleteItemsAction(_ sender: Any?) {
            guard let items = (sender as? NSMenuItem)?.representedObject as? [FTPItem] else { return }
            confirmDelete(items)
        }

        private func confirmDelete(_ items: [FTPItem]) {
            guard !items.isEmpty else { return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            if items.count == 1 {
                let item = items[0]
                if item.isDirectory {
                    alert.messageText = "确定删除文件夹「\(item.name)」吗？"
                    alert.informativeText = "文件夹内的全部内容（含子文件夹）都会被删除，且无法撤销。"
                } else {
                    alert.messageText = "确定删除「\(item.name)」吗？"
                    alert.informativeText = "删除后无法撤销。"
                }
            } else {
                let dirCount = items.filter { $0.isDirectory }.count
                alert.messageText = "确定删除选中的 \(items.count) 个项目吗？"
                alert.informativeText = dirCount > 0
                    ? "其中 \(dirCount) 个文件夹的全部内容也会被删除，且无法撤销。"
                    : "删除后无法撤销。"
            }
            let confirm = alert.addButton(withTitle: "删除")
            confirm.hasDestructiveAction = true
            alert.addButton(withTitle: "取消")
            if let window = tableView?.window {
                alert.beginSheetModal(for: window) { [weak self] response in
                    guard response == .alertFirstButtonReturn, let self else { return }
                    self.parent.onDelete(items)
                }
            } else if alert.runModal() == .alertFirstButtonReturn {
                parent.onDelete(items)
            }
        }
    }
}

private struct DeleteProgressBar: View {
    let progress: DeleteProgress

    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(title)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Text(detail)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial)
    }

    private var title: String {
        if progress.batchTotal > 1 {
            return "正在删除（\(progress.batchIndex)/\(progress.batchTotal)）\(progress.name)"
        }
        return "正在删除 \(progress.name)"
    }

    private var detail: String {
        progress.processed > 0 ? "已处理 \(progress.processed) 项" : "请稍候…"
    }
}

private struct TransferBar: View {
    @EnvironmentObject var viewModel: FTPViewModel
    let transfer: Transfer

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("\(transfer.direction) \(transfer.name)")
                    .lineLimit(1)
                Spacer()
                if transfer.state == .running {
                    Button("取消") {
                        viewModel.cancelTransfer(id: transfer.id)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                } else {
                    Button("清除") { viewModel.clearFinishedTransfers() }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
            }
            HStack(spacing: 8) {
                ProgressView(value: transfer.progress)
                Text("\(Int((transfer.progress * 100).rounded()))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 38, alignment: .trailing)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial)
    }
}
