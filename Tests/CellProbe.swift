import AppKit

// 复刻 ContentView.swift 中 createCell 的约束逻辑，验证视图层级顺序。
// 用法: cellprobe old | new
let mode = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "new"

func makeCell(identifier: String, withImage: Bool, oldOrder: Bool) -> NSTableCellView {
    let cell = NSTableCellView()
    cell.identifier = NSUserInterfaceItemIdentifier(identifier)
    let text = NSTextField(labelWithString: "")
    text.translatesAutoresizingMaskIntoConstraints = false
    text.lineBreakMode = .byTruncatingTail
    cell.textField = text

    if oldOrder {
        // 旧顺序：先激活含 text 的跨层级约束，此时 text 尚未加入 cell —— 会崩
        if withImage {
            let image = NSImageView()
            image.translatesAutoresizingMaskIntoConstraints = false
            cell.imageView = image
            cell.addSubview(image)
            NSLayoutConstraint.activate([
                image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                image.widthAnchor.constraint(equalToConstant: 18),
                image.heightAnchor.constraint(equalToConstant: 18),
                text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 6),
            ])
        } else {
            NSLayoutConstraint.activate([
                text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            ])
        }
        cell.addSubview(text)
        NSLayoutConstraint.activate([
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
    } else {
        // 新顺序：先把所有子视图加入，再统一激活约束
        cell.addSubview(text)
        var constraints: [NSLayoutConstraint] = [
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ]
        if withImage {
            let image = NSImageView()
            image.translatesAutoresizingMaskIntoConstraints = false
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
    }
    return cell
}

// 放进真实 NSTableView 并强制布局，确保 cell 真正参与布局
let tableView = NSTableView()
let scroll = NSScrollView()
scroll.documentView = tableView
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                      styleMask: [], backing: .buffered, defer: false)
window.contentView = scroll

let nameCell = makeCell(identifier: "name", withImage: true, oldOrder: (mode == "old"))
let sizeCell = makeCell(identifier: "size", withImage: false, oldOrder: (mode == "old"))
nameCell.textField?.stringValue = "DCIM"
sizeCell.textField?.stringValue = "1.0 KB"
window.layoutIfNeeded()
print("CELLPROBE OK mode=\(mode)")
