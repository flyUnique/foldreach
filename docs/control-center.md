# Foldreach 自建控制中心

共享端可以把指定设备的**跨网无人值守授权**交给协调服务集中限制。管理员能为设备和设备对命名、分组、限制为仅查看或禁止接入，也能检查连接容量、中继节点和操作记录。控制中心不持有设备私钥，不提供远程桌面入口。

普通邀请、局域网和未勾选集中管理的授权继续使用原有流程。只需要原有服务时，使用[单机部署说明](../Relay/README.md)即可。

![合成设备的私有管理页，列出三个可接入设备对、一个离线设备对和一个禁止接入的设备对](../Relay/qa/overview.png)

*图中名称、标识和在线状态来自隔离测试。*

## 共享端如何选择

1. 先部署下方服务，确认管理页和协调 TLS 入口可用。在共享电脑上打开「已配对设备」，选择控制端，管理无人值守授权并使用跨网地址。
2. Mac 勾选「使用集中管理限制无人值守访问」。Windows 或 Linux 勾选「交由协调服务集中管理」。保存后，共享端为这条授权提供双方公钥的 SHA-256 摘要及共享端平台。换方向要在另一台共享电脑上单独设置。
3. 用管理密钥登录控制中心，在「设备对」里核对共享端和访问端，展开「核对设备标识」查看完整摘要。名称和分组只用于识别与筛选。修改上限时勾选确认并保存。多个页面同时修改时，旧页面会提示重新核对。
4. 「设备」中的上限同时约束该设备作为共享端和访问端的所有受管设备对。「设备对」只限制一个方向。两端设备与设备对的三项限制取最严格值。

| 选择 | 效果 |
| --- | --- |
| 遵循本机授权 | 仍需满足控制端请求、共享端实际授权、系统许可和活动会话等条件。不会自动获得控制或锁屏连接权限 |
| 仅查看 | 请求控制最多得到查看。现有控制会话在下次复核时结束，需要以有效权限重新接入 |
| 禁止接入 | 关闭对应的等待和信令，拒绝新登记及后续策略复核。活动桌面在共享端下一次复核失败时停止 |

协调服务只看得到信令和复核请求。**禁止接入不等于从本机设备簿删除授权。** 丢失设备时，还应立即在每台共享电脑上暂停或撤销对应授权。管理员不能限制另外发起的手动邀请、局域网授权或被共享端明确取消集中管理后的登记。已有未受管设备不会自动纳入管理。

「可接入」表示主机仍在等待匹配。「信令中」表示已匹配，端点可能还在验证身份。「近期复核」表示最近 20 秒收到了有效策略查询。控制中心无法从这些状态确认用户是否正在操作桌面。设备页也不会把仅作为访问端出现的设备推断为在线。

## 部署结构

建议在受控的 Linux 主机上使用普通服务账户、Python 3.9 或更新版本、Docker Compose 和专用域名。管理脚本只操作本机 Unix 套接字对应的 Docker 引擎。能操作该引擎的人员也有权读取挂载进容器的文件，应限制该权限。

| 入口 | 绑定与访问范围 |
| --- | --- |
| 协调服务 | 配置的本机 IPv4 上的 TCP 46173，TLS 1.3，使用客户端信任且匹配协调域名的证书 |
| 私有控制中心 | 仅 `127.0.0.1:8788`，可改端口。使用本机浏览器、可信管理隧道或独立的私有 HTTPS 代理 |
| 各 TURN 节点 | TCP 和 UDP 3478，UDP 49160–49259。每台机器使用独立的域名、可达地址和防火墙规则 |
| 可选浏览器接入 | [同源网关](cross-platform.md#浏览器与微信共用网关) 使用自己的来源，和管理站点分开部署 |

示例域名及 `192.0.2.0/24` 地址是占位值。先把服务限制在已批准的来源与测试网络内，按需配置出口策略和带宽。不要转发 TCP 5900、管理端口、Docker 接口或数据库目录。协调入口使用原始 TLS TCP，HTTP 反向代理只用于管理页面与独立网页网关。

### 自部署包只读预检

在解包后的顶层目录执行，保留 `Relay/`、`release/`、`docs/` 和 `dist/gateway/` 的相对位置。先通过可信渠道核对 ZIP 的 SHA-256，使用保留可执行权限的工具解压到空目录，再执行 `python3 -B release/verify.py` 检查整个目录。以下第一条检查 `Relay/runtime.sha256` 和 26 个公开运行文件，遇到缺失、改动、软链接或额外文件会停止。它不启动服务，也不读取部署目录。这个本地清单只能发现文件差异，不能代替独立可信签名。

```sh
python3 -B Relay/bundle.py --check
python3 -B release/preflight.py --target center --target turn
```

第二条只列出本机的部署声明。首次安装显示缺少路径是正常现象。后续按下文设置 `FOLDREACH_CENTER_HOME` 和 `FOLDREACH_TURN_HOME`，准备好对应材料后，可分别在本机运行以下检查。它只检查元数据和权限，未核对密钥值、证书链或网络。实际 `ops.py validate` 会在本机读取配置和密钥，检查格式、证书与私钥匹配，并运行 Compose 配置检查。

```sh
python3 -B release/preflight.py --target center --files --strict
python3 -B release/preflight.py --target turn --files --strict
```

每台机器只需预检它承载的角色。服务目录放在解包目录之外，生产配置不要写入包内模板。源码维护者可从仓库根目录用 `python3 -B Relay/bundle.py --output "$stage/Relay"` 导出至新的或空的子目录。`stage` 指向独立的打包工作目录。工具仅复制列出的公开文件，未包含测试程序或部署材料。

### 准备镜像和目录

以下命令在解压后的包根目录执行，各机器保留同一版本的 `Relay/`。完整自部署包的 `runtime/` 已含 Linux amd64、arm64 两种架构的镜像索引、配置和数据层。先校验所有架构，再导入主机所需架构，已有同名标签的内容不一致时停止。导入不启动服务。

```sh
python3 -B Relay/images.py check
python3 -B Relay/images.py load
python3 -B Relay/doctor.py
export FOLDREACH_OFFLINE=1
```

完整包内的 `doctor.py` 会先核对所有文件及已导入的本机镜像。在没有外部网络的临时容器中导入协调组件，向随包的 coturn 发送本机 STUN 请求，用匹配当前架构的网关打开微信入口。使用一次性密钥并在结束时清理。此步骤用于确认安装环境，不访问实际网络、域名、证书或服务目录。

每次打开终端都应重新设置 `FOLDREACH_OFFLINE=1`。本地镜像别名按配置摘要生成，部署前会复核平台、各层与配置摘要。请保留整个运行目录，以供后续验证、重建和切换。部署和检查使用本地 Docker，禁用自动拉取。网页网关的独立 Compose 操作见包根目录 `START-HERE.md`。

如果协调域名使用私有 CA，可按 `START-HERE.md` 叠加 [Compose 配置](../Relay/deploy/compose.gateway-ca.yaml)。用 `GATEWAY_CA_FILE` 指向只含受信根证书的本机绝对路径。容器只读挂载该文件，使用 [Go 证书信任设置](https://pkg.go.dev/crypto/x509#SystemCertPool) 限定根证书来源。网关仍核对协调域名。配置只对这个网关生效。客户端、反向代理和管理端的信任须独立配置。

**从源码目录自行准备镜像**时，可在允许联网的准备机使用以下固定摘要并按需导出。此路径直接使用上游镜像引用，运行管理脚本时不设置 `FOLDREACH_OFFLINE`。协调主机需要 Python 镜像，每台中继主机使用 coturn 镜像。

```sh
docker pull python:3.12.13-slim@sha256:229a2c5bfa27522db7815ea81f9bed70af17ccb9de9fc7ad142b1877b5830d36
docker pull coturn/coturn@sha256:a00afb5b4890de4df22bbe70379c6b316685dffee297d53cac1271dcb91fab93
```

每台主机使用独立的本地私有目录。用同一服务账户创建和维护，目录权限 0700，私有文件 0600。避免网络文件系统、软链接和共享账户。使用 `init` 创建新目录，已有目录会保留。后续修改实际目录里的 `config.json`。模板中没有凭据。

### 初始化协调主机

```sh
umask 077
mkdir -p "$HOME/.foldreach"
export FOLDREACH_CENTER_HOME="$HOME/.foldreach/center"
cp -n Relay/deploy/center.example.json "$HOME/.foldreach/center.json"
vi "$HOME/.foldreach/center.json"
python3 -B Relay/ops.py init "$FOLDREACH_CENTER_HOME" "$HOME/.foldreach/center.json"
```

先在[协调配置模板](../Relay/deploy/center.example.json)的副本填写 `BIND`、`SIGNAL_DOMAIN` 和 `TURN_HOSTS`。单节点只写一个域名，多节点用逗号连接，最多 16 个。为私有管理 HTTPS 填写 `ADMIN_ORIGIN`，只在本机访问则保留空字符串。将证书链和未加口令的服务私钥作为实际文件放入 `tls/fullchain.pem`、`tls/privkey.pem`，保留私有权限。证书申请和续期由部署者负责。

`init` 为协调服务生成四份独立的随机密钥，每份为 32 字节的小写十六进制编码。用受控的凭据管理工具读取和分发对应文件，避免在终端回显、命令行参数、URL、日志、工单或截图中暴露值。

| 协调主机文件 | 使用方 |
| --- | --- |
| `keys/host-token` | 获准发起跨网共享的电脑。按原有流程派生设备对的登记凭据 |
| `keys/turn-secret` | 协调服务和同一池的全部 coturn 节点。仅向节点分发这一份 |
| `keys/admin-token` | 有权设置访问上限的管理员 |
| `keys/metrics-token` | 只能读取 `/metrics` 的采集方 |

部署模板通过只读文件传入密钥，生成的 TURN 运行配置只写入容器的临时内存文件系统。共享端及访问端获得的 TURN 账号按连接临时签发。控制中心数据库不保存上述密钥、房间名、登记凭据、原始公钥、配对码、SDP、桌面或输入内容。管理员自填的名称与分组会落盘，不要在其中写入敏感内容。

### 部署一台或多台 TURN

在每台中继主机执行。将协调主机的 `turn-secret` 通过可信渠道放到例子中的私有输入文件，设置 0600。分别编辑[节点模板](../Relay/deploy/turn.example.json)的副本，每台填写自己的 `TURN_HOST`、`BIND` 和 `PUBLIC_IP`。公网地址直接在网卡上时后两项相同。存在地址转换时，`BIND` 是本机地址，`PUBLIC_IP` 是外部地址，示例要求等端口映射并允许对应中继端口范围。确认网络设备实际支持该路径。

```sh
umask 077
mkdir -p "$HOME/.foldreach"
export FOLDREACH_TURN_HOME="$HOME/.foldreach/turn"
cp -n Relay/deploy/turn.example.json "$HOME/.foldreach/turn.json"
vi "$HOME/.foldreach/turn.json"
python3 -B Relay/ops.py init "$FOLDREACH_TURN_HOME" "$HOME/.foldreach/turn.json" \
    --turn-secret-file "$HOME/.foldreach/turn-secret"
python3 -B Relay/ops.py validate "$FOLDREACH_TURN_HOME"
python3 -B Relay/ops.py deploy "$FOLDREACH_TURN_HOME"
python3 -B Relay/ops.py check "$FOLDREACH_TURN_HOME"
```

同一台机器部署不同节点时，各节点需要互不冲突的监听地址和不同服务目录。部署后按密钥管理要求处理临时输入副本。TURN 只挂载所需密钥和配置，运行时使用只读根文件系统并保留固定镜像启动所需的 `NET_BIND_SERVICE`。正式配置禁止回环、部分私有地址及多播作为转发目标，需按实际网络补充限制。

### 启动与检查控制中心

```sh
python3 -B Relay/ops.py validate "$FOLDREACH_CENTER_HOME"
python3 -B Relay/ops.py deploy "$FOLDREACH_CENTER_HOME"
python3 -B Relay/ops.py check "$FOLDREACH_CENTER_HOME"
```

`validate` 检查参数、密钥、权限、TLS 文件和 Compose 配置。`validate` 和 `deploy` 在改变协调实例前，使用同版本的离线 Python 镜像在无网络容器内进行 [TLS 内存握手](https://docs.python.org/3.12/library/ssl.html#ssl.SSLContext.wrap_bio)。检查服务器用途、有效期、域名与私钥匹配，验证域名使用 DNS 备用名称，不回退到仅含通用名称的证书。此检查只将提供的证书作为本地信任依据。通过后，`deploy` 才创建或重建该目录对应的服务，可能中断信令。`check` 核对运行副本数、当前部署的证书和域名、TLS 1.3、就绪状态与管理接口，并汇总已探测到的节点。它只核对部署证书，不验证外部客户端的系统信任链。TURN 节点的 `check` 只做本机 TCP STUN 探测。上线前还需在不同授权网络上实际验证直连和强制中继。

保留默认管理地址时，打开 [http://127.0.0.1:8788](http://127.0.0.1:8788) 并使用独立管理密钥。设置了 `ADMIN_ORIGIN` 时访问对应 HTTPS 站点。管理页在内存中持有密钥，刷新和退出后重新输入。请使用可信浏览器并关闭密码保存。查看「运行状态」确认容量与 TURN 探测结果。没有受管设备时先完成共享端的选择。

### 维护与停服

以下命令分别在对应机器执行，停止当前服务并保留目录和数据。只在计划停服时使用。

```sh
python3 -B Relay/ops.py stop "$FOLDREACH_CENTER_HOME"
python3 -B Relay/ops.py stop "$FOLDREACH_TURN_HOME"
```

更新版本、证书或密钥后先重新验证，再在维护窗口部署。主机访问密钥轮换后按[登记凭据更新说明](../Relay/README.md#02-无人值守与升级)逐台更新。TURN 密钥需在同池所有节点和协调服务协调轮换，原临时账号会受影响。

## 管理 HTTPS 与监控

需要通过专用管理网络访问时，使用独立域名和[私有 Nginx 模板](../Relay/deploy/admin.nginx.conf)。示例只在回环 `9443` 监听 HTTPS，开启 TLS 1.3 和客户端证书验证。配置站点证书、私钥及管理员客户端证书的签发 CA，替换域名，必要时把监听地址改为专用管理接口并限制防火墙来源。只授予指定操作人员客户端证书，按组织要求管理吊销与轮换。管理站点与浏览器远程桌面站点不要共享来源。

将协调主机 `config.json` 的 `ADMIN_ORIGIN` 设置为用户实际访问的 HTTPS 来源，例如 `https://admin.example.org:9443`，不含路径和末尾斜杠。代理保留原始 Host、Origin 和 Authorization，超时大于 12 秒。变更后重新部署协调服务，检查 Nginx 配置，再按现有运维流程加载站点。此时用原生 HTTP 工具探测回环入口也必须提供正确的 Host。受信任的本机进程可直接访问回环接口，仍需出示相应密钥。

| 方法和路径 | 认证 | 功能 |
| --- | --- | --- |
| `GET /healthz` | 无 | 管理 HTTP 循环可响应 |
| `GET /readyz` | 无 | 策略存储可读。强制中继且全部节点探测失败时返回 503 |
| `GET /metrics` | 监控或管理密钥 | Prometheus 文本，包含连接、等待、匹配、限流、认证失败、策略复核计数和每个节点的探测与分配次数 |
| `GET /api/status` | 管理密钥 | 返回 `devices`、`grants`、最近 `events`、`service`、服务器当前 Unix 秒和 `version`。再次提交 `X-Wait-Version` 请求头后等待变化或至多 12 秒再返回快照 |
| `PATCH /api/devices/{id}` | 管理密钥 | 更新设备名称、分组及上限 |
| `PATCH /api/grants/{id}` | 管理密钥 | 更新单方向设备对的名称、分组及上限 |

用 `Authorization` 请求头的 Bearer 方案传递密钥，不支持查询参数或 Cookie 登录。启用 mTLS 后通过 HTTPS 代理访问时还需要客户端证书。管理页和静态资源不含设备信息。接口校验精确 Host，有 Origin 时必须与配置来源一致。管理监听最多同时处理 32 个请求，其中最多 16 个长轮询。管理接口共用每分钟 600 次的令牌桶。代理上不要开启请求头或请求正文日志。

编辑请求使用 `application/json`，最多 2048 字节。以下示例中的 `revision` 必须来自对应记录的最新快照。名称最多 64 个字符，分组最多 32 个，未提交的字段保留原值。`cap` 接受 `control`、`view` 和 `blocked`。`effective` 由服务计算。认证失败、来源不符、版本冲突、限流、服务不可用分别返回 401、403、409、429、503。冲突时重新读取记录并由操作人核对。请求超时后先确认结果再决定是否重试。

```json
{"revision":3,"label":"设计工作站","group":"设计","cap":"view"}
```

设备 ID 为公钥 SHA-256 的 64 位小写十六进制字符串。设备对 ID 取 `SHA256("foldreach/managed/v1/" + room)` 的小写十六进制编码。它用于后台查找。两类 ID 都不能代替登记或身份验证。数据库处于专用本地目录，采用 SQLite 格式 1。遇到空文件、损坏、未知版本或已初始化后主数据库缺失时停止打开，保留原件。名称、分组和限制长期保留。操作记录只含时间、事件类型、目标摘要及相关权限上限。单个管理密钥无法区分多名操作人员，也没有不可篡改的审计承诺。

### 容量和关注指标

| 协调模板参数 | 默认值 | 说明 |
| --- | --- | --- |
| `MAX_CONNECTIONS`、`MAX_WAITING` | 256、192 | 所有协调连接上限与等待登记上限。为配对、查询和策略复核保留余量 |
| `REQUESTS_PER_MINUTE` | 600 | 每个来源地址补充的请求额度，可突发至桶容量。地址仅在进程内有界保存。同一网关或 NAT 下的设备共用额度 |
| `MAX_GRANTS` | 2000 | 持久化的受管设备对上限，满额拒绝新设备对，保留原记录和限制 |
| `AUDIT_DAYS`、`AUDIT_LIMIT` | 30、5000 | 只保留同时满足时间与数量限制的记录。新增事件和每小时维护时清理过期数据 |
| `DEFAULT_CAP` | `control` | 仅决定新受管设备对的额外上限。设为 `view` 可统一从仅查看开始，设为 `blocked` 可先由管理员复核 |
| `RELAY_ONLY` | 0 | 设为 1 后强制客户端仅使用 TURN |
| `TURN_PROBE_INTERVAL` | 30 秒 | 并发检查各节点 TCP 3478 的 STUN 响应，核对事务标识，单次上限 3 秒 |
| `REPLICAS` | 2 | 允许 1 或 2 个同机进程，只有一个持有本地独占锁并监听 |
| `NETWORK` | `host` | 示例用于 Linux 宿主机。隔离演练使用指定容器的内部网络命名空间 |

建议监测 `/readyz`、`foldreach_connections`、`foldreach_waiting`、`foldreach_limited_total`、`foldreach_managed_denied_total` 和 `foldreach_turn_reachable`。节点值 1 表示已响应、0 表示探测失败、−1 表示尚未探测。`foldreach_turn_selections_total` 统计临时账号分配次数，无法判定最终媒体路径。累计指标在进程接管或重启后重置。服务采用内存限流，不能替代入口防火墙、TLS 握手保护、网络带宽限制或操作人员身份管理。

## 网络选择与故障切换

**同一协调入口可以配置多台 TURN。** 每次匹配给双方选择同一个节点，正常时在可达节点中轮转，单个节点探测失败后跳过它，恢复后重新参与。全部 TCP 探测失败时仍会轮转尝试原列表，部分环境可能只允许 UDP。强制中继标记始终保持。健康探测未验证公网 UDP、运营商路径、证书更新或 TURN 配额。已建立的媒体不自动迁移，实际路径失效后需重新接入。

**一个设备对必须到达同一个活动协调实例。** 等待中的 TLS 流只存在于所属进程。模板中的主备使用同机本地 `flock`，备用进程每 0.5 秒重试获取独占锁。活动进程退出或崩溃后，接管进程重新打开同一数据库和监听地址。等待连接及信令交换需要重来。网页管理会重新同步，受管活动会话若在复核时遇到不可用会停止。主进程卡住但仍持有锁时，需要运维人员先确认状态再处置。健康检查描述当前服务入口，不能证明备用进程在另一台机器上可用。

计划内切换会验证两份运行实例及当前主实例，再停止主实例、核对备用接管并重启原实例。请先安排维护窗口。命令只适用于本机双副本部署。

```sh
python3 -B Relay/ops.py switch "$FOLDREACH_CENTER_HOME"
python3 -B Relay/ops.py check "$FOLDREACH_CENTER_HOME"
```

**跨主机恢复需要额外的入口和存储运维。** 此实现不复制跨机状态，不提供跨地域一致性、自动异地选主或按实时延迟就近调度。不要把 SQLite 放在多机共享盘，不要把同一协调域名轮询到互不共享等待连接的独立主机。可以按区域部署不同协调域名和独立 TURN 池，确保每个设备对的两端配置相同区域入口。另一个方案是对同一协调域名使用只指向单一活动站点的四层入口，灾备切换由部署者隔离原站点并变更路由。切换站点期间须考虑 DNS 缓存、证书、旧连接和未备份的撤销记录。

### 在线备份与异机恢复

使用 SQLite 在线备份接口复制一致快照，保存在受限目录，不覆盖已有文件。`verify` 只读检查版本、表、完整性和外键，无法认证备份来源或判断是否最新。备份包含可关联的设备摘要和管理记录，请使用加密的可信备份介质，并对备份本身单独执行保留和删除策略。

```sh
umask 077
mkdir -p "$HOME/.foldreach/backups"
archive="$HOME/.foldreach/backups/center-$(date -u +%Y%m%dT%H%M%SZ).sqlite3"
python3 -B Relay/ops.py backup "$FOLDREACH_CENTER_HOME" "$archive"
python3 -B Relay/ops.py verify "$archive"
```

恢复时先隔离故障站点，确认它不能继续接受登记。在备用机器准备同版本程序、可信备份和适用于新机器的配置。`archive` 指向已安全传入的备份。只在新的安装目录恢复。禁止以空数据库直接替换原服务。

```sh
umask 077
export FOLDREACH_CENTER_HOME="$HOME/.foldreach/recovered"
python3 -B Relay/ops.py init "$FOLDREACH_CENTER_HOME" "$HOME/.foldreach/center.json"
python3 -B Relay/ops.py verify "$archive"
python3 -B Relay/ops.py restore "$FOLDREACH_CENTER_HOME" "$archive"
```

`restore` 会把备份中每个设备对的上限改为 `blocked` 并增加版本号，同时把此安装的 `DEFAULT_CAP` 设为 `blocked`。原设备层面的限制仍保留。原备份文件保持不变。该流程也防止备份之后新增、后又撤销的设备对在恢复时直接重新接入。

数据库备份不含服务密钥和证书。部署前从可信密钥存储恢复匹配的 `host-token` 与 `turn-secret`，或完成全套轮换。安装新站点的协调证书和私钥，安全更新管理员和监控方凭据。按上方 `validate`、`deploy`、`check` 顺序在受控路由内验证，再切换入口。逐台核对共享端本机授权、原记录与备份之后的撤销操作，确认后只解除对应设备对的限制。新登记仍会保持禁止，直到管理员逐项批准或在完成核对后调整默认值并重新部署。恢复时间和可接受的数据损失取决于部署者的备份周期及实际路由，当前没有自动跨机切流。

## 客户端协议

保留原有 TLS 1.3 和大端长度帧，协调请求正文最多 1024 字节。手动邀请、未受管 `online`、`presence` 和控制端 `join` 保持原格式。管理信息只由共享端在受管的跨网无人值守登记和复核时提交。

| 请求 | 必填字段 | 成功响应 |
| --- | --- | --- |
| `online` | 原有 `room`、`token`，增加 `managed: true`、`hostID`、`viewerID`、`platform` | 等待时返回 `status=waiting` 和 `managed=true`。匹配时共享端原有 `paired` 响应再携带 `managed=true` 和 `access=control` 或 `view` |
| `policy` | 新建 TLS 连接，沿用该设备对的 `room`、`token` 和完全相同的管理信息 | 返回 `status=policy`、`managed=true`、`access=control` 或 `view`，随后关闭短连接 |

`platform` 仅接受 `macos`、`windows` 或 `linux`。两端 ID 必须是不同的 64 位小写十六进制摘要。`token` 沿用[原设备对登记凭据](architecture.md#发现登记与寿命)，新查策略的请求无法创建登记。首次受管登记绑定设备对、方向和共享平台。摘要来自已持有该方向登记凭据的共享端，不能代替端点公钥身份验证。控制端 `join` 仍提交主机摘要及相应的设备对名称，服务在匹配前复核上限。控制端只收到原来的 `paired`。主机在本地授权通过后才加密下发临时 TURN 凭据。

缺少管理能力、绑定不符、受限或无有效登记时返回 `status=unavailable` 或关闭连接。共享端要求等待、匹配和策略响应都明确确认管理状态，不能因旧服务忽略扩展字段而回退。受管活动会话约每 8 秒复核一次，失效、超时或上限已不能容纳当前权限时终止。管理员保存操作和当前桌面实际停止之间存在复核及网络延迟。

只运行 `server.py` 时默认关闭管理。直接运行受管协调服务需要同时部署 `admin.py`、`center.py`、`panel/`，设置 `CONTROL_CENTER=1`、`STATE_DIR` 和独立的 `ADMIN_TOKEN_FILE`，以及原有服务域名、TLS 和密钥参数。默认管理端口 8788。启用本机备用等待需 `CONTROL_STANDBY=1`。完整设置以[协调容器配置](../Relay/deploy/compose.center.yaml)和[中继容器配置](../Relay/deploy/compose.turn.yaml)为准。

## 离线测试与故障演练

以下维护者测试在完整源码仓库根目录执行。自部署包另附独立的源码 ZIP，需解压至运行目录之外。浏览器检查复用 `web` 中已安装的 Playwright 和本机 Chrome。两个容器脚本需要 OpenSSL、Docker 以及预先缓存的固定镜像。运维演练另需 `nginx:1.28.0-alpine@sha256:30f1c0d78e0ad60901648be663a710bdadf19e4c10ac6782c235200619158284`。脚本不拉取镜像，不修改系统信任，不读取正式部署文件，不绑定宿主机的业务端口。

```sh
python3 -B -W error -m unittest discover -s Relay -v
Relay/test-center.sh
Relay/test-ops.sh
node Relay/qa/panel.mjs
```

2026-12-17 本机使用临时目录、合成身份和独立容器命名空间验证了以下范围。

- Python 回环测试覆盖原协议、受管凭据绑定、权限合并、失效登记、等待和转发的关闭、限流、容量、HTTP 认证与冲突、备份保护及未知格式保留。
- `test-center.sh` 验证真实 TLS 1.3、主进程被终止及正常停机后的接管、重启后的策略保持、撤销和关闭管理时的原协议。用同一组临时证书和登记凭据从本版的普通模式切换到受管模式，复核已有设备对仍可按原协议连接，主动选择管理之前不进入清单。未使用历史发行版二进制。
- `test-ops.sh` 首先导出并核对干净的子包，预检两种服务的临时材料。测试证书私钥匹配时，仍拒绝错误域名、仅客户端用途及过期证书。过期样例需 OpenSSL 支持 `-not_after`。替换成错误域名后部署被拒绝，两个运行中的协调容器均未被替换。整套演练由导出的 CLI 部署两个协调副本、两台 coturn 和私有 Nginx。检查容器元数据和启动输出不包含本次生成的密钥值，验证客户端证书与独立 Bearer 密钥、受管策略、UDP 和 TCP 的实际 TURN 分配及释放。停止一个节点后只给新匹配分配存活节点，恢复后再次使用两台节点。另以带设备对的在线备份部署新的隔离实例，先观察拒绝，再明确解除为仅查看。
- 管理页在实际 Chrome 中检查空清单、实时更新、筛选、访问上限、并发修改、名称转义、审计、深色窄屏大字、退出和刷新。演练中曾发现固定 coturn 镜像启动权限不足和共享网络环境下两个副本主机名相同的问题。模板保留所需文件能力，切换时再区分进程命名空间。修正后完整演练通过。
- 在已解压的离线包中，用随包的两份网关 Compose 配置测试错误 CA 拒绝和正确 CA 接入，通过同一私有 Nginx 分别测试管理 mTLS 和控制台 HTTPS，验证微信入口、WebSocket 升级、转发到真实协调服务的在线查询及错误来源拒绝。测试网络和生产站点隔离，未加载宿主机 Nginx 配置。
- 实际 TURN 分配只能证明本轮测试网络上的凭据和端口可用。合成 WebRTC 媒体与输入的直连、强制中继验证另见[跨端验收](acceptance-0.5.md)及[中继测试](../Relay/README.md#本地验证)。本轮控制中心演练未进行公网部署、异地真实故障切换、运营商网络测试或真实桌面控制。
