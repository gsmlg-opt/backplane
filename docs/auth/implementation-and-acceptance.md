# 公开账号与应用授权实施记录

2026-11-29，在 `9a433e05` 基线的当前工作区实施。设计要求、迁移命令和浏览器操作分别见[设计](user-system-design-implementation.md)、[身份迁移与第三方登录手册](federation-and-cutover.md)及[浏览器验收记录](browser-verification.md)。

## 用户和应用如何使用

普通用户在 API origin 打开 `/login`，完成密码或已配置的第三方登录。如果账号有 TOTP，先进入五分钟的第二因素挑战。完整认证后进入 `/account`，可以管理个人资料、登录方式、会话和应用授权。退出当前网页、撤销其他浏览器会话、撤销一个应用和撤销全部应用分别有独立的 POST 操作。恢复码只在生成时展示。已验证邮箱首次使用一组恢复码时收到安全通知。默认由运维人员邀请新用户。

运维人员通过专用访问堡垒进入后台。开发和生产的后台均无需 Backplane 账号或应用登录。开发时可从 `http://localhost:4221/` 直接打开后台，管理公开用户、角色和登录提供商。

Auth → RBAC → Users 可新增账号、编辑资料和多个角色，以及单独设置或修改密码。角色用于账号分组。未选择角色的账号使用 `default_user`（界面显示 `default user`）。Auth → RBAC → Roles 管理角色名称和显示标签。

应用从同一 origin 的 OIDC discovery 开始。后端 Web 应用注册 confidential client，原生应用注册 public client 并使用系统浏览器。注册精确的回调 URI 和相应资源、scopes。应用生成随机 state、nonce 和 PKCE verifier，保存至本次登录会话，发送 S256 challenge。回调时核对 state 和响应 issuer，通过已公布的 token endpoint 兑换授权码；Web 客户端使用其服务端凭据。根据 discovery 的 JWKS 验签，并核对 ID token 的 issuer、audience、过期时间和 nonce。用稳定的 sub 关联本地用户。应用只在需要相应资料时申请 email 或 profile。请求资源令牌时，授权和授权码兑换携带同一个规范 resource URI。刷新可省略 resource 以继承原资源。独立应用若需即时撤权，应在线查询 introspection。使用仅离线验签的应用需要自行管控 access token 有效期。[OIDC Core](https://openid.net/specs/openid-connect-core-1_0.html) · [RFC 8252](https://www.rfc-editor.org/rfc/rfc8252)

ChatGPT 的配置入口使用公开 HTTPS MCP URL。先从 401 的 WWW-Authenticate 获取 protected-resource metadata，核对资源与 authorization server 的规范地址。静态注册方式填写管理页面实际显示的精确回调。使用 CIMD 时，运维方为每个受信文档指定资源和 scope，并预先建立对应 scope。使用运行中节点的受信 release 控制台更新 PostgreSQL 设置，所有节点应读取同一策略。部署时显式指定应用配置会覆盖数据库默认策略。下面是只申请一个已存在工具权限的配置示例，需将工具前缀替换为实例实际允许的前缀。[OpenAI 客户端配置说明](https://developers.openai.com/plugins/build/auth) · [MCP 授权规范](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization)

```elixir
Backplane.Settings.set("auth.oauth.cimd_sources", %{
  "https://chatgpt.com/oauth/client.json" => %{
    "resources" => ["mcp"],
    "scopes" => ["day::now"]
  }
})
```

外部文档标识出现在协议响应中，内部外键继续使用 UUID。服务仅在配置了受信来源时宣告支持 CIMD。它检查 HTTPS、DNS 地址、TLS 名称、返回大小、类型与回调，固定已验证的目标 IP，拒绝重定向。本版与支持 public client 的元数据协商 `none`，执行 S256 PKCE。令牌权限取决于运维授权、当前角色、用户同意及资源策略。连接 ChatGPT 时按管理页给出的 client ID 和回调逐字登记，两种回调模式不能互换。实际公开元数据已通过应用自己的获取器读取和解析；完整 ChatGPT 会话仍须在可从公网访问的实例中验收。[ChatGPT 当前元数据](https://chatgpt.com/oauth/client.json)

## 运维配置

- 设置 `BACKPLANE_API_URL` 和 `BACKPLANE_ADMIN_URL` 为两个稳定的 HTTPS origin，分别配置反向代理和证书。API origin 同时是 OAuth issuer，公开账号使用 API 的 host-only 会话 Cookie，生产开启 Secure 和 HttpOnly。Admin origin 由专用访问堡垒限制访问。
- Admin 的 **System → Config → Public accounts** 可切换公开注册、设置经 Postmark 验证的发件地址并选择 service 类型的 API 凭据。先在凭据库创建 Postmark Server Token。启用邮件后再开放注册。服务端将一次性链接加密写入 challenge，Styx 作业只携带记录 ID，投递成功即清除内容。邮件服务缺失时，公开注册、验证和恢复显示相应状态。开发和测试可使用受控进程邮箱。
- 通过 `mix auth.operator invite EMAIL` 为用户排队发送邀请。已有地址换绑只在用户确认新地址后生效。密码修改、恢复以及关键 MFA 变更更新安全版本；重新登录时仍执行现有的本地 MFA。
- 在 **Auth → Sign-in Providers** 选择 GitHub、Google 或 Apple，登记 API origin 对应的回调并选择 vault 凭据。Apple 还需要 Team ID、Key ID 和 Sign in with Apple 私钥。issuer、所需权限、配置轮换和失效处理见[提供商操作表](federation-and-cutover.md)。
- 注册、通知与交互时限使用现有 Settings。时限键前缀为 `auth.ttl.`，单位秒。transaction/enrollment 默认 600，mfa_challenge/recent 默认 300，verify/reset/invite 分别为 86400、1200、259200，session/idle 为 86400/43200。OAuth 注册设置及上限独立管理，授权码 60 秒、access token 600 秒、refresh family 默认空闲 30 天、绝对 90 天。既有静态客户端超限或缺少 S256 时，先按 preflight 报告升级。
- 生产启动要求已完成 canonical cutover；MCP、LLM、Skill 和命名资源执行 required 策略。机器访问保留已签发的 `bp2_` 凭据和 host-agent 流程。数据库切换会影响旧人工会话与授权。发布失败时保留维护模式并 forward-fix，部署回退需要另行验证经过演练的目标版本。[发布顺序与回滚边界](federation-and-cutover.md)

## 权限和持久化

`auth_users.id` 是 OAuth subject。密码独立散列，外部 identity 按 provider、issuer 和 subject 绑定。展示邮箱时，只有受控验证或受信第三方返回的相符证据才能产生 verified claim。同邮箱冲突引导用户先登录原账号再链接，避免错误合并。

浏览器持有不透明随机引用。服务端校验引用摘要、浏览器绑定、当前步骤、绝对期限和待操作账号。每个授权请求单独保存 client、回调、state、nonce、PKCE、resource 和原始 scope。登录/MFA 完成后，按客户端和目标资源策略计算活跃账号可同意的已注册 scope 与 OIDC scope。显示页面记录集合和策略指纹，签发前再核查。拒绝和可信协议错误仅返回已登记的回调，携带原 state 和 issuer。无法建立回调信任时在本域报错。

用户、client 和 resource 确定一项 grant。access token 与授权码都有 grant 修订、安全版本和权限版本快照。刷新链有独立 family UUID 和代数。授权确认、代码消费、刷新轮换、签名、快照和资源绑定均在相应的数据库事务内完成。只有提交后控制器才返回凭据。重放判定先验证客户端身份、作用域、目标资源和快照，再撤销对应 family。在线验证检查账号状态、客户端策略、用户授予的 consent、audience、token scope 和资源政策。共享 Memory/Skills 的读写范围由资源规则决定，provenance 用于追溯创建者。

## 验收矩阵

| 项 | 实际覆盖与边界 |
| --- | --- |
| A01 | Chrome 全新浏览器从 /login 登录并进入 /account，无需 OAuth 参数。 |
| A02 | 公开首页及文档的 Sign in / My account 导航通过 PageController 与门户路由测试。 |
| A03 | 兼容 GET/POST /oauth/login 和 POST /oauth/logout 走同一套登录流程。HTTP E2E 从旧入口继续原授权事务。 |
| A04 | 两个应用共享一个浏览器会话，分别创建事务并按相反顺序确认/拒绝；核对 client、scope、state 和授权码。资源及 verifier 错误另有 HTTP 覆盖。 |
| A05 | 认证领域和 HTTP 测试均验证启用 TOTP 的公开用户通过密码校验后还须完成 MFA，随后才能建立会话或继续应用授权。 |
| A06 | GitHub、Google、Apple 适配测试分别经过统一的本地 MFA 完成器。使用受控上游响应。 |
| A07 | 两条真正竞争的 PostgreSQL 连接尝试同一 TOTP 时间步，只有一个成功。覆盖可接受漂移与超窗拒绝。 |
| A08 | 恢复码和邮件挑战分别经过有锁竞争测试。HTTP 测试先 GET 预览，再 POST 消费。 |
| A09 | 密码重置后的旧会话被拒，下一次密码登录仍进入 MFA。验证与重置均经应用链接和受控邮箱。 |
| A10 | 同邮箱冲突、已有绑定无法转移、本人身份解绑以及最后有效方式保护经过领域测试。 |
| A11 | Chrome 两站点 Apple form_post 实测有/无原 cookie 两条路径。上游签名响应来自模拟 provider。[浏览器证据](browser-verification.md) |
| A12 | 跨账号替换 session、grant 或资料 owner 参数未影响原用户。identity 归属使用带 owner 查询并单独测试。 |
| A13 | Chrome 和 HTTP 测试核对拒绝回到受信 callback 并携带 access_denied、原 state 和 iss；无效 client/回调在本域失败。 |
| A14 | 已展示 consent 后调整 client scope，确认请求返回 invalid_scope 且无授权码、无 grant。资源 HTTP 用例核对默认 scope 交集。 |
| A15 | 通过 HTTP 获取 JWKS 验证 ID token 签名。ID token 和 UserInfo 使用相同的 email/profile 披露函数，包含真实邮箱验证状态。 |
| A16 | 已登录/匿名的 prompt=none、prompt=login、max_age=0 及已有 grant 均有 HTTP 用例。核心轮换测试核对原始 auth_time 和 amr。 |
| A17 | 同一授权码在独立数据库连接并发兑换，只有一条有效后继链。 |
| A18 | 同一 refresh 的并发和重放、错误 client、错误资源、另一条 family 的隔离经数据库及 HTTP 测试。 |
| A19 | 签名、audience 和真实数据库绑定约束注入故障。回滚后无可用后继 token；修复条件后可重试原凭据。 |
| A20 | 以前的双 BEAM 实测基于角色撤权策略，详见[历史记录](federation-and-cutover.md)。现行撤权验收检查账号安全状态、客户端策略和 consent 的跨节点失效。 |
| A21 | MCP、LLM、Skill 和命名 endpoint 经路由授权、兑换与刷新，互换资源或不匹配 audience 的请求被拒。 |
| A22 | 实际授权与兑换取得 Skill token，刷新后读取 catalog 并创建 skill。 |
| A23 | 独立数据库按旧版本库的迁移建立静态 client，再运行新迁移。验证 UUID、secret、redirect、subject 保留；预检报告列出超限和 PKCE 配置。 |
| A24 | CIMD HTTP E2E 仅替换文档传输。核对协议 URL、内部 UUID、固定地址 HTTPS fetch、本地策略变更、签发及 introspection；另从真实公开地址读取 ChatGPT 文档。 |
| A25 | discovery、成功和可信错误回调均核对 RFC 9207 issuer。 |
| A26 | 不同用户和 OAuth client 读取同一共享 Memory，创建者 provenance 保留，缺写权限的操作返回 403。Skill 共享目录和写 scope 有路由回归。 |
| A27 | bp2_ 凭据、认证缓存、host-agent 连接和通道在原机器流程中通过回归。 |
| A28 | required 模式下零 client、关闭最后 client 和开启开发 bypass 均不能开放资源。另测缓存不可用时 503 和匿名访问 discovery。 |
| A29 | 后台访问回归覆盖空用户库、无登录 Cookie 的首页和用户管理页。 |
| A30 | 后台访问回归通过 LiveView 创建公开用户，检查 Auth 审计记录对应的用户和 `admin_ui` 操作者。 |
| A31 | 旧 UUID/sub 保持稳定，冲突会阻断切换，重跑幂等。旧邮箱验证和凭据状态按迁移规则处理。 |
| A32 | Chrome 桌面和 390px 手机、两种主题、键盘、错误恢复、真实 CSS/JS、关闭脚本均有记录。[浏览器验收](browser-verification.md) |
| A33 | 合成敏感标记验证框架默认日志、项目 RuntimeSink、OAuth SQL 及缓存遥测。按批清理过期事务/挑战/factor，另测连续清理两批 federation 事务。自定义遥测订阅者与反向代理独立配置。 |
| A34 | ChatGPT 公共 CIMD 获取成功。ChatGPT 产品内连接、真实第三方账号、Postmark 外投及独立 Flutter 客户端尚未联调。 |
| A35 | 签名或已验证的第三方邮箱仍必须满足邀请/开放注册策略；覆盖缺邮箱补全、错误邀请回滚和绑定冲突。 |
| A36 | social-only step-up 绑定原 user/session，切换账号失败；适配器的静默回调不能取代要求的本地第二因素。 |
| A37 | 公开用户角色用于账号分组，未选择时采用 `default_user`。账号状态和 TOTP 按公开认证策略生效。后台可从堡垒直接访问。 |
| A38 | 运行手册给出维护模式、备份和 forward-fix 流程。对旧二进制直接回滚没有已验证兼容目标。 |

真实外部验收需要已部署且可从外部到达的 HTTPS origin、第三方应用凭据和获准使用的测试账号。ChatGPT 侧登记该实例、从管理页面抄录实际回调，观察正常同意与拒绝、允许与拒绝的工具、撤销后重新访问。GitHub、Google、Apple 各走一次首次准入及已有绑定登录，验证本地 TOTP，Apple 另查跨站 POST 与丢失 cookie 的结果。Postmark 从经验证的域发往指定测试收件人并实际确认链接。报告应记录日期、环境、客户端类型、状态码和结果，凭据及链接值省略。

## 本地验证命令与结果

2026-11-29 恢复堡垒访问时，在用户表为空的开发库上重启网关。独立 Chrome 会话访问 4221 首页转到 `/dashboard/overview`，LiveView 已连接。直接访问 `/auth/rbac/users` 返回 200。4220 匿名访问 `/account` 返回 303 到 `/login`。该轮 System、Auth、Admin 和公开 API 共运行 405 项测试，404 项通过。唯一失败是已有的 System 移动侧栏测试，其预期分组缺少 Diagnostics。

使用项目 Nix 环境的 Elixir 1.18.5、OTP 28 和 PostgreSQL。从仓库根目录运行以下命令，使用专用测试分区应用数据库迁移并验证改动。

```sh
export MIX_ENV=test
export MIX_TEST_PARTITION=_auth_acceptance
mix do --app backplane_system cmd mix ecto.create
mix ecto.migrate
mix compile --warnings-as-errors
mix test --warnings-as-errors \
  apps/backplane_oauth/test apps/backplane_auth/test \
  apps/backplane_api/test/backplane/api/{auth,page_controller_test.exs,endpoints_mcp_test.exs,endpoints_llm_test.exs,skill_protocol_events_test.exs,skill_protocol_router_test.exs,skill_protocol_http_integration_test.exs} \
  apps/backplane_admin/test/backplane/admin/{operator_access_test.exs,controllers/oauth_callback_controller_test.exs,live/auth_settings_live_test.exs,live/auth_federation_live_test.exs,live/system_config_live_test.exs,live/system_config_secrethub_test.exs} \
  apps/backplane_mcp/test/backplane/transport/sse_http_test.exs \
  apps/backplane_llama/test/backplane/llm/resource_authorization_test.exs \
  apps/backplane_host_agent/test/backplane/host_agent/{connector,agent_channel}_test.exs \
  apps/backplane_system/test/backplane/{clients_test.exs,clients/auth_cache_test.exs}
mix run --no-start test/ci_workflow_test.exs
mix duskmoon_bundler.build backplane_api --tailwind
```

恢复受信网络后台入口前，账号与 OAuth 实施的集成测试共 **509 项，0 失败**。OAuth core 12、System 42、Auth 196、LLM 10、MCP 4、Admin 55、host-agent 10、API 180。该次 CI workflow 检查另有 9 项通过，共享 Memory 另有 48 项通过。迁移预检和双 BEAM 进程资源授权验证见[运行手册](federation-and-cutover.md)。

同一轮检查中，164 个已修改的 Elixir 文件通过格式检查，`git diff --check`、公开资产构建和相关 HEEx 格式检查通过。`mix credo --strict` 报告基线中的 Duskmoon Bundler 上游 TODO（原始 `config/config.exs` 第 100 行）。Umbrella `mix dialyzer --format short` 报告 19 项范围外诊断，涉及 Markdown 预览、Agent Runtime、Diagnostics、LLM Router、MCP/Skill 协议及既有测试 fixture 类型。

日志检查以实际应用接入的记录器为边界。测试捕获公开页面的 debug 日志，并以真实 control event 验证 RuntimeSink 已运行。合成密码、OTP、邮件链接和 MFA 重定向 handle 均未出现在输出。订阅 Phoenix 通用遥测的第三方处理器能访问 Plug.Conn；反向代理的 URL/query 访问日志也有独立配置，部署验收需检查这两处。
