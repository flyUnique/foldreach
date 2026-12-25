# 设备 ID 跨网连接的本地验收

2026-12-24 至 25 日，在 `2f4fc3e` 基础上验证工作区改动。测试使用本地 TLS 协调服务、coturn 容器、临时证书、隔离设备簿和合成画面。未部署公网服务，未变更系统证书信任、录屏、辅助功能或登录项。

## 建联结果

首次 ID 测试仅从共享端传递 10 位 ID，测试环境预先知道协调服务域名。控制端核验完整公钥，双方核对会话校验码并选择权限。通过 WebRTC 解码画面和收到模拟键鼠事件后才判定控制链路通过。

| 组合 | 本次验证 | 覆盖边界 |
| --- | --- | --- |
| Swift ↔ Swift | 真实 TLS 回环匹配，强制 TURN，ID 首次验证、视频和输入事件。另测配对码、无人值守、锁屏与移动登录 | 运行共享 Swift 会话库，使用合成桌面及模拟登录 |
| Swift ↔ 共享 Web 客户端 | 两个主控方向都按 ID 发起，普通 ICE 实际选中直连，强制 TURN 时实际选中中继。验证按键、鼠标、显示器切换、剪贴板文本、文件、断开及已授权重连 | 控制端为 Chrome 经 Go 网关，反向由 Chrome 中的桌面客户端逻辑与模拟系统接口共享。浏览器产品本身只提供控制端 |
| Linux ↔ Linux | Xvfb 下两个 Electron 客户端通过 ID 及强制 TURN 建联，XTest 收到键鼠。双方重启后只输入小写 ID，自动带出域名并按原授权控制。也验证仅查看、网络恢复、暂停、撤权及局域网配对码 | Ubuntu ARM64 容器、合成登录状态和虚拟显示器 |
| Windows ↔ Linux | 分别以 Windows、Linux 作为第一次 ID 邀请的共享端，强制 TURN 下完成画面、键鼠、反向独立授权、暂停和停止。局域网配对码另测 | Windows ARM64 包在 Wine 中运行，未验证原生 Windows |
| Android → Swift | API 37 模拟器运行隔离 APK，通过设备 ID 强制中继建联，收到视频并发出控制输入。局域网另测已保存授权、后台退出及撤销。预览包覆盖安装后保留记录 | 特制中继测试包只信任本轮服务证书，正式包不含该配置。未测 Android 真机 |
| HarmonyOS、微信 → Swift | 两种客户端分别通过设备 ID 验证直连和强制 TURN，收到画面并发出控制输入 | 鸿蒙使用实际 HAP 资源、ArkTS 桥和模拟系统 Kit。微信使用移动 Chrome 运行控制台并另测小程序编译与渲染。未测鸿蒙真机共享、微信真机或业务域名 |
| macOS、iOS | Xcode 双目标 Debug 构建、应用及内嵌 WebRTC 签名验证、Mac ZIP 解包后隔离启动、iOS 模拟器安装及启动 | 未用两台 Apple 真机完成 ID 操作，未做正式发行签名 |

Swift 140 项、共享 Web 138 项、协调服务 45 项测试通过。另通过 Go 竞态检测、网关打包测试和跨端回归。检查了无效 ID、自连、错误公钥、与已保存公钥不一致、仅限已配对、过期、取消、重复占用、ID 独立限流和不可通过 ID 取走在线授权等情况。

一次并发复测遇到 Wine 启动超时，未进入配对。单独复测退出码为 0，Windows 转储和致命错误标记均为 0。临时容器端口冲突及一次协调测试超时在独立复测中通过。打包网关曾对已内嵌的 LICENSE 和 NOTICE 返回 404，补齐静态文件清单后重新打包，HTTPS 回归通过。

## 在受控环境复测

先按[跨平台指南](cross-platform.md)准备工具链及依赖。协调测试需要本机 46173/TCP 和 3478/TCP、UDP 空闲。按顺序执行，等待容器清理完成。脚本退出后会关闭临时服务。

```sh
swift test
python3 -B -W error -m unittest discover -s Relay
scripts/build-gateway.sh
scripts/build-harmonyos.sh
python3 -B scripts/build-desktop.py --stage-only
scripts/test-cross.sh --interop
FOLDREACH_ID_DIRECT=1 FOLDREACH_MOBILE_WEB_TESTS=1 scripts/test-relay.sh
FOLDREACH_ID_TEST=1 FOLDREACH_WEB_TESTS=1 FOLDREACH_MOBILE_WEB_TESTS=1 scripts/test-relay.sh
scripts/test-linux-desktop.sh --relay
scripts/test-windows-compat.sh --relay
FOLDREACH_WINDOWS_FIRST=1 scripts/test-windows-compat.sh --relay
```

Android 需先启动专用 FoldreachQA 模拟器并设置 `ANDROID_SERIAL`，在强制中继命令中增加 `FOLDREACH_ANDROID_RELAY=1`。验证真实公网还需部署[同一套协调服务、TURN 和网关](../Relay/README.md)，在两个独立网络使用获授权的真实设备复测。
