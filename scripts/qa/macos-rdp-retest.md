# macOS 原生 RDP 复测

该脚本用于验证 macOS 控制端到局域网 Windows 的原生 RDP 连接。它会自动检测 Microsoft Remote Desktop、Windows App 和 FreeRDP，并检查 RDP URI、TCP 连接和 X.224 服务响应。

脚本只接受私有 IPv4 地址。它不会接受、传递或记录密码。Microsoft Remote Desktop 和 Windows App 通过系统 `rdp://` 处理器完成认证。FreeRDP 只接收 `/v:地址:端口`，账户和密码由 FreeRDP 自己提示。

## 仅检查客户端、URI 和 Windows RDP 服务

```sh
python3 scripts/qa/macos-rdp-retest.py --host 192.168.1.20
```

`--client auto` 的选择顺序是 Microsoft Remote Desktop、Windows App、FreeRDP。可以用 `--client microsoft-remote-desktop`、`--client windows-app` 或 `--client freerdp` 固定客户端。

## 启动客户端并检查实际传输

```sh
python3 scripts/qa/macos-rdp-retest.py \
  --host 192.168.1.20 \
  --client auto \
  --connect \
  --interactive \
  --report .build/macos-rdp-report.json
```

脚本先完成 X.224 探测，再启动选定的客户端。等待窗口建立到目标 `host:port` 的 TCP established 连接后，脚本要求操作者看到 Windows 桌面并输入 `yes`。只有传输连接和人工桌面确认都成功时，结果才是 `status=passed`。不使用 `--interactive` 时，`status=passed` 表示客户端已建立到目标端口的传输连接。

默认不会留下 FreeRDP 进程。需要继续使用已打开的 FreeRDP 窗口时加 `--keep-open`。Microsoft Remote Desktop 和 Windows App 由系统管理，脚本不会强制关闭它们。

## 结果与限制

- JSON 报告按 0600 写入，只包含客户端是否存在、URI 校验、X.224 响应、传输连接和桌面确认状态。
- X.224 证明目标端口是 RDP 服务并且可达。它不代替账户认证。
- GUI 客户端的最终桌面确认需要操作者确认，避免把登录窗口或证书提示误判为已连接。
- 测试必须使用专用 Windows 测试账户和局域网地址。脚本不会改变 Windows 远程桌面设置、防火墙、macOS 屏幕共享或钥匙串。

本机回归测试如下。

```sh
python3 -m unittest scripts/qa/test_macos_rdp_retest.py
```
