# HyperConnect Flutter（小米互联服务 Linux 核心能力的 Flutter/Dart 重实现）

本项目在 Flutter（Linux 桌面）+ 纯 Dart 核心中重新实现了参考项目
[Noah0932/hyperconnect-linux](https://github.com/Noah0932/hyperconnect-linux)
Rust 守护进程 `mi-continuity-linux` 的部分核心能力，协议常量、帧格式和超时语义与参考实现对齐。

> **许可说明**：参考仓库采用 `All Rights Reserved + PolyForm Strict 1.0.0`，禁止未经授权的修改/衍生/分发。
> 本项目是独立编写的 Dart 实现，仅用于个人学习、研究与本地实验；对外分发、商用或二次发布前请自行联系原作者取得授权。
> “小米 / HyperOS / HyperConnect” 等商标与官方客户端知识产权归小米公司所有，本项目与小米无官方关联。
> 界面使用 HarmonyOS Sans SC 字体（© Huawei Device Co., Ltd.，HarmonyOS Sans Fonts License Agreement，许可文本见 `assets/fonts/LICENSE-HarmonyOS-Sans.txt`）。

## 已实现功能

| 模块 | 说明 |
|---|---|
| 账号与设备证书 | 小米账号 `passToken → miconnect serviceToken` 登录、**扫码登录**（`longPolling/loginUrl` 获取二维码 → 长轮询扫码确认 → `passToken`/`ssecurity`/`location` → STS `clientSign` 换取 `serviceToken` → 自动申请证书）、加密 API 请求（AES-256-GCM + SHA-256 签名）、P-256 设备密钥/CSR 生成、`lv2-cert.pem` / `device-cert.pem` 证书申请、**刷新证书**（优先用已保存的 `pass-token.txt` 重新登录；无 passToken 的扫码缓存会话则复用缓存 `serviceToken/ssecurity` 重新签发证书）、会话缓存与原子持久化（0600） |
| 局域网设备发现 | 手写 DNS/mDNS 编解码（压缩指针、PTR/SRV/TXT/A、单题 QDCOUNT=1、QU 0x8001 单播探测）、`_lyra-mdns._udp` AppData 解析、多网卡过滤（loopback / 169.254/16 / 198.18/15 / TUN）、按网卡独立 UDP socket 组播（绕过 Dart 未实现的 multicastInterface）+ 每 10s 对每个可用网卡所在 /24 子网做 QU 单播主动扫描（手动刷新立即重扫）、20s TTL、`last-endpoints.json` 缓存与回退 |
| 小米互传 | `miLyraShareTransfer` 完整链路：Lyra 握手后的 file channel 协商、Express/SDK TLV 帧、manifest/accept/stream offer/stream begin/result/completion、KCP 事件通道（conv 0x12345678）、独立 TCP 数据通道（AES-128-GCM 记录 + TLV footer）、流式落盘（临时文件 + 缓冲写入 + hardlink 原子发布 + 重名处理）、PC→手机发送与**手机→PC 文件/视频自动接收**（保存到接收目录，支持 MP4/MOV/MKV/WebM/AVI 等常见视频格式）、双向进度/取消/拒绝状态机；**OpenSSL libcrypto 原生 AES-GCM（FFI，Windows/macOS 自动探测，缺失时回退表驱动纯 Dart AES-GCM）+ 128KB 分片**（替代 pointycastle 约 1MB/s 的慢速 GCM；Linux 实测数 GB/s） |
| 跨设备剪贴板 | `message_center` 文本公告编解码（≤3072 字节文本、序列号 1..127 轮转）、350ms 轮询、摘要去重、回环抑制；电脑→手机仅同步文本，手机→电脑仅内联文本；**KDE Wayland 通过 Klipper D-Bus (`org.kde.klipper.klipper`) 读写剪贴板**，避免后台 GTK/XWayland 读到旧内容或无法写入；**PC↔PC 剪贴板同步**：同一小米账号下的多个桌面实例通过 LAN（UDP 45654 广播/组播 + 随机端口 TCP）直接互传文本与图片（PNG/JPG/GIF/SVG/WebP/BMP，≤32MiB），AES-256-GCM 密钥由账号 `lv2-cert.pem` 派生；支持从文件管理器复制图片文件（Windows CF_HDROP、macOS file URL、Linux text/uri-list）按原始格式同步，接收端写入系统剪贴板；设置中可开启「PC间文件剪贴板同步」（默认关闭），复制普通文件后经加密 TCP 传至其他 PC 并缓存到数据目录 `clipboard-files/`，在文件管理器直接粘贴（Windows CF_HDROP / macOS file URL / Linux text/uri-list，单次最多 32 个文件、总计 1GiB） |
| 自定义设备名称 | 界面「设备名称」或 RPC `settings.set {key:"deviceName"}` 修改并持久化到数据目录 `device-name.txt`（0600）；修改后重启会话并重新广播，使手机/其他 PC 立即看到新名称；未设置时回退 `HYPERCONNECT_DEVICE_NAME` / 主机名 |
| 接收进度条 | 手机→PC 文件/视频接收过程通过 `transfer.progress` / `transfer.getStatus` 暴露进度、当前字节、总字节、文件名与保存目录，界面显示独立接收进度卡，完成后提示保存路径 |
| 断连检测与状态细分 | Lyra 20s 认证超时、4s KCP ping、10s 无活动/6s 未确认断连、mDNS 20s TTL、会话 2s→20s 指数退避、设备列表按 id 去重排序、`connectionState` / `statusLabel` / capabilities |
| RPC 接口面 | Unix Socket JSON-RPC 2.0（4 字节大端长度帧，16MiB 上限，0600 权限，多客户端，事件广播）：账号、设备、互传、剪贴板、设置与系统状态 |
| 日志系统 | 应用运行日志与未捕获异常/Flutter 崩溃堆栈写入工作目录 `logs/`（不可写时回退数据目录 `logs/`，可用 `HYPERCONNECT_LOG_DIR` 覆盖）：`hyperconnect.log` 与 `crash.log`，启动时自动轮转；支持 TRACE/DEBUG/INFO/WARN/ERROR 日志级别，可通过设置界面/ RPC 在线切换并持久化（初始级别可用 `HYPERCONNECT_LOG_LEVEL` 设置）；诊断信息弹窗显示日志目录与级别 |
| 多网卡绑定 | 所有局域网 UDP/TCP（mDNS、剪贴板对等 UDP 45654 / TCP、Lyra 会话 UDP、互传 UDP/TCP 与文件接收端口）均绑定到选定网卡的本地 IPv4 地址；设置界面/RPC 可选择「首选网络接口」（默认自动选择，持久化到 `lan-interface.txt`，也可用 `HYPERCONNECT_LAN_IFACE` 指定），避免 VPN/TUN 默认路由抢走局域网流量 |

**不包含**（范围外）：投屏/屏幕镜像、ADB 无线调试配对、云服务/小爱/米家界面、原版 Electron 客户端契约兼容。

## 目录结构

```text
hyperconnect_flutter/
├─ lib/
│  ├─ main.dart                       # 极简 Flutter 状态/操作页
│  └─ src/
│     ├─ runtime.dart                 # AppRuntime 组装/生命周期/事件
│     ├─ core/                        # bytes, wire(varint 字段), tlv, der/x509, crypto, png,
│     │                               # private_store, http_client, paths, address
│     ├─ account/                     # account_client + account_manager
│     ├─ discovery/                   # advertisement, dns_codec, mdns_browser, endpoint_cache, interfaces(FFI)
│     ├─ lyra/                        # negotiation_transport, kcp, handshake, networking, session,
│     │                               # session_manager, udp
│     ├─ transfer/                    # file_protocol, file_store, file_transport, file_stream,
│     │                               # file_channel(FileReceiver), file_offer, share_queue, share_sender
│     ├─ clipboard/                   # message_center, clipboard_manager,
│     │                               # clipboard_backend(Memory/Process), gtk_clipboard_backend
│     ├─ devices/                     # device_registry.dart
│     └─ rpc/                         # rpc_server, rpc_router, rpc_client
├─ bin/hyperconnect_daemon.dart       # 无头守护进程入口
├─ linux/runner/my_application.cc     # GTK 剪贴板 MethodChannel（hyperconnect_flutter/clipboard）
└─ test/                              # 单元/集成测试（见下）
```

## RPC 接口

- 窗口默认竖屏尺寸（Linux/Windows/macOS 均为 520×880，可自由拉伸），界面按窄窗口自适应，弹窗宽度同步收窄。
- 系统托盘：启动后创建托盘图标（左键显示主窗口，右键菜单含「显示主窗口 / 隐藏到托盘 / 退出程序」）。首次点击关闭窗口会询问「隐藏到托盘」或「退出程序」，选择记录在数据目录 `close-behavior.txt`，后续按记录执行。主界面右上角「设置」可随时修改关闭行为（每次询问 / 隐藏到托盘 / 退出程序）。
- Socket 默认路径：`$XDG_RUNTIME_DIR/hyperconnect-flutter.sock`，否则 `/tmp/hyperconnect-flutter-<uid>.sock`（可用 `--socket` / `HYPERCONNECT_SOCKET` 覆盖）。
- 帧格式：`[4 字节大端长度][UTF-8 JSON]`，`{"jsonrpc":"2.0","id":...,"method":"...","params":{...}}`。
- 错误码：`-32601` 方法不存在、`-32602` 参数错误、`-32000` 运行时/功能失败。

### 方法

| 方法 | 参数 | 结果 |
|---|---|---|
| `system.ping` | — | `{ok:true}` |
| `system.getStatus` | — | `{platform,hostVersion,protocolVersion,deviceName,dataDir,receiveDirectory,socketPath,account,clipboard,supervisor,devicesCount}` |
| `account.getStatus` | — | `{loggedIn,userId,cUserId,displayName,tokenAvailable(=certsReady),certsReady,certsError,nickName,hasPassToken}` |
| `account.sync` | `{loggedIn:bool,userId?,cUserId?,passToken?,nickName?}` | `{accepted:true,...accountStatus}`；`certsError` 给出失败原因 |
| `account.logout` | — | accountStatus |
| `account.refreshCertificates` | — | accountStatus |
| `account.qrStart` | — | `{sessionId,qrImageBase64,mime:"image/png",loginUrl,timeoutSeconds,tips}`（二维码图片 PNG 的 base64） |
| `account.qrPoll` | `{sessionId}` | `{status:"pending"}` / `{status:"confirmed",account}` / `{status:"expired"}` / `{status:"cancelled"}` / `{status:"error",message}`；单次调用最多长轮询约 10s |
| `account.qrCancel` | `{sessionId}` | `{accepted:true}` |
| `device.list` | — | `{devices:[Device]}` |
| `device.select` | `{deviceId}` | `{accepted:bool,reason?}` |
| `device.remove` | `{deviceId}` | `{accepted:true}` |
| `device.refreshDiscovery` | — | `{accepted:true}` |
| `device.probe` | `{ip}` | `{accepted:true}`（加入手动单播探测并刷新 mDNS） |
| `transfer.send` | `{deviceId,filePaths:[string]}` | `{accepted:true,operationId:"ft-linux-<ms>-<seq>"}` |
| `transfer.cancel` | `{operationId?}` | `{accepted:bool,operationId?,reason?}` |
| `transfer.getStatus` | — | `{running:false,status:"idle",progress:0}` 或 `{running:true,...TransferUpdate}`（含 direction/currentSize/totalSize/fileName/savePath） |
| `clipboard.getState` | — | `{enabled,fileClipboardEnabled,backend,changeSeq,lastEvent}` |
| `clipboard.readLocal` | — | `{text,files,hasImage,backend}`（读取当前本机剪贴板，用于诊断） |
| `clipboard.writeLocal` | `{text}` | `{accepted:true}` |
| `clipboard.setEnabled` | `{enabled:bool}` | clipboardState |
| `settings.get` | — | `{deviceName,receiveDirectory,mitalkId,clipboardEnabled,fileClipboardEnabled,lanInterface,lanInterfaces,logLevel,logDir,dataDir}` |
| `settings.set` | `{key,value}` | `{accepted:bool,reason?,deviceName?}`；支持 `deviceName`、`receiveDirectory`/`downloadPath`、`mitalkId`、`clipboardEnabled`、`fileClipboardEnabled`、`lanInterface`、`logLevel` |

`Device` 字段：`id, name, type(phone/pad/pc), addr, online, selected, sameAccount, interconnectEligible, connectionState(connected/offline), statusLabel, modelCode, modelName, marketName, capabilities{fileTransfer,clipboard}`。

### 事件（通知）

`account.statusChanged`、`device.listChanged`、`device.presence`、`service.presence`、`transfer.progress`、
`clipboard.stateChanged`、`settings.deviceNameChanged`、`transport.restored`。

`transfer.progress` 字段：`operationId, deviceId, direction(send/receive), status(pending/waitingPeerConfirm/running/completed/failed/cancelled/rejected), progress, currentSize, totalSize, fileCount, fileName?, savePath?, error?, speed?`（`speed` 为字节/秒，界面显示实时速度；接收进度约 100ms 节流上报，发送进度在手机确认完成前最高显示 99%）。

## 使用方式

### 环境准备

- Flutter SDK（本项目在 Flutter 3.50.3 / Dart 3.14.3 下开发）。
- 如需构建 Linux 桌面 App：`cmake`、`ninja-build`、`clang`、GTK3 开发包（`gtk+-3.0`）以及 `libx11-dev`、`libxi-dev`（托盘图标/窗口管理依赖 nativeapi）。
- 网络受限环境可设置 `FLUTTER_STORAGE_BASE_URL` / `PUB_HOSTED_URL` 镜像后执行 `flutter pub get`。

### 1) 无头守护进程

```bash
dart run bin/hyperconnect_daemon.dart \
  --socket /tmp/hyperconnect.sock \
  --data-dir ~/.local/share/hyperconnect-continuity \
  --receive-dir ~/Downloads/HyperConnect \
  --userId <小米账号userId> --passToken <passToken>
```

或省略凭据启动后通过 RPC 调用 `account.sync` 传入 `userId/passToken`（两者通常来自小米 SSO 登录态；
本项目不包含扫码/密码登录流程）。数据目录文件与参考实现一致：
`device.json`、`device.csr`、`device-cert.pem`、`lv2-cert.pem`、`session.json`、`last-endpoints.json`、`mitalk-id.txt`。

无头模式剪贴板默认尝试 `wl-clipboard`（`wl-paste`/`wl-copy`）或 `xclip`；不可用或加 `--no-clipboard` 可禁用。

### 2) Flutter macOS 桌面 App

项目已生成 `macos/` 平台 runner（已关闭 App Sandbox 并开启网络客户端/服务端权限，剪贴板使用系统 `pbpaste`/`pbcopy` 文本后端）。
只能在 macOS 主机上构建（需 Xcode Command Line Tools），或通过 GitHub Actions 的 `macos-latest` runner 构建：

```bash
flutter pub get
flutter build macos --release
```

产物：`build/macos/Build/Products/Release/hyperconnect_flutter.app`。

macOS 剪贴板支持文本（`pbpaste`/`pbcopy`）与图片（`osascript` JXA 读取 NSPasteboard 的 PNG/TIFF 并转 PNG，用于 PC↔PC 图片同步）。
GitHub Actions 工作流 `.github/workflows/desktop-build.yml` 会在推送 `main` 或手动触发时同时构建 **Linux / Windows / macOS** 三个平台，并在 Actions 页面提供每个平台的**便携版**和**安装版**下载；推送 `v*` 版本标签时还会自动创建 GitHub Release，并附带 `update.json` 与 `SHA256SUMS`：

```bash
# 发布新版本：先更新 pubspec.yaml 的 version（如 0.2.0+1）并提交，然后打标签推送
git tag v0.2.0
git push origin v0.2.0
```

- 标签必须与 `pubspec.yaml` 的版本前缀一致（`v0.2.0` / `0.2.0` ↔ `0.2.0+1`，也可带额外增量后缀如 `0.2.0.01`），否则 Release 任务会失败；
- 标签构建时产物文件名中的 `<版本>` 使用 tag 的完整版本号（如 `0.1.2.11`，去掉前缀 `v`）；本地无 tag 构建时回退为 `pubspec.yaml` 的基础版本（如 `0.1.2`），也可用环境变量 `DISPLAY_VERSION` 覆盖；
- 清单地址：`https://github.com/WWNNL/hyperconnect_flutter/releases/latest/download/update.json`；
- 每个平台产物包含文件名、下载 URL、大小和 SHA-256，可用于后续应用内更新检测。

| 平台 | 便携版 | 安装版 |
|---|---|---|
| Linux x64 | `hyperconnect_flutter-<版本>-linux-x64-portable.tar.gz`（解压即用） | `hyperconnect_flutter-<版本>-linux-amd64.deb`（Debian/Ubuntu）与 `hyperconnect_flutter-<版本>-linux-x86_64.rpm`（Fedora/Bazzite） |
| Windows x64 | `hyperconnect_flutter-<版本>-windows-x64-portable.zip`（解压运行 exe） | Inno Setup 安装程序 `hyperconnect_flutter-<版本>-windows-x64-setup.exe` |
| macOS | `hyperconnect_flutter-<版本>-macos-portable.zip`（`.app`） | `hyperconnect_flutter-<版本>-macos-installer.dmg`（拖入 Applications）与 `.pkg`（安装到 /Applications） |

本地构建 Linux 安装包（需要 dpkg-deb 与 rpmbuild）：
```bash
bash packaging/linux/build_packages.sh
# 产物位于 dist/linux/{portable,installer}/
# 也可单独构建 rpm（使用当前环境的 rpmbuild）：
bash packaging/linux/build_rpm.sh
```
GitHub Actions 中 Linux RPM 通过 `fedora:latest` 容器内安装的最新 `rpm-build` 构建，避免使用 Ubuntu 自带的旧版 rpm 工具链。

Windows 打包脚本为 `packaging/windows/build_packages.ps1`（需要 Inno Setup），macOS 为 `packaging/macos/build_packages.sh`（使用系统自带 ditto/hdiutil/pkgbuild）。

### 3) Flutter Windows 桌面 App

项目已生成 `windows/` 平台 runner 并做了跨平台适配，但 **Flutter 官方不支持从 Linux 交叉编译 Windows 桌面程序**：
需要在 Windows 10/11 上安装 Flutter SDK 与 Visual Studio 2022（勾选「使用 C++ 的桌面开发」/ CMake），
或使用仓库自带的 GitHub Actions 工作流（`.github/workflows/windows-build.yml`）构建。

在 Windows 机器上：

```powershell
cd hyperconnect_flutter
flutter pub get
flutter build windows --release
```

产物在 `build\windows\x64\runner\Release\`（`hyperconnect_flutter.exe` 与 `data/`、DLL 目录需一起拷贝分发）。

Windows 适配内容：
- 图片剪贴板（电脑→手机）：除文本外读取系统剪贴板图片，支持注册 `PNG` 格式与 `CF_DIB` / `CF_DIBV5`（24/32 位 BI_RGB / BI_BITFIELDS）并复用 universalClipboard 图片 Offer 通道同步到手机
- 剪贴板：`WindowsClipboardBackend` 通过 Win32 FFI（`OpenClipboard` / `GetClipboardData` / `SetClipboardData`）读写文本，无需 GTK
- RPC：Windows 改用 `127.0.0.1:<port>` 回环 TCP（替代 Unix Domain Socket），`RpcClient` 自动识别
- 路径：数据目录使用 `%LOCALAPPDATA%\hyperconnect-continuity`，接收目录 `%USERPROFILE%\Downloads\HyperConnect`
- 文件落盘：`CreateHardLinkW` 实现原子不覆盖发布；跳过 POSIX `chmod`
- 网络：mDNS / LAN 剪贴板同步在 Windows 上禁用 `reusePort` 并回退绑定；网卡枚举回退 `NetworkInterface.list`
- 当前 Windows/macOS/Linux 剪贴板后端均支持文本与图片（PC↔PC：PNG/JPG/GIF/SVG 等），电脑→手机仅同步文本；手机→电脑图片/文件仍未实现；PC↔PC 图片优先按原始文件字节同步，接收端 Windows/macOS 会按目标平台写入剪贴板（SVG 在 Linux 走 wl-copy `image/svg+xml`，Windows 写临时文件 CF_HDROP + SVG 格式，macOS 写 `public.svg-image`）

> 本 Linux 开发机无法实际编译/运行 Windows 产物，`windows/` runner 与 Windows 专用代码仅通过 `flutter analyze` 与 Linux 测试验证；首次在 Windows 上构建若遇到环境/API 报错，可发我编译输出继续修。

### 2) Flutter Linux 桌面 App

#### 多台 PC 之间剪贴板同步

所有运行本应用的 PC 只要登录**同一个小米账号**即可自动同步剪贴板文本（无需额外配置）：

- 任一 PC 复制文本 → 本机手机链路发送给手机 + LAN 广播给其他 PC；
- 复制普通文件：在设置中开启「PC间文件剪贴板同步」（默认关闭）后，A 电脑 Ctrl+C 复制文件，同样开启该选项的 B 电脑在文件管理器中 Ctrl+V 即可粘贴；文件通过加密 TCP 传输并缓存在 B 数据目录的 `clipboard-files/` 下，图片文件在开启文件同步时按文件同步，关闭时仍按图片剪贴板同步；
- 手机复制文本 → 本机接收后写入手机同步并广播给其他 PC；
- 其他 PC 收到后只更新本机剪贴板，不再回环广播；
- LAN 传输使用 UDP 45654（同时发送广播、239.255.77.88 组播，并定期发送 hello 发现彼此后改用单播兜底），载荷用 `lv2-cert.pem` 派生的 AES-256-GCM 密钥加密；如防火墙拦截需要放行 UDP 45654 及临时 TCP 端口；
- macOS 首次运行需在「系统设置 → 隐私与安全性 → 本地网络」中允许 HyperConnect，并在防火墙提示时允许传入连接；
- 若两台 PC 的 `lv2-cert.pem` 不一致将无法解密对方的剪贴板包（正常同一账号登录会拿到相同的账号证书）；
- 排查时确认两端应用都在运行且已登录同一账号，Linux 日志应出现 `LAN clipboard peer service started` 与 `clipboard peer discovered`。

#### 设备显示名称

主界面底部「设备类型」按钮可切换证书/上报类型（切换时自动重新签发设备证书并重连），可选类型：
- 手机（1）、平板（2）、Windows PC（4）、Mac（14）；
- 仅支持手机可识别的类型；类型 3、5 不被 HyperOS 识别，已移除，旧版本保存的 3/5 会在启动时自动回退为 Windows PC（4）并重新签发证书；
- Windows PC（4）显示普通电脑图标，但 HyperOS 对 PC 类别的分享面板固定显示「我的小米笔记本」；
- Mac（14）显示 MacBook 图标并保留自定义设备名称。

设备在手机「小米互传」/共享面板中显示的名称来自连接后的设备信息与能力广播：默认使用主机名
（`/etc/hostname` 或系统 hostname）。设备类型默认按 XML PC 类型 `4`（Windows PC）签发证书并上报，手机端显示电脑图标而不是 MacBook 图标；旧证书（CN 后缀 `.14`）会继续按 14 协商，点击「刷新证书」后切换为 `.4`。
可在界面底部点击「设备名称」修改（或用 RPC `settings.set {"key":"deviceName","value":"我的电脑"}`），
名称会持久化到数据目录 `device-name.txt`，修改后自动重连并广播新名称；也可在首次启动前用环境变量覆盖：

```bash
HYPERCONNECT_DEVICE_NAME="我的Linux电脑" ./run_ui.sh
```

#### 直接运行已构建好的界面（本机已构建）

```bash
./run_ui.sh
```

它会优先启动 `build/linux/x64/release/bundle/hyperconnect_flutter`（兼容 debug 构建）。
界面启动后会自动启动内嵌运行时并连接本地 RPC Socket。主界面精简为三块：**账号**（扫码登录 / 账号令牌登录 / 证书状态 / 退出登录）、**附近设备**（在线状态、点击选中、移除）、**跨设备剪贴板开关**；底部提供「发送文件」「设备名称」弹窗，传输进行时显示发送/接收进度卡（手机发来的视频接收时显示接收进度、速率与总大小），诊断信息与事件日志收进右上角图标，操作结果通过底部 SnackBar 提示。点击底部「发送文件」会弹出虚线拖放框：可直接把文件拖入方框（支持多文件），或点击方框打开系统文件选择器，再点发送。

> 本机（Bazzite）缺少 `clang`/`cmake`/`ninja`/GTK 开发包，构建是在临时 distrobox 容器 `hc-build` 中完成的。
> 重新构建界面可执行：
> ```bash
> distrobox enter hc-build -- bash -lc 'cd /home/wwnnl/Projects/FlutterProjects/hyperconnect_flutter && flutter build linux --release'
> ```
> 不需要该容器时可执行 `distrobox rm -f hc-build` 清理。

#### 自行构建（已具备 Linux 桌面工具链的环境）

```bash
flutter pub get
flutter run -d linux          # 或 flutter build linux --release
```

`lib/main.dart` 启动内嵌 `AppRuntime` 并通过本地 RPC 连接展示精简界面：账号卡片（扫码/令牌登录、证书状态）、设备卡片（选中/移除）、剪贴板开关；
底部「发送文件」「设备名称」弹窗执行对应操作，传输时显示发送/接收进度条，右上角「诊断信息」弹窗保留底层状态与最近事件。
桌面端剪贴板通过 `linux/runner/my_application.cc` 中的 GTK MethodChannel 实现（文本、图片 RGBA、文件 URI 列表读取与文本写入）。

### 3) 手机端准备

- 手机与电脑处于同一局域网并登录同一小米账号，开启小米互传 / 跨设备剪贴板。
- 手机→PC 发送视频/文件：在手机相册或文件管理器中分享/使用「小米互传」选择本机设备，PC 会自动接收并保存到接收目录（默认 `~/Downloads/HyperConnect`），界面同步显示接收进度，完成后提示保存路径。

## 测试与验证

```bash
flutter analyze
flutter test
```

共 67 个测试，覆盖：

- `test/core_test.dart`：wire/TLV/crypto/DER/CSR 验签、私有文件 0600 原子写入
- `test/account_test.dart`：passToken 登录、clientSign、加密 API 请求/响应、证书申请、会话缓存复用
- `test/qr_login_test.dart`：扫码登录 start/长轮询/STS 换取 serviceToken、过期与取消、经 RPC 完成扫码登录并自动申请证书
- `test/discovery_test.dart`：Advertisement、DNS 查询 QU 位、Lyra 发现、TTL 过期、缓存回退、发送探测
- `test/lyra_core_test.dart`：协商传输（分片重排/重传/ping）、KCP 回环（分片/重传/多消息）
- `test/handshake_test.dart`：sync 请求结构、networking probe 设备/服务、完整 ECDH+证书+Finished 握手与会话密钥派生
- `test/transfer_test.dart`：SDK 帧 hex 向量、bulk 加解密、流 offer/manifest、文件落盘安全/冲突、TCP 记录加解密
- `test/clipboard_test.dart`：message_center 文本公告、去重/图片 PNG/文件 URI 解析
- `test/clipboard_peer_test.dart`：两个 AppRuntime 实例之间通过 LAN 对等同步双向文本，以及 jpg / svg / gif 图片文件同步
- `test/file_channel_test.dart`：通道控制帧、PortBinding 校验、通道凭证签名、FileReceiver 完整接收 manifest→stream→视频落盘流程（含 TCP 立即关闭时缓冲数据不丢失）、视频 MIME 识别
- `test/devices_test.dart`：设备列表排序去重、选中、状态标签、能力字段与离线 presence
- `test/rpc_runtime_test.dart`：RPC 帧/权限/错误/事件广播、AppRuntime 方法与事件集成、设备名称持久化、接收传输状态查询

发送文件 UI 使用 `file_selector`（系统文件选择器）与 `desktop_drop`（系统拖放）插件，支持 Linux/Windows/macOS。
- `test/session_lifecycle_test.dart`：Lyra 会话认证超时与停止清理

其他已人工实测：真实小米扫码取码接口、本机桌面 release 包启动、KDE Wayland 下经 Klipper D-Bus 的原生剪贴板读写（`clipboard.readLocal` / `clipboard.writeLocal`）。

**未在本环境验证**：真实小米手机/云端联调、真实 GTK 剪贴板通道与 `flutter build linux`（当前环境缺少 cmake/GTK 开发包，
C++ runner 仅按 Flutter Linux Embedding API 编写并人工核对签名）。真实设备互通依赖手机 HyperOS 协议行为，需按上表在真机环境验证。

## 已知限制（与参考实现对齐或范围外）

- 不包含投屏/屏幕镜像与 ADB 配对功能。
- RPC 为自定义精简接口，不兼容原版 Electron 客户端协议。
- 扫码登录协议为社区逆向的 `longPolling/loginUrl` 流程（未签名的 `sid=miconnect` 请求，实测取码接口可用）；若小米侧策略调整可能失效，仍保留 `userId/passToken` 手动同步作为备份方式。
- 手机→电脑剪贴板仅处理内联文本（≤3072 字节）；手机→电脑文件/视频通过小米互传接收并保存到接收目录；超长文本被忽略。
- 电脑→手机剪贴板仅同步文本；PC↔PC 文本与图片始终同步，普通文件剪贴板同步默认关闭，可在设置中开启（最多 32 个普通文件、总计 1GiB，不支持文件夹）。
- 文件传输无断点续传；接收端取消未接入；发送端 60s 活动超时 / 600s 接受超时；接收端 60s 空闲超时。
- Dart `RawDatagramSocket.multicastInterface` 当前未实现（赋值会抛 `UnimplementedError`），组播发送改为回退到系统默认路由发出（组播加入仍按网卡执行）；
  如遇多网卡发送问题需要改用 FFI `setsockopt` 或按网卡拆 socket。
- AppData/协议行为基于参考项目分析，HyperOS 系统更新可能导致协议失效。
