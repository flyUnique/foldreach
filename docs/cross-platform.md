# Foldreach 0.5.2 跨平台指南

[返回使用说明](../README.md) · [设备 ID 验收](acceptance-device-id.md) · [部署跨网服务](../Relay/README.md) · [查看实测范围](acceptance-0.5.2.md) · [签名与升级](release.md)

## 从两台设备开始

在同一个可信局域网内，准备一台保持唤醒的 Mac、Windows、Linux 或 HarmonyOS 设备作为共享端，另一台设备打开 Foldreach。原生客户端可直接通过局域网配对。HarmonyOS 共享端会检测锁屏、熄屏和后台，结束旧会话并释放输入状态，同时按目标私有地址选择网络接口。普通应用包可以申请共享端屏幕采集，但系统级键鼠注入需要 `ohos.permission.CONTROL_DEVICE`，未获该权限时会保持仅查看。浏览器和微信需要额外的[网页入口](#浏览器与微信共用网关)。

1. 共享端在「工作台」选择「共享这台电脑 → 开启邀请」。选择对方可以到达的本机 IP。Mac 上选择「局域网」并生成配对码，授权屏幕录制。HarmonyOS 共享端按会话申请系统屏幕采集。要控制 Mac，还需开启辅助功能权限。HarmonyOS 设备只有在系统签发 `CONTROL_DEVICE` 后才可注入键鼠，普通发布包保持仅查看。
2. 控制端在 5 分钟内扫码、从图片识别或粘贴共享端显示的完整配对码。使用[跨网 ID 邀请](../README.md#通过设备-id-跨网连接)时，也可直接输入共享端的 10 位设备 ID。默认「仅查看」。需要键盘和鼠标时，选择「请求控制」并点击「连接」。
3. 双方通过可信方式核对 8 位校验码。完全一致时，控制端点「校验码一致，确认连接」。共享端勾选「授权这台设备无人值守」并点「允许控制」，或只授权「仅查看」。屏幕上的通知和私人内容也会被看到。
4. 断开后，在控制端「快速连接」点「仅查看」或「控制」。经批准的设备不再需要对方确认。若首次未勾选，之后可在共享端「已配对设备 → 授权无人值守」选择权限和地址，无需另建身份。
5. 只打算临时帮忙时保留单次批准。下次共享端可以开启「仅接受已配对设备的请求」，控制端从设备簿发起请求，双方仍须核对。

同一对电脑可以互换角色。授权按方向独立保存。允许 A 控制 B 后，如需 B 控制 A，请在 A 授予 B 权限，并在 B 的「已配对设备」为 A「添加连接地址」。已有配对记录不会自动获得访问权。

## 选择安装包

从源码构建时，下表路径从仓库根目录计算。使用完整交付包时，打开 `index.html`，或略去表格路径开头的 `dist/`。这些是本地开发构建，未部署公共服务。可在 `dist` 下使用 `shasum -a 256 -c SHA256SUMS` 核对本次构建的文件。校验和只用于核对内容，发布时还需要可信签名。

| 平台 | 文件或入口 | 使用方式 |
| --- | --- | --- |
| Windows 安装版 | `dist/windows/Foldreach-0.5.2-windows-x64.msi` 或 `-arm64.msi` | 需要管理员批准安装。开始菜单启动，程序以当前用户身份运行，升级前从托盘退出 |
| Windows 便携版 | `dist/windows/Foldreach-0.5.2-windows-x64.zip` 或 `-arm64.zip` | 完整解压，进入 Foldreach，运行 Foldreach.exe。保留 resources 和运行库。无安装服务，不要求管理员权限 |
| Ubuntu | `dist/linux/foldreach_0.5.2_amd64.deb` 或 `_arm64.deb` | 选择与处理器匹配的本地软件包安装，进入应用菜单打开 Foldreach。安装包会注册 `foldreach://` 链接 |
| Linux 便携版 | `dist/linux/Foldreach-0.5.2-linux-x64.tar.gz` 或 `-arm64.tar.gz` | 解压后以普通用户执行 `./Foldreach/foldreach`。系统限制 Chromium 沙箱时请选 deb 包，勿关闭安全沙箱 |
| Android | `dist/android/Foldreach-0.5.2-preview.apk` | 使用本机调试证书签名、关闭调试的预览包。Android 10 以上，需新版系统 WebView。发布用 `-unsigned.apk` 需自行签名 |
| HarmonyOS | `dist/harmonyos/Foldreach-0.5.2-unsigned.hap` | 未签名。DevEco Studio 打开 `harmonyos`，为目标设备配置开发证书与 Profile，构建签名包再安装。支持手机、平板、二合一设备 |
| 浏览器 | `dist/gateway/foldreach-gateway-<系统>-<架构>` | 选择网关运行主机的程序，网页已内嵌。访问该网关的可信地址 |
| 微信小程序 | `dist/wechat/Foldreach-0.5.2-wechat.zip` | 开发者工具导入工程，正式使用需要自己的 AppID 和已校验业务域名 |
| Mac | `dist/macos/Foldreach-0.5.2-macOS-local.dmg` 或 `-local.zip` | 本地临时签名，使用 [Apple 端说明](../README.md#apple-端构建与验证) |
| iOS | `dist/ios/Foldreach-0.5.2-iOS-unsigned.xcarchive.zip` | 未签名归档。真机安装需用源码和开发团队签名，可参阅[导出 IPA](release.md#testflight-与本地-ipa) |

以 Ubuntu 24.04 为例，先用 `dpkg --print-architecture` 确认输出是 `amd64` 或 `arm64`，再执行以下命令。

```sh
sudo apt install "./dist/linux/foldreach_0.5.2_$(dpkg --print-architecture).deb"
```

## 共享端保持在线

- 局域网监听只绑定选中的私有 IPv4 或已有专网的 100.64.0.0/10 地址。仅允许可信设备到达 TCP 46172。跨网请部署[协调服务与 TURN](../Relay/README.md)。共享端的「跨网」填写协调服务域名和服务访问密钥。控制端从配对码获得地址，或输入设备 ID 后填写相同的服务域名，无须取得服务密钥。
- 已有无人值守授权且未暂停时，Windows、Linux 可关闭工作台并留在系统托盘。托盘可打开工作台、停止共享、暂停或完全退出。桌面环境没有可用的托盘时请保留窗口，可再次启动程序唤回工作台。应用退出后不可接入。可在「设置 → 桌面应用」勾选「登录当前账户时启动工作台」，默认关闭。需要先登录系统。
- 「停止共享」只结束当次会话。要阻止再次接入，请点「停止并暂停无人值守」，或从托盘暂停。暂停跨重启保存。设备遗失时请在每台共享端进入「已配对设备 → 撤销授权」或「移除设备」。控制端删除记录只影响自己。
- Windows 需已登录的本地控制台和普通交互桌面，无法控制锁屏、UAC 安全桌面或高权限应用。Linux 共享请使用已解锁的本机 X11 会话，要求 systemd-logind 能确认当前用户、显示器和锁屏状态，键鼠还需要 XTest 和 RandR。可用 `echo "$XDG_SESSION_TYPE"` 检查会话类型。Wayland 可以控制其他设备。Wayland 共享端仅支持手动邀请与当次查看，需本机 logind 会话、系统屏幕共享门户和 PipeWire。批准后在系统选择器中选屏，取消则不发送画面。已有的 X11 无人值守授权在 Wayland 中暂停。
- HarmonyOS 共享端每次准备会话时枚举 `display.getAllDisplays()`，主屏是 ArkWeb `HOME_SCREEN` 的实际视频源，次屏索引会在准备阶段安全拒绝。停止、取消、锁屏、熄屏、睡眠或后台退出会清理采集会话和已按下的输入状态。Network Kit 遍历所有 NetHandle，按 LAN 目标所在的 IPv4 前缀绑定接口，mesh TLS 使用默认网络并在系统不允许 TLS 绑定时回退默认路由。`inputEventClient` 属于 API 26 的系统能力，普通应用无法申请 `ohos.permission.CONTROL_DEVICE`，所以官方普通包的 `canControl` 为假，控制端只能请求查看。需要系统签名的控制变体可运行 `scripts/build-harmonyos-system-control.sh --release`，脚本结束后会恢复普通模块清单。
- **设备簿包含本机身份私钥。** Windows、Linux 和 Android 的活动设备簿使用 SQLite 保存，旧文件会自动迁移并保留，可由本机显式回滚。Linux 优先使用桌面密钥环。缺少可用加密后端时，Linux 只允许在用户专用目录内以明文建立新设备簿，目录权限 0700、数据库权限 0600，已经加密的数据库不会降级保存。HarmonyOS 使用 S3 加密 RDB，浏览器和微信控制台继续使用来源隔离的 IndexedDB。Swift 和 Electron 的 SQLite 目前加密行内容，尚未引入 SQLCipher。请勿跨设备复制、同步或发送设备簿，设备遗失时请从其他共享端撤销对应授权。
- Windows、Linux 锁屏、用户切换、休眠、主屏状态改变会停止共享。回到可用桌面后按已保存的权限恢复等待。Mac 锁屏连接需要另外开启系统屏幕共享和单独的设备授权，见[从控制端登录](../README.md#锁屏后从控制端登录)。只在可信设备和站点输入系统账号。切勿将 TCP 5900 转发到公网。
- 一台共享电脑一次接受一条活动会话。主工作台开启临时邀请或主动连接时暂停后台接入。多机查看可在「已配对设备」中点「独立窗口查看」，Windows、Linux 最多五个额外的仅查看窗口。移除对应设备或修改路由会关闭相应窗口。
- 局域网授权默认绑定选定地址。在「可选权限」可勾选「地址变化时跟随这张网卡」和「在局域网内发布本机在线状态」。同一网段可能看到服务名及短指纹。原网卡不唯一、隔离多播或换网卡时，请在两端更新地址，并调整网页网关的允许列表。公钥不变无需重新配对。
- 配置对方的唤醒网卡地址后，可从同一局域网手动发起唤醒。需要对方事先配置硬件与系统电源选项。发送唤醒请求后仍需等待对方上线，重新认证并核验有效授权。
- 跨网设备可以刷新在线状态。启用[集中管理](control-center.md)后，协调服务可进一步限制本机授权。策略复核失败时，受管会话会结束。管理中心无法替代本机撤销授权。
- 网络短暂中断时，双方已协商重连的普通无人值守桌面会重新校验原设备，原先仅查看的连接不会变成控制。临时邀请、锁屏登录、拒绝、主动断开和撤权不触发该流程。

## 已连接主机

打开「已配对设备」即可找到「已连接主机」。列表按最近使用时间排列，默认展示前三台，更多主机可展开查看。记录仅保存在当前设备或浏览器站点，各端独立维护。

- 局域网和跨网 Foldreach 会话进入桌面后，按对端公钥更新最近连接时间。点「仅查看」会使用设备当前地址重新验证身份和授权。要请求控制，请在下方的设备卡片中选择「控制」。
- 系统客户端成功打开后，按协议、私有地址和端口更新最近打开时间。点「连接」可再次打开相同客户端。客户端启动成功后仍需完成系统登录。
- 点击主机旁的移除按钮，只删除这一条快捷入口。清空 Foldreach 会话记录会同时清除对应的 Foldreach 快捷入口。系统协议主机可单独移除。设备配对和授权均保留。

## 系统协议连接

Windows 和 Linux 检测到可用系统客户端后，可从「已连接主机」点「连接局域网主机」，输入单个私有 IPv4 地址并选择协议和端口。已有 Foldreach 配对的局域网设备也可以直接从设备卡片选择「系统协议」。macOS 可在「局域网设备」中发现并打开服务。账户认证和证书检查由各自的客户端完成。

- Windows 控制端使用系统 `mstsc.exe` 连接 Windows RDP，目标端口默认为 `3389`。
- Linux 控制端按安装情况使用 `xfreerdp`、`wlfreerdp`、`vncviewer`、`gvncviewer` 或 `remmina`。RDP 默认 `3389`，VNC 默认 `5900`。
- macOS 控制端的「Apple 屏幕共享」使用系统 `vnc://地址:5900` 处理目标 Mac。
- macOS 控制端连接 Windows 时优先使用 Foldreach 包内的 FreeRDP 原生 Cocoa 客户端。原生 SwiftUI 开发包和 Electron 桌面壳都支持这条入口。桌面壳可将 `MacFreeRDP.app` 放在 Electron `resources/mfreerdp.app`，或通过 `FOLDREACH_FREERDP_APP` 指定路径。开发包未携带该组件时，原生端会尝试 Launch Services 的 `rdp://` 处理器，桌面壳会检测 Microsoft Remote Desktop、Windows App、PATH 和常见 Homebrew 路径中的 `xfreerdp`、`xfreerdp3`，最后保留 `open rdp://` 的入口并在缺少处理器时提示。
- macOS「已配对设备」页提供手动「扫描局域网」入口。页面打开时不会扫描本机私有 IPv4 子网，用户点击后才识别 Foldreach Bonjour、Windows RDP 和 VNC 服务。未配对 Foldreach 设备显示「待配对」，RDP 与 VNC 主机显示临时连接卡片。发现过程不建立 Foldreach 配对、不写入设备簿、不读取账户密码，默认覆盖最大 `/16` 网段。网络隔离、主机防火墙丢弃连接或本地网络权限会影响结果。需要扫描新上线的设备时再次点击「重新扫描」。
- 目标端必须由管理员提前启用服务、账户和防火墙。Foldreach 不自动开启 RDP、VNC 或屏幕共享，也不会保存系统账户密码。
- 系统协议不经过 Foldreach 协调服务和 TURN，不能用于 `mesh` 地址。iOS、浏览器、微信、Android 和 HarmonyOS 继续使用 Foldreach WebRTC。

这个入口与 Foldreach 远程控制会话分开计时和授权。它不会把系统账户权限写入设备簿，也不会因为 Foldreach 撤销配对而撤销目标系统账户。完成连接后请在目标系统的 RDP、VNC 或屏幕共享设置中检查会话和账户权限。

## 控制方式

| 操作 | 使用方法 |
| --- | --- |
| 鼠标与键盘 | 点一下桌面获得键盘焦点。按 Shift + Esc 释放键盘。失焦时释放按键和按钮。本地系统可能保留部分组合键 |
| 触控 | 轻点左击，长按右击，单指拖动，双指上下滑动滚动 |
| 放大与移动 | 双指张开或捏合，最大 5 倍。放大后双指移动视野。桌面可按住鼠标中键平移。「还原画面」恢复适配。仅查看也能缩放 |
| 文字和特殊键 | 控制时点「键盘」，可发送文字、Esc、Tab、退格、回车和滚动。Linux 仅支持被控端当前键盘映射能表示的字符，超出范围的文字段会跳过 |
| 画质 | 会话工具中可选自动调节、流畅、均衡、高清。查看分辨率、帧率、往返延迟、流量和路径时，未采到的数据可能留空 |
| 屏幕与声音 | 在共享端允许控制后分别授权。切屏期间暂停输入，系统声音取自本机输出，Linux 需有可用的 PulseAudio 或兼容输出监视器 |
| 断开 | 点击「断开」。移动端和网页进入后台会结束连接，重新打开后从已配对设备接入 |

### 文件、剪贴板和备份

- 已获控制且双方都支持时，在会话工具中选择文件或发送文本。文件非空且不超过 32 MiB，文本按 UTF-8 计算不超过 64 KiB。移动端若提示预先选择文件，请先在「已配对设备」中选择，再连接并确认发送，避免切到系统选择器导致会话结束。
- 接收方每次单独确认。完整收到并通过 SHA-256 校验后，再点「另存为」或「复制文本」。安卓和鸿蒙使用系统保存能力，浏览器下载受内核及站点许可限制。结束会话前保存所需内容。远程键盘直接输入文字和传输一段文本有不同用途。
- 「设置」最多保留 80 条本机连接记录，可清空。创建加密备份时使用 12 至 256 字符的独立口令。文件包含本机身份私钥和配对信息，请放在受控位置。只在尚未使用的设备簿中恢复，入站权限清空并暂停接入。其他电脑曾经批准的权限可能仍认可该身份，旧设备遗失时务必在共享端撤权。详见[备份格式](architecture.md#身份备份与版本升级)。

## 浏览器与微信共用网关

原生 Windows、Linux、Android 和 HarmonyOS 应用内置控制台与信令连接能力。网页使用同源网关把 WebSocket 信令转给指定的 Foldreach 监听器或协调服务。桌面视频与输入继续走 WebRTC。浏览器与共享端仍需具备直连路径，或通过配置了 TURN 的跨网服务会合。

### 在本机试用

下例假设 Mac 使用 Apple 芯片，局域网共享端地址为 `192.168.1.20`。将地址换成共享端选中的实际地址。

```sh
./dist/gateway/foldreach-gateway-darwin-arm64 -lan 192.168.1.20
```

用同一台 Mac 的新版浏览器打开 [本机工作台](http://127.0.0.1:8787/)。默认只监听本机回环。停止时按 Ctrl + C。Intel Mac 使用 `darwin-amd64`，Linux 使用 `linux-amd64` 或 `linux-arm64`，Windows 使用 `windows-amd64.exe` 或 `windows-arm64.exe`。不要直接双击网页 ZIP 内的 HTML，单独静态托管缺少信令入口。

### 向自己的设备提供 HTTPS

已有协调服务和 HTTPS 反向代理时，可以使用[附加的 Docker Compose 配置](../Relay/README.md#可选的浏览器和微信网关)。以下示例将控制台与协调服务分开部署。示例域名均需替换。网关主机必须能连到允许列表中的目标。只有共享端和原生客户端直接使用协调端口。

```sh
./dist/gateway/foldreach-gateway-linux-amd64 \
    -listen 0.0.0.0:8443 -origin https://control.example.org:8443 \
    -cert /etc/foldreach/fullchain.pem -key /etc/foldreach/privkey.pem \
    -mesh desk.example.org
```

- `-origin` 填浏览器实际访问的来源，包含方案与非默认端口，末尾不加斜杠。以逗号分隔 `-mesh` 的协调域名或 `-lan` 的私有 IPv4，至少配置一类。只允许具体地址，使用固定端口。公网入口优先只配置自己的协调服务。
- 若已有 HTTPS 反向代理，网关保持监听 `127.0.0.1:8787`，将 `-origin` 设为外部 HTTPS 来源，如 `https://control.example.org`。使用独立站点根路径，保留原始 Host、Origin 与 WebSocket Upgrade，将 `/` 和 `/signal/` 一起代理。信令超时建议大于 180 秒。禁用该站点的请求体及调试日志。
- 仅向可信用户开放站点。部署端能更改网页代码，影响同站点下的本机身份和输入。请核对域名与证书，使用独立浏览器配置，避免第三方脚本和公用电脑。域名、端口、浏览器或站点数据变化均可能改变本机身份。网页不提供任意端口代理。

### 接入微信小程序

1. 用具有 web-view 能力的主体和 AppID，在微信管理后台登记自有 HTTPS 业务域名。推荐使用标准 443 端口，按后台的实际要求完成校验。可参考[腾讯云的小程序业务域名配置说明](https://cloud.tencent.com/document/practice/1301/100434)。
2. 若校验需要公开文件，在网关参数增加 `-verification /path/MP_verify_XXXXXXXX.txt`。仅提供该文件名和纯文本校验内容，核验结束可撤掉该参数。不要将证书目录设为静态文件目录。
3. 在仓库根目录执行下面的命令。输入自己的公开 AppID 和已通过校验的站点。脚本生成固定域名的 `dist/wechat/Foldreach-0.5.2-wechat-configured.zip` 和仅包含站点地址的二维码，原始配置保持不变。

```sh
node scripts/build-wechat.mjs "$WECHAT_APP_ID" https://control.example.org
```

4. 解压导入微信开发者工具，完成真机预览和平台审核。默认未配置包使用 `touristappid`，适合查看工程。网页提供 WebRTC 运行能力，需在实际微信内核验证。若提示当前环境不支持，改用受支持的系统浏览器或原生客户端。
5. 小程序首页输入或扫码确认可信站点，进入控制台后输入设备 ID 和协调服务域名，也可以扫码或粘贴 Foldreach 配对码。首页二维码只表示站点地址。小程序切到后台将卸载控制台，需再次打开。配对码、账号或密钥不传入页面网址。

## 从源码构建

在仓库根目录执行。开发机使用 Node.js 24、pnpm 11.25.0、Go 1.26 以上、Python 3、zip 与 unzip。构建 Linux deb 和运行隔离集成测试还需要 Docker。App 图标来自现有 Apple 资产。打包脚本只复制指定资源。

```sh
(cd web && pnpm install --frozen-lockfile && pnpm check && pnpm test && pnpm build)
python3 scripts/build-desktop.py
scripts/build-gateway.sh darwin-arm64 darwin-amd64 linux-amd64 linux-arm64 windows-amd64 windows-arm64
scripts/build-android.sh
scripts/build-harmonyos.sh
node scripts/build-wechat.mjs
```

- 只构建一个桌面端可在脚本后指定 `linux-x64`、`linux-arm64`、`win32-x64` 或 `win32-arm64`。仅需暂存目录时加 `--stage-only`。脚本按照 `desktop/runtime.sha256` 校验 Electron。Linux x64 的 Debian 架构名为 amd64。
- Android 使用 Gradle Wrapper、JDK 21、Android SDK 35 和 Build Tools 36.0.0。可设 `ANDROID_HOME`、`ANDROID_BUILD_TOOLS`。依赖已缓存时可加 `--offline`。包名 `org.foldreach.controller`。正式签名与预览签名可能不兼容，换签名前请先在每台被控电脑撤销旧设备。
- HarmonyOS 需要 DevEco Studio、HarmonyOS SDK 26.0.1、ohpm 和 hvigor。最低 API 12。默认使用 macOS 的 DevEco 安装位置，可设 `DEVECO_STUDIO_HOME` 和 `DEVECO_SDK_HOME`。首次用 IDE 前运行打包脚本以生成本地资源。签名文件与配置请留在本机。普通包使用 `scripts/build-harmonyos.sh --release`，有系统签名身份时才使用 `scripts/build-harmonyos-system-control.sh --release`。后者的 `module.system.json5` 请求 `CONTROL_DEVICE` 并声明仅在 EntryAbility 活动会话中使用，普通华为云或应用市场签名不能安装这个变体。
- 上述步骤生成客户端基础产物。继续按[发布指南](release.md)构建 MSI、AAB、APP 与 Apple 归档，再执行跨端整包检查。生成新的控制台后，重新打包所有内嵌它的客户端和网关。保留 `pnpm-lock.yaml`、`go.sum`、Gradle Wrapper 与第三方许可。运行 `scripts/test-cross.sh` 检查共享代码和桌面组件。在 Mac 上准备好网关、HAP 和 Docker 后，可加 `--interop` 测试与 Swift 端的互通。详细步骤见[验收记录](acceptance-0.5.2.md)。
