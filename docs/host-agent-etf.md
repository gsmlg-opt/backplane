# Host Agent 私有 Channel 协议

方案依据为 Agent Note `c5ea5e76-b7d2-4e52-8ac6-9bc536f756bb` 第 1 版。Backplane 的实施基线是 main 的 `56bdd023`，客户端基线是 main 的 `d6bc3fba`（Hex 0.9.2），Phoenix 为 1.8.17。

## 建连与协商

**JSON 兼容已弃用。** 下表描述 1.10.x 的双格式实现。自 Backplane 1.11.0 起，Host Agent 私有 WebSocket 将只使用 `etf_v1`，移除 `json_v2`（`vsn=2.0.0`）。请在升级网关前将现有 agent 切换到 ETF 并验证重连。[Host Agent 部署说明](deploy/host_agent.md)

独立 agent 通过原地址 `/host-agent/socket/websocket` 和原 host token 建连。握手中的 `vsn` 决定 Phoenix serializer。建连后，join 才能协商 Host API 和 bundle 的业务表示。

| Agent 配置 | 握手 vsn | 帧和业务版本 |
| --- | --- | --- |
| 旧文件省略 wire_format，或显式 json_v2 | 2.0.0 | JSON 文本，原有 Host API 和 bundle v1 |
| etf_v1，双格式服务端 | 3.0.0 | ETF binary，各业务按双方支持的版本选择 |
| etf_v1，旧服务端 | 3.0.0 | 握手拒绝，Worker 按已有退避重试。运维可显式切回 JSON |

3.0.0 是这个私有 socket 的选择值。一次连接只有一种编码。ETF join 在 `host_api.versions` 和 `skill_bundle.versions` 声明有序版本，保留 Host API 的旧 `protocol` 字段。双方用 join reply 的 `selected` 建立当前 channel 的业务状态。缺少新字段的对端按 v1 处理。

## 消息与原始字节

每条 binary message 承载以下未压缩的 ETF term。

```elixir
{"bph", 1, join_ref, ref, topic, event, payload}
```

两个 ref 各允许 nil 或最多 128 字节的 UTF-8 文本。topic 上限为 512 字节，event 为 128 字节。reply 的 event 为 `phx_reply`，payload 带字符串 `status` 和 `response`。广播的两个 ref 均为 nil。WebSocket 控制帧由传输层消费。

Host API v2 请求的 `body`、带 `protocol=host_api.v2` 的响应 chunk 的 `data`，以及成功 bundle v2 回复的 `response.result.data` 承载原始字节。业务版本决定字段解释，因此合法 Base64 文本也能作为原始字节往返。v1 继续在边界编解码 Base64。Host API 请求仍受 inventory、revision 和 host token 约束，消费者处理当前 frame 后才确认，断线取消 pending 请求。bundle 完成 checksum 校验后才安装。

## 配置与回滚

```toml
[agent]
wire_format = "etf_v1"
```

先部署支持两种格式的服务端，再逐台迁移配置并受控重连。回滚时先把 agent 改为 `json_v2` 并重连，然后才能撤回双格式服务端。Memory 和 Diagnostics 从原 spool 继续按业务 receipt 确认。HTTP 调用沿用原请求的 channel 归属和取消语义。

## 依赖

Backplane 从 Hex 依赖 `phoenix_socket_client ~> 0.10.0`，锁定 0.10.0。上游 tag 对应 `8d5ce08295e8358721001ed2b42b12e1c84cde49`。Hex 和 GitHub 发布资产的 SHA-256 均为 `46d79bdf42dad269703d9017cf39afbd782e9ef4a9d0854d9bf27414f0007a91`，包内 32 个文件逐一与该提交匹配。[Hex 包](https://hex.pm/packages/phoenix_socket_client/0.10.0) · [发布运行](https://github.com/gsmlg-dev/phoenix_socket_client/actions/runs/48722468844) · [Codec API](https://hexdocs.pm/phoenix_socket_client/0.10.0/Phoenix.SocketClient.Codec.html)

上游发布测试还发现并修复了部分遥测配置丢失默认过滤条件，以及消息处理进程退出后注册表短暂返回旧 PID 的问题。新的回归覆盖旧 PID、已启动的替代进程，以及入队结果不确定时禁止重发。Backplane 通过正式包直接使用 codec，依赖声明和运行实现均已移除本地覆盖逻辑。[上游 #114](https://github.com/gsmlg-dev/phoenix_socket_client/issues/114)

## 实现位置与失败行为

| 位置 | 职责与调用约定 |
| --- | --- |
| phoenix_socket_client 的 `Codec`、`MessageProcessor`、`Socket` 和 WebSocket adapter | 每条连接持有一个 codec 及其选项。通用回调将 `Message` 编码为 `{:text, bytes}` 或 `{:binary, bytes}`，接收时按 opcode 解码。默认 JSON 使用原有 serializer 和 json_library。发送 binary 使用 HTTP.WebSocket 的 ArrayBuffer。直接调用和批处理共用相同的 codec。 |
| `apps/backplane_host_protocol` | 纯 OTP 协议、能力协商、完整 envelope 计量、已知 DTO 转换和受限解码。无常驻服务或应用依赖。 |
| `apps/backplane_api` | 只在 host-agent socket 登记两个 serializer。HostETFSerializer 转换 Phoenix Message、Reply 和 fastlane Broadcast。HostAgentChannel 在鉴权后将业务版本存入当前 socket assigns。 |
| `apps/backplane_host_agent` | Config 同时选择 vsn 与 codec，Connector 校验 join，Worker 按 channel 身份持有能力和服务状态。现有 TOML/YAML 文件可显式切换，两种新模板和 Admin 的 Setup Example 均包含 ETF 选择。 |
| `backplane_system`、`backplane_llama`、`backplane_skills` 与 agent 业务模块 | Transport 保存请求的连接、版本、revision 和 ACK；HostProxy 交付透明正文；AgentManage 和 Installer 分别负责归档读取、分块校验与安装。 |

客户端的同步 push 将编码或排队错误返回给调用者。`push_async` 在入队后返回，对失败的 push 给发起进程发一次 `{:socket_client_push_error, channel_pid, event, reason}`。迟到的 encode/decode 结果按当前连接登记的 ref 核对；在处理器接纳超时或旧连接关闭后，不再发送该结果。握手拒绝记录请求的格式及 HTTP 状态，ETF 收到 403 时保留 `handshake_rejected`。持续协议错误走 Worker 定时重试，无自动格式探测。HTTP 调用取消后由原 caller 观察结果。

ETF 使用 `minor_version: 2`。解码先校验 opcode、总字节数、ETF 版本字节和压缩标记，再用 `binary_to_term/2` 的 `:safe`、`:used` 选项检查单 term 完整消费。字符串 key、普通文本和元数据均校验 UTF-8。无效的 term 或多余字节在业务派发前拒绝。已知 DTO 出口处理 desired state、工具清单和结果、Memory pull 的记录及通知。日期用 ISO 8601，Decimal 用正常十进制文本，枚举转字符串；同名 key 冲突和未知 struct 返回明确错误。

每连接同步解码一次只占一个受监控子进程，子进程负责解析及结构校验。深度上限 64、节点上限 100,000（含 map key）、堆预算 2,000,000 words、独立终止定时器 1,000 ms。调用方超时会终止并回收子进程，调用方消失时独立定时器仍生效。堆预算约束 BEAM 进程堆；off-heap binary 分配、BIF 调度和机器总内存仍受运行时影响。双端 WebSocket 都限制重组后的完整消息为 655,360 bytes。

## 业务交付与恢复

- Host API v1 使用 `body_base64` 和 Base64 chunk，v2 的 `body` 和 `data` 直接携带原文。原请求最多 384 KiB，每块最多 48 KiB，每响应最多 50,000,000 bytes，每 host 最多 8 个 pending 请求。下游消费者处理完当前 frame 才 ACK，上游获得确认后推进。断线、caller 死亡、取消、超时和服务 revision 变化均终止对应请求。
- bundle v2 使用 `skill_bundle.v2` 和 `encoding=binary`，默认每块 48 KiB。安装端逐块核对 index、大小、数量及 checksum，写入临时归档，完整 checksum 匹配后才解包安装。既有 `AgentManage.skill_bundle_chunk/3..5` 调用继续产生 v1 数据。
- Memory 和 Diagnostics 保留原 JSON/canonical 事件和批次预算（批次最高 512 KiB，Diagnostics 单事件 64 KiB）。WireBatch 按实际 topic/event 和最长两个 ref 预算完整消息，超限时对未发出的批次取能容纳的前缀。最终 codec 使用实际 ref 复核；编码错误返回 uploader。单条无法装帧时，capture、Diagnostics 保留带原因的 dead letter，Memory outbox 记录 failed；Trace 返回阻塞序号并保留 JSONL 和 cursor。
- 恢复可先以显式 JSON 重连，再对保存的 capture 行使用 `Backplane.HostAgent.Memory.Spool.Turso.requeue/2`。Diagnostics 沿用既有保留策略及 requeue 操作。普通 Memory outbox 可对编码失败的序号调用 `Backplane.HostAgent.Memory.Local.retry_wire_failure/2`，下次正常同步使用原 request_key 和冻结正文。处理器繁忙、入队超时或临时不可用按可重试的传输错误处理。接收端按事件身份和摘要去重，发送端核对批次、逐项 receipt 和本地行身份后才改变交付状态。临时传输故障继续走原重试流程。

## T01–T30 验收记录

下表的 WebSocket 均为本机实际监听器。上游测试的通用 binary codec 与 Backplane 使用的 ETF codec 分别验证。基准使用独立回显链路。

| ID | 结果 | 执行证据 |
| --- | --- | --- |
| T01 | 通过 | 上游默认 JSON 的既有测试，以及 Codec.JSON、json_library 和 MessageProcessor 原 JSON 回调表示的回归。 |
| T02 | 通过 | 独立 WebSocket 对端收到 binary ArrayBuffer，逐字段核对七元组；实际 Connector 双向完成 join、注册和 API 请求。 |
| T03 | 通过 | 上游两种 processor 模式实测 join、heartbeat、同步/异步 push、reply、广播、leave；Phoenix 实测正常关闭与 channel 异常关闭。 |
| T04 | 通过 | 基线旧 agent 连接新服务端，认证、JSON join 和 get_desired 成功。 |
| T05 | 通过 | 新 agent 显式 JSON 连接基线旧服务端，认证、join 和 get_desired 成功。 |
| T06 | 通过 | 新 ETF agent 连接旧服务端，仅一次握手、HTTP 403、零 Channel 业务事件；Worker 设置重试定时器。 |
| T07 | 通过 | 未知 vsn 握手被拒；ETF 连接收到文本后关闭。测试覆盖 ref、topic、event 恰好达到上限和超 1 byte。 |
| T08 | 通过 | 上游过期 attempt 和迟到编码结果、Worker 连接归属、Transport 旧 ACK 与 replacement 清理。 |
| T09 | 通过 | ETF 可独立选择业务 v1、v2 或禁用；缺失选择字段按 v1 解释，显式 nil 保留禁用，JSON 拒绝 v2 选择。 |
| T10 | 通过 | 旧配置、两种模板、远程编辑、未知格式、URL 参数保留、重复或冲突 vsn、显式 JSON 回滚。 |
| T11 | 通过 | 协议测试拒绝截断、垃圾、尾随字节和拼接 term。 |
| T12 | 通过 | 预热后核对未知 atom 解码前后 atom 数量；测试拒绝非法已知 atom、struct、PID、port、ref 和 fun。 |
| T13 | 通过 | DTO 中同名的 atom/string key 返回 duplicate_key。 |
| T14 | 通过 | 协议预算、堆限制、解码超时、owner 退出后回收；真实连接触及结构限制后，另一独立 host 仍可认证并 heartbeat。 |
| T15 | 通过 | 顶层压缩和非法嵌套压缩 fixture 被拒，raw 字段中的相同字节按原文往返。 |
| T16 | 通过 | Gaoxy 0.16.8 与 http_web_socket 1.0.1 双向验证 160 × 4,096 bytes、单帧超 1 byte、重组累计超 1 byte。超限关闭码 1009。 |
| T17 | 通过 | Host API 和 bundle 实测 NUL、非 UTF-8、ETF 字节及形似 Base64 的内容；完整业务安装核对 65 KiB 资产。 |
| T18 | 通过 | Transport、ApiForwarder、AgentManage、Installer 定向测试核对 48 KiB 边界、尾块、空响应以及非法分块。 |
| T19 | 通过 | 分段 SSE 和多帧响应字节保真；错误归档 checksum 拒绝安装，并保留已安装版本。 |
| T20 | 通过 | 慢消费者、丢失/重复/迟到 ACK、主动取消、一个未确认 frame 和超时后副作用请求计数。 |
| T21 | 通过 | consumer、channel、forwarder 退出，deadline 以及真实连接撤销 host token 后的鉴权检查。 |
| T22 | 通过 | 同一 Memory/Diagnostics 冻结行先经 JSON 后经 ETF；核对 canonical bytes、hash/digest、identity 和库中唯一行。 |
| T23 | 通过 | 旧 BEAM 写出 capture、Diagnostics 以及普通 Memory remember outbox；新 BEAM 经 JSON 交付后扣留三项回复。ETF 重试取得两份 duplicate 和相同的远端 Memory ID，三项各保留一行，后续 memory_pull 完成。 |
| T24 | 通过 | CaptureUploader、Diagnostics Uploader、Receipt 和接收上下文覆盖缺项、未知、重复、冲突及摘要/批次不匹配。 |
| T25 | 通过 | 业务 JSON 可容纳的稠密批次触发 ETF wire 缩批；仅发送前缀，未发后缀身份保持，编码末端复核完整 envelope。 |
| T26 | 通过 | 单事件超限进入可见保留状态，模拟末端编码超限触发缩批，显式 JSON 回滚后可重新交付。 |
| T27 | 通过 | 从干净目录使用锁定的 Hex 0.10.0 构建并启动 backplane 和 host_agent 两个 prod release。临时数据库完成迁移及 cutover，包内 Worker 连接真实网关。双方分别断言 ETF 和两项业务 v2，heartbeat 成功。独立 agent 的 release 清单仅新增共享协议，未引入 Backplane.Repo、API 或 Admin。 |
| T28 | 通过 | 从空 Hex 缓存、deps 和 _build 获取正式包，锁文件逐字节保持一致。prod 编译后验证 Hex.SCM、版本 0.10.0、内外 checksum 及从独立构建目录加载的 Codec。 |
| T29 | 通过 | 定向覆盖本地 HTTP router、公开 Skill Protocol、MCP、LLM、Trace JSONL/cursor 以及 Memory/Diagnostics 持久行。 |
| T30 | 通过 | 双端 encode/decode 错误遥测断言有限 operation/reason/version、count 和可测总字节数；同步错误、例外文本和元数据均排除原始正文和 token。 |

独立 host_agent release 对比基线依赖闭包仅增加 `backplane_host_protocol`。基线已有 Ecto/Postgrex 等间接库和 umbrella 编译期配置；实测独立 release 以自身 runtime 配置启动。两个 release 也在同一轮以独立节点和临时端口联通。网关启用公开及 Admin 监听器，agent 通过打包后的 Worker 报告 `vsn=3.0.0`，已认证的网关 Channel 在另一端独立报告 `HostETFSerializer` 及两项 v2 选择。

## 复现

Backplane 的本地定向运行使用 Elixir 1.18.6 / OTP 28（ERTS 16.4.0.7）。客户端及基准使用 Elixir 1.18.5 / OTP 28（ERTS 16.4.0.5）。Backplane CI 配置为 Elixir 1.18.4 / OTP 28.5.0.5。运行 Backplane 测试时需要已配置的本地测试数据库、PostgreSQL 扩展，以及本次 Backplane 源码和锁文件。以下命令在各仓开发 shell 中执行。

在 phoenix_socket_client 仓库执行客户端 gate。默认测试命令采用该仓 release workflow 的筛选条件。

```sh
mix compile --warnings-as-errors
mix format --check-formatted
mix test --exclude performance --max-cases 1 --timeout 120000
mix credo --strict
mix dialyzer
git diff --check
```

在 Backplane 根目录按已提交的上游版本解析 Hex 依赖。

```sh
bp=$(pwd)
mix deps.get --check-locked
mix compile --warnings-as-errors
MIX_ENV=test mix compile --warnings-as-errors
```

定向测试命令使用 Bash 或 Zsh 的花括号展开。从 Backplane 根目录执行。

```sh
mix test \
  apps/backplane_host_protocol/test \
  apps/backplane_api/test/backplane/api/channels/host_agent_{channel,socket}_test.exs \
  apps/backplane_api/test/backplane/api/{host_api_services,host_etf_wire,host_etf_fragmentation,skill_protocol_http_integration,responses_websocket_endpoint}_test.exs \
  apps/backplane_admin/test/backplane/admin/live/host_agents_live_test.exs \
  apps/backplane_skills/test/backplane/skills/agent_manage_test.exs \
  apps/backplane_system/test/backplane/host_api/transport_test.exs \
  apps/backplane_llama/test/backplane/llm/host_services_test.exs \
  apps/backplane_host_agent/test/backplane/host_agent/{agent_channel,channel,connector,config,config_file,installer,skill_actions,api_forwarder,worker,reporter,memory_router,capture_router,memory_proxy,hub_proxy,wire_batch,trace_syncer,trace_store}_test.exs \
  apps/backplane_host_agent/test/backplane/host_agent/memory/{capture_uploader,outbox_sync,event_envelope,spool_turso}_test.exs \
  apps/backplane_host_agent/test/backplane/host_agent/diagnostics/uploader_test.exs \
  apps/backplane_diagnostics/test/events_test.exs \
  apps/backplane_diagnostics_client/test/contract_test.exs \
  apps/backplane_memory/test/backplane/memory/ingest_test.exs \
  apps/backplane_mcp/test/backplane/transport/mcp_handler_test.exs
MIX_ENV=test mix run --no-start --no-compile -e 'Enum.each(["ci_workflow_test", "dockerfile_test", "release_config_test"], fn suite -> Code.require_file("test/#{suite}.exs") end)'
```

新旧互测使用实施前基线的独立源文件和独立编译目录。所有测试 host、token、归档和 spool 仅在本地运行中使用。两个服务端进程都核对实际握手和版本。

```sh
export MIX_ENV=test
legacy=$(mktemp -d)
git archive 56bdd0233c2878d54f3029c13b2913a553fc30ef | tar -x -C "$legacy"
(cd "$legacy" && mix deps.get --check-locked && mix compile --warnings-as-errors)
compat="$bp/scripts/verify_host_agent_wire_compat.exs"
mix run --no-start --no-compile --no-deps-check "$compat" server current "$legacy"
(cd "$legacy" && mix run --no-start --no-compile --no-deps-check "$compat" server legacy "$bp")
mix run --no-start --no-compile --no-deps-check scripts/verify_host_agent_frozen_delivery.exs "$legacy"
```

本地 release 使用独立输出目录。实际启动实验使用临时数据库及 host-agent 配置，分别核对 API/Admin、Worker 和 release 内实际可加载的模块。成对验证设置 `PHX_SERVER=true`、独立 `RELEASE_NODE` 及临时端口；通过网关 RPC 创建测试 host，并以权限 0600 写入临时 agent 配置。使用两份 release 各自的 `bin/<release> start` 启动，再用 `bin/<release> rpc` 读取双方协商状态并发送一条 heartbeat。退出后回收进程、临时数据库和凭据。

```sh
release_dir=$(mktemp -d)
MIX_ENV=prod mix npm.install --frozen
MIX_ENV=prod mix assets.deploy
MIX_ENV=prod mix release backplane --path "$release_dir/backplane" --overwrite
MIX_ENV=prod mix release host_agent --path "$release_dir/host_agent" --overwrite
```

T28 使用当前 Backplane 源文件和锁文件，在独立的 Hex 缓存、deps 和 _build 中解析并编译正式包。下列探针应返回 `{~c"0.10.0", true}`。

```sh
MIX_ENV=prod mix deps.get --only prod --check-locked
MIX_ENV=prod mix deps.compile --include-children phoenix_socket_client
elixir -pa _build/prod/lib/phoenix_socket_client/ebin -e '
  Application.load(:phoenix_socket_client)
  IO.inspect({Application.spec(:phoenix_socket_client, :vsn), Code.ensure_loaded?(Phoenix.SocketClient.Codec)})'
```

锁文件记录的 Hex 内层 checksum 为 `ed8dd0be779abe897a70bb3ac85cab3df4c595f1b1c58817dbae7fc3e68511fe`。T04–T06 分别使用实际加载 0.9.2 和 0.10.0 的两个独立 BEAM；T22–T23 在 0.10.0 上复验 capture、Diagnostics 和普通 Memory outbox 的持久确认及去重。基准报告保留初次测量时的源码和运行环境。

## 验证范围与静态检查

两仓均执行了改动文件的格式检查及 `git diff --check`。上游非性能测试命令报告 178 tests、0 failures、7 excluded、22 skipped，warnings-as-errors 编译、strict Credo 和 Dialyzer 通过。Backplane 的 CI 矩阵、Dockerfile 和 release 配置合同共 54 tests、0 failures。上游发布工作流在 Elixir 1.18.6 / OTP 28 上也报告 178 tests、0 failures，并完成 Hex、HexDocs 和 GitHub 发布。

Backplane 在 dev/test 的 warnings-as-errors 编译通过。38 个定向测试路径覆盖 11 个 app，共 655 tests、0 failures。格式检查覆盖 63 个改动文件，业务源文件和测试的 strict Credo 覆盖 57 个文件，零问题。全 umbrella Dialyzer 退出 2，12 条未被忽略的 `call_without_opaque` 位于 7 个本次未改的源文件，涉及 Agent Runtime、Diagnostics analyses、LLM router 和 MCP Protocol 对 Task 的调用。Hex 解析同时报告现有 Phoenix 1.8.17 的安全公告 GHSA-mp48-9ff3-7rrv；本次锁文件只更新客户端。Backplane 验证范围为定向测试与本机 release 构建、启动，生产环境尚未部署。

合入远端依赖更新 `91efadb3` 后，使用 Phoenix 1.8.18 和 Hex 客户端 0.10.0 再次执行 test 环境的 warnings-as-errors 编译、655 项定向测试及 54 项打包配置测试，均通过。上文的双 release 联通和性能数据来自原始验收环境。

在 Backplane 根目录可按以下方式复查本次迁移涉及的源文件。该提交范围包含协议、接入代码和验证脚本。

```sh
migration=91efadb3..3eb68574
git diff --name-only "$migration" | rg '\.exs?$' | xargs mix format --check-formatted
git diff --name-only "$migration" | rg '^apps/[^/]*/(lib|test)/.*\.exs?$' | xargs mix credo --strict
mix dialyzer
git diff --check "$migration"
```

## 基准

9 类固定负载、两种编码，各测三轮。48 KiB 分块的客户端完整帧由 65,713 降至 49,364 bytes，回显往返 p50 由 1,482 降至 303 µs。heartbeat p50 由 25.64 升至 43.62 µs，约 509 KB 的 Diagnostics 文本批次由 5.18 升至 6.78 ms。稠密 Memory 的客户端帧由 520,127 增至 618,164 bytes。完整报告给出每类负载、环境、采样数、端到端分位数和吞吐、编解码耗时、GC/内存以及慢消费者排空结果。[基准与复现命令](testing/host-agent-etf-benchmark.md)
