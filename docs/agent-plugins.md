# Agent Plugins：发布、同步、安装与会话执行

管理已有 Skill、检查打包版本或升级服务时，请先看[版本管理与升级指南](skill-plugin-management.md)。

## 在 Backplane 发布自己的插件市场

**Plugins → Marketplace**（`/plugins/marketplace`）列出本实例市场当前提供的插件、实际版本和来源。点击插件名可以查看该版本包含的组件。点击 **Connect a client** 查看 Git 地址及客户端接入说明。

1. 本实例已内置名为 `backplane` 的市场。点击 **Configure marketplace** 进入独立配置页（`/plugins/marketplace/backplane/edit`），可直接编辑当前已发布的插件选择。
2. 表格列出 Catalog 中已启用的插件，默认每页 20 项。搜索会更新结果总数并回到第一页。**Plugin** 表头复选框只勾选或清空当前结果页中具备版本的插件，翻页或切换搜索会保留其他勾选项和版本选择。新勾选项默认 **Latest (automatic)**，跟随该插件最近导入的版本，包括候选版本，不按版本号大小排序。选择具体版本则固定到该版本。不同来源的同名插件可以同时勾选；市场按来源优先级提供其中一个。
3. 点击 **Publish changes** 后，agent 即可从该市场获取已勾选且在 Catalog 启用的插件。取消勾选并保存可移除单项，清空勾选可发布空市场。**Cancel** 返回市场首页并丢弃未保存的修改。
4. 将对应的市场端点配置给 agent。自动跟随的插件在同步或创建新版本后直接更新，无需再次发布市场。全局 channel 不决定市场版本，客户端已有安装也不会因此自动升级。

市场的 catalog 和 resolve 返回所选版本的 `release_id` 和该市场的 `artifact_url`。`published_at` 表示全局发布时间，只在本市场发布的候选版本在此字段返回 `null`。

## 管理插件和版本

在 **Plugins → Catalog**（`/plugins`）可以看到本地创建和上游同步的插件，默认每页 20 项。**Plugin** 列显示插件名，**Source** 列显示上游来源名或本地发布者。逐行勾选，或用表头复选框选中或清空当前页。翻页保留已勾选的插件。点击 **Enable selected** 或 **Disable selected**，即可批量启用或停用各页已勾选的插件。停用后，全局 registry 和各市场停止提供该插件。停用期间无法编辑该插件，发布其他选择会保留其原有市场更新策略。重新启用后，自动跟随项使用最新导入的版本，固定项仍使用原版本。

在 **Plugins → Upstreams** 可配置来源优先级，默认 100，数字越小越优先。同优先级下先选本地插件，再按插件 identity 排序。排序使用所选版本 manifest 中的名称。优先来源失效后，市场会自动提供下一个已勾选且可用的同名版本。停用来源会停用其全部插件；重新启用来源后，可在 Catalog 逐个或批量启用。删除来源会删除其插件、版本、市场选择、channel 和服务端安装记录。**Delete only** 保留客户端副本。要让已配置的托管客户端在重连后停用旧副本，请在预览页明确选择 **Delete and revoke**。

点击插件名进入详情。**Contents** 按类型列出包里的技能、MCP 服务、Hooks 等组件，只显示有内容的类别。**Metadata** 显示来源、版本、作者和许可证等信息。详情默认展示 `stable` 指向的包；尚无 `stable` 时展示最近导入的包。

## 创建本地插件

在 **Plugins → Craft**（`/plugins/craft`）点击 **Add** 进入独立创建页（`/plugins/craft/new`）。按名称勾选所需的 Skill，可多选；每个新选的 Skill 都固定到其当前 revision。可按需加入主 MCP Hub 或已启用的命名 MCP 端点，也可直接导入完整的插件归档。新插件自动使用本地发布者 `local`。需要限定工具前缀时，先在 **System → Endpoints** 配置命名端点。高级配置支持自定义 manifest 和 MCP JSON，托管 MCP 地址使用公共 API origin，认证信息由客户端提供。

点击已有本地插件的 **New version** 进入 `/plugins/craft/:id/versions/new`。先选择基础 release。同一 release 有多条构建记录时，还要选择具体的 build。默认保留包内已有的 Skill 和 MCP 配置。对需要升级的路径勾选 **Update**，点击 **Compare** 检查文件和权限变化，再用 **Create candidate** 保存候选版本。若要先测试再分发，请在创建候选版本前将对应市场的选择固定到原版本。[查看构建记录和版本选择规则](plugin-builds.md)

## 将市场配置给 agent

开发环境从公共 API 提供一个只读 Git 地址 `http://localhost:4220/marketplaces/backplane`。部署时将主机和端口替换为本实例的公共 API 地址。以下命令中的 `MARKETPLACE_URL` 指向该地址。

| 使用方 | 接入方式 |
| --- | --- |
| Codex | 索引位于 `.agents/plugins/marketplace.json`。执行 `codex plugin marketplace add "$MARKETPLACE_URL"`，再执行 `codex plugin add <插件名>@backplane`。 |
| Claude Code | 读取 `.claude-plugin/marketplace.json`。执行 `claude plugin marketplace add "$MARKETPLACE_URL"` 和 `claude plugin install <插件名>@backplane`。 |
| Cursor | 读取 `.cursor-plugin/marketplace.json`。按其中的 `source` 找到插件目录，复制到 `~/.cursor/plugins/local/` 后重新加载。团队市场可将仓库镜像至支持的 Git 托管平台后使用 **Import from Repo**。 |
| Grok Build | 读取 `.grok-plugin/marketplace.json`。执行 `grok plugin marketplace add "$MARKETPLACE_URL"`，再执行 `grok plugin install <插件名> --trust`。 |
| agy | 读取 `.agy-plugin/marketplace.json`（各插件清单位于 `.antigravity-plugin/plugin.json`）。由于 `agy plugin install` 仅支持本地目录、GitHub 仓库和官方内置市场，先执行 `git clone --depth 1 "$MARKETPLACE_URL" ~/.cache/backplane-marketplace`，按 `.agy-plugin/marketplace.json` 中的 `source` 找到插件目录后执行 `agy plugin install ~/.cache/backplane-marketplace/<source>`。因市场每次更新会重建单提交仓库，后续升级请先执行 `git -C ~/.cache/backplane-marketplace fetch --depth 1 origin main && git -C ~/.cache/backplane-marketplace reset --hard origin/main`，再重新执行 `agy plugin install`。 |
| Sigma | 读取 `.sigma-plugin/marketplace.json`。 |
| Synapsis | 读取 `.synapsis-plugin/marketplace.json`。 |

这些索引都只包含该市场当前选中且可用的版本。原先带 `.git` 的地址，以及 Codex、Cursor 的旧地址，都重定向到 `/marketplaces/backplane`。旧客户端配置如按 URL 限定认证请求头，需将凭据作用域更新到新地址。

在 **System → Config** 打开 Marketplace 的匿名读取后，这个 Git 地址不需要凭证，正式环境同样生效。Skills 和 Plugins 也各有一个匿名读取开关。写入和插件管理接口仍然需要认证。需要认证时，使用具备 `plugin::read` 的 bearer。Codex 和 Git 可通过临时环境变量向指定仓库发送凭证。先将完整 Git 仓库 URL 赋给 `MARKETPLACE_URL`，从自己的凭证管理器载入 `BACKPLANE_TOKEN`，再在同一子 shell 中运行添加或升级命令。

```sh
(
  export GIT_CONFIG_COUNT=1
  export GIT_CONFIG_KEY_0="http.${MARKETPLACE_URL}.extraHeader"
  export GIT_CONFIG_VALUE_0="Authorization: Bearer ${BACKPLANE_TOKEN}"
  codex plugin marketplace add "$MARKETPLACE_URL"
)
```

## 从外部市场导入插件

在 **Plugins → Upstreams**（`/plugins/upstreams`）选择内置的 **OpenAI Plugins** 或 **Cursor Plugins**，点击 **Sync all plugins**。Backplane 会添加或复用该来源，并同步索引中的全部插件。调研时的 OpenAI 索引包含 Superpowers、Figma、Notion、Linear 等 65 项，Cursor 索引包含 Playwright 等 160 项。实际同步以配置的 ref 为准。[OpenAI 索引快照](https://github.com/openai/plugins/blob/981b02c0c44058b595f3b4180002c3ae3c806d40/.agents/plugins/marketplace.json) · [Cursor 索引快照](https://github.com/cursor/plugins/blob/4d5593ed7f5d978ab643800443aad3d8c131d289/.cursor-plugin/marketplace.json)

自定义市场使用 **Add upstream**，填写 HTTPS Git 仓库、ref 和可选索引路径。支持 GitHub、GitLab、自建 GitLab 和 Gitea。首次保存市场来源即开始同步。来源也可以是独立插件仓库或仓库中的插件目录。导入默认产生候选版本；开启来源的自动发布后，有效版本会发布到默认 channel。手动和定时同步都会读取最新索引、尝试导入所有条目，包括上游新增的插件。单个包失败时，其他有效包继续导入，诊断显示在来源列表。要控制具体 agent 可获取哪些插件，在 Marketplace 配置表中选择。

Backplane 默认从 `.agents/plugins/marketplace.json` 发现 Codex 市场，同时支持 Cursor 和 `.claude-plugin/marketplace.json` 兼容索引。索引条目的 `source.path: "./"` 表示插件在仓库根目录。插件可提供根 `plugin.json`、Codex、Cursor 或 Claude 兼容清单。Codex 和 Claude 清单可用 `skills` 声明包内的技能目录或目录列表；导入会把这些技能连同资源和执行权限复制到标准的 `skills/<名称>/`，保留原文件。同名目标冲突会返回导入错误。远端 MCP 的 OAuth 发现参数保留在原生配置，使用 portable 配置的宿主负责鉴权。遇到 Cursor 的无 schema 根 `mcp.json` 时，Backplane 把原始字节保存在 `.backplane/native/mcp.json`，并在根目录生成标准配置。该保留路径已占用、存在未知 schema 或自定义 skill 根目录时，导入会返回诊断。[Cursor 团队市场文档](https://cursor.com/docs/plugins#add-a-team-marketplace)

## 初版实现评审

以下记录对应 2026-10-23 的初版和已批准设计 Agent Note
`22fadaea-6cfe-461f-8721-3c6b446bccb2`。
代码最初开发于 `codex/agent-plugins`，基于 `e8317e799b8c7bceb8831b6300a95bddd368d919`，
集成时纳入 `main@512066a9` 的 `1.10.32` 基线。本文描述仓库实现；尚未发布 Hex 包或部署服务。

## 目标和边界

Backplane 保存和分发完整的 Agent Plugins 1.0.0 包，让消费端使用同一确定 release。
标准包、平台发布记录、消费端运行状态分别建模。Skills 的现有独立管理入口继续存在；
组合插件时复制选定的不可变 skill revision，包括脚本、引用和资源。

本次提供共享协议包、registry、Host Agent 安装 API、真实 Runtime、Codex 分发和管理 UI。
Sigma/Synapsis 后续使用这些接口接入产品；本仓库的宿主验证不代表它们已经完成集成。
插件执行使用宿主进程的权限，本实现不提供操作系统沙箱。

## 所有权和数据流

```mermaid
flowchart LR
  Upload[完整包上传 / 固定 skill 组合] --> Registry[backplane_plugins]
  Git[GitHub commit / marketplace] --> Registry
  Registry --> Release[不可变 release + artifact digest]
  Release --> API[受保护的分发 API]
  API --> Client[backplane_plugin_protocol Client]
  Client --> Install[Host Agent 独立 release 缓存]
  Install --> Session[Agent Runtime run 专属 Session]
  Session --> Skills[skill 内容和资源]
  Session --> MCP[本地 stdio / 远端 MCP]
  Release --> Export[Git / 本地 Codex marketplace]
  Export --> Codex[Codex 原生安装和新会话]
```

| 所属应用 | 实际职责 |
| --- | --- |
| `backplane_plugin_protocol` | 独立 Hex 包；离线 manifest/MCP 校验、组件发现、安全归档、完整性校验、注入传输的分发客户端 |
| `backplane_plugins` | 发布者身份、不可变制品、来源同步、channels、desired/actual 安装记录、Codex 导出 |
| `backplane_agent_runtime` | `Plugins.Session`、run 专属工具目录、skill 资源接口、MCP 连接和关闭 |
| `backplane_host_agent` | `AgentPlugins` 的缓存、staging、升级、回滚、启用选择、状态上报和本地 Codex 导出 |
| `backplane_system` | 共享 Repo、vault 和迁移 `20261023000000_create_plugin_registry.exs` |
| `backplane_api` / `backplane_admin` | 公共分发与管理 API，以及 Marketplace、Catalog 和插件详情、Craft、Upstreams 管理页面 |

新增 `plugin_sources`、`plugins`、`plugin_releases`、`plugin_channels` 和
`plugin_installations` 表。完整压缩制品保存在 release 的数据库字段中，使用现有备份边界；
此版没有单独引入对象存储或 gateway 子系统。迁移通过现有 `mix ecto.migrate` 执行。

本地 umbrella 使用仓库中的协议实现；Runtime 独立包声明协议依赖下限 `1.10.32`。
发布时须核对最终包版本与依赖下限，并将新 Plugin 协议包纳入 Hex 发布流程；现有发布矩阵
尚未包含该包。先发布包含 origin/脱敏修复的 MCP 协议包和新 Plugin 协议包，再发布 Runtime。
本地验证通过不代表 Hex 已提供这些源码。

## 包格式与局部失败

根目录使用规范的 `plugin.json`、可选的 `mcp.json` 和 `skills/<name>/SKILL.md`。
schemas 随协议包提供，加载不下载 schema。缺少版本或非 SemVer 版本仍可导入；
平台使用 release UUID 和 SHA-256 标识实际内容。原始文件和解析索引分别保留。

manifest 致命错误拒绝插件，未知字段产生警告。无效 skill 只跳过该 skill；
无效 MCP 顶层只禁用 MCP，无效单个 server 只跳过该 server。
扩展原样保留；共享 Runtime 先提供 portable skills/MCP，对未支持的扩展提供诊断。
Catalog 的插件详情分开展示规范校验、客户端支持表和消费端组件报告；支持 shared Runtime
不代表 Sigma/Synapsis 已接入，Codex 专有扩展交由 native client 解释。

归档拒绝路径穿越、绝对路径、重复条目、符号链接和非普通文件，并限制条目数、深度和大小。
直接目录 Loader 另按文件系统解析后的 root 约束读取：允许指向 root 内的链接；
manifest 越界拒绝插件，skill/MCP 越界仅影响对应组件，其他资源越界只拒绝该路径。
链接循环和遍历限制仍检查。Archive 的导入/安装快照策略保持拒绝链接。
执行位随制品保存和恢复。只有 stdio 的 `args`、`env` 值和 `cwd` 替换
`${PLUGIN_ROOT}` / `${PLUGIN_DATA}`，仅替换一次；未知占位符保留，键名、command、远端 URL
和 headers 不替换。宿主凭证以每 server 的 `bindings` 单独注入，不写回包。

## 来源、发布与回滚

`Plugins.import_files/2`、`import_archive/2` 和 `compose/4` 创建候选版本。
`publish_release/2` 发布确定 release 并选择 channel。重复内容可复用既有记录，已发布制品
不随上游 branch、skill 或 channel 变化。选择旧 release 即可回退 channel。

Git 来源先把 ref 解析为 commit。同步市场时，从该 commit 读取索引和索引引用的本地目录，跨仓库条目各自固定 commit。每个版本的 provenance 同时记录市场 commit 和插件仓库。一个条目导入失败时会按索引位置记录诊断，其他有效条目继续导入。来源重新同步会保留已有版本；从上游索引移除插件也不会删除已导入的版本。已有来源升级后会在下次同步时读取整个市场。

`Scheduler` 每 30 秒检查到期来源，每个来源的同步间隔至少 3600 秒。暂停同步会阻止手动和定时同步，保留已有分发。停用来源还会停用已有插件。
HTTPS Git 来源可引用 vault 凭证，其他仓库须单独授权。详见[插件来源同步与运维](plugin-sync.md)。Git 命令关闭交互认证和 hooks，
错误记录不包含原始输出或凭证。导入不会启动 MCP 或修改全局 gateway ToolRegistry。

## API 与认证

前缀为 `/plugin-protocol/v1`。这是 Backplane 自己的分发协议，Agent Plugins 1.0 规定包格式。
复用现有 MCP protected resource，沿用其开放开发环境、DB client、OAuth 和 authority unavailable
语义；新增独立 plugin scopes。

| API | 所需 scope | 行为 |
| --- | --- | --- |
| `GET /catalog`、`GET /resolve?plugin_id=...` | `plugin::read` | 仅返回已启用的插件。channel 默认 `stable`，resolve 可指定已发布的 `release_id` |
| `GET /artifacts/:digest` | `plugin::read` | 已启用插件的已发布制品，支持 gzip、digest 校验、ETag/304 和单段 HTTP 字节范围请求 |
| `GET /installations` | `plugin::read` | 已认证消费端只能读 `client:<client_id>` 的目标记录 |
| `POST /installations/:id/report` | `plugin::install` | 同一目标限制；实际上报与 desired 分开 |
| `GET /plugins`、`GET /plugins/:id/releases` | `plugin::manage` | 管理目录和候选/历史版本 |
| `POST /releases`、`POST /compose`、`POST /releases/:id/publish` | `plugin::manage` | 上传、组合与发布 |
| `GET/POST /sources`、`PATCH/DELETE /sources/:id`、`POST /sources/:id/sync` | `plugin::manage` | 来源管理与全量同步，sync 返回导入的 release 和诊断 |
| `POST /installations` | `plugin::manage` | 设置 target、plugin_id、release_id 和 enabled |

市场和全局制品下载均返回强 ETag 和 `Accept-Ranges: bytes`。续传时可发送
`Range: bytes=N-`，并将原 ETag 作为 `If-Range`。匹配时返回 206 和实际字节范围；
ETag 已变化时返回完整制品（200），起点超出制品时返回 416 和 `Content-Range: bytes */总长度`。

上传字段为 `archive_base64`，可选 `publisher`、`identity`。
组合字段为 `manifest`、`skills`（每项具有 `skill_id`、不可变 `revision`、`name`），
以及可选 `files_base64`（包内相对路径到 Base64 文件内容的对象）。`mcp.json` 也通过该对象添加。
发布字段为 `channel`。状态上报接受 `actual_release_id`、`actual_enabled`、`status`、`components`；
只保存允许的组件状态和通用诊断，舍弃任意原始 provider 错误或秘密字段。

`Client` 不依赖 Phoenix/Repo；调用者提供 HTTP transport 和认证。transport 负责 TLS、超时、
接收大小与不向其他 origin 转发认证。共享 `Client.download/3` 再验证 digest、归档和组件。
不设置自动重定向的 http_fetch 适配示例：

```elixir
client = Backplane.PluginProtocol.Client.new(
  base_url: "https://gateway.example",
  auth: access_token,
  transport: fn request ->
    request.url
    |> HTTP.fetch(method: request.method, headers: request.headers, body: request.body,
         redirect: :manual)
    |> HTTP.Promise.await()
    |> case do
      %HTTP.Response{} = response ->
        {:ok, %{status: response.status, body: HTTP.Response.read_all(response)}}

      {:error, reason} ->
        {:error, reason}
    end
  end
)
```

## Host Agent 与共享 Runtime 接入

`AgentPlugins` 是显式调用的共享安装接口，未修改已有 WebSocket skills 同步循环。
消费端可调用 `reconcile/2` 获取自己 target 的 desired 记录，安装后上报结果，或按下面步骤逐项控制。
默认安装目录是 `~/.backplane/plugins`；可通过 `root:` 指定宿主目录。

```elixir
alias Backplane.HostAgent.AgentPlugins
alias Backplane.AgentRuntime.Plugins.Session

{:ok, installed} = AgentPlugins.install(client, plugin_id, release_id: release_id)
{:ok, enabled} = AgentPlugins.set_enabled(plugin_id, true)
{:ok, session} = Session.start_link(
  installation: enabled, run_id: run_id,
  bindings: %{"remote" => %{"headers" => %{"Authorization" => "Bearer " <> secret}}}
)
{:ok, catalog} = Session.catalog(session, run_id)
snapshot = Session.snapshot(session)
{:ok, skill} = Session.load_skill(session, run_id, "skills/example/SKILL.md")
# 宿主把 catalog.registry / authority / tools 接入既有 run 工具目录，并消费 skill 指令。
Session.stop(session)
```

每个插件使用哈希身份目录，内容位于 `releases/<digest>/plugin`，数据独立放在 `data`。
准备、校验和 staging 完成后原子切换安装记录；失败保留旧记录。历史 release 缓存保留供回滚，
升级不删 `PLUGIN_DATA`。缓存重用检查全部文件和模式；已有目录的 symlink ancestor 会被拒绝。
当前同一个 BEAM 内的安装操作串行化，目录应由单个 Host Agent 实例拥有。

Session 在启动时读取确定 release 并检查 Host 提供的 `content_digest`；手工构造的 installation
可省略该字段，这时调用者承担目录完整性责任。安装目录仍应由宿主按不可变目录管理。
Session 的内存快照、skill 身份和 MCP 连接属于同一 run。升级安装指针不会切换旧 Session。
传入 `enabled: false` 不会激活。此 API 不将任意磁盘目录变成只读操作系统挂载。

每个 server 单独启动和 admission，畸形 catalog、无效 schema、启动/认证失败会关闭该连接，
保留 skills 和其他 server。原生 MCP loader 等待 ready，读取 tools/list 全部分页；重复 cursor
或超时失败保持局部边界。工具调用校验 run，工具经现有 ToolCatalog 进入宿主授权边界。
stdio 的 cwd 限制在插件或其 data 目录，两个保留环境变量由宿主最后设置。远端 MCP 的请求、
重定向和旧 SSE endpoint event 都限制在配置 origin，协议层仍负责生成保留请求 headers。
会话停止或所拥有的 supervisor 退出后，相应连接关闭或工具标记不可用。

诊断不保存 bound secrets；Session 和协议 transport 的 OTP status/crash 输出也进行脱敏。
相关协议修复分别跟踪在 [#77](https://github.com/gsmlg-opt/backplane/issues/77)
与 [#78](https://github.com/gsmlg-opt/backplane/issues/78)。

## Codex 分发

`Plugins.Codex.export/2` 导出新目录；`snapshot/1` 可取得文件和 release 映射；
`publish_git/2` 显式生成、提交并推送指定 HTTPS Git repository/branch，使用 vault credential。
只清理上次映射中属于本导出的插件目录，保留其他仓库内容。
发布和来源同步都支持 GitHub、GitLab、自建 GitLab、Gitea 等 HTTPS Git 服务。
凭证使用 HTTP Basic token，metadata `git_username` 默认为 `x-access-token`（GitLab 常用 `oauth2`）；目标服务须支持
此认证方式。header 限定到该目标 URL。携带凭证时关闭 HTTP redirects；不接受 URL 内嵌凭证、
query、fragment 或 SSH。测试的本地 bare repository 通过显式 fixture 选项启用。

输出包含 `.agents/plugins/marketplace.json`、`plugins/<plugin UUID>/...` 和
`.agents/plugins/backplane-releases.json`。映射保存平台 release/digest，不改写第三方 manifest。
`channel:` 选择各插件版本，`plugin_ids:` 可进一步指定插件范围。Host Agent 同样支持从已安装
release 生成本地 marketplace，且校验当前缓存没有被修改。

Codex 0.163.0 实测要求条目名称等于包内 manifest.name。跨发布者同名时，导出与市场分发使用相同的来源优先级，在所选范围内提供一个版本。
数据库插件身份仍然独立，不按名称合并，也不通过悄悄改包名来规避客户端规则。
导出名称取自所选 release 的 manifest；同一身份改名后仍能导出名称正确的旧 release。

该 Codex 版本的原生操作为：

```sh
codex plugin marketplace add /path/to/export --json
codex plugin add plugin-name@backplane --json
# Git 来源更新时先执行 codex plugin marketplace upgrade，再重新 add 插件。
# 本地来源更新后重新 add 同一插件，然后创建新会话。
```

实测在上游 `version` 仍为 `1.0.0` 时，更新本地来源后，仅修改来源不会更改已安装副本；
重新 `plugin add` 会复制新内容，新会话才作为此次验收目标。
不承诺 Codex 现有会话热更新或其缓存具有共享 Runtime 的目录锁定语义。

## 验证与交付限制

自动验证覆盖协议解析/打包、完整文件与执行位、固定 Git snapshots、第三方 marketplace、
失败保留旧发布、组合快照、channels、desired/actual、API scopes/目标隔离、Host 升级/回滚/数据保留、
真实 stdio MCP、分页、run 隔离、畸形 catalog 的资源回收，以及管理页面操作和导航。
协议包独立 `mix hex.build` 通过。精确命令与原生客户端验收说明见 [验证记录](agent-plugins-verification.md)。

手工验收使用标准样例 `apps/backplane_agent_runtime/examples/plugin`，包括 skill、Python 脚本、
marker 资源和 MCP。真实 Codex CLI/app-server 在隔离配置/缓存下安装平台导出的 V1/V2，
新会话发现 skill、连接 MCP、工具调用分别返回两个 marker。生成的 Git marketplace 也经
本地 Git HTTP fixture 克隆、安装并调用 MCP；这验证 Git 通道格式，不代表远端 GitHub 写入。

这份初版验收使用独立测试端口 4421 和数据库 sandbox，覆盖当时的渠道回退、来源与分发页面及桌面和窄屏布局。当前操作入口见本文开头的四个管理菜单。
测试数据不代表生产安装状态。

明确限制：GitHub 真正的远端凭证/推送未执行；所选插件目录中的 symlink/submodule 会被跳过且不会被跟随，其余普通文件仍可导入。自动源同步尚无远端生产运行证明。
Gitea 的实际认证未验收；Git 子进程尚无独立的硬性超时，停滞的网络命令可能占用同步任务与数据库连接。
初版验收没有覆盖发布、部署或 Sigma/Synapsis 接入；后续消费端兼容情况见本文开头的配置表。初版独立 Host Agent 的 WebSocket 同步循环不会
自动调用新安装 API。未运行全仓库测试、全仓库 Dialyzer 或发布 CI。
