# Foldreach 0.4.0 跨端验收 · 2026-12-17

[安装与试用](cross-platform.md) · [设备授权与锁屏登录](../README.md) · [协议](architecture.md#04-跨端实现)

这次验证关注三件事。配对后能否保留授权，互换控制方向时能否独立限权，不能直连时能否经中继建立同一类会话。测试只使用临时身份、合成画面、虚拟桌面和隔离的设备簿。没有采集工作电脑的桌面、输入真实口令、改变系统权限或对外部署。

## 已验证的范围

| 平台 | 实际运行的程序与结果 | 未覆盖 |
| --- | --- | --- |
| Ubuntu 24.04 | ARM64、amd64 的 deb 在 Docker 中用 dpkg 安装并校验，以普通用户运行两份实际 Electron 和 Go 组件。Xvfb、Openbox、XTest 和 WebRTC 均实际运行，logind 会话和锁屏状态由隔离的 D-Bus 对象提供。两种架构均通过直连和强制 TURN。amd64 使用 CPU 转译 | 物理 GPU、桌面自带的密钥环和锁屏通知、真实系统沙箱。Wayland 仅作控制端 |
| Windows x64 | 在 QEMU 的 x86_64 Linux 客户机中通过 Wine 12.0-rc2 运行两份 ZIP 内的程序，独立用户目录和双虚拟桌面。直连和强制 TURN 均通过首次配对、视频、无人值守重连、反向授权、Win32 鼠标与键盘事件及正常退出 | 没有原生 Windows 测试机，未验证实际 DPAPI、UAC 和桌面策略 |
| Windows ARM64 | 解压发出的 ZIP，在 Wine 12.0-rc2 的私有桌面与 Linux ARM64 便携包互通。两种发起顺序均验证直连、强制 TURN、显示画面、鼠标、键盘、暂停与反向单独授权。检测到加密设备簿格式 | 原生 Windows、真实 DPAPI 与用户切换、UAC、系统通知区及安全软件兼容性 |
| Android | API 37 专用模拟器运行实际 APK 和 WebView 145。直连验证配对、退后台断开、终止后重启、已配对访问、合成登录、撤销。独立的测试 APK 跑通强制中继。用预览包覆盖安装，原配对保留，WebView 远程调试已关，通过系统文档选择器导入合成二维码 | 物理相机、不同厂商 WebView、真实蜂窝网络、发布证书 |
| HarmonyOS | DevEco 工具链编译 ArkTS、Debug 和 Release HAP。取发布包内资源，用实际 Bridge、Transport、DeviceStore 和 Policy 代码，配合替代的系统 Kit 与移动版 Chromium 运行直连和中继。信令实际经过套接字和 TLS 测试服务 | 没有连接的 hdc 设备或可用模拟器镜像。HAP 未签名，ArkWeb、系统扫码、证书链、S3 加密数据库和生命周期需实机验证 |
| 浏览器 | Chrome 159 通过 Go 网关处理器连接 Swift，验证直接连接、强制中继、身份持久化、损坏保护、窄屏、深色、大字、触控、二维码与无 WebRTC 时的提示。另实际启动打包的 macOS ARM64 网关，用临时 HTTPS 证书检查资源及信令入口 | Safari、Firefox、真实公网代理、多网段 NAT |
| 微信小程序 | 默认 ZIP 可解压。3 项原生页面逻辑测试通过。用经摘要校验的 miniprogram-compiler 0.2.3 中的 WCC、WCSC 编译模板、样式，检查渲染、事件绑定和 web-view 生命周期。网页控制台在移动版 Chrome 经网关直连和中继 | 未绑定正式 AppID、未校验线上业务域名、未在微信开发者工具或手机微信中运行、未提审 |
| Apple | Apple Silicon、macOS 27.2、Xcode 27.2、Swift 6.4.2。Mac ZIP 解压后验证应用和 WebRTC 框架签名，与本地可执行文件比对。隔离启动时身份目录 0700、文件 0600，未开启 46172 监听，正常退出。iOS 模拟器 Debug、设备目标 Debug 和 Release 均编译成功。独立 iPhone 17 Pro 模拟器 iOS 27.2 验签、安装、启动、检查设备簿并退出 | Mac 使用本地临时签名。没有真机 Apple 账户认证、真实 Mac 解锁、Intel 硬件、iOS 真机签名或公证 |

## 配对、控制与收回

1. 两份桌面应用首次以配对码连接。比对两端校验码后只在共享端批准指定设备。合成窗口收到鼠标和按键的按下与松开。Linux 额外验证按住按键再失焦会释放。观察器只检查自己窗口的事件类型。
2. 关闭工作台，确认共享端窗口已隐藏，等待旧的用户操作失效。跨网等待 23 秒跨过登记心跳。查询设备在线后，重新仅查看，确认共享提示可见、没有输入工具栏、没有第二次批准。
3. Ubuntu 两端同时终止应用进程，在各自原用户目录重启。两边身份一致，控制端直接连接成功。模拟锁屏后结束原会话，恢复后按原授权重新登记。暂停后再次重启，仍为暂停。撤销后原授权清除。
4. 原控制端单独给原共享端授权，原共享端添加连接地址。先只授权查看，即使请求控制也得不到键鼠。随后明确升级为控制，同一对设备无需第二份邀请码。Ubuntu 双实例、Windows x64 双实例和 Windows ARM64 与 Ubuntu 跨系统组合均覆盖。
5. Swift 与公共控制端直连时，锁屏场景由模拟服务发出 Apple 账户认证挑战。只用随机占位数据，检查加密响应长度和 128 × 80 合成画面。模拟本机解锁后才恢复 640 × 360 视频和普通控制。另以虚拟的共享端将合成画面发给 Swift 控制端。真机登录步骤见[锁屏验收](acceptance-lock-screen.md#真机验收清单)。
6. 中继测试使用临时 CA、TLS 1.3 协调服务与真实 coturn。Swift 四个分支分别覆盖手动、无人值守、锁屏分段和移动端登录交接。新增四种移动与网页环境通过强制 TURN 验证首次配对、视频和输入。完整的新增端登录和撤销流程在直连测过。测试域名只在本次用例内映射，不修改系统信任。

## 构建检查与复现

使用 [分端构建命令](cross-platform.md#从源码构建)和 [Apple 构建命令](../README.md#apple-端构建与验证)准备产物，以下命令均从仓库根目录执行。自动化只应在隔离环境中运行。`CHROME_PATH` 可指定本机 Chrome 或 Chromium 的可执行文件。

### 共享代码和 Apple 互通

```sh
swift test
swift test -c release
scripts/test-cross.sh --interop
scripts/test-compose-gateway.sh
scripts/verify-macos.sh
codesign --verify --deep --strict dist/Foldreach.app/Contents/Frameworks/WebRTC.framework
scripts/test-apple-packages.sh
python3 -B -W error scripts/verify-cross.py
(cd dist && shasum -a 256 -c SHA256SUMS)
```

- Swift Debug 与 Release 各发现 62 项。两项依赖测试环境的用例在普通测试中跳过，在下述独立流程启用。其中 `crossClientWebRTC` 由 `web/tests/interop.mjs` 启动，`coordinatedTURN` 由 `scripts/test-relay.sh` 启动。
- 在补充两张文档截图之前，从 Git 可见的 239 个文件另建临时源码目录，不带本地生成的资源、配置、`node_modules` 或测试数据。首次强制离线的 pnpm 安装缺少元数据，按构建指南联网执行冻结锁文件的安装后通过依赖策略检查。重新运行共享测试、Swift 测试、四种桌面暂存构建、Android、HarmonyOS、微信和本机网关打包。复用了校验过的依赖下载缓存。四套桌面的应用文件、原生助手及网页资源与原打包目录相同，重新构建的 APK、HAP 和网页资源也通过一致性检查。README 中的工作台截图来自 `web/tests/browser.mjs` 的临时桌面和手机视口，画面里使用的是一次性测试设备标识。
- `scripts/test-cross.sh` 验证前端类型、24 项 TypeScript 测试、构建、桌面和触屏浏览器场景、5 项桌面主进程测试、9 项 Python 协调服务测试、3 项微信逻辑测试。Go 模块校验、竞态测试、本机及 Windows、Linux 两种架构的 `go vet` 均通过。pnpm 审计在本次运行未报告已知漏洞。
- `--interop` 在上述检查之外编译微信模板和样式、运行 2 项打包网关黑盒测试，再分别以普通浏览器、微信网页和鸿蒙桥接环境对接 Swift。需要 Go、Node 24、pnpm 11、Python 3、OpenSSL 3、Docker、Chrome、Xcode 以及已打包的网关和 HAP。
- 网关有 6 份可执行文件。对 macOS ARM64 包实测 HTTPS、Host、Origin、目标白名单、固定路径、校验文件以及拒绝访问私钥路径。所有网关、桌面客户端、两份 APK、HAP 的内嵌控制台均与同次 `web/build` 结果逐字节相同。
- Compose 测试单独创建空环境文件和无网络的临时项目，启动 Linux ARM64 网关，容器中本地请求网页、微信入口和限定的信令路由。确认网关以 UID 65534 运行，有可信 CA 列表，未传入主机或 TURN 密钥。测试结束后删除容器。
- iOS 额外运行 `xcodebuild -project Foldreach.xcodeproj -scheme 'Foldreach iOS' -configuration Debug -destination 'generic/platform=iOS Simulator' -derivedDataPath .build/Xcode build`，然后 `scripts/test-apple-packages.sh --simulator`。脚本只操作自己新建的临时用户目录和模拟器，可用 `FOLDREACH_SIM_DEVICE`、`FOLDREACH_SIM_RUNTIME` 指定已安装的设备类型和运行时标识。设备目标改用 `generic/platform=iOS`、`CODE_SIGNING_ALLOWED=NO` 分别编译 Debug 与 Release。
- `scripts/verify-cross.py` 检查 PE、ELF、Mach-O 架构、许可、资源、权限、版本和 ZIP 完整性等。包含 Mac 包时，`dist/SHA256SUMS` 列出 21 个文件，其中包含 3 份网关许可声明。以 `--write-checksums` 生成清单，随后用不带参数的命令核对。摘要用于识别本次产物，不能替代开发者签名。

### 中继和 Android

先准备名为 `FoldreachQA` 的一次性 Android 模拟器。以下示例的设备号须替换为该模拟器在 `adb devices` 中的实际序号。仅在专用空白模拟器执行覆盖安装，测试入口会核对模拟器名称。ARM64 测试镜像为 `system-images;android-37.0;google_apis_playstore;arm64-v8a`。

```sh
export ANDROID_SERIAL=emulator-5590
export JAVA_HOME="$(/usr/libexec/java_home -v 21)"
export ANDROID_HOME="$HOME/Library/Android/sdk"
export PATH="$ANDROID_HOME/platform-tools:$PATH"
scripts/build-android.sh
adb -s "$ANDROID_SERIAL" emu avd name
adb -s "$ANDROID_SERIAL" install -r android/app/build/outputs/apk/debug/app-debug.apk
adb -s "$ANDROID_SERIAL" shell am start -W org.foldreach.controller/.MainActivity
(cd web && FOLDREACH_ANDROID=1 node tests/interop.mjs)
(cd web && node --import tsx tests/android-preview.mjs --paired)
FOLDREACH_WEB_TESTS=1 FOLDREACH_MOBILE_WEB_TESTS=1 FOLDREACH_ANDROID_RELAY=1 scripts/test-relay.sh
```

两项 Android JVM 测试通过，Lint 未报告问题。预览包使用调试签名，APK v2 验证通过，产物不可调试。直连使用模拟器到主机回环的 10.0.2.2。中继在临时副本中生成独立包 `org.foldreach.controller.relayqa`，仅对临时测试域信任测试 CA，结束后已确认卸载。发布包无临时 CA、域名映射或测试包名。复测完毕后已关闭本次专用模拟器并清理其测试数据。没有模拟器时去掉 `FOLDREACH_ANDROID_RELAY=1` 可单独跑其余中继流程。

### 桌面双角色

```sh
docker build --platform linux/arm64 -t foldreach-linux-qa:24.04 -f desktop/tests/Dockerfile desktop/tests
docker build --platform linux/amd64 -t foldreach-linux-qa:amd64 -f desktop/tests/Dockerfile desktop/tests
scripts/test-linux-desktop.sh --deb
scripts/test-linux-desktop.sh --deb --relay
FOLDREACH_LINUX_ARCH=x64 FOLDREACH_LINUX_QA_IMAGE=foldreach-linux-qa:amd64 scripts/test-linux-desktop.sh --deb
FOLDREACH_LINUX_ARCH=x64 FOLDREACH_LINUX_QA_IMAGE=foldreach-linux-qa:amd64 scripts/test-linux-desktop.sh --deb --relay
docker build --platform linux/arm64 -t foldreach-wine-qa:arm64-12-bti -f desktop/tests/Dockerfile.wine desktop/tests
scripts/test-windows-compat.sh --zip
scripts/test-windows-compat.sh --zip --relay
FOLDREACH_WINDOWS_FIRST=1 scripts/test-windows-compat.sh --zip
FOLDREACH_WINDOWS_FIRST=1 scripts/test-windows-compat.sh --zip --relay
```

- 两种 deb 校验安装架构、图标、菜单入口、文件属主和写权限。安装包内仅 Chromium 的沙箱助手为 root 所有、模式 4755。便携包不带该特权。测试容器使用单独的合成桌面、关闭 GPU 和沙箱，调试端口仅用于容器内的自动化。交付程序没有这些启动参数。实际桌面应保持沙箱开启。
- 本轮 amd64 复用了本地已缓存的 Ubuntu 24.04 桌面测试镜像并补充同一组依赖。Windows 兼容层使用独立的 Wine 前缀。没有在宿主机上安装驱动、服务或远程管理工具。容器测试仅连接本轮生成的虚拟桌面，使用临时网络、信任链和配置。

### Windows 原生验收入口

在有图形桌面的 Windows 测试账户中运行 `.\scripts\test-windows-package.ps1 -Architecture x64` 或 `.\scripts\test-windows-package.ps1 -Architecture arm64`。需要对应 ZIP 和 `dist/SHA256SUMS` 来自同一份可信构建。请在普通用户会话中运行，不需要管理员权限。

脚本先验摘要、PE 架构与资源，再解压到临时目录，用独立的用户数据目录连续启动两次，检查可见工作台、加密设备簿、重启后内容不变、没有 46172 共享监听和正常关闭。不会邀请其他设备。加 `-InspectOnly` 只做静态检查。PowerShell 7.4 的断网容器已对两种 ZIP 运行此选项，原生 Windows 上的启动分支待测。

## 异常和修正记录

### Linux 与网页

- 两个虚拟 X 服务器并发启动时，曾有 6 次探测中的 2 次未检测到输入能力。检查发现 Xlib 可走抽象套接字，而 Go 组件要求文件套接字。调整测试环境，先建立 X11 套接字目录并确认窗口管理器就绪，50 次探测通过。
- amd64 强制中继复测中有 1 次在线查询后短暂不可达。两侧进程仍在，无崩溃转储。已保存设备在发起身份握手之前最多重试两次，等待 350 和 950 毫秒。邀请、用户取消、认证失败、拒绝和已发出的请求不会重放。补充了次数、取消及失败类型测试。
- amd64 虚拟桌面两次未响应测试脚本的关闭快捷键。确认进程仍在、窗口可见，重新聚焦并发送快捷键即可退出。脚本现核对同一窗口是否消失，限定重试次数。最终两个架构与两条路径共 4 轮安装、重启、再连接、反向控制和退出测试通过。
- 曾有 2 次前端重入渲染导致 DOM NotFoundError，已将同一轮状态变化合并到微任务，最终互通无该错误。首次反向控制演练还发现原共享端没有出站地址时无法添加，已补齐同一公钥下的地址编辑入口并验证反向权限上限。
- 本轮 Mac 和 iOS 未发现新的 Foldreach 原生异常报告。较早版本的记录见[首次验收](acceptance.md)。

### Windows ARM64 兼容环境

Wine 10 初始化有 1 次超时，单独检查发现非法指令和栈溢出，切换 Wine 12.0-rc2。初次以 Node 模式检查版本时，Wine 标准输出句柄导致 1 次 EISDIR，测试改为写临时文件。早期 2 次中继超时已检查进程和 Chromium 端诊断。针对测试域名解析不稳，仅在容器内为临时 TURN 名称指定地址，未修改客户端。

应用在 ARM64 兼容环境中共观察到 **5 次提前退出**。均检查了容器进程、退出值和可用的诊断信息，未找到应用的 dmp 文件。此处只统计应用已启动后的退出。

| 次数 | 受影响的路径 | 诊断、调整与随后复测 |
| --- | --- | --- |
| 1 | 共享 Windows、重新仅查看时中断 | 检查到 Wine 进程结束，调整隔离 DNS 后连续 6 次中继互通通过 |
| 2 | Windows 作为控制端恢复时中断 | 一次外层状态 232，改用 Win32 父进程后另一次捕获 0xa652fbf0。测试环境补充空音频设备并增加受限的异常诊断，随后直连与中继交替通过 7 轮 |
| 1 | 反向授权时中断 | 状态 0x1a0，Wine 报告非法指令，另有 libEGL 缺失。补齐图形运行库后，从实际 ZIP 连续通过 4 轮，两个发起方向各覆盖直连和中继 |
| 1 | 更新后的 Debian Wine 12.0-rc2 测试镜像，工作台启动阶段 | 先通过 2 轮，随后在打开工作台前退出，外层退出值 0，Wine 诊断再次出现非法指令与异常栈错误 |

这些复测确认了已成功的互通路径，同时说明 ARM64 Wine 的间歇性异常仍可能发生。无法只凭时序推断故障原因，也无法据此判定 Windows 真机稳定性。

### Windows x64 兼容环境

- Wine 9 配合 Rosetta 时，首次运行和直接通过 QEMU 用户态启动各 1 次在测试组件阶段出现处理器转译错误。检查进程后确认 Wine 还会再次加载自身，改在其再次启动时选择模拟器，四项 Go 组件用例全部通过。
- 完整 x64 ZIP 在 Wine 9 下 1 次提前退出，外层值 0，无 dmp。隔离诊断副本 2 次未进入工作台，分别出现 Rosetta 描述符错误和 QEMU 信号 11。切换 Wine 12.0-rc2 时另有 1 轮在 Wine 初始化和测试启动器阶段出现信号 11，未进入应用。检查了剩余进程、退出值、异常记录和转储状态。
- 改用 QEMU 10.0.13 全系统模拟的 x86_64 Linux 6.12 客户机和 Wine 12.0-rc2。无外部网卡，普通用户在 Xvfb 中运行实际 ZIP 内的程序，四项 Win32 组件测试、可见工作台、加密设备簿创建和正常关闭通过。
- 在同一客户机内建立两份 Wine 用户目录、两块虚拟桌面，仅使用隔离的虚拟网卡。首次配对和视频通过，再次仅查看时，内核记录 1 次内存耗尽并回收共享端主进程。确认剩余进程和日志后，将 2980 MiB 客户机调整至 4300 MiB，增加仅用于测试的 2 GiB 临时交换空间，缩小虚拟屏幕并分别记录采集、解码和连接状态。
- 缩小到 856 像素宽后，测试等待侧栏版本号可见而超时 1 次。两端进程正常，窄窗布局按设计隐藏了侧栏。复测脚本直接检查版本文本是否存在，使用 928 × 674 桌面。未调整交付程序的会话超时或权限规则。
- 调整后直连复测通过。两个方向共 5 次建立视频，覆盖首次控制、仅查看重连、控制重连、反向仅查看和反向控制。两侧测试窗口均收到鼠标与键盘按下和松开。主动断开时兼容层输出了数据通道关闭警告，画面采集时有光标转换警告。两个主程序均正常退出。未再次耗尽内存。
- 强制中继另在该客户机内启动 Python 3.12 协调服务、临时 CA 和 coturn 4.7.0。第一次测试探针在服务就绪前运行，连接被拒绝，应用尚未启动。改为先检查监听端口、TLS 1.3 证书握手和 TURN 端口，再启动两端。设置 `RELAY_ONLY=1` 后重复上述 5 次会话，均通过所选 ICE 候选对确认中继路径。两端测试窗口收到操作，退出值为 0。测试中部分 ICE 候选返回 701，Chromium 报告临时域名带末尾点时的解析失败。
- 最后一轮在临时域名映射中加入带点的完整名称，仍有部分 701 告警。重新运行 5 次中继会话后暂停两端并正常退出。使用原用户目录重新启动两份程序，验证两端设备标识保持不变且均为暂停。只恢复其中一个共享端，经过 23 秒等待后控制端查询到在线，直接经中继接入并收到视频。测试窗口再次收到鼠标与键盘按下和松开，无需重新配对或逐次批准。最后两端各自撤销授权并正常退出。已清理虚拟磁盘、测试网络和临时凭据。以上运行均限于隔离的兼容环境，无法证明真实公网 DNS 或原生 Windows 上的表现。

## 真机验收清单

使用双方知情的测试设备，只打开不含私人内容的窗口。请勿在日志、截图、问题单或网址中提交配对码和账户信息。

1. Windows x64、ARM64 和 Ubuntu 24.04 本地 X11 分别启动程序，保留默认沙箱和普通用户权限。确认新安装没有开放共享。检查系统托盘、混合缩放、多显示器主屏、切换用户及休眠恢复。Wayland 上只验证控制端。
2. 首次连接核对校验码，先仅授权查看，断开再请求控制仍只能查看。随后明确升为控制，重启应用，验证已配对设备可直接使用键鼠。交换方向，只在新共享端单独授权，在原共享端添加地址。测试本机锁屏、UAC 和撤销时旧输入失效。
3. 依次用局域网、真实不同网络间的直接连接、自建强制中继重复上述流程。测试无网络、协调服务重启、地址漂移、设备离线、锁屏、恢复和权限降低。确认停止后仍能重连，暂停后不能自动接入。
4. 为 HarmonyOS 安装可用的签名包，为微信配置正式 AppID 和已核验业务域名。连同 Android、iOS 和实际浏览器检查扫码、触控、软键盘、后台切换、存储保留和相机拒绝。登录测试仅连接本人授权的 Mac 测试账户，按[锁屏验收清单](acceptance-lock-screen.md#真机验收清单)检查系统认证和交接。
5. 结束后在每台共享端移除本轮授权，关闭测试服务和临时权限。正式分发前还需使用对应平台的发布签名、验证升级路径并完成安全评审。
