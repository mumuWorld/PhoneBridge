import SwiftUI

struct ConnectionView: View {
    @EnvironmentObject var viewModel: FTPViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var address = "ftp://192.168.1.10:2121"
    @State private var username = "anonymous"
    @State private var password = ""
    @State private var port = "21"
    @State private var saveBookmark = false
    @State private var bookmarkName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("连接 FTP 服务器")
                .font(.headline)

            Form {
                TextField("地址", text: $address)
                    .help("例如 ftp://192.168.1.10:2121，也可只填 IP")
                TextField("端口", text: $port)
                    .help("地址中已带端口时以地址为准")
                TextField("用户名", text: $username)
                SecureField("密码", text: $password)

                Toggle("保存为书签", isOn: $saveBookmark)
                if saveBookmark {
                    TextField("书签名称", text: $bookmarkName)
                }
            }
            .frame(minWidth: 380)

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("连接") {
                    let portValue = Int(port) ?? 21
                    Task {
                        await viewModel.connect(
                            address: address,
                            username: username,
                            password: password,
                            port: portValue,
                            save: saveBookmark,
                            bookmarkName: bookmarkName
                        )
                        dismiss()
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}
