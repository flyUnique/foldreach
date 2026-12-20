# Foldreach 0.5.0 验收记录

2026-12-17，构建 5。用应用和协议的实际代码，在临时身份、合成画面、虚拟桌面、容器和模拟器中验证。没有接入个人设备簿、改变工作电脑的录屏或辅助功能设置、部署公网服务、提交公证或上传应用商店。

[使用与配对](../README.md) · [跨平台指南](cross-platform.md) · [Apple 验收细节](apple-improvements.md) · [控制中心](control-center.md) · [签名与归档](release.md)

## 核心场景

| 场景 | 已验证 | 边界 |
| --- | --- | --- |
| 配对和无人值守 | 两端核对后明确授权。重启程序保留原身份和单向权限，无须再输配对码。仅查看禁止键鼠，反向控制需独立批准。暂停跨重启保留，撤销后关闭等待或当前连接 | 仅记住设备不开放接入。需系统已登录、权限有效、应用运行和网络可达 |
| 网络恢复 | 实际 WebRTC 数据通道及媒体。直连与强制 TURN 各自验证。模拟 ICE 中断后以原设备及权限上限重新协商，覆盖撤权、超时和取消 | 未测运营商切网质量、实际弱网连续性或公网容量 |
| Mac 锁屏 | 合成系统登录端点完成受控通道、登录界面、锁屏画面、收到本机解锁事件后的桌面交接和再次授权复核。覆盖拒绝、取消、超时和授权被收回 | 未在物理 Mac 上输入实际账户密码验收。只面向已经登录的当前用户锁屏。注销、关机、睡眠和 FileVault 启动前登录不支持 |
| 屏幕与声音 | Swift 与网页客户端互为共享端和访问端。画质变更、合成显示器切换、音频数据和输入时序。Linux 虚拟输出监视器经数据通道到另一端 WebAudio 播放 | 未在物理双屏、混合 DPI 或 Windows 实际音频设备上验收 |
| 文字和文件 | 双向、逐次确认、摘要比对、主动拒绝、大小与序号限制。实测 2.5 MB 合成文件和跨端多分块传输。桌面手动粘贴只进入草稿，手动复制才写本机剪贴板 | 无后台自动收件或剪贴板同步。上限为每份文件 32 MiB、文本 64 KiB |
| 设备管理 | 搜索、备注和分组、本地历史、独立查看窗口、地址跟随、mDNS 发布和发现、休眠唤醒报文、加密备份及跨端恢复 | 发现测试用独立容器，不向真实局域网发送唤醒请求。恢复身份不会恢复本机入站授权 |
| 受管访问 | 受管跨网会话中途被降为仅查看时断开，重新连接受上限约束。进一步禁止后拒绝登记，管理员明确解除后才恢复。旧服务不支持受管能力时不回退 | 只限制共享端已选择集中管理的授权。局域网及手动邀请仍由共享端决定 |

## 各端覆盖

- **macOS 与 iOS**。SwiftPM Debug、Release 各发现 91 项，各通过 89 项。另两项依赖外部测试环境，分别通过互通脚本和 TURN 脚本单独运行。Swift 与 WebCrypto 对同一 FRBK01 备份双向验证。Mac 通用程序和内嵌 WebRTC 的架构与本地签名、展开后启动、设备簿权限、无初始共享监听、正常退出均已检查。只读挂载 DMG、检查应用程序链接、复制到独立空目录，再验签并确认启动退出。iOS 模拟器小屏、大字和深色界面、通用设备 Debug 与 Release 构建、未签名 arm64 归档通过。交付 ZIP 已排除构建机路径和调试符号，本地完整归档保留。
- **Windows ARM64**。从 ZIP 启动真实 Windows 应用，与 Linux 便携版互换角色。Wine 与虚拟 X11 显示器上完成直连和强制 TURN，双向画面、Win32 测试窗口和 XTest 按下与释放、仅查看、暂停、反向授权和受保护设备簿通过。
- **Windows x64**。在无外部网卡的 QEMU x86_64 Linux 客体内运行两份 Windows ZIP，使用 Wine 12.0-rc2、独立桌面和独立用户资料。直连与强制 TURN 均实测首次配对、交换角色、仅查看、控制、Win32 键鼠、保留暂停、完全退出后重连和双端撤销。中继另测心跳后一轮在线查询。使用的是兼容层，尚无 Windows 真机结论。
- **Windows 安装器**。两个架构各解包 92 个文件，与对应 ZIP 逐字节比对。PowerShell 对两个 ZIP 执行只读检查，核对摘要、程序架构和资源。Wine 隔离目录内执行全新安装、从 0.4.0 测试安装器升级、拒绝降级、卸载及无关数据保留。正式安装和原生账户数据迁移仍需在 Windows 复核。
- **Ubuntu X11**。arm64 与 amd64 均使用真实 deb 启动，虚拟 X11 桌面和合成登录状态下分别跑局域网与集中管理强制中继。实际屏幕采集、XTest、缩放平移、输出声音、文件传输、独立查看窗口、登录偏好、后台等待、重连与撤销通过。锁屏事件由受控环境模拟。
- **Wayland**。arm64 deb 在独立的无头 Sway、PipeWire 和系统门户上验证取消选屏后无画面、选中后传送视频、控制请求限制为查看及模拟锁屏后停止。测试环境使用软件绘制和共享内存缓冲区，不能据此推断真实 GPU、GNOME 或 KDE 的兼容情况。
- **Android**。专用模拟器上运行实际 APK，WebView 配合 Swift 完成直连。独立测试包用临时证书验证强制中继。预览 APK 覆盖安装后原设备保留、调试关闭、图片二维码经系统选择器导入。另用两个测试应用身份验证加密备份写入系统下载目录、通过系统选择器导入新设备簿并核对公钥。
- **HarmonyOS**。DevEco SDK 构建 HAP 与 APP，核对包名、版本、ArkTS 字节码、网页资源。使用 HAP 打包资源和桥接代码，在模拟系统能力的 Chromium 环境验证 Swift 直连、TURN、文件保存结果、登录交接与撤权。没有正式 Profile、已签名真机安装或真实 ArkWeb、Scan Kit 验收。
- **浏览器与微信**。46 项共享 TypeScript 测试、16 项 Electron 组件测试、3 项微信测试、2 项网关集成测试。Go 模块校验、竞态检查和 Windows、Linux 双架构 vet 通过。Chrome 覆盖窄屏、大字、明暗主题、触控、授权和异常身份。微信 WXML 与 WXSS 编译通过，用移动版 Chrome 验证微信网页路由、直连和 TURN。未使用正式微信 AppID、业务域名、微信内核或提交审核。

## 服务与签名

- 42 项 Relay 单元与回环测试通过。TLS 1.3、双向 TLS 管理代理、受管策略、同机两个进程主备切换、两个真实 coturn 节点的 UDP 与 TCP 分配和释放、单节点故障恢复、在线备份及隔离恢复通过。私有 HTTPS 网关验证网页、微信入口、WebSocket 转发和错误来源拒绝。控制中心 Chrome 测试覆盖并发修改、筛选、审计、退出及窄屏。数据库为单机 SQLite，未做多机自动容灾。
- 发布流程通过 16 项 Python 和 10 项 Node 测试。使用一次性测试密钥签署并核对 Windows 可执行文件与 MSI、Android APK 和 AAB、双架构 APT 索引、桌面更新清单。已验证错误指纹、清单篡改、损坏包和版本回退被拒绝。鸿蒙签名适配器只验证编译和无效 Profile 被拒绝。Linux 两种架构的已安装客户端通过本机 HTTPS 界面演练，验证首次检查前无主动请求、拒绝错误签名、用户单独确认下载、删除残缺文件和原样保存合格 deb。更新清单的测试密钥和源地址均未写入交付包。
- 自部署 ZIP 在空目录核对内部清单、26 个 Relay 运行文件及双架构镜像数据。改动模板、额外文件、软链接和损坏数据层均被拒绝。直接用包内代码和本机镜像完成隔离控制中心演练。两种架构分别在本地 Docker 运行 Python、coturn 和对应 Go 网关，验证 STUN 和微信首页，amd64 由兼容环境执行。
- 运行目录的 `doctor.py` 使用一次性凭据在隔离容器自检，失败清理和拒绝错误网络有单元测试覆盖。服务端部署前通过内存 TLS 握手拒绝域名错误、过期及仅限客户端用途的证书。证书与私钥匹配但域名错误时，运行中的两份协调实例均保留并通过复检。使用实际 Compose 配置叠加私有 CA，网关拒绝不受信任的协调证书，替换为正确 CA 后可查询在线状态。
- 在全新目录解开源码，使用本机相同工具链和已有的依赖缓存重新构建。自部署包、源码、六个网关、网页、微信导入工程、Windows 双架构 ZIP 和 Linux 双架构两种格式均与工作区一致。另从解压源码构建了 MSI、Mac、iOS、Android 及鸿蒙，检查结构和应用资源，不承诺这些包逐字节一致。
- 完整 ZIP 包含 32 个交付文件、摘要清单、离线索引和部署手册。完整包、源码包和自部署包分别有相邻的 SHA-256 校验文件。另在无网络的 Ubuntu amd64 容器中，用非特权用户将交付包解到带中文及空格的路径，逐份核对摘要、初始化独立协调端和中继端，验证原有密钥不会被重复初始化覆盖。离线 Chrome 验证 32 个文件入口、所有相对链接、深色模式和 320 像素大字布局。对源码包、自部署包、完整包的临时副本做 OpenSSH 分离签名与独立验签，篡改、改名、错误指纹和覆盖被拒绝。
- 当前没有预设公网服务或正式分发账号。操作系统代码签名、Apple 公证、正式时间戳、商店资格、真实 TLS 域名和用户设备信任链不在离线验收范围内。

## 复现入口

按[跨平台构建说明](cross-platform.md#从源码构建)和[归档流程](release.md)准备依赖与各端构建。下列命令只适用于该项目的隔离测试环境。测试用 Chrome、模拟器、Docker 镜像和 SDK 不包含在 Linux 服务运行镜像中。

```sh
FOLDREACH_TEST_APPLE_RECOVERY=1 swift test
FOLDREACH_TEST_APPLE_RECOVERY=1 swift test -c release
scripts/test-apple-packages.sh --dmg --simulator
scripts/test-cross.sh --interop
FOLDREACH_WEB_TESTS=1 FOLDREACH_MOBILE_WEB_TESTS=1 scripts/test-relay.sh
python3 -B -W error -m unittest discover -s Relay -v
Relay/test-center.sh
Relay/test-ops.sh
node Relay/qa/panel.mjs
python3 -B -W error -m unittest discover -s release/tests -v
FOLDREACH_UPDATE_FIXTURE="$PWD/dist/Foldreach-macOS.zip" node --test release/tests/*.test.cjs
python3 -B scripts/test-selfhost.py --exercise --runtime-matrix
python3 -B scripts/export-delivery.py --check
node web/tests/delivery.mjs
bash release/tests/delivery.sh
```

- Android 使用名为 `FoldreachQA` 的临时模拟器，指定 `ANDROID_SERIAL` 后运行 `scripts/test-android-documents.sh`。在上述中继脚本增加 `FOLDREACH_ANDROID_RELAY=1` 运行专用 Android 测试包。请勿使用个人设备或已有身份。更多模拟器准备步骤见[跨端验收方法](acceptance-cross-platform.md#中继和-android)。
- Linux 使用 `desktop/tests/Dockerfile` 准备对应架构测试镜像，按需设置 `FOLDREACH_LINUX_ARCH=arm64` 或 `x64` 及 `FOLDREACH_LINUX_QA_IMAGE`，分别执行 `scripts/test-linux-desktop.sh --deb --audio` 和 `scripts/test-linux-desktop.sh --deb --managed --audio`。相同架构和镜像下运行 `scripts/test-desktop-updates.sh` 验证临时更新站点。另用 `desktop/tests/Dockerfile.portal` 构建 `foldreach-linux-qa:portal` 后执行 `scripts/test-wayland.sh --deb`。
- Windows ARM64 以 `FOLDREACH_WINE_IMAGE` 指向匹配的测试镜像，分别执行 `scripts/test-windows-compat.sh --zip` 和附加 `--relay` 的命令。原生 Windows 使用[PowerShell 验收入口](acceptance-cross-platform.md#windows-原生验收入口)。本机 x64 模拟客体的临时磁盘和测试身份不交付。
- 服务和安装器的其他测试分别见[服务演练](control-center.md#离线测试与故障演练)与[归档验收](release.md#复测与验收边界)。请勿将测试用临时证书、测试门户、模拟锁屏事件或兼容层启动参数用于真实用户环境。

## 异常与修正

1. Apple 早期一次并发测试出现七个配对等待超时。核对测试进程和回环监听后终止该测试，未发现新增崩溃报告。增加独立握手超时和套接字关闭用例后，Debug 重复六轮及最终 Debug、Release 通过。详见[Apple 记录](apple-improvements.md)。
2. Windows x64 第一轮在 Wine 初始化阶段外层环境退出 137，应用尚未启动，缺少容器记录，原因未完全确定。第二轮在两个工作台加载完毕后 Docker 明确报告虚拟机容器内存超限，退出 137。核对 Docker 容器状态、内存和进程后，将 Wine 初始化与应用测试分离，缩小虚拟机内存和指令缓存，添加内存记录及进程诊断。直连和强制中继完整复测通过。另一次强制中继已完成所有检查并返回 0，随后客体关机时报告一次临时交换盘读取错误。确认进程退出和虚拟磁盘状态后，调整测试客体，在关机前显式释放交换盘，再跑强制中继通过。兼容层有少量 DNS 重试和关闭会话时的 WebRTC 通道终止日志，未发现新增应用转储。
3. Wayland 早期三次自动化点击等待无头合成器动画回调超时，改用键盘确认。随后两次画面协商失败，查看门户与 PipeWire 日志后确认软件渲染环境缺少所需 DMA 缓冲区。参见 [xdg-desktop-portal-wlr 的相关记录](https://github.com/emersion/xdg-desktop-portal-wlr/issues/289)。仅测试镜像使用校验过的门户源码启用共享内存缓冲，应用默认代码和系统选屏流程保持原样。重新验证成功。
4. 早期 Android 文件选择测试默认打开最近目录，改为选择系统下载目录后通过。一次 Windows ARM64 中继脚本在启动应用前因 Bash 空数组退出，修正后双向复测通过。首次更新清单演练发生在 MSI 生成前，正确拒绝缺失产物，补齐后重测通过。
5. 由解压源码验证 Mac 包时，启动前的 Swift 隔离检查进程触发一次断言。已核对进程退出及 swift-frontend 的 EXC_BREAKPOINT / SIGTRAP 诊断。Foundation 把 `/private/var` 规范为 `/var` 后，测试直接比较路径字符串导致误判。改为核对实际主目录和 Application Support 的完整规范路径，若不一致则正常拒绝启动。解压目录两轮、工作区一轮及另一份从锁定依赖构建的源码各验证 ZIP 和 DMG 启动、隔离和退出，iOS 模拟器也通过。未观察到本版 Foldreach 应用新增原生异常退出。

## 真机必测

由双方知情的测试人员在专用设备上执行[锁屏清单](acceptance-lock-screen.md#真机验收清单)及[跨端清单](acceptance-cross-platform.md#真机验收清单)。另检查 Wayland 系统选屏、真实多屏混合缩放与热插拔、输出音频、登录项、移动端文件保存、休眠唤醒和受管网络分区。Mac 只使用系统支持的正常账户认证，不修改安全策略或绕过系统授权。
