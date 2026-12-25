# 跨网接入

共享电脑和控制端都主动连接协调服务。浏览器和微信网页控制台通过[同源网关](../docs/cross-platform.md#浏览器与微信共用网关)转接信令。协调服务默认负责会合与交换信令。建立连接后关闭信令通道，视频和控制由 WebRTC 直连或经 coturn 转发。默认没有公共服务，局域网配对无需部署。

**需要按设备或设备对限制访问、监控节点、切换主备或备份策略时，请使用[可选控制中心部署指南](../docs/control-center.md)。** 它提供独立的私有管理页、命令行和多节点模板。只有共享端逐项选择集中管理后才会登记两端摘要，活动会话需继续向服务复核。下方单机示例保留原有接入方式，不开启管理端口。

完整自部署包已包含两个 Linux 架构的离线镜像，请按包内 `START-HERE.md` 操作。先在包根目录运行 `python3 -B release/verify.py` 和 `python3 -B Relay/bundle.py --check` 做[只读预检](../docs/control-center.md#自部署包只读预检)。生产配置使用包外私有目录。下方单机示例在独立工作副本中执行，不要把本地 `.env` 或证书打入分发包。

## 受控试用环境

示例适用于公网 IPv4 直接配置在网卡上的 Linux 主机，已安装 Docker Compose。使用单独的域名和系统信任的有效 TLS 证书。主机在 NAT 后、经过 HTTP 代理或使用端口映射时，需要按实际网络调整 TURN 的公网地址和端口映射。协调服务使用原始 TLS TCP，不能直接挂在只支持 HTTP 的反向代理下。

| 服务 | 入站端口 | 用途 |
| --- | --- | --- |
| 协调 | TCP 46173 | TLS 1.3，证书域名与共享端设置一致 |
| coturn | UDP 和 TCP 3478 | STUN、TURN 客户端接入 |
| coturn | UDP 49160–49259 | 中继分配端口 |

在服务器的 `Relay` 目录下准备环境。证书链和私钥分别放到 `tls/fullchain.pem` 和 `tls/privkey.pem`。请使用实际文件，避免容器内无法解析指向宿主机其他目录的软链接。

```sh
umask 077
mkdir -p tls
python3 -B - <<'PY'
from pathlib import Path
import secrets
text = Path(".env.example").read_text()
for field in ("HOST_TOKEN", "TURN_SECRET"):
    text = text.replace(field + "=\n", field + "=" + secrets.token_hex(32) + "\n")
with open(".env", "x") as out:
    out.write(text)
PY
```

命令创建两个独立密钥并直接写入 `.env`，已有文件时停止。设置 `TURN_HOST` 为解析到本机的域名，`PUBLIC_IP` 为网卡上的公网 IPv4。仅把 `HOST_TOKEN` 提供给有权发起共享的电脑。切勿向客户端发送 `TURN_SECRET`、私钥或完整环境文件。单机示例的容器管理员能读取服务环境变量，请限制对 Docker 和该目录的访问。控制中心模板使用只读密钥文件。

```sh
docker compose config --quiet
docker compose up -d
docker compose ps
```

在 Mac 的「设置」填入协调服务域名和访问密钥，保存后回到「工作台」，选择「跨网」。Windows、Linux 和 HarmonyOS 直接在「开启邀请 → 跨网」填写。控制端可使用配对码，或按下方说明通过 ID 接入。服务证书更新后重启协调容器。更改环境文件后用 `docker compose up -d --force-recreate` 重建容器。停止服务使用 `docker compose down`，现有中继连接会中断。

## 0.2 无人值守与升级

1. 先将服务端 `server.py` 更新到本仓库版本。在服务器的 `Relay` 目录执行 `docker compose up -d --force-recreate coordinator`，再更新两端应用。重建协调容器会中断等待和正在交换信令的请求。已建立的 WebRTC 会话不依赖该信令连接。
2. 新配对时在共享端明确勾选无人值守并选择权限。已配对设备可以在共享端单独授权，选择「跨网」。从局域网切换过来时，控制端在「已配对设备」中更改连接地址，选择相同的协调服务域名。
3. 每台被控电脑针对已授权的每个设备分别建立 TLS 长连接。同一服务端实例最多同时处理 256 条连接，包括空闲登记、查询、接入和信令交换。请为控制端连接和状态查询预留空间。等待期间每 20 秒检查心跳，8 秒未收到回复则清理登记。主机失联后自动重试，最长退避 30 秒。
4. 在被控电脑上暂停或撤销时，应用会结束相关共享并取消登记。协调服务重启不会恢复已撤销的权限。匹配一次后主机停止等待其他请求，当前会话结束后重新登记。在线状态表示可发起连接，授权由被控电脑独立验证。
5. 如果轮换 `HOST_TOKEN`，重建协调容器后在每台共享 Mac 的「设置」重新填写原域名和新密钥。保存会为同域名的既有授权重新生成登记凭据，控制端不需重新配对。Windows 和 Linux 请在「已配对设备」逐台打开「管理授权」，填写新密钥并保存，留空会沿用旧登记。更换服务域名时请同时修改主机的设备授权和控制端的连接地址。

## 0.3 锁屏连接

可沿用 0.2 协调服务。两端都更新应用后，按[锁屏连接说明](../README.md#锁屏后从控制端登录)单独授权。锁屏时仅登记获锁屏权限的设备对。系统登录通信与桌面控制共用 WebRTC 有序数据通道，协调服务不参与 Mac 账户认证。不要在协调服务器或路由器开放或转发 TCP 5900。

## 可选的浏览器和微信网关

已有协调服务的 Linux 主机可以加一个网页控制台。网关只在本机 `127.0.0.1:8787` 提供 HTTP，独立域名的 HTTPS 反向代理也要运行在这台主机上。网关容器使用非特权用户和只读文件系统，不挂载服务端证书或传入协调密钥。原有原生客户端无需增加这个服务。

1. 保留 `Relay/` 与 `dist/gateway/` 的相对目录。复制对应的 `foldreach-gateway-linux-amd64` 或 `foldreach-gateway-linux-arm64` 到后者，保留可执行权限和许可。文件来自[跨端构建](../docs/cross-platform.md#从源码构建)。
2. 在 `Relay/.env` 添加 `GATEWAY_ORIGIN=https://control.example.org`，改成实际外部来源，不带路径和末尾斜杠。ARM 服务器另加 `GATEWAY_ARCH=arm64`。协调域名默认取 `TURN_HOST`，若域名不同，请单独写 `GATEWAY_MESH=desk.example.org`。
3. 配置[反向代理](../docs/cross-platform.md#向自己的设备提供-https)，将站点根路径和 WebSocket 转发到本机。保留 Host 和 Origin。微信要求的校验文件可单独在反向代理上按文件名提供。不要把整个部署目录公开。
4. 在 `Relay` 目录执行以下命令，只新增网关。服务重启后要继续使用同一网页来源，控制端才能读到原来的配对记录。

```sh
docker compose -f compose.yaml -f compose.gateway.yaml config --quiet
docker compose -f compose.yaml -f compose.gateway.yaml up -d --no-deps gateway
docker compose -f compose.yaml -f compose.gateway.yaml ps gateway
```

替换网关程序后在启动命令增加 `--force-recreate`。要单独停用网页入口，执行 `docker compose -f compose.yaml -f compose.gateway.yaml stop gateway`。这个示例仅转接指定的跨网服务。网页需要连接局域网主机时，请使用[独立网关的目标列表](../docs/cross-platform.md#在本机试用)。

## 注意事项

- 默认 `RELAY_ONLY=0`。切换为 `1` 后只使用中继候选，适合验证兜底路径。TURN 客户端使用 UDP 或 TCP，WebRTC 的媒体与数据通道保留端到端加密。此示例没有配置单独的 TURN over TLS 监听。
- 临时邀请以访问密钥登记，等待上限 305 秒。无人值守使用设备对专属的 HMAC 登记凭据，保持心跳时没有该时限。信令转发上限为 180 秒、每方向 512 KiB。一次连接有两份按 [coturn TURN REST](https://github.com/coturn/coturn/blob/master/README.turnserver) 生成的临时凭据，期限 1 小时。服务器仅将它们交给受认证的主机，控制端凭据随主机同意消息加密下发。长时间中继会话可能需重新接入。
- 登记 JSON 使用 `protocol: "foldreach/1"` 标识网络版本。新客户端和当前服务端会校验该字段，旧客户端缺少字段时仍可接入。服务端返回的 `waiting`、`heartbeat`、`paired`、`policy` 和拒绝响应都带当前版本，便于在升级不一致时区分协议故障和网络不可达。
- 单机示例默认不记录设备清单。可选的 `TURN_HOSTS` 接受逗号分隔的域名，每个节点共用独立于主机访问密钥的 TURN 密钥。启用后按 TCP 3478 探测结果轮选，节点另行部署。默认每个来源每分钟补充 600 次登记或查询额度，允许短时突发。可调 `MAX_CONNECTIONS`、`MAX_WAITING` 和 `REQUESTS_PER_MINUTE`，请为查询、接入及策略复核保留连接容量。
- 接入密钥是该服务实例的共享密钥。服务未实现多租户或防滥用计费。示例限制部分内部地址和分配数量。正式对公网开放前应根据实际网络限制出站目标、来源及带宽，更新并审核依赖，完成安全评估。当前仅建议受控试用。
- 协调端能观察会合标识、客户端地址和时序。直连对端可以获得 ICE 候选中的地址。仅与可信设备配对。

## 开启设备 ID 邀请

更新协调服务和两端客户端。网页及微信入口还需更新同源网关，在网关的 `-mesh` 允许列表中配置相同的服务域名。旧服务不识别 `hostID` 和 `joinID`，仍可使用普通配对码。开启 ID 邀请会把共享端的稳定公钥交给协调服务，知道 ID 的人可以占用一次临时邀请。请仅在双方准备好后开启，并通过可信渠道核对校验码。协调服务不提供 ID 搜索列表。

客户端可预填协调服务域名。Apple 端通过 Xcode 构建设置 `FOLDREACH_COORDINATOR` 传入，其他端在构建共享 Web 资源时使用同名环境变量。只填写裸域名，不能包含协议、端口、路径或凭据。未预填时首次连接可手工输入。控制端不需要服务密钥。请勿把共享端密钥放入安装包。

## 本地验证

在完整源码仓库的根目录运行以下命令。第一条验证等待、取消、冲突、限权和转发。第二条需要 Docker、OpenSSL 3、Xcode 和空闲的本机端口 46173、3478。

```sh
python3 -B -W error -m unittest discover -s Relay -v
scripts/test-relay.sh
FOLDREACH_ID_DIRECT=1 scripts/test-relay.sh
FOLDREACH_ID_TEST=1 FOLDREACH_WEB_TESTS=1 scripts/test-relay.sh
```

脚本生成临时 CA 和服务证书，在两个本地容器运行 Python 3.12 与 coturn。仅在测试连接内信任临时 CA，不修改系统信任配置。测试用回环地址替换服务域名，默认将 ICE 限定为中继候选。`FOLDREACH_ID_DIRECT=1` 使用普通 ICE 策略并断言实际选中直连。`FOLDREACH_ID_TEST=1` 让网页互通用例只交换设备 ID，两种模式均覆盖 Swift 和共享 Web 客户端互换主控方向。分别运行手动和无人值守用例，后者等待 29 秒覆盖完整心跳期限，再核对在线查询、双方信令、合成视频和控制数据通道。脚本退出时停止本轮容器并删除临时密钥。该验证不覆盖公网域名、真实防火墙或不同运营商网络。

控制中心另有[离线测试与故障演练](../docs/control-center.md#离线测试与故障演练)，使用独立网络命名空间和临时存储。浏览器控制台和管理页需要不同的来源与凭据。
