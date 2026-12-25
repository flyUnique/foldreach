# 折距 Foldreach

**折叠网络，直达桌面。** Foldreach（折距）是一款按设备配对的远程桌面应用。Mac、Windows 和 Linux 可以互相控制，手机、平板和浏览器可以作为控制端。各端可以使用设备 ID 或配对码连接，共用设备身份校验和 WebRTC 会话协议。

**一次配对，按设备授权。** 在被控电脑上允许一台设备无人值守控制后，只要共享端处于可接入状态，在控制端点「控制」就能连接。无需重新生成配对码，也无需被控端再次确认。只想临时共享时，保留默认的单次批准即可。

局域网使用私有地址或已有组网地址。跨网可以自建协调服务，优先尝试点对点通信，必要时使用 TURN。组网范围限于 Foldreach 会话，不安装 VPN、不接管系统路由，也不依赖 Tailscale 账号。

Foldreach 协议仍是默认连接方式。桌面控制端还可以从「已配对设备」打开本机支持的 RDP、VNC 或 Apple 屏幕共享客户端。系统客户端独立处理账户、密码和证书，Foldreach 不启用远程服务、不传递凭据，也不把这些连接转发到公网或协调服务。

<p align="center">
  <img src="docs/readme/desktop.png" width="70%" alt="桌面工作台既能连接远程桌面，也能开启邀请共享本机">
  <img src="docs/readme/phone.png" width="25%" alt="手机工作台可扫码或粘贴配对码，选择仅查看或请求控制">
</p>

<p align="center"><em>在电脑上开启邀请，在手机上扫码。开启跨网 ID 邀请后，也可以在控制端输入共享端的 10 位设备 ID。</em></p>

## 选择客户端

| 平台 | 控制其他设备 | 允许其他设备控制本机 | 使用条件 |
| --- | --- | --- | --- |
| Mac | 支持 | 支持，另可授权锁屏连接 | macOS 14 起，需手动授予系统权限 |
| Windows | 支持 | 已登录、已解锁的本地桌面 | x64、ARM64，可安装 MSI 或完整解压 ZIP 后运行 Foldreach.exe |
| Ubuntu / Linux | 支持 | 已解锁的 X11 桌面，Wayland 可手动共享画面 | x64、ARM64，推荐 Ubuntu 24.04 的 deb 包。Wayland 共享须逐次选屏，限查看 |
| iPhone / iPad | 支持 | — | iOS 17 起，Xcode 签名安装 |
| Android | 支持 | — | Android 10 起，使用新版系统 WebView |
| HarmonyOS | 支持 | 支持共享画面、锁屏/睡眠检测、后台回收和多显示器枚举；系统级键鼠注入受 `CONTROL_DEVICE` 权限限制 | HarmonyOS 5 起，v0.5.2 官方发布包已完成华为签名与本地验签，华为云调试覆盖共享端界面 |
| 浏览器 | 支持 | — | 新版浏览器，可信的同源 Foldreach 网关 |
| 微信小程序 | 支持 | — | 小程序入口和网页控制台，需配置正式 AppID、HTTPS 业务域名和网关 |

**[各端安装与连接](docs/cross-platform.md)** · [品牌规范](docs/brand.md) · [Apple 新功能](docs/apple-improvements.md) · [自部署与控制中心](docs/control-center.md) · [打包与签名](docs/release.md) · [性能与资源](docs/performance-0.5.2.md) · [0.5.2 验收记录](docs/acceptance-0.5.2.md)

**画质和流量**　日常办公可用「均衡」，弱网或低功耗设备可选「流畅」。单屏 X11 桌面静止后会降低采集频率，Windows 会在检测到静止画面后限制编码帧率。输入或画面变化后恢复。跨网使用「自动」时，首屏可能先显示较小的画面，测得带宽余量后逐步恢复。弱网快速滚动时，细字可能暂时变模糊。需要固定画质上限时可手动选档。两端都支持时，系统声音使用 Opus 压缩，持续数字静音时停止发送音频。声音仍需单独授权和主动播放。详见[不同画质下的 CPU、内存和带宽](docs/performance-0.5.2.md)。

各客户端版本为 0.5.2（构建 7），沿用原配对协议。双方支持并同意后才启用新增能力。两台电脑互换角色时，另一端单独批准授权，再在本机「已配对设备」为对方「添加连接地址」，无需再次配对。各平台独立保存本机身份。换设备、重装后丢失本地数据或更换浏览器站点，都需要重新核对身份。

## 从本地交付包开始

- 解压完整包，打开 `index.html`，按平台选择客户端。同一局域网的原生客户端可直接配对。网页和微信入口使用自己的[同源网关](docs/cross-platform.md#浏览器与微信共用网关)。
- 自部署包在 `self-host` 目录，解开后按 `START-HERE.md` 操作。已附 Linux amd64 和 arm64 的 Python 与 coturn 运行镜像。首次部署需自行准备 Linux、Docker Compose、可信域名与证书。服务默认未运行。
- 源码包解开后，先在源码根目录运行 `python3 -B release/verify.py`，再运行 `python3 -B release/preflight.py` 盘点材料。签名材料不随源码包提供。v0.5.2 的 HarmonyOS 官方签名包已上传 GitHub Release，其他平台签名、更新站点和应用商店上传仍需另行配置。
- 先通过可信渠道核对完整包的 SHA-256。使用 `shasum -a 256 -c SHA256SUMS` 或 `sha256sum -c SHA256SUMS` 可检查解压后的各端文件。

### HarmonyOS 官方签名与华为云调试

v0.5.2 的 HarmonyOS HAP 与 APP 使用华为开发者中心的 `Foldreach Release 2` 发布证书和 Release Profile 签署，包名为 `org.foldreach.controller`，APP ID 为 `6917625044465407643`。本机使用 DevEco `hap-sign-tool` 完成 Profile、证书、包名、有效期、密钥匹配和 HAP/APP 验签，叶证书 SHA-256 为 `15EC158093ECB1A096823017CF639192C6A4903A10986FA67507EA238F6B1A76`。

华为云调试在 Mate X8 真机（HarmonyOS 7.0.0.130）上安装成功并启动进入 Foldreach 工作台，配对入口正常显示，测试会话随后释放。共享端实现已加入 HarmonyOS 包，工作台会显示「共享这台电脑」并按会话申请屏幕采集。共享端每秒复核 `screenLock` 与 `power` 状态，锁屏、熄屏、睡眠或后台时立即关闭连接并释放键鼠状态。Network Kit 会枚举所有网络接口，局域网目标按同网段 NetHandle 绑定，跨网连接绑定默认网络。系统级键鼠注入使用 `inputEventClient`，需要系统签发的 `ohos.permission.CONTROL_DEVICE`，普通应用等级无法声明该权限，因此官方普通应用包会明确降级为仅共享画面。系统控制变体由 `scripts/build-harmonyos-system-control.sh` 构建，只有匹配的系统签名身份才能安装。ArkWeb 当前只提供 `HOME_SCREEN` 采集模式，包会枚举显示器并固定主屏作为实际视频源，收到次屏切换请求会安全拒绝，不会把主屏画面伪装成次屏。华为云两台 MateBook 调试机均能安装、启动并打开共享端入口，但云调试设备没有可用局域网地址，当前账号也未配置协调服务域名和访问密钥，无法完成真实配对、画面传输、弱网和强制中继链路。详见 [0.5.2 验收记录](docs/acceptance-0.5.2.md)。

- [官方签名 HAP](https://github.com/flyUnique/foldreach/releases/download/v0.5.2/Foldreach-0.5.2-harmonyos.hap)，SHA-256 `830dda77caff160a08037796e96600a346595656100a58a4dfcf9d24b5279fa3`
- [官方签名 APP](https://github.com/flyUnique/foldreach/releases/download/v0.5.2/Foldreach-0.5.2-harmonyos.app.zip)，SHA-256 `8952589b3506e2f80f99458268ae1d17147ffdec1e240a89b7788991a64598c0`
- [完整 SHA-256 校验清单](https://github.com/flyUnique/foldreach/releases/download/v0.5.2/SHA256SUMS)

## 通过设备 ID 跨网连接

1. 两端使用同一套[协调服务和 TURN](Relay/README.md)。本仓库没有预设公网服务。共享端在「跨网」配置服务域名和访问密钥，Mac 在「设置」中配置。浏览器和微信控制台还需要允许该域名的新版网关。
2. 共享端选择「跨网」，勾选「允许通过设备 ID 连接」并开启邀请。5 分钟内可接受一台设备的请求。只把设备 ID 和服务域名告诉对方，服务访问密钥留在共享端。
3. 控制端在「工作台」输入对方的 10 位设备 ID，核对或填写协调服务域名，点「连接」。默认仅查看。要操作对方桌面，先选「请求控制」。双方通过可信途径核对 8 位校验码，控制端确认后，共享端按需批准。
4. 成功后会保存完整公钥和接入地址。再次输入 ID 时自动带出已保存的跨网服务。已有有效无人值守授权的设备可以直接重连。其余设备仍由共享端开启邀请并确认。设备 ID 重复时，请从「已配对设备」选择目标或重新使用配对码。

未勾选 ID 邀请时，新设备仍可使用临时配对码。RDP、VNC 和系统屏幕共享继续使用原有的私有地址入口。各端的角色和验证范围见[设备 ID 本地验收记录](docs/acceptance-device-id.md)。

## 首次配对并开启无人值守

在 Windows 或 Linux 共享时，进入「工作台 → 共享这台电脑 → 开启邀请」，选择本机地址或跨网服务。控制端扫码、从图片识别或粘贴配对码，选择「请求控制」。双方核对 8 位校验码，控制端确认后，共享端勾选「授权这台设备无人值守」并点击「允许控制」。再次连接时直接在「快速连接」点击「控制」。也可在「已配对设备」管理每台设备的权限。

共享时，Windows 和 Linux 工作台显示开始时间。要看已共享多久，打开「会话工具」里的「画面与网络」。查看后可关闭工具窗口，避免计时文字持续刷新画面。

### 在 Mac 上开启共享

1. 被控 Mac 打开 Foldreach，在「设置」允许屏幕录制和辅助功能。仅查看时不需要辅助功能。按系统提示重新打开应用。若希望登录 macOS 后自动运行，可在「设置」开启「登录时启动」，按系统提示批准登录项。
2. 在「工作台」选择接入方式。局域网选择控制端可以访问的监听地址。需要从其他网络访问时，先按[部署指南](Relay/README.md)部署协调服务及中继，填写域名和访问密钥，选择「跨网」。点击「生成配对码」，5 分钟内有效。
3. 控制端用手机扫码或粘贴配对码，选择「请求控制」并点击「连接」。双方当面或通过电话核对 8 位校验码。控制端点击「一致，确认连接」。
4. **被控 Mac 勾选「允许这台设备无人值守访问」，点击「允许控制」。** 仅需看画面时选择「仅允许查看」。只有首次共享成功才保存新授权。整个主屏幕和通知都可能被看到，请只授权你信任的设备。
5. 以后在控制端的「快速连接」或「已配对设备」点击「控制」或「仅查看」。请求的权限不会超过 Mac 的授权和系统当前许可。手动配对默认仅查看。设备 ID 本身不授予访问权限。

**已配对的设备不用重新配对。** 升级后在被控 Mac 进入「已配对设备」→ 选择对应设备的「允许此设备无人值守访问…」→ 选择「允许控制」和接入方式 → 「授权无人值守控制」。旧记录不会自动取得长期权限。两端都要使用 0.2.0 或更新版本，跨网还需更新协调服务。旧版仍可使用手动流程。

## 锁屏后从控制端登录

被控 Mac 使用 0.3.0 或更新版本，需要**已经登录本机账户、保持唤醒、Foldreach 在运行**。锁屏会断开原会话，之后可从已获授权的控制端重新连接。无需人在被控 Mac 前点确认。跨网可继续使用 0.2 的协调服务。

**被控 Mac 只需配置一次**

1. 在「系统设置 → 通用 → 共享」打开「屏幕共享」，选择「仅这些用户」，添加当前登录 Mac 的本机账户。无需开启单独的 VNC 密码或允许任何人请求控制。屏幕共享与远程管理互斥，受管理的 Mac 请先核对组织设置。参见 [Apple 屏幕共享设置](https://support.apple.com/zh-cn/guide/mac-help/mh11848/mac)。
2. 在 Foldreach「已配对设备」找到控制端，点「管理授权」或「允许此设备无人值守访问…」，选择「允许控制」，勾选「允许锁屏连接」并保存。首次配对也可以同时勾选无人值守和锁屏连接。已有设备无需重新配对，旧授权默认关闭锁屏连接。
3. 在 Foldreach「设置 → 锁屏连接」点「检查本机服务」可确认本机服务有响应。这项检查只读协议标识，不测试账户或密码。可按需开启「接通电源时防止自动睡眠」，默认关闭。它允许显示器熄灭，仅在接通电源、有有效锁屏授权且未暂停时请求阻止空闲睡眠，会增加能耗。详见 [Apple 睡眠和唤醒说明](https://support.apple.com/zh-cn/guide/mac-help/mchle41a6ccd/mac)。

**每次连接**

控制端点「控制」。请在 3 分钟内完成登录。只在你信任且已核对的设备上输入被控 Mac 的本机用户名和密码。若仍看到锁屏，请在远程登录窗口内正常解锁。

- **Mac** 会打开 Apple「屏幕共享」。如有选择，使用标准连接、当前登录用户和现有显示器。临时地址为本机回环地址，请勿保存密码。详见 [Apple 连接说明](https://support.apple.com/zh-cn/guide/mac-help/mh14066/mac)。
- **iPhone 或 iPad** 在 Foldreach 的登录页输入账户。用户名和密码各限 63 个 UTF-8 字节。锁屏画面出现后，轻点输入框再点「键盘」。输入内容不会作为普通远程桌面文字发送。切到后台会断开。
- **Windows、Linux、Android、HarmonyOS、浏览器或微信网页控制台** 在「Mac 账户」和「登录密码」中输入凭据。只在自己信任的客户端和站点操作，请勿让浏览器或输入法记住密码。只接受 Apple Remote Desktop 账户认证，字段各限 63 个 UTF-8 字节。手机或网页进入后台后请重新连接。
- 被控 Mac 报告当前桌面解锁后，Foldreach 会关闭登录通道，重新核验授权并接回主屏幕。系统登录失败、取消或超时后可重新点「控制」。屏幕共享权限、被控端的录屏和辅助功能权限都需要用户自行开启。

**注意访问范围。** Apple 屏幕共享是独立的系统服务，可能对能访问 Mac 的网络开放。请仅允许所需用户，不要向公网转发 TCP 5900。撤销 Foldreach 授权会关闭对应的应用通道。如不再使用系统屏幕共享，请在系统设置中另行关闭。Foldreach 不保存账户密码。Mac 系统客户端的历史记录和钥匙串由系统管理。

当前支持已登录用户的锁屏场景。睡眠、关机、注销、切换到其他用户、重启后尚未登录、FileVault 启动前解锁都不在接入范围内。已验证受控链路、客户端握手与模拟解锁交接，真实 Mac 锁屏登录仍需按[真机验收清单](docs/acceptance-lock-screen.md)验证。

## 在线会话和设备管理

- **画面与声音** 工具栏支持缩放、平移、查看连接情况和调整画质。切换显示器、播放系统声音需要共享端分别授权，并受平台能力限制。普通桌面默认无声音，不采集麦克风。
- **传输** 控制会话可以按次发送文字或文件，单次文件上限 32 MiB，文字上限 64 KiB。接收方确认并通过摘要校验后，再手动复制或保存。传输不会持续同步系统剪贴板。无人值守接入也不会自动接收文件。
- **断网恢复** 已授权并协商重连的普通桌面可在网络短暂中断时尝试重新接入。新连接固定原设备，重新验证身份，权限不超过原会话。手动邀请、系统登录、拒绝或主动结束不会自动重试。
- **已连接主机** 各端在「已配对设备」中按最近使用时间列出本机连接过的主机。Foldreach 成功进入桌面后记录，局域网和跨网都支持。重连默认仅查看，仍需验证对方身份和当前授权。移除主机只删除快捷入口，保留配对、授权和会话历史。主机列表不随备份迁移。
- **系统远程协议** Windows 和 Linux 检测到可用客户端时，可点「连接局域网主机」直接填写私有 IPv4 地址、协议和端口，也可从设备卡片选择「系统协议」。成功打开系统客户端后保存主机，登录结果由系统客户端确认。Windows 控制端使用系统 `mstsc.exe`，Linux 控制端使用已安装的 `xfreerdp`、`wlfreerdp`、`vncviewer`、`gvncviewer` 或 `remmina`，Mac 控制端优先使用随 Foldreach 打包的 FreeRDP 原生客户端，再回退到 Microsoft Remote Desktop 的 `rdp://` 处理器或外部 FreeRDP。原生 Mac 开发包和桌面壳都会保留 Windows RDP 入口，未发现客户端时会在点击后给出可读错误。目标电脑必须提前启用对应服务并单独配置系统账户权限。该入口只接受局域网私有地址，跨网地址、手机、鸿蒙、浏览器和微信继续使用 Foldreach WebRTC。
- **局域网设备发现** macOS「已配对设备」页提供手动「扫描局域网」入口。点击后并发识别 Foldreach Bonjour 服务、TCP 3389 上的 RDP X.224 响应和 TCP 5900 上的 VNC/RFB 响应。Foldreach 未配对设备显示为「待配对」，不会因此获得访问权。RDP 和 VNC 卡片上的「连接」直接打开内置 FreeRDP 或系统屏幕共享处理器，成功打开后会在「已连接主机」记录私有地址、协议、端口和最近打开时间，供下次重连。该记录不保存账户、密码、证书或协议内容，也不创建 Foldreach 配对授权。扫描只覆盖最大 `/16` 的私有网段，结果会受网络隔离、防火墙丢包和 macOS 本地网络权限影响。无法通过这些协议识别的普通网络设备不会伪装成可连接入口。需要访问路由到其他私有网段的设备时，在同一区域输入单个私有 IPv4 地址并点击「扫描地址」，不会在页面打开时自动探测，也不会放宽到公网地址。
- **多台设备** 在「已配对设备」设置备注、分组或搜索，按需用独立窗口同时查看多台电脑。Mac 最多四个额外查看窗口，Windows、Linux 最多五个。同一台共享端一次只接待一个会话。
- **设备管理** 有条件的桌面端可手动发送局域网唤醒包，对方需预先配置硬件和网络。短标识、在线状态和发现结果都不能代替身份核对。需要统一限制跨网授权时，请由共享端为指定设备单独选择[集中管理](docs/control-center.md)。
- **身份备份** 「设置」可用单独的口令加密备份。恢复到未使用的新设备簿后，本机无人值守暂停，入站授权不会迁移。身份私钥仍可用于访问其他已授权电脑，请妥善保管备份，迁移后停用旧实例，丢失时从其他共享端撤权。

## Apple 端的在线状态和操作

- **可接入** 需要 Mac 已登录、保持唤醒、Foldreach 正在运行、网络可达、系统权限有效，并且没有其他会话或临时邀请占用本机。可关闭工作台窗口，让应用留在菜单栏。锁屏时只有明确授权的控制端才能发起系统登录。睡眠、切换用户或退出会断开，恢复当前用户会话后重新等待连接。
- **网络变更** 局域网跟随已选网卡的地址变化。控制端先尝试保存的地址，必要时用 Bonjour 查找同一设备。网络隔离、系统本地网络权限或组网的多播限制会影响发现。即使显示「未发现」也可以尝试连接。切换网络方式或改域名时，先在 Mac「管理授权」中修改接入方式，再在控制端「更改连接地址…」。仍验证原设备公钥。换了设备身份才需要重新配对。
- **操作** Mac 点击远程画面获得键盘焦点。手机支持轻点左击、长按右击、拖动、双指滚动，以及每次最多 64 个 UTF-16 代码单元的文字发送。部分系统快捷键由本机处理。控制端进入 iOS 后台会断开。
- **停止本次共享** 两端均可断开。Mac 可使用菜单栏的「停止共享」或在应用前台按 ⇧⌘.。本次结束后会重新等待已授权设备。网络中断后可再次点击「控制」。
- **暂停或撤销** 在被控 Mac 工作台或菜单栏暂停无人值守，暂停状态跨重启保留。在被控 Mac 的「已配对设备」可降为仅查看、撤销授权或移除设备。共享期间也可以「撤销授权并断开」。撤销后对方仍可通过手动接入申请。移除会同时删除本机的配对和授权。两端独立管理，丢失控制端时请从被控 Mac 撤销。
- **临时接入** 未授予长期权限时，Mac 可开启「仅限已配对设备」并点击「开启接入」。5 分钟内允许一次请求，双方仍需核对。创建邀请或发起其他连接时暂停后台接入，结束后恢复。复制配对码会写入系统剪贴板，请通过可信渠道传递。

## Linux 资源复测

准备 [Linux 测试镜像和 deb](docs/acceptance-0.5.2.md#复测) 后，运行 `scripts/test-linux-desktop.sh --deb --resources`。加上 `--relay` 可改测强制中继。脚本仅在容器内使用合成画面和文件。输出中的 `SAMPLE` 包含共享端与控制端的 CPU、内存、进程数、文件描述符数量、解码帧率和视频带宽。其中 `workbench` 单独测量共享端工作台停在屏幕前景时的开销。`RESUME` 记录静止后恢复滚动的预期显示延迟，`FILE` 包含 32 MiB 文件的准备与送达时间、两端内存采样峰值和最长界面任务。详见[测量口径与数据](docs/performance-0.5.2.md)。

要检查持续会话和在线待机，可运行 `scripts/test-linux-desktop.sh --deb --soak --relay`，直连时去掉 `--relay`。脚本在专用容器网络中运行约 83 分钟。两端先用同一条连接交替显示静止与滚动画面，停止共享后在线等待约 10 分钟，最后验证仅查看重连与暂停。测试不会打开真实桌面。

### 弱网与整页切换

下面的测试在独立容器里生成表格、图表和移动标记。常规测试每条约两到三分钟，静止后翻页约一分钟。输出只含统计值。以 `SAMPLE` 的 `timing.capture_to_display.p95_ms` 检查画面滞后，同时看 `freezes`、`frozen_ms` 和 `max_frame_gap_ms`。`CONTINUITY` 汇总整次测试中从合成窗口打开前到最后一段结束的停顿和接收统计，包含各段之间的切换时间。

```sh
scripts/test-linux-desktop.sh --deb --pages
scripts/test-linux-desktop.sh --deb --pages --relay
scripts/test-linux-desktop.sh --deb --pages --from-idle
scripts/test-linux-desktop.sh --deb --pages --relay --from-click
scripts/test-linux-desktop.sh --deb --weak=2500 --jitter --from-click
scripts/test-linux-desktop.sh --deb --weak=2500 --jitter --from-idle
scripts/test-linux-desktop.sh --deb --weak=2500 --jitter --repeat-pages --seed=891
scripts/test-linux-desktop.sh --deb --weak=2500
scripts/test-linux-desktop.sh --deb --weak=3300 --jitter
scripts/test-linux-desktop.sh --deb --weak=2500 --then=14000
scripts/test-linux-desktop.sh --deb --weak=10000 --then=3300
scripts/test-linux-desktop.sh --deb --weak=5500 --then=1000 --change-after=54
```

Linux 视频基准的 `SAMPLE.timing` 记录每段相邻画面的预计呈现间隔。`--pages` 和 `--weak` 还在 `CONTINUITY` 中记录跨场景的间隔。`long_gaps` 和 `long_gap_ms` 分别是至少 250 毫秒的间隔数和这些区间的总时长。`max_frame_gap_ms` 是最长间隔。`freezes`、`frozen_ms` 保留 WebRTC 统计的起止差值。变化的帧率和编码提示会影响这些计数。

`SAMPLE.timing.layouts.first_frame_ms` 按换页顺序列出新页提交至首帧预计显示的毫秒数。只有与该时段的合成页码及反码都匹配的画面才计入。未匹配时保留空位，`missing` 列出漏页数。`timing.estimated_layouts` 另给出仅按时间戳估计的结果。标记匹配不能保证所有文字已清晰，分析时还需要检查帧间隔和停顿次数。

`--weak` 强制使用测试 TURN，参数为 1000～50000 kbit/s。Linux 和 Mac 都可加 `--delay-ms=1` 模拟低往返、上行受限的链路。这个参数指定转发器向每个方向分别添加的固定延迟，接受 0～200 毫秒的整数，默认 13。`LIMIT.delay_ms` 记录注入值，实测往返还包括限速排队和对端收发时间。可选 `--then` 从第一份客户端上行数据报起计时。Linux 默认 48 秒后改变速率，配合 `--change-after=54` 可改为 54 秒，用于在不同画面阶段检查突降或恢复。接受 1～120 的整数。Mac 的短场景固定在 10 秒后变速。`LIMIT.change_after_s` 记录设定秒数。变速测试会在最后一组切页前多运行 16 秒的指针移动，便于核对帧率与清晰度是否恢复。加 `--jitter` 可叠加抖动和模拟丢包。用 `--seed` 指定丢包随机种子，范围为 1～999999，默认值为 123。相同种子固定随机数序列，两次测试的包数和发包时刻仍可能不同。结束前核对 `LIMIT` 中的最终速率、排队溢出和主动丢包。

用 `--repeat-pages` 在固定 `--weak` 链路下连续测量 24 次换页。先普通滚动 10 秒、快滚 16 秒、再普通滚动 8 秒，随后测量 50 秒换页。该模式与 `--then`、`--from-idle` 和 `--from-click` 分开使用。

使用 `--from-idle` 时，每次都先核实采集轨道已降到每秒 5 帧，再让测试窗口直接整页替换。连续测 8 次，包含等待共享端从静止恢复的时间。它可配合 `--pages` 及可选的 `--relay`，也可配合固定带宽的 `--weak`，不能同时使用 `--then`。只在单个 X11 合成显示器上运行。

把 `--from-idle` 替换为 `--from-click` 可测量点击后看到新页的时间。测试脚本在隔离容器内完成双端授权，确认合成窗口就绪、采集降至 5 帧/秒后，通过控制端发送一次点击。共享端的合成窗口收到事件后刷新整页。每轮 8 次，`ACTIONS` 输出从操作到提交、从操作到预计呈现的毫秒数。漏页留空，不保存画面或输入内容。

### Wine 与 Ubuntu 双端切页

使用[验收记录](docs/acceptance-0.5.2.md#复测)列出的两个 ARM64 测试镜像。在独立 Xvfb 桌面间测量快滚和 8 次切页。默认由 Ubuntu 共享，设 `FOLDREACH_WINDOWS_FIRST=1` 由 Windows 共享。`--pages` 直连，另加 `--relay` 走普通中继。`--weak` 自动选择限速中继，支持 `--jitter`。每轮用两个 `PAIR` 记录快滚和换页，`timing.layouts` 列出新页首次匹配的预计呈现时间差和漏页数。请同时核对脚本退出状态及兼容层诊断。这个模式不发出远程输入。

```sh
scripts/test-windows-compat.sh --zip --pages
FOLDREACH_WINDOWS_FIRST=1 scripts/test-windows-compat.sh --zip --weak=2500 --jitter
```

## Windows 原生复测

将独立的 `Foldreach-0.5.2-windows-retest.zip` 核对摘要后解压到隔离的 Windows 测试账户。按 `scripts/qa/windows-retest.md` 在解压目录用 PowerShell 运行。脚本自动选择 x64 或 ARM64 便携包，使用临时设备簿和本机合成视频。每轮检查启动、两种画面尺寸、关闭、临时测试目录是否出现转储和可用的系统异常记录。不会采集桌面、启动共享或注入键鼠。若系统不允许执行，按本机管理要求核验与签名。

```powershell
.\scripts\test-windows-package.ps1 -ExerciseVideo -Rounds 20 -ResultFile .\windows-run.json
```

## Apple 端构建与验证

运行 `python3 -B scripts/test-mac-resources.py` 可在 Mac 上复测 720p、1080p、1440p 普通滚动和 1080p 快滚。每组使用两个独立进程，以合成画面测试 WebRTC，不读取桌面或控制输入。每组约 24 秒，首次编译和准备依赖另计。输出 `SAMPLE` 的 CPU 按单个逻辑核计，物理内存以 MiB 计，延迟只覆盖提交到解码。加 `--pages` 单独测 1080p 和 1440p 两档的整页切换。每两秒切换一次图表和表格，并按合成帧号统计每张新页面从首次提交到首次解码的延迟及遗漏数。

使用 Docker 和空闲的本机回环 UDP 3478 端口可复测 Mac 自动画质。每段都建立新的本机 TURN 会话，使用与 Linux 相同的限速和抖动模型。无需设置公网服务器。

```sh
python3 -B scripts/test-mac-resources.py --weak=2500
python3 -B scripts/test-mac-resources.py --weak=1500 --pages --jitter
python3 scripts/qa/macos-rdp-retest.py --host 192.168.1.20 --connect --interactive
scripts/package-macos.sh
```

第一条依次测试快滚和切页，第二条只测切页。查看 `last_edge` 与 `min_edge` 判断接收端实际分辨率。`switch_ms` 保留 11 次切换的顺序，漏页的位置记为 `null`。可同时检查最慢一次的 `switch_max_ms` 和漏页数 `missed`。首帧和切换覆盖整段，普通帧时延与资源统计取末段稳定窗口。Mac 的时延止于解码，Linux 的时延止于浏览器预计显示时刻，两种口径分开比较。

`macos-rdp-retest.py` 会优先检测 Foldreach 包内的 FreeRDP，再检测 Microsoft Remote Desktop、Windows App 和外部 FreeRDP，校验 RDP URI 并探测 Windows 的 X.224 响应。加上 `--connect --interactive` 后还会启动客户端、检查到目标端口的 established 连接，并要求确认已经看到 Windows 桌面。脚本不接收或记录密码。

macOS 的 Xcode Debug、Release 和 `scripts/package-macos.sh` 都会构建并将固定版本的 FreeRDP 原生 Cocoa 客户端放进 `Foldreach.app/Contents/Helpers/mfreerdp.app`。构建机需要 CMake，最终用户无需另装 FreeRDP、Microsoft Remote Desktop 或 Windows App。只有显式设置 `FOLDREACH_SKIP_FREERDP=1` 时才会生成不带该组件的本地包。

需要归档一个可直接运行的开发包时运行 `scripts/package-macos-dev.sh`。它输出 `dist/Foldreach-macOS-dev.zip` 和相邻校验文件，并拒绝覆盖已有产物。

使用 Xcode 及其自带的 Swift 工具链。首次构建需要下载 [WebRTC M159](https://github.com/stasel/WebRTC/releases/tag/159.0.0)，SwiftPM 按清单内的 SHA-256 校验二进制。iOS 的系统登录使用 [RoyalVNCKit](https://github.com/royalapplications/royalvnc/tree/090b96eddeee183e9fec293c5cd881d302a4349d)。请同时保留根目录和 Xcode 工作区的 `Package.resolved`。

```sh
open Foldreach.xcodeproj
swift test
swift test -c release
python3 -B -W error -m unittest discover -s Relay -v
scripts/test-relay.sh
scripts/package-macos.sh
scripts/verify-macos.sh
```

- Mac 本地包生成在 `dist/Foldreach.app` 与 `dist/Foldreach-macOS.zip`。本地配置使用临时签名，未启用 Mac Hardened Runtime。对外分发需要使用相同团队的 Developer ID 为应用和内嵌框架签名、开启 Hardened Runtime、完成公证并另行实测。
- Xcode 选择「Foldreach iOS」运行模拟器。安装到自己的 iPhone 或 iPad 需要设置开发团队和适用的签名。iOS 目标支持竖屏和横屏。
- [协调与中继测试](Relay/README.md)单独启用临时证书和 Docker 容器，普通 Swift 测试会跳过该用例。
- [架构和协议](docs/architecture.md) · [工程约定](AGENTS.md) · [0.3.0 锁屏验收](docs/acceptance-lock-screen.md) · [0.2.0 无人值守验收](docs/acceptance-unattended.md) · [0.1.0 验收](docs/acceptance.md)

其他平台按[分端构建说明](docs/cross-platform.md#从源码构建)准备依赖，再用 [0.5.2 验收记录](docs/acceptance-0.5.2.md)中的脚本复测。早期测试范围见 [0.4.0 跨端验收](docs/acceptance-cross-platform.md)。安装包、设备数据及签名材料不提交到 Git。

## 当前边界

每个会话只传输一块屏幕。清晰档长边目标最高 2560 像素，采集上限 30 帧／秒。实际效果由主机、网络和解码能力决定。只有 Mac 共享端提供单独授权的系统锁屏连接。Windows 与 Linux 锁屏时停止共享，回到原用户的可用桌面后按已保存授权重新等待。Wayland 仅支持手动共享画面。

这是可运行的开发版本，没有预设公共服务器。设备身份、授权和登记凭据保存在本机用户目录中，同账户进程仍可能读取这些信息。自定义配对协议尚未接受独立安全审计，请在可信设备和受控环境中试用。

## 开源许可

Foldreach 维护的源代码、脚本和文档采用 [Apache License 2.0](LICENSE)。该许可允许个人和组织使用、修改、分发和集成 Foldreach，并包含明确的专利授权与免责声明。提交代码即表示提交者有权按该许可提供贡献。

仓库中的第三方组件不随 Foldreach 许可证重新授权。分发时必须保留它们各自的版权和许可文本。项目级汇总见 [NOTICE](NOTICE)，组件明细见下列文件以及各平台包中的 `NOTICE.txt` 和 `NATIVE-NOTICE.txt`。

## 第三方组件

[WebRTC 许可](Apps/WebRTC-LICENSE.txt)和 [RoyalVNCKit、CryptoSwift 许可说明](Sources/ReachMobileLogin/Acknowledgments.txt)随相应组件提供。

其他客户端的构建脚本会收集前端依赖和 [noVNC](https://github.com/novnc/noVNC/tree/v1.7.0) 的许可至 `NOTICE.txt`。桌面包还包含 Electron、Chromium、Go 与本机依赖的许可。分发网关请同时保留对应目录中的许可文件。

This product includes software developed by the "Marcin Krzyzanowski" (http://krzyzanowskim.com/).
