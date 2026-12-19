# 托管插件安装与撤销

## 启用与回退

1. 先按正常发布流程执行数据库迁移，再发布服务端。既有 `plugin_installations.id` 就是指派实例。迁移给现存行设置第 1 代，保留实际状态和最后上报时间，已确认代号留空。
2. 在 System → Clients 给每个受管消费端单独签发具有 `plugin::read`、`plugin::install` 的凭据。保管凭据的环境变量默认名为 `BACKPLANE_PLUGIN_TOKEN`。不要把管理权限授予轮询器。不同主机不要共用同一个客户端身份或安装目录。
3. 在独立 Host Agent 的运行时配置中显式配置轮询。未配置时不启动。示例中的 URL 是全局注册表的 HTTPS 基址，client_id 填签发凭据的客户端 ID，不能填 host ID。

```elixir
config :backplane_host_agent, :managed_plugins,
  base_url: "https://registry.example.org",
  client_id: System.fetch_env!("BACKPLANE_PLUGIN_CLIENT_ID"),
  token_env: "BACKPLANE_PLUGIN_TOKEN",
  root: Path.expand("~/.backplane/plugins"),
  interval_ms: 60_000
```

4. 正常启动 Host Agent。启用 `start_on_application` 的应用监督树会在首次启动时立即轮询，随后在每轮结束后等待指定时间，最小间隔 1 秒。凭据缺失、断网、上报失败时下一轮会重试。HTTP 禁止自动重定向，单次响应上限 32 MiB。配置的客户端只接受与自身目标匹配的带代号指派。
5. 在 Plugins → Installations 点击 Add，选择客户端和全局已发布的精确版本。插件详情可按插件筛选。只在 Marketplace 固定的候选无法指派。可编辑版本、停用、重新启用、撤销。停用后再启用沿用原指派。撤销后再建会生成全新的实例，旧请求失效。
6. 先试点一个客户端。确认应用回执，测试停用、离线重连和版本切换，再扩大范围。暂停管理时移除 Host Agent 的轮询配置并重启，保留数据库迁移、撤销队列、安装缓存和数据目录。恢复旧服务端前暂停托管写入并排空在途请求。

## 状态含义

- 目标为 `client:<id>`，与 Host Agent 的主机标识独立。界面不按名称或字符串相同推断主机绑定。
- 期望版本或启用状态发生变化时，代号递增，包括从 A 切换到 B 后再切回 A。同一操作重复提交不会推进代号。界面并列显示最近一次实际观测、当前期望和匹配当前代号的确认信息。
- “Applied” 只表示本地版本和启用标志符合期望。组件状态单独上报。轮询器不会启动 MCP、终止已有会话或移除旧版本、数据与用户配置。旧消费端的无代号观测无法确认新版指令，也不会覆盖带代号报告。
- 超过 15 分钟未报告显示 “Offline or overdue”。这是时效提示，不证明客户端断线。未上报的原生 Git 消费端的运行状态未知。
- 安装时先全局解析指定版本并核验本地完整性。已缓存且当前内容完好的相同版本无需再次下载。新版本校验和准备完成后，原子替换指向当前版本的本地记录。停用和撤销直接检查本地指派，无须解析或下载。未安装时报告 absent。没有归属记录的手动安装不会被自动停用。

## 协议与撤销

所有接口都位于全局 `/plugin-protocol/v1` 下。市场路径只提供读取。匿名读取开关不开放安装管理和回执。

| 请求 | 范围 | 作用 |
| --- | --- | --- |
| GET /installations | plugin::read | 已认证客户端只能获取自己的目标。请求头 `x-backplane-capabilities: managed-installations-v1` 额外返回 revocations |
| POST /installations | plugin::manage | 设置 target、plugin_id、release_id 和 enabled |
| POST /installations/:id/report | plugin::install | 提交本次实际结果。带代号回执须匹配 target、plugin_id、assignment_id、generation |
| POST /revocations/:id/report | plugin::install | 仅限原客户端。使用相同四个字段与停用结果，删除来源后仍有效 |

启用确认要求 status 为 installed 或 enabled、actual_enabled 为 true、actual_release_id 等于期望版本。停用确认报告 disabled 及本地实际版本，或 absent 及空版本，actual_enabled 均为 false。failed、partial 保留诊断且不会确认成功。过期实例或代号返回 409，已删除的普通指派返回 404。重复提交同一撤销回执是安全的。

删除来源默认只清理注册表记录。管理员在预览中选择 **Delete and revoke** 或通过管理 API 指定 `revoke=true` 时，服务端在同一事务中先为每条指派写入独立停用请求，再级联删除来源。撤销记录仅保留实例、目标、插件、代号、状态和时间，不保留包或凭据。每页最多下发 100 条待处理请求，最长重试 180 天。若响应的 `next_revocation_cursor` 非空，客户端将它放入下一次 GET 的 `x-backplane-revocation-cursor` 请求头，继续读取同一目标的其余撤销请求。最后一页同时返回当前指派。内置客户端自动翻页，前面的未确认项不会阻塞后续请求。离线时先撤销再创建的指派，会在重连时先处理旧停用指令。新实例确认后，旧实例未完成的请求标记为已替代。创建撤销请求时清理超过期限的记录和完成 30 天以上的记录。旧版客户端、无凭据的请求或其他目标收不到撤销。操作员应关注长期未确认的撤销并核查目标是否已经升级。

Telemetry 事件 `[:backplane, :plugins, :stale_receipt]` 记录过期回执次数，`[:backplane, :plugins, :revocations]` 记录本批待处理数。宿主 `[:backplane, :host_agent, :plugin_poll]` 只使用 ok、partial、unavailable 三种结果标签。
