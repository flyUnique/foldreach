# Foldreach 发布与升级

[使用说明](../README.md) · [跨端构建](cross-platform.md) · [跨端验收](acceptance-0.5.2.md) · [自部署服务](control-center.md)

默认生成供本机验证的开发包。仓库不保存签名私钥、证书口令或应用商店凭据。命令从仓库根目录运行，签名材料放在仓库外。v0.5.2 的 HarmonyOS 官方签名资产已发布到 GitHub Release，其他平台的签名和商店上传仍按各自流程执行。涉及公证、时间戳或微信上传的选项会访问对应外部服务，只在准备提交时使用。

所有平台分发包都随包携带 Foldreach 的 `LICENSE` 和 `NOTICE`。Windows 与 Linux 放在应用根目录，macOS 放在 `Contents/Resources`，Android 放在 APK/AAB 的 `assets`，HarmonyOS 放在 `resources/rawfile`，浏览器和微信包放在归档根目录。Electron、WebRTC、FreeRDP、Go 及其他依赖的原有声明继续保留在各自的 `NOTICE.txt`、`NATIVE-NOTICE.txt` 或组件许可文件中。

## 本地交付目录

本次使用 `Foldreach-0.5.2-complete.zip` 及同名 `.sha256`。先通过独立可信渠道核对摘要，再解压至空目录。用浏览器打开 `index.html` 选择本机平台。服务器按 `START-HERE.md` 执行。命令所需源码在单独的 `Foldreach-0.5.2-source.zip` 中，服务包内也附有同一份源码。解压源码后先在其根目录运行 `python3 -B release/verify.py`。保持已核验的运行目录只读，另行建立构建和部署目录。

| 材料 | 当前交付状态 | 正式使用前 |
| --- | --- | --- |
| Windows x64、ARM64 | ZIP、MSI | 按下文签署程序和安装器，验签、升级及真机复测 |
| Linux amd64、arm64 | deb、tar.gz | 按需生成签名 APT 仓库，单独分发可信指纹 |
| macOS | 通用架构临时签名 ZIP 与 DMG | Developer ID、强化运行时、公证、装订及 Gatekeeper 验证 |
| iOS | 未签名真机归档 ZIP | 配置团队、描述文件，按渠道重新归档并导出 |
| Android | 测试证书预览 APK、未签名 APK 与 AAB | 正式签名并核对证书指纹 |
| HarmonyOS | 源码默认生成未签名 HAP 与 APP；v0.5.2 另有华为官方签名包 | 使用匹配的证书和 Profile，完成验签、云调试和覆盖升级后再发布 |
| 微信与浏览器 | 导入工程、静态资源与六个独立网关 | 可信 HTTPS、AppID、业务域名及目标内核实测 |
| 服务、更新 | 双架构离线镜像、部署脚本、校验程序 | 使用自有 TLS 证书和独立密钥。桌面更新源按需配置 |

本地包不含正式签名材料。正文中的命令按角色独立执行。不要直接把整页当作发布脚本运行。

## 无密钥环境的发布预检

[preflight.py](../release/preflight.py) 是独立的 Python 3.9+ 标准库脚本，适合随自部署包交付。只输出固定的字段名、用途和「已配置」「缺少」「待修正」三种状态。默认仅检查当前进程中列出的环境变量是否已声明、格式是否合理。无需密钥即可列出 12 类目标共 27 项准备材料。若为网页网关声明了 `GATEWAY_CA_FILE`，额外检查这份可选的公开证书路径。脚本不加载 .env，不读取私钥、配置文件或令牌内容，不探测钥匙串、容器、DNS、网络和平台账户，不会弹出授权提示。

```sh
python3 -B release/preflight.py
python3 -B release/preflight.py --target windows --target macos --target updates
python3 -B release/preflight.py --target center --target turn --target gateway --files
python3 -B release/preflight.py --target android --json --strict
```

- 可重复指定 `--target`，只检查本次发布或该节点需要的部分。可选值为 `windows`、`macos`、`ios`、`apt`、`android`、`harmonyos`、`wechat`、`updates`、`delivery`、`center`、`turn` 和 `gateway`。示例命令中的路径和名称需通过环境变量提供，不要把密码或令牌值传给预检。
- `--files` 仅用于已确认位于本机的绝对路径。附加检查文件或目录类型、文件非空、鸿蒙同名证书和 Profile。对于 [受管部署](../Relay/README.md)，`FOLDREACH_CENTER_HOME` 和 `FOLDREACH_TURN_HOME` 分别指向交给 ops.py 的中心和节点目录。检查声明目录下的配置、密钥、TLS 和状态目录，按服务要求核对 POSIX 所有者、0700 或 0600 权限及硬链接数。预检不读取文件内容，也不生成缺失材料。
- 默认缺项仍返回 0。加 `--strict` 后，所选目标有缺失或格式错误则返回 1，参数用法错误返回 2。`--json` 输出版本为 1 的结构化报告，包含固定检查项及 configured、missing、invalid 数量。请按实际工作岗位分别检查签名机、打包机与部署主机，无需把不同机器的密钥集中到同一处。
- 「已配置」只代表声明或所选的元数据检查通过。证书是否有效、私钥是否匹配、账户是否有权限、节点是否可达，仍由各平台验签及部署验证确认。

## 统一版本与本地检查

[version.json](../release/version.json) 记录三段版本号和递增构建号。Windows Installer 支持的上限为 255.255.65535，本项目构建号范围为 1 至 2100000000。发新版时必须同时递增，便于避免 MSI、deb 或客户端把重打包当作同一版本。现有设备簿、信令协议、锁文件和历史验收记录独立编号。

```sh
python3 -B release/version.py
version="$(python3 -B release/version.py --print version)"
build="$(python3 -B release/version.py --print build)"
node --test release/tests/*.test.cjs
python3 -B -W error -m unittest discover -s release/tests -v
```

升级时执行 `python3 -B release/version.py --set "$NEXT_VERSION" "$NEXT_BUILD"`。脚本先核对全部当前值，再修改 Xcode 工程、Android 与鸿蒙配置、Electron 和网页包、版本标签、构建和测试中的产物路径。最后再运行不带参数的检查。若不同步，先核对报错文件，保留未完成的其他改动。

先按[各端指南](cross-platform.md#从源码构建)准备依赖并构建同一份网页资源。发布流程用 Python 3.9 以上、Node 24、OpenSSL、JDK 21 和各平台 SDK。首次构建打包工具镜像需要下载依赖，其后本地打包和测试可关闭容器网络。

```sh
docker build -t foldreach-release:local - < release/Dockerfile
```

输出目录或目标文件已存在时，发布脚本会拒绝覆盖。每次签名、测试或重打包请选用新的输出位置。不要把整个 `dist` 当作公开目录，归档里的调试符号、未签名包、临时检验材料与正式分发文件需要分开管理。

## Windows 安装与更新

```sh
python3 -B scripts/build-desktop.py win32-x64 win32-arm64
docker run --rm --network none --user "$(id -u):$(id -g)" \
    -v "$PWD/release:/release:ro" -v "$PWD/dist/windows:/windows" \
    foldreach-release:local python3 -B /release/windows.py /windows /windows
```

输出 `Foldreach-<版本>-windows-x64.msi` 和 `Foldreach-<版本>-windows-arm64.msi`。在第二条命令末尾加 `--verify-only` 可复核已有安装包，`--arch arm64` 或 `--arch x64` 可只处理一个架构。安装器需要管理员批准，安装到 Program Files，建立开始菜单入口。应用仍以当前登录用户运行。安装器没有自定义动作、后台服务、登录启动或自动打开共享的步骤。没有管理员权限时可使用完整解压的 ZIP。

更新前请从托盘退出应用。两个架构共用一个升级标识，按版本和架构区分产品标识。旧版本在安装事务开始后、新文件写入前移除。低版本和同版本的其他架构无法覆盖已安装的产品。跨架构迁移前先在测试机核对，保留原用户目录。卸载不主动删除用户身份或设备簿。要撤销授权，请先在每台共享端撤销。

打包器检查两个 PE 头、64 位组件、升级与降级规则、开始菜单、快捷方式、服务与自定义动作。解包后逐文件比对 SHA-256。wixl 0.106 没有 ARM64 开关，脚本使用 64 位目录与组件布局，装入实际 ARM64 程序，将摘要模板设为 `Arm64;1033`，架构版本为 500。依据 [Microsoft 64 位安装包说明](https://learn.microsoft.com/en-us/windows/win32/msi/using-64-bit-windows-installer-packages)。

### Authenticode

有受信任的签名证书时，在装有相同工具的专用 Linux 签名机运行以下命令。使用 PKCS#12 文件的场景可用下例。需要硬件密钥、云签名或企业签名服务的证书须使用对应提供方的适配方式。不要导出受保护密钥来套用命令。

```sh
python3 -B release/windows.py dist/windows dist/signed-windows \
    --pfx "$WINDOWS_PFX" --sha256 "$WINDOWS_CERT_SHA256" --timestamp-url "$RFC3161_HTTPS"
python3 -B release/windows.py dist/signed-windows dist/signed-windows \
    --verify-only --sha256 "$WINDOWS_CERT_SHA256"
```

证书指纹为 64 位十六进制 SHA-256。口令从隐藏提示或标准输入读取。工具先签 Foldreach.exe 和输入助手，生成匹配的 ZIP 和 MSI，再签 MSI。各阶段均用指定的证书指纹验签。内部证书可通过 `--ca-file` 明确指定受信根。省略时间戳仅用于本地验证。发布前仍需在原生 Windows 上检查证书链、可信时间戳、系统策略、UAC、休眠、用户切换及升级后的设备簿。

## Linux 与 APT

```sh
python3 -B scripts/build-desktop.py linux-x64 linux-arm64
```

客户端可选择 deb 或便携 tar.gz。仓库仅收录同版本的 amd64 与 arm64 两个 deb。发布机需安装 dpkg-dev、GnuPG 和 gpgv，事先为归档签名准备专用密钥环，使用受控的 GPG 代理解锁。不要把密钥目录挂到公开站点。

```sh
GNUPGHOME="$APT_SIGNING_HOME" python3 -B release/apt.py dist/linux "dist/apt-$version" \
    --fingerprint "$APT_PRIMARY_FINGERPRINT"
```

脚本验证包名、版本和架构，生成每种架构的 Packages 与 Packages.gz、含 SHA-256 和 14 天有效期的 Release、签名的 InRelease 与 Release.gpg。两种签名均需通过 gpgv 才会输出完整快照。对外提供 HTTPS 时先放置包，再原子切换索引。过期前重新签发索引，保留仍有客户端使用的旧包。

客户端管理员通过独立可信渠道核对公钥完整指纹，将导出的 `foldreach-archive-keyring.gpg` 放入 `/etc/apt/keyrings/`，确保 APT 可读。可在 `/etc/apt/sources.list.d/foldreach.sources` 配置以下内容，替换示例地址。先用 `apt update` 和 `apt-cache policy foldreach` 核对来源和版本，再按本机策略安装。只对该仓库指定签名公钥，不启用全局信任或绕过验签。详见 [Debian apt-secure](https://manpages.debian.org/trixie/apt/apt-secure.8.en.html)。

```text
Types: deb
URIs: https://updates.example.org/apt
Suites: stable
Components: main
Architectures: amd64 arm64
Signed-By: /etc/apt/keyrings/foldreach-archive-keyring.gpg
```

## Mac 与 iOS

```sh
scripts/package-macos.sh
python3 -B release/apple.py macos dist/macos --dmg
python3 -B release/apple.py ios dist/ios
```

Xcode 的 Mac Debug 和 Release 目标都在构建阶段嵌入固定版本的 FreeRDP Cocoa helper。需要归档本地 Debug 包时运行 `scripts/package-macos-dev.sh`，它会生成 `dist/Foldreach-macOS-dev.zip` 及相邻的 SHA-256 文件。开发包与本地 Release 包都是临时签名，仍需按下文的 Developer ID 和公证流程才能通过 Gatekeeper。

两端使用项目锁定的依赖版本，首次构建需要下载或准备好缓存。Mac 默认从 `dist/Foldreach.app` 暂存，检查应用及 WebRTC 的 arm64、x86_64 切片与签名，ZIP 解包后再检。可用 `--app` 指定另一份构建。`--dmg` 生成包含应用和「应用程序」快捷方式的磁盘映像，再用 hdiutil 核对。默认包带 `-local`。本地临时签名包请保留项目原有运行时配置，避免不同签名团队导致动态库无法载入。iOS 默认生成未签名真机归档和同名 ZIP。完整调试符号留在本机构建目录，交付 ZIP 只含归档信息、程序及随附的框架信息。Mac 打包时先在暂存副本去除调试路径再签名，原始符号可供本地诊断。

### Developer ID 和公证

在已准备好证书的 Mac 使用完整身份名，例如 `Developer ID Application: 组织名 (团队ID)`。**加入 `--notary-profile` 会把应用提交给 Apple 公证**。同时选 `--dmg` 时会再提交签名后的磁盘映像。只想签名时省略公证参数，输出文件带 `-signed`，尚不可作为已公证包分发。

```sh
python3 -B release/apple.py macos dist/notarized --dmg \
    --identity "$MAC_SIGN_IDENTITY" --notary-profile "$MAC_NOTARY_PROFILE"
```

脚本从内到外签署 WebRTC 和应用，启用强化运行时、时间戳，检查相同团队和签名身份，拒绝调试或禁用库校验的授权。公证通过后装订并校验凭证，执行 Gatekeeper 评估，再生成最终 ZIP。完成公证的 ZIP 才使用标准更新文件名。Apple 的[公证指南](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)和[自定义流程](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)说明了签名、装订和分发顺序。

### TestFlight 与本地 IPA

```sh
python3 -B release/apple.py ios dist/ios-export --team "$APPLE_TEAM_ID" --method app-store-connect
```

可选 `debugging`、`release-testing` 或 `app-store-connect`。使用本机已就绪的团队与签名资源，脚本不传 `-allowProvisioningUpdates`，不注册设备、不上传 IPA。导出后核对应用及框架签名、包名、版本、团队、描述文件有效期及调试权限。用于 TestFlight 时应先核实 App Store Connect 的应用记录、隐私声明和导出合规，再通过正式运营流程上传。

## Android 与鸿蒙

先按[跨端指南](cross-platform.md#从源码构建)运行两个构建脚本。若构建脚本仅生成 APK、HAP，追加以下归档命令。鸿蒙需在 PATH 中提供 DevEco 的 hvigorw、ohpm 和 Node，设置 DEVECO_SDK_HOME。

```sh
export JAVA_HOME="$(/usr/libexec/java_home -v 21)"
export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
(cd android && ./gradlew :app:assembleRelease :app:bundleRelease)
(cd harmonyos && hvigorw assembleApp --mode project -p product=default -p buildMode=release --no-daemon)
python3 -B release/mobile.py android dist/android/release
python3 -B release/mobile.py harmonyos dist/harmonyos/release
```

默认输出带 `-unsigned` 的 APK、AAB、HAP 和 APP。四种产物都要与网页构建逐文件一致，并通过包名、非调试、版本及构建号检查。APK 与 AAB 核对 DEX，HAP 与 APP 内的模块核对 ArkTS 字节码。包名为 `org.foldreach.controller`。开发签名、上传签名与应用市场最终签名可能不同，切换签名前应在受控设备上检查覆盖升级和本地身份保留。

正式签署时指定仓库外密钥库、别名和签名证书 SHA-256 指纹。以下两条分别运行。密钥和密钥库使用相同口令，口令从隐藏提示或标准输入传入。

```sh
python3 -B release/mobile.py android dist/android/signed \
    --keystore "$ANDROID_KEYSTORE" --alias "$ANDROID_ALIAS" --sha256 "$ANDROID_CERT_SHA256"
python3 -B release/mobile.py harmonyos dist/harmonyos/signed \
    --keystore "$HARMONY_P12" --alias "$HARMONY_ALIAS" --sha256 "$HARMONY_CERT_SHA256"
```

- Android 通过 zipalign 和 apksigner 检查 APK，使用 jarsigner 严格验证 AAB，核对预期签名证书。此脚本使用 Unix 的标准输入设备，需要 macOS 或 Linux。参见 [Android 命令行构建](https://developer.android.com/build/building-cmdline)。
- 鸿蒙使用同目录、同名的 `.p12`、`.cer`、`.p7b`，调用 DevEco SDK 的 hap-sign-tool。检查应用市场发布 Profile 的签名、分发类型、包名与有效期，核对密钥和签名证书。两个包分别签署并复核签名证书与原始 Profile。AppGallery 上架审核仍由正式发布人员完成。

普通 HarmonyOS 发布包必须保持 `module.json5` 中没有 `ohos.permission.CONTROL_DEVICE`，这样才能由普通应用等级的华为证书安装。需要系统键鼠控制时，先获得华为系统签名身份，再运行 `scripts/build-harmonyos-system-control.sh --release`。脚本临时使用 `module.system.json5`，请求 `CONTROL_DEVICE`，声明只在 `EntryAbility` 活动会话中使用，并在退出时恢复普通清单。没有系统签名身份时，只能对未签名 HAP 做清单和构建检查，不能把该变体作为普通 Release 或华为云调试包发布。

HarmonyOS 共享端在运行中每秒复核锁屏、屏幕和睡眠状态。状态变化、后台和窗口销毁都会结束会话并释放按键、鼠标按钮和采集请求。连接局域网目标时会枚举 NetHandle，按目标地址所在的链路前缀绑定套接字。显示器列表会通过 `getAllDisplays()` 枚举，ArkWeb 的 `HOME_SCREEN` 只支持主屏，次屏请求会在准备阶段拒绝。

### v0.5.2 HarmonyOS 官方签名验收

本次使用华为开发者中心生成的 `Foldreach Release 2` 发布证书和 Release Profile，包名为 `org.foldreach.controller`，APP ID 为 `6917625044465407643`。`release/mobile.py harmonyos` 调用 DevEco `hap-sign-tool` 对 HAP 和 APP 签署并验签，同时校验 Profile 签名、`release`/`app_gallery` 类型、有效期、证书链和私钥公钥匹配。叶证书 SHA-256 为 `15EC158093ECB1A096823017CF639192C6A4903A10986FA67507EA238F6B1A76`。

华为云调试已在 Mate X8 真机（HarmonyOS 7.0.0.130）完成。上传的 HAP 安装成功并启动进入 Foldreach 工作台，配对入口正常显示，随后释放设备。HarmonyOS 是控制端，本次结果覆盖签名、安装、启动和界面加载，未宣称桌面主机远程控制已经建立。

- [官方签名 HAP](https://github.com/flyUnique/foldreach/releases/download/v0.5.2/Foldreach-0.5.2-harmonyos.hap) — SHA-256 `830dda77caff160a08037796e96600a346595656100a58a4dfcf9d24b5279fa3`
- [官方签名 APP](https://github.com/flyUnique/foldreach/releases/download/v0.5.2/Foldreach-0.5.2-harmonyos.app.zip) — SHA-256 `8952589b3506e2f80f99458268ae1d17147ffdec1e240a89b7788991a64598c0`
- [证书](https://github.com/flyUnique/foldreach/releases/download/v0.5.2/Foldreach-0.5.2-harmonyos.cer)、[Release Profile](https://github.com/flyUnique/foldreach/releases/download/v0.5.2/Foldreach-0.5.2-harmonyos.p7b)、[SHA256SUMS](https://github.com/flyUnique/foldreach/releases/download/v0.5.2/SHA256SUMS)

## 微信小程序

先使用正式 AppID 与已校验的业务域名生成配置包。以下命令只检查本地内容。

```sh
node scripts/build-wechat.mjs "$WECHAT_APP_ID" "$WECHAT_ORIGIN"
zip="dist/wechat/Foldreach-$version-wechat-configured.zip"
node release/wechat.cjs check "$zip" "$WECHAT_APP_ID" "$WECHAT_ORIGIN"
```

多个域名要在两条命令中按相同顺序提供，使用规范的小写 HTTPS 地址，不含路径、参数或端口。检查器拒绝占位 AppID、空白名单、附加文件、篡改资源和源代码差异。先在微信开发者工具和手机微信内预览，核对业务域名、WebRTC、扫码、后台回收和隐私说明。

**仅在准备上传开发版时**，由发布环境从其锁定的依赖集提供[微信官方 miniprogram-ci](https://github.com/wechat-miniprogram/miniprogram-ci-dist)。设置 `FOLDREACH_WECHAT_PRIVATE_KEY` 为仓库外上传密钥路径，再将检查命令中的 `check` 改为 `upload`。程序将已验证文件复制到临时目录，以统一版本调用 SDK 上传开发版，结束后清理临时目录。该步骤不会提审或公开发布。

## 桌面更新

### 构建时绑定公钥

[默认配置](../release/update-config.json) 为 `{}`，禁用在线更新。要启用自建更新站点，请在受控环境准备独立 Ed25519 签名密钥，将对应的公钥导出为标准 SubjectPublicKeyInfo PEM。更新密钥与设备配对身份、TLS 证书、平台代码签名证书及 APT 密钥各自独立。私钥仅交给签名机。

```sh
mkdir -p .build/release
export FOLDREACH_UPDATE_CONFIG="$PWD/.build/release/public.json"
node release/feed.cjs config https://updates.example.org/client/stable.json \
    "$UPDATE_PUBLIC_PEM" "$FOLDREACH_UPDATE_CONFIG"
```

此命令只写入 HTTPS 地址和 Base64 编码的 32 字节公钥。请在构建桌面包前设置变量，确保 Mac 的 `Contents/Resources/update-config.json`、Electron 的 `resources/app/update-config.json` 与预期一致。不要在签名后修改包内配置。更新站点不能下发新的信任公钥。更换公钥需要通过原密钥签发过渡版本，若原密钥泄露，应停用旧站点并通过可信独立渠道重新分发应用。

### 生成与校验清单

先完成各平台签名、验签、安装和回归。更新签名工具只为传入的文件生成摘要和签名，无法代替平台证书、Apple 公证检查或发布人员的制品审核。以下示例将五个桌面目标复制到一个新目录，未上传任何文件。标准输入应由受控签名环境提供 PKCS#8 Ed25519 私钥，不要将密钥值作为命令参数或贴入终端记录。

```sh
node release/feed.cjs sign "$FOLDREACH_UPDATE_CONFIG" "dist/updates-$version" \
    "dist/notarized/Foldreach-$version-macOS.zip" \
    dist/signed-windows/Foldreach-"$version"-windows-{x64,arm64}.msi \
    dist/linux/foldreach_"${version}"_{amd64,arm64}.deb < "$UPDATE_PRIVATE_PEM"
node release/feed.cjs verify "$FOLDREACH_UPDATE_CONFIG" "dist/updates-$version"
```

同一份更新清单列出所有已启用的目标。按地址将包和清单放在同一 HTTPS 目录，直接返回 200，不重定向，不对响应额外压缩。先提供全部按版本命名的文件，再原子切换 JSON。清单有效期 14 天，到期前使用原文件重新签发。同一版本不能更换字节，修复或回退旧逻辑都需发布版本号和构建号更高的新包。

| 项目 | 约定 |
| --- | --- |
| 外层 JSON | `payload` 为 UTF-8 清单原始字节的 Base64，`signature` 为对这些原始字节签署的 64 字节 Ed25519 签名的 Base64。先验签，再解码清单 JSON |
| 清单头 | `schema=1`、`product=Foldreach`、`channel=stable`、`version`、`build`、`issuedAt`、`expiresAt`。时间为整数 Unix 秒 |
| 每个 artifacts 元素 | `platform`、`arch`、`filename`、`size`、`sha256`。大小按字节计，摘要 64 位小写十六进制 |
| 平台 | `darwin/universal` 对应 Mac ZIP，`win32/x64` 和 `win32/arm64` 对应 MSI，`linux/x64` 和 `linux/arm64` 对应 amd64、arm64 deb |
| Electron 验证 | 上限为 64 KiB 清单、1 GiB 单包、31 天有效期，允许签发时间最多超前 300 秒。只接受固定产物文件名，拒绝重复、过期、缺失当前平台、低版本或同版本换包 |

[主进程更新模块](../release/update.cjs) 使用打包配置，拒绝渲染进程指定路径、下载目标或公钥。检查成功后把本机目标的最高版本、构建号和摘要写入用户更新目录。再次检查会使上一次的下载确认失效。用户确认后才按清单大小流式下载，写入独立目录下的临时文件，核对长度和 SHA-256 后改名。取消、超限、断网或校验失败时清理临时目录。只把验证后的路径交回主进程供定位，用户自行决定是否运行安装程序。Linux 使用仓库安装时可继续通过系统包管理器更新。

这些措施依赖可信的本机安装、账户、时间和初始公钥。同账户进程若能改写客户端、删除本地版本记录或替换已下载文件，可能破坏这些检查。更新站点也可能阻止获取新清单。启动安装程序前仍应核对平台签名。移动端和微信沿用各自的系统或平台更新流程。

## 生成自部署包与完整包

从干净的开发构建出发，完成跨端指南中的基础打包及本页的本地 MSI、Apple、Android 和鸿蒙归档。不需要上传、平台账号或正式签名。保留默认的空更新配置和小程序示例 AppID。输出在 `dist/` 下。准备机的本地 Docker 需要保存以下两个上游摘要中 amd64 和 arm64 的完整索引及各层。若本地环境支持多平台镜像存储，可在允许联网的准备机执行以下步骤。

```sh
for ref in \
    python:3.12.13-slim@sha256:229a2c5bfa27522db7815ea81f9bed70af17ccb9de9fc7ad142b1877b5830d36 \
    coturn/coturn@sha256:a00afb5b4890de4df22bbe70379c6b316685dffee297d53cac1271dcb91fab93
do
    docker pull --platform linux/amd64 "$ref"
    docker pull --platform linux/arm64 "$ref"
done
```

打包程序只解析 [Docker 导出](https://docs.docker.com/reference/cli/docker/image/save/)中的指定内容寻址对象，丢弃导出文件中的其他镜像、标签及引擎元数据。主机不支持保存完整索引时，可使用可信准备机的多架构 `docker image save` 输出，在首条命令增加 `--from-save /path/to/runtime.tar`。两种途径都核对固定索引摘要。

```sh
python3 -B scripts/package-selfhost.py
python3 -B scripts/verify-cross.py --delivery --write-checksums
python3 -B scripts/test-selfhost.py
python3 -B scripts/export-delivery.py
python3 -B scripts/export-delivery.py --check
(cd dist && shasum -a 256 -c SHA256SUMS)
```

- `package-selfhost.py` 在 Git 仓库默认选择已跟踪源码文件的当前内容。仅在首次提交前明确审核工作区后可加 `--include-untracked`。解压源码的重建过程使用原 `CONTENTS.sha256` 的文件列表。工具拒绝已知私有路径、密钥格式、个人目录和敏感扩展名，打包前仍应人工核对变更。生成两个带独立内部清单的包，并在每个 ZIP 旁生成同名 `.zip.sha256`。单独分发时，只需将对应的校验文件和 ZIP 放在同一目录中，从这个目录核对即可。自部署包只在指定名称下复制服务、文档、网关、小程序和源码包。
- `verify-cross.py` 对照实际工作区和内嵌资源检查 32 份发布文件并生成 `SHA256SUMS`。正式签名、调试目录、外层完整 ZIP、索引和手册不在这份内部清单中。完整 ZIP 包含全部 32 份文件、清单、索引及手册，另有相邻的 SHA-256 文件。各 ZIP 单独分发用的 `.sha256` 不重复装入完整包。重建同一版本时，仅打包和导出脚本可显式加 `--replace` 覆盖各自固定名称的生成文件。存在相邻的 `.zip.sig` 文件时拒绝替换，须另用独立暂存目录。
- `test-selfhost.py` 在空目录解包并检查源码、镜像、预检和篡改拒绝。Docker 支持双平台运行时可加 `--runtime-matrix`，临时加载两种架构的镜像，在无外部网络的命名空间内分别验证 Python 模块、coturn 的真实 STUN 响应及同架构网关。临时别名验证后清理。加 `--exercise` 可导入本机镜像并执行完整隔离容器演练。此可选演练还需本机已缓存[控制中心测试](control-center.md#离线测试与故障演练)使用的 Nginx 镜像和 OpenSSL，不启用宿主机网络。
- 清单校验用于发现损坏和差异。普通 ZIP 与内部清单可被同时替换，跨信任边界交付时须使用可信的外部摘要或独立签名。不要将私钥或解密口令放在包内。

### 从解压源码复建

把源码解压至空目录，用 `python3 -B release/verify.py` 核对后再构建。工具从最初的 `CONTENTS.sha256` 获取待打包文件，解压副本无需初始化 Git 或添加 `--include-untracked`。准备相同版本的依赖缓存、工具链及 Docker 镜像，按前文运行构建和打包命令。新旧目录分开保留，用 `cmp` 或各自的 SHA-256 比较输出。

网关和输入助手构建时去掉本机路径与 Git 状态。便携压缩包按稳定次序写入，统一时间、文件权限和路径。此次用同一台构建机中独立解压的源码复建，源码包、自部署包、网页、六种网关、微信导入工程、两种 Windows ZIP 及两种 Linux deb 和 tar.gz 的摘要分别一致。MSI 检查安装表和解包后的全部文件。未要求 MSI、Apple 归档、移动端或带签名和时间戳的包逐字节相同。跨工具链或更换镜像后需要重新验证。

## 离线签署交付 ZIP

签名由持有独立发布密钥的授权人员执行。此步骤只给整份 ZIP 生成相邻的 `.sig`，不向网站或应用商店上传。平台应用仍按相应章节签名，HTTPS 更新清单使用独立密钥。本次本地交付只在临时副本上演练，未附正式发布签名。

使用支持 [OpenSSH 文件签名](https://man.openbsd.org/ssh-keygen.1) 的 macOS 或 Linux 主机。准备单独的 OpenSSH Ed25519 发布密钥，不能复用个人登录密钥或设备身份。私钥放在仓库和分发目录之外，权限 0600。公钥文件只保留一行 `ssh-ed25519`。在可信环境运行 `ssh-keygen -lf "$DELIVERY_PUBLIC_KEY" -E sha256`，通过独立可信渠道让签名人与接收人取得完整 `SHA256:…` 指纹。预检环境变量只填密钥文件的绝对路径和公开指纹，口令由本机 OpenSSH 读取，不放入参数。

在签名前完成上面的 `--check`，确保待签文件及脚本来自可信的只读构建，签名期间不允许替换文件。签名工具绑定版本、文件名及全部 ZIP 内容，不覆盖已有签名。可只签单个要交付的包。以下示例在已配置独立密钥的签名机执行。

```sh
(
    set -e
    python3 -B release/preflight.py --target delivery --files --strict
    version="$(python3 -B release/version.py --print version)"
    for file in "dist/Foldreach-$version-source.zip" \
        "dist/self-host/Foldreach-$version-selfhost.zip" "dist/Foldreach-$version-complete.zip"
    do
        python3 -B release/delivery.py sign "$file" --signing-key "$DELIVERY_SIGNING_KEY" \
            --public-key "$DELIVERY_PUBLIC_KEY" --fingerprint "$DELIVERY_KEY_FINGERPRINT"
    done
)
```

接收方**先验签再解压**。把 ZIP 与同名 `.zip.sig` 放在一起，使用独立提供的可信公钥、预期文件名和版本。若已有独立核验过的同版本签名脚本，执行下面的第一种方法。不要为了验签先运行待验证归档里的代码。

```sh
file=Foldreach-0.5.2-selfhost.zip
python3 -B release/delivery.py verify "$file" \
    --public-key "$DELIVERY_PUBLIC_KEY" --fingerprint "$DELIVERY_KEY_FINGERPRINT"
```

也可直接使用系统 OpenSSH。先确认公钥与可信指纹一致，再在私有目录准备仅含一条 `foldreach-release ssh-ed25519 公钥内容` 记录的 `allowed_signers`。核对预期版本，以下命令的 `file` 必须为原始文件名，不带目录。

```sh
file=Foldreach-0.5.2-selfhost.zip
ssh-keygen -Y verify -f "$HOME/.foldreach/allowed_signers" \
    -I foldreach-release -n "$file@foldreach.app" -s "$file.sig" < "$file"
```

该签名只证明内容与指定公钥及文件名相符，不声明签署时间或最新版本。撤销或轮换密钥时需独立更新信任文件、通知接收方并重新核对指纹。

## 复测与验收边界

下列脚本仅使用测试密钥、回环或断网容器。先生成相应客户端与归档，再从仓库根目录运行。临时密钥用后清理，不修改系统信任。Mac ZIP 可使用当前本地测试版，测试清单不会上传。

```sh
FOLDREACH_UPDATE_FIXTURE="$PWD/dist/Foldreach-macOS.zip" node --test release/tests/*.test.cjs
bash release/tests/feed.sh dist/Foldreach-macOS.zip dist
bash release/tests/delivery.sh
node web/tests/delivery.mjs
bash release/tests/android.sh
bash release/tests/harmonyos.sh
docker run --rm --network none -v "$PWD/release:/release:ro" -v "$PWD/dist/linux:/input:ro" \
    foldreach-release:local bash /release/tests/apt.sh /input
docker run --rm --network none -v "$PWD/release:/release:ro" -v "$PWD/dist/windows:/input:ro" \
    foldreach-release:local bash /release/tests/authenticode.sh /input
```

生成 Windows 原生复测包时，先完成两种架构的便携 ZIP 和 `scripts/verify-cross.py --delivery --write-checksums`，然后在源码根目录执行 `python3 -B scripts/package-windows-retest.py`。生成的独立包带有两种架构、校验清单和 PowerShell 脚本。复测步骤见[使用说明](../README.md#windows-原生复测)。测试工具与兼容层补丁均不装入客户端。

在有 wine64、wineserver64、xvfb-run 的对应架构容器中运行安装器测试。将 `WINE_IMAGE` 设为已准备的兼容层镜像，`OLD_MSI_DIR` 设为可信旧安装包目录。没有旧安装包时，省略旧包挂载和最后一个文件参数，只验证全新安装及卸载。

```sh
arch=arm64
docker run --rm --network none --user 1000:1000 --platform linux/arm64 \
    -v "$PWD/release:/release:ro" -v "$PWD/dist/windows:/current:ro" -v "$OLD_MSI_DIR:/old:ro" \
    "$WINE_IMAGE" timeout -k 5 120 xvfb-run -a bash /release/tests/windows.sh \
    "/current/Foldreach-$version-windows-$arch.msi" "/old/Foldreach-$OLD_VERSION-windows-$arch.msi"
```

### 2026-12-17 隔离验证

使用已有 0.4.0 包副本与 0.5.0 构建 5 进行演练。平台证书、更新清单与交付包的测试签名均使用临时材料，未替换本地未签名分发文件。

| 项目 | 实际覆盖 | 仍需验证 |
| --- | --- | --- |
| Windows | x64、ARM64 生成并解包 MSI，早期快照每包 86 个文件，0.5.0 最终包各 92 个文件与对应 ZIP 逐字节一致。独立 Wine 环境完成 0.4.0 安装、0.5.0 升级、拒绝降级、保留新版、卸载和无关用户标记保留。另用临时 CA 签署并验证两个版本、两个架构的主程序、助手及 MSI，错误指纹被拒绝 | 原生 Windows、UAC、证书信誉、真实时间戳和数据迁移。Wine 的 32 位组件及虚拟显示告警仍可见，安装脚本未启动客户端 |
| APT | 临时 GPG 密钥签发两种索引签名。断网容器实际执行 apt-get update 与两种架构下载，逐字节一致。修改 deb 或篡改 InRelease 后被拒绝 | 长期归档密钥、正式 HTTPS、镜像同步、轮换和过期维护 |
| Mac 与 iOS | Mac 双架构本地签名和 WebRTC 复核、ZIP 展开启动、隔离设备簿、无初始共享监听、正常退出、DMG 校验。iOS 真机目标 arm64 未签名 xcarchive | Developer ID、时间戳、Apple 公证、签名 IPA、真机和商店审核 |
| Android 与鸿蒙 | Android 实际 APK 和 AAB 以临时自签证书签署并严格验签，错误指纹被拒绝。鸿蒙 DevEco 生成 HAP 和 APP，验证资源、ArkTS 字节码及包名版本。签名适配器针对本机 SDK 编译通过，无效 Profile 被拒绝 | 正式签名证书、有效鸿蒙发布 Profile、真机覆盖安装、各商店分发 |
| 微信 | 临时 AppID 和示例域名生成配置 ZIP，本地校验并模拟 SDK 上传，拒绝错误 AppID、域名和夹带文件 | 正式业务域名、开发者工具、微信真机、真实上传与提审 |
| 更新 | 五种桌面包生成签名清单，Node 及 Swift CryptoKit 验证签名与篡改拒绝。Node 的 HTTPS 回环传送实际 Mac ZIP。Linux 双架构真实 deb 安装至断网容器，临时指定旧版本号和测试公钥，实际界面与主进程拒绝错误签名并清理损坏下载，单独确认后正确下载并核对 deb。另测过期、重放、降级、重定向、文件超限、断开及取消 | Mac 与 Windows 更新界面、真实更新站点、原生安装政策与长期密钥轮换 |
| 整包 | 三份实际 ZIP 的临时副本由独立 Ed25519 测试密钥签名，脚本和 OpenSSH 双重验签，修改内容、改名或使用错误指纹均被拒绝 | 发布密钥、可信指纹分发、撤销和轮换 |

测试中的脚本兼容性问题也已复核。Mac 本机 lipo 每次只能校验一个架构，现逐项检查。Wine 安装日志包含 NUL，检测降级时先规范日志再确认 WIX_DOWNGRADE_DETECTED。Android 的 jarsigner 严格验证需要显式从标准输入读取 PKCS#12 口令。修正后各自复测通过，未观察到新的 Foldreach 原生异常退出。
