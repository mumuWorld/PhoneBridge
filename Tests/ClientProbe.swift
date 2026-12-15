import Foundation

func log(_ s: String) {
    FileHandle.standardOutput.write(Data((s + "\n").utf8))
}

@main
struct ClientProbe {
    static func main() async {
        let host = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "127.0.0.1"
        let port = CommandLine.arguments.count > 2 ? Int(CommandLine.arguments[2]) ?? 2121 : 2121

        let client = FTPClient()
        log("[probe] connect \(host):\(port)")
        do {
            try await client.connect(host: host, port: port, username: "anonymous", password: "")
            log("[probe] CONNECT OK, path=\(await client.currentPath())")
            let items = try await client.list()
            log("[probe] LIST OK, count=\(items.count)")
            for item in items.prefix(8) {
                log("        - \(item.isDirectory ? "[D]" : "[F]") \(item.name)  \(item.sizeText)")
            }
            if let firstDir = items.first(where: { $0.isDirectory }) {
                try await client.changeDirectory(firstDir.path)
                log("[probe] CWD \(firstDir.name) -> \(await client.currentPath())")
                let sub = try await client.list()
                log("[probe] LIST(sub) OK, count=\(sub.count)")
            }

            // 上传测试：制造一个 200KB 临时文件，观察进度是否走到 100%
            let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("probe-upload.bin")
            let payload = Data(repeating: 0x41, count: 200 * 1024)
            try payload.write(to: tmp)
            log("[probe] UPLOAD start, size=\(payload.count)")
            var lastPct = 0
            try await client.upload(localURL: tmp, remotePath: "/probe-upload.bin") { received, total in
                let pct = total.map { Int(Double(received) / Double($0) * 100) } ?? -1
                if pct != lastPct {
                    lastPct = pct
                    log("[probe] UPLOAD progress \(pct)% (\(received)/\(total.map(String.init) ?? "nil"))")
                }
            }
            log("[probe] UPLOAD DONE, lastPct=\(lastPct)%")
        } catch {
            log("[probe] FAILED: \(error.localizedDescription)")
        }
        exit(0)
    }
}
