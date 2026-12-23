# PhoneBridge

Mac 端安卓手机文件管理工具：基于局域网 FTP，支持浏览、上传、下载、重命名与删除，仿访达单窗口。

一个 macOS 原生 FTP 客户端，用于通过 Wi-Fi 管理安卓手机上的文件。仿访达单窗口布局，不依赖 FileZilla。

> 应用名仍为 PhoneFiles（Bundle ID `com.workbuddy.phonefiles`），仓库名 PhoneBridge 取「连接 Mac 与手机的桥梁」之意。

## 已实现功能

- 连接手机 FTP 服务，支持 `ftp://IP:端口` 或直接填 IP
- 侧边栏：新建连接、书签、最近连接（自动记录，最多 12 条）、断开
- 远程目录浏览、返回上一级、后退
- 本地文件上传到当前目录（可多选）
- 远程文件下载到指定文件夹
- 从访达拖入文件/文件夹上传；从列表拖出文件到访达下载（文件承诺，松手时才下载）
- 上传重名文件时弹窗选择：替换 / 保留两者（自动重命名为「文件名 (1).扩展名」）/ 跳过，可勾选「本次其余冲突同样处理」
- 重命名 / 同目录移动（RNFR/RNTO）
- 删除文件/文件夹、新建文件夹
- 传输进度显示与取消
- MLSD 目录列表，失败时自动回退到 LIST
- 连接书签、连接历史、下载目录持久化
- 运行日志：系统统一日志 + 本地日志文件，便于排查问题（见下方「日志与排障」）

## 运行

先构建（见下方「重新构建」），然后双击工程根目录下生成的：

```
PhoneFiles.app
```

如果 macOS 拦截，右键 → 打开，或执行：

```
xattr -dr com.apple.quarantine PhoneFiles.app
```

首次打开请在手机端启动任意 FTP 服务（如 MiXplorer、Material Files、Solid Explorer 的 FTP 服务器），拿到 `ftp://IP:端口` 地址，然后在 App 里点「新建连接」。

## 操作说明

- 双击文件夹：进入；双击文件：下载
- 把访达里的文件/文件夹拖进列表：上传到当前目录
- 把列表里的文件拖到访达窗口/桌面：下载到该位置（仅文件，文件夹拖出暂不支持）
- 多选：按住 ⌘ 或 Shift 点击可选中多项
- 右键文件：打开 / 下载 / 重命名 / 移动 / 删除（删除前确认；多选时支持批量删除/下载所选文件）
- 删除文件夹：先尝试直接 RMD（SwiFTP 等递归删除的服务器一条命令搞定）；普通服务器不支持时自动回退为逐层递归清空再删目录，状态栏显示已处理数量
- 工具栏：后退、上一级、刷新、新建文件夹、上传、选择下载位置
- 侧边栏书签：保存常用连接，点击即连
- 侧边栏「最近连接」：每次成功连接自动记录（按地址去重、最新在前），点击即连，点已连接的项则刷新；可单条移除或清空
- 重命名即可实现同目录内移动；跨目录移动请先下载再上传

## 日志与排障

App 运行时会同时输出两路日志：

- **日志文件**：`~/Library/Logs/PhoneBridge/phonebridge.log`（超过 5MB 自动轮转为 `phonebridge.old.log`）。格式为 `时间 [级别] [分类] 内容`，分类有 `app` / `vm` / `ftp` / `transfer`。遇到问题复现一次后，把这个文件发出来即可定位。
- **系统统一日志**：在「控制台 / Console.app」按子系统 `com.workbuddy.phonefiles` 过滤，或终端执行：

  ```bash
  log stream --predicate 'subsystem == "com.workbuddy.phonefiles"' --level debug
  ```

记录内容：启动版本与系统信息、连接/登录过程、每条控制通道命令与响应（`>>>` 发送 / `<<<` 接收，`PASS` 命令已打码为 `***`，不落密码明文）、PASV 返回与数据通道地址、传输开始/完成/中断、FIN 收尾、超时与断开原因、各文件操作成败。

默认输出全部级别（DEBUG）。可通过环境变量调高门槛，例如 `PHONEBRIDGE_LOG_LEVEL=INFO`（可选 `DEBUG`/`INFO`/`WARN`/`ERROR`；对双击启动的 App 可用 `launchctl setenv PHONEBRIDGE_LOG_LEVEL INFO`）。

## 重新构建

```bash
./Scripts/build_app.sh
```

工程用 Swift 5.9 + SwiftUI，源码在 `Sources/PhoneFiles/`。若 SwiftPM 清单沙箱受限，脚本里已加 `--disable-sandbox`。

## 已知限制

- 仅 FTP，明文传输，不支持 FTPS/SFTP/WebDAV。
- 仅被动模式；不支持断点续传、多任务并发队列。
- 不集成访达，不是磁盘挂载，而是一个独立窗口。
- 能否看到 `/Android/data` 等目录取决于手机端 FTP 服务的权限（非 Root 通常看不到）。
- 需要手机和 Mac 在同一局域网；手机 IP 变化后需要改连接地址。
- 目标系统 macOS 13 及以上；中文/特殊字符文件名兼容性取决于服务端编码。
- 当前一次只处理一个传输任务，任务队列和多路并发留待下一版。

## 源码结构

- `Sources/PhoneFiles/FTP/FTPClient.swift`：FTP 协议引擎（控制连接、被动数据连接、LIST/MLSD 解析、上传下载、目录操作）
- `Sources/PhoneFiles/FTP/FTPModels.swift`：数据模型与错误类型
- `Sources/PhoneFiles/ViewModels/FTPViewModel.swift`：界面状态与操作绑定
- `Sources/PhoneFiles/Views/`：单窗口界面、连接窗口
- `Sources/PhoneFiles/PhoneFilesApp.swift`：App 入口
