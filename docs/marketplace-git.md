# 市场 Git 分发与运维

客户端继续从 [市场地址](agent-plugins.md#将市场配置给-agent) 读取一个只读 Git 仓库。每次发现和下载均通过现有 `plugin::read` 授权，在交付文件前再次校验权限和市场选择。撤下版本、停用来源或插件后，新请求立即按当前可用版本解析。已交付给客户端的副本不会被远程删除。

## 版本切换

- PostgreSQL 在一次查询中选出有效版本。构建时只按这些版本的插件 ID、发布 ID、摘要和归档长度读取字节，每批最多 20 项且合计不超过 32 MiB。每次解包前校验摘要。
- 每个节点独立构建单提交仓库。缓存键包含市场 ID 和 slug、有序的有效版本及其输出字段、投影版本。编辑器基线和未胜出的选择不进入文件树。变更投影规则或提交元数据时递增 `MarketplaceGit.Selection` 中的 `@projection_version`。
- 原生索引指向完整的插件目录。作者提供的原生清单保留原始字节，配置冲突时按客户端隔离。根目录保留 portable `mcp.json`，Sigma 和 Synapsis 直接使用它。共享内容在 fast-import 中只写一个 blob，各路径独立指定执行位。
- 本次升级固定了生成 JSON 的键顺序。同一选择可能得到一个新的 Git 提交 ID。滚动升级期间宜将市场 Git 流量一次切换到已升级的节点。新版本各节点无需共享目录或会话粘性。
- 如果发现 A 后服务端已切换到 B，Git 可能返回 `ERR unavailable request, rediscover marketplace refs`。重新执行 `git fetch origin` 即可重新发现。服务端不会为满足旧请求重新公开 A 的对象。若要回退，在市场编辑器里重新选定仍可用的 A 并发布。

## 容量与回退

节点需要可执行的 Git 和 Python 3，以及可写的私有临时空间。服务在 `System.tmp_dir!()` 下创建权限为 0700 的随机目录，构建通过 Git 对象连通性验证后才原子发布。缓存和请求临时文件分别计量，部署时还需为文件系统元数据、并发构建和传输预留空间。

| 限制 | 每节点默认值 |
| --- | --- |
| 同时构建 | 2 个，同一键最多 1 个构建者 |
| 在途请求 | 8 个，含构建者，等待最多 15 秒 |
| 已发布仓库 | 最多 32 个，共 512 MiB，存活 5 分钟 |
| 单次构建 | 最多 50,000 个文件，路径和内容共 128 MiB，fast-import 暂存预算 512 MiB |
| 清单解析 | 每个参与投影的清单或 MCP JSON 文档最多 1 MiB |
| Git HTTP | 请求体 1 MiB，响应包 160 MiB，每条 Git 命令最多 60 秒 |

响应先写入有上限的私有文件，Gaoxy 按传输背压读取并分块发送。请求结束或进程退出时释放临时文件和仓库租用。淘汰优先选择最近最少使用且空闲的仓库。整个虚拟机异常停止后，遗留的临时目录由主机临时文件策略清理，运行中的目录不能手动删除。

按需在发布配置中设置 `config :backplane_plugins, Backplane.Plugins.MarketplaceGit.Cache` 的 `enabled`、`max_builds`、`max_requests`、`max_entries`、`max_bytes` 和 `ttl_ms`。停用复用时设 `enabled: false`，排空在途请求并重启节点。此时每次请求结束即释放仓库，仍保留授权复核、完整性和并发限制。恢复复用后首次访问将重新构建。

- HTTP 409 时检查归档摘要、清单 JSON、文件路径冲突及快照大小。损坏或超限的归档需要重新导入并重新发布。
- HTTP 503 时检查 Git、Python 3、临时空间和构建并发。HTTP 504 表示 Git 命令超时。失败构建不占用后续重试的缓存键。
- 观察 `[:backplane, :plugins, :marketplace_git, :rank]` 的查询次数和同前缀的 `:cache` 事件。后者使用 `action` 区分 `:build`、`:hit` 和 `:evict`。事件不含仓库地址、凭据或包内容。

## 验证

在 Elixir 1.18.4、OTP 28、PostgreSQL 17.12 和 Git 2.56.1 上，使用同一组只含最小清单的插件，对比基线 `e5b6f45` 与新版。下表按一次发现请求统计市场相关 SQL，不含身份认证、测试数据写入和测量准备。新版本的两次排名分别对应开始选取和交付前复核。

| 插件数 | 旧版每次 SQL | 新版首次 SQL | 新版再次 SQL | 首次读取归档的批数 |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 3 | 3 | 2 | 1 |
| 20 | 22 | 3 | 2 | 1 |
| 100 | 102 | 7 | 2 | 5 |

旧版连续两次发现各构建一次。新版首次构建一次，未过期的再次访问没有重建，也没有读取归档。另用四个独立数据库连接同时访问一个尚未构建的单插件市场，共执行八次排名、一次归档读取和一次构建。两个先后启动的独立 BEAM 实例使用同一测试库，第二个实例从空缓存提供了第一个实例已发现的提交。

标准开发或 CI 环境在完成测试库迁移后，从仓库根目录执行以下命令。HTTP 用例通过本地 Gaoxy 服务和真实 Git 客户端验证克隆、旧请求失败、重新发现、版本回退、执行位和交付前撤权。

```bash
MIX_ENV=test mix test \
  apps/backplane_plugins/test/backplane/plugins/{marketplace_git,marketplace_git_cache,marketplace_git_query,marketplace_snapshot,enablement}_test.exs \
  apps/backplane_api/test/backplane/api/{marketplace_git_http,marketplace,plugin_enablement,public_read}_test.exs
```

## 原生 Codex 验收

使用独立的临时 `HOME` 和 `CODEX_HOME`、仅回环地址可用的本地测试服务以及 `apps/backplane_agent_runtime/examples/plugin`。从最小环境启动 `codex-cli 0.172.0-alpha.2`，没有继承用户凭据、登录或发送模型请求。测试环境没有挂载 Linux cgroup 控制器，Gaoxy 的测试探针使用空的可见控制器列表，保留默认回退容量和实时物理内存检查。仓库内的生产代码及常规测试均未修改该探针。

将 `MARKETPLACE_URL` 指向临时服务的 `/marketplaces/backplane-test`，在隔离的配置目录中执行以下命令。

```bash
codex plugin marketplace add "$MARKETPLACE_URL" --json
codex plugin add backplane-example@backplane-test --json
```

市场切换到 B、再回到 A 后，各执行一次刷新和安装。

```bash
codex plugin marketplace upgrade backplane-test --json
codex plugin add backplane-example@backplane-test --json
```

三次安装结果依次为 `1.0.0`、`2.0.0`、`1.0.0`。从每次返回的 `installedPath` 读取到对应的 A、B、A 资源，Skill 脚本的执行位保留。每次启动独立的 `codex app-server --stdio`，`skills/list` 均列出已启用的 `backplane-example:plugin-hello`，`mcpServerStatus/list` 均能发现 `echo` 服务及工具。该测试环境限制了 bubblewrap 的 `NETLINK_ROUTE` 操作，未能通过 Codex 的 `thread/start` 创建会话，本轮未验证会话内工具调用。
