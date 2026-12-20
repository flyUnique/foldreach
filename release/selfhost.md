# Foldreach 0.5.2 自部署手册

适用于 `Foldreach-0.5.2-selfhost.zip`。以下命令从解压后的同名目录运行。只需在已有专网中连接两台原生客户端时，可直接按 `README.md` 使用局域网配对，无需部署服务。

本包包含协调服务、控制中心、TURN、两种 Linux 架构的离线运行镜像、六种网关程序、网页控制台、微信小程序导入工程、源码及签名脚本。客户端安装包在完整交付包中。没有预置域名、管理员密钥、TLS 私钥或正式签名。解压和检查不会绑定端口。

## 1　核验到手的文件

先用独立可信渠道取得 SHA-256，在外层目录比对下载的 ZIP。已签署的分发版本还应使用独立可信的公钥和 OpenSSH 核对相邻的 `.zip.sig`，验签命令见发布方提供的 `docs/release.md`。当前本地验证包未附正式签名。清单可以检查传输损坏，发布者身份需另行验证。使用 Linux 上的 `unzip` 或保留 Unix 执行位的工具解压到**空目录**。不要用生产目录覆盖示例，不要将任何私有材料写进包内。

收到单独的 `.zip.sha256` 时，先与可信摘要核对，再将它和自部署 ZIP 放到同一目录，在该目录运行 `sha256sum -c Foldreach-0.5.2-selfhost.zip.sha256`。收到完整交付包时，也可在解压后的完整包根目录运行 `sha256sum -c SHA256SUMS`。以下步骤进入已核验并解压的自部署目录执行。

准备 Linux amd64 或 arm64、Python 3.9 以上、支持本地 Unix 套接字的 Docker Engine 及 Compose v2。部署不需要拉取基础镜像。可选的 HTTPS 反向代理、DNS、有效证书、必要的系统环境与客户端构建工具由主机提供。私有 CA 需事先在使用方和网关建立信任。

```sh
python3 -B release/verify.py
python3 -B Relay/bundle.py --check
python3 -B Relay/images.py check
python3 -B release/preflight.py --target center --target turn --target gateway
```

前三项应全部通过。第一项核对顶层 `CONTENTS.sha256` 覆盖的文件并拒绝额外文件。第二项核对 26 份服务文件。第三项依据固定的上游镜像索引校验 Python 3.12.13 slim 和 coturn 的双架构清单、配置与数据层。最后一项仅盘点本机声明，首次运行显示四项未配置属于正常情况。

## 2　规划接入范围

以一台已隔离的 Linux 主机为例。部署前先安排防火墙、可信网络、域名及证书。替换示例中的保留地址和域名。管理端、协调端与网页控制台用途不同。

| 用途 | 示例 | 访问范围 |
| --- | --- | --- |
| 协调 | `desk.example.org`，TCP 46173 | 双端访问，原生 TLS 1.3，不能走普通 HTTP 代理 |
| TURN | `east.example.org`，TCP 和 UDP 3478、UDP 49160 至 49259 | 双端可达，若有 NAT 需相同端口转发 |
| 控制中心 | `127.0.0.1:8788` | 本机管理。跨机访问应配置专用管理网络和 `Relay/deploy/admin.nginx.conf` 中的双向 TLS |
| 网页控制台 | `127.0.0.1:8787` | 可选。用 `Relay/deploy/gateway.nginx.conf` 提供独立 HTTPS 来源和 WebSocket |
| Mac 系统屏幕共享 | 仅在被控 Mac 配置 | 不向公网转发 TCP 5900 |

模板使用主机网络。下面的 `deploy` 会实际绑定配置地址。只做离线检查时停在 `validate`。不要开放管理端、数据库、密钥目录或 Docker 接口。

## 3　导入本地镜像并准备配置

```sh
python3 -B Relay/images.py load
python3 -B Relay/doctor.py
```

自检只需已导入镜像和本机 Docker Compose。在没有外部网卡的临时容器中，使用一次性凭据检查协调组件、TURN 的 STUN 响应和本架构网关的微信入口。它不绑定主机端口，也不访问实际站点。失败时先检查完整包、Docker 权限及网关文件的可执行位。仅做文件核对时跳过导入和自检。

```sh
export FOLDREACH_OFFLINE=1
umask 077
mkdir -p "$HOME/.foldreach"
export FOLDREACH_CENTER_HOME="$HOME/.foldreach/center"
export FOLDREACH_TURN_HOME="$HOME/.foldreach/turn"
cp -n Relay/deploy/center.example.json "$HOME/.foldreach/center.json"
cp -n Relay/deploy/turn.example.json "$HOME/.foldreach/turn.json"
```

`load` 只导入当前 Docker 主机所需架构，使用 `foldreach-local/` 下按内容命名的标签。遇到同名但内容不匹配的镜像会拒绝使用。新开终端、重启后执行管理命令时重新设置上面三个环境变量。

编辑这两个 JSON 副本，保留所有键。协调配置中 `BIND` 填本机服务网卡的 IPv4，`SIGNAL_DOMAIN` 填协调域名，`TURN_HOSTS` 只填本次使用的 TURN 域名。单机双副本使用本地独占锁和 SQLite，一次只有一个活动进程。跨主机容灾请参阅 `docs/control-center.md`。TURN 配置中 `TURN_HOST` 要与前一步一致，`BIND` 填本机地址，`PUBLIC_IP` 填双方可达的映射地址。无地址转换时可以与 `BIND` 相同。

以下仅在首次部署运行。请先把命令中的 `/secure/...` 替换成拥有协调域名的证书链和对应无口令服务私钥的实际路径。生产目录若已存在，先备份并查阅升级说明，勿重复初始化。

```sh
python3 -B Relay/ops.py init "$FOLDREACH_CENTER_HOME" "$HOME/.foldreach/center.json"
install -m 600 /secure/fullchain.pem "$FOLDREACH_CENTER_HOME/tls/fullchain.pem"
install -m 600 /secure/privkey.pem "$FOLDREACH_CENTER_HOME/tls/privkey.pem"
python3 -B Relay/ops.py init "$FOLDREACH_TURN_HOME" "$HOME/.foldreach/turn.json" \
    --turn-secret-file "$FOLDREACH_CENTER_HOME/keys/turn-secret"
python3 -B release/preflight.py --target center --target turn --files --strict
python3 -B Relay/ops.py validate "$FOLDREACH_TURN_HOME"
python3 -B Relay/ops.py validate "$FOLDREACH_CENTER_HOME"
```

后续配置使用各服务目录的 `config.json`。目录 0700，密钥和私有文件 0600。`init` 本地生成随机密钥，服务之间只共享 TURN 密钥。协调服务的 `validate` 和 `deploy` 会先在断网容器里用拟部署的证书完成内存中的 TLS 握手，核对域名、有效期、服务器用途和私钥。请确保证书的 DNS 备用名称包含协调域名，并单独验证客户端信任。密钥通过受控的凭据管理工具分发，不要打印到日志、录屏或填入 URL。

## 4　启动并核对

在已获准的目标网络执行。每一步成功后再继续。

```sh
python3 -B Relay/ops.py deploy "$FOLDREACH_TURN_HOME"
python3 -B Relay/ops.py check "$FOLDREACH_TURN_HOME"
python3 -B Relay/ops.py deploy "$FOLDREACH_CENTER_HOME"
python3 -B Relay/ops.py check "$FOLDREACH_CENTER_HOME"
```

协调端应报告 TLS 与管理服务正常。网络和域名生效后检查至少一个 TURN 节点已响应。先在主机回环访问 `http://127.0.0.1:8788`，使用 `keys/admin-token` 登录。`keys/metrics-token` 专供监控。`keys/host-token` 只交给获准发起跨网共享的电脑。控制端从邀请获得地址，不需要服务密钥。

在共享端选择跨网并填入协调域名和服务访问密钥。两端核对校验码，默认仅查看。确需免逐次确认时，由共享端明确授权指定设备及方向。需要受管上限时再单独开启集中管理。断开后从已配对设备重连，再验证暂停、降权和撤销。部署检查只覆盖本机服务，跨网络可用性需要在双方知情的测试设备上分别验证直连与强制中继。临时把 `RELAY_ONLY` 改为 1 并重新部署可测试强制中继，完成后恢复原值再部署。

## 5　按需开启浏览器与微信入口

原生客户端不依赖此步骤。使用已导入的本地镜像，替换控制台来源和协调域名。确认当前用户拥有 Docker 本地访问权限。端口、协议和域名必须与实际站点完全一致。

```sh
export GATEWAY_ORIGIN=https://control.example.org:9444
export GATEWAY_MESH=desk.example.org
GATEWAY_ARCH="$(docker version --format '{{.Server.Arch}}')"
FOLDREACH_PYTHON_IMAGE="$(python3 -B Relay/images.py gateway)"
export GATEWAY_ARCH FOLDREACH_PYTHON_IMAGE
python3 -B release/preflight.py --target gateway --strict
test -x "dist/gateway/foldreach-gateway-linux-$GATEWAY_ARCH"
```

以下两种方式选一种。在同一终端执行，若切换终端，请先重做本节开头的配置。轮换证书或更新网关时，在维护窗口将 `--force-recreate` 加到启动命令。

**使用镜像内已受信任的公开证书**

```sh
docker compose --env-file /dev/null -p foldreach-web -f Relay/compose.gateway.yaml config --quiet
docker compose --env-file /dev/null -p foldreach-web -f Relay/compose.gateway.yaml up -d --pull never
```

**使用自有 CA**

先独立核对 CA 的公开证书，选择专用的 PEM 格式 `.crt` 或 `.pem` 文件，允许容器用户读取，例如 0644。请勿使用私钥、身份密钥库或整个证书目录。这份配置只让该网关信任文件中的协调服务根证书，浏览器和原生客户端的信任由各自系统管理。

```sh
export GATEWAY_CA_FILE=/secure/coordinator-ca.crt
python3 -B release/preflight.py --target gateway --files --strict
docker compose --env-file /dev/null -p foldreach-web -f Relay/compose.gateway.yaml \
    -f Relay/deploy/compose.gateway-ca.yaml config --quiet
docker compose --env-file /dev/null -p foldreach-web -f Relay/compose.gateway.yaml \
    -f Relay/deploy/compose.gateway-ca.yaml up -d --pull never
```

使用主机现有的 Nginx 或等效代理。`Relay/deploy/gateway.nginx.conf` 默认只在回环 9444 监听。先为控制台域名设置正确证书、访问来源与实际接口，检查配置后再加载。保留 Host、Origin 和 WebSocket Upgrade。网关进程只访问配置的协调域名，不接受任意转发目标。微信入口还需要有权限的 AppID、校验过的 HTTPS 业务域名及微信内核实测。详见 `docs/cross-platform.md`。

## 6　备份与停止

```sh
umask 077
mkdir -p "$HOME/.foldreach/backups"
archive="$HOME/.foldreach/backups/center-$(date -u +%Y%m%dT%H%M%SZ).sqlite3"
python3 -B Relay/ops.py backup "$FOLDREACH_CENTER_HOME" "$archive"
python3 -B Relay/ops.py verify "$archive"
```

数据库和密钥、证书应分开安全保管。恢复必须在新服务目录进行。恢复后设备对默认禁止接入，逐项核对本机授权和后续撤权记录再解除限制。`docs/control-center.md` 说明了双节点 TURN、同机切换、管理员证书、审计和故障恢复。

仅在计划停服时执行，保留私有目录和数据。只启动了原生服务时跳过第一条。关闭协调服务不能保证已建立的未受管直连会话立即断开，紧急撤权请在共享端停止并暂停无人值守。

```sh
docker compose --env-file /dev/null -p foldreach-web -f Relay/compose.gateway.yaml down
python3 -B Relay/ops.py stop "$FOLDREACH_CENTER_HOME"
python3 -B Relay/ops.py stop "$FOLDREACH_TURN_HOME"
```

## 客户端和签名

把包内的 `Foldreach-0.5.2-source.zip` 解压到运行目录之外。进入新的源码根目录，先执行 `python3 -B release/verify.py`，再查阅 `docs/release.md`。`python3 -B release/preflight.py` 汇总签名、更新与部署材料，默认不读取密钥、不上传也不签名。桌面更新源默认关闭。`release/delivery.py` 用于独立签名机签署交付 ZIP，以及在有可信脚本和公钥时校验已有签名。构建客户端需要单独安装相应 SDK 和依赖。`docs/acceptance-0.5.md` 列出实测与仍需真机确认的范围。
