# 用户迁移与第三方登录运行手册

## 身份切换

在完成编译的源码环境使用 `mix auth.preflight`。打包环境使用以下只读命令。

```sh
bin/backplane eval 'Backplane.Auth.IdentityMigration.Command.preflight()'
```

预检输出 JSON。发生冲突时命令输出相同的报告并以失败状态退出。报告中的 ID 可在受信维护环境中用于对账。报告省略邮箱、密码哈希、完整 OAuth 令牌、凭据以及原始第三方 claims。

- `counts` 报告来源表、canonical 表、第三方配置及迁移映射的记录数量。
- `conflicts` 报告 UUID 重叠、规范化邮箱重叠、缺失的 identity 引用、无法确认的 issuer、重复的 issuer 与 subject，以及仍有有效凭据但找不到用户的 OAuth subject。逐项查验用户及提供商记录。保留已有 `auth_users.id` 与原 OAuth subject。涉及重新映射时，先根据 `oauth_subjects` 确认受影响应用并与维护者制定明确的迁移方案。
- `oauth_clients` 报告需要 S256 PKCE、认证方法升级或 TTL 复核的客户端。应用升级时先验证已注册的精确回调、S256 verifier、匹配的客户端认证方式与重新授权路径。短期建议值为授权码 60 秒、access token 600 秒、ID token 3,600 秒和 refresh idle 30 天。
- `named_resources` 与 `resource_policy` 报告已配置资源、机器客户端数量及 legacy bypass。生产 required 策略优先于旧 bypass。
- `legacy_users_without_enabled_identity` 列出无已启用迁移身份的活跃旧用户。核对其替代登录或恢复方案。
- `legacy_sessions` 和 `oauth_subjects` 的有效凭据计数用于估计重新登录及授权的影响。原 OAuth 应用使用稳定 UUID，因此迁移保留的一对一账号继续关联原应用账号。旧网页会话和应用令牌需要重新获取。

部署顺序如下。

1. 从维护环境运行预检。出现冲突时保留原有账号记录，使用明确的归属及来源证据处理后重新运行预检。
2. 关闭进入网关的用户流量并停止所有旧版和新版节点。确认数据库备份与后台访问堡垒配置。
3. 运行 `mix ecto.migrate`。打包环境运行 `bin/backplane migrate`。
4. 运行 `mix auth.migrate_identities --confirm-maintenance`。打包环境运行以下等价命令。
5. 重跑预检，检查 `cutover_complete` 和映射数量，再启动新版本并完成浏览器验收。

```sh
bin/backplane eval 'Backplane.Auth.IdentityMigration.Command.cutover()'
```

切换命令在一个数据库事务内锁定相关表、再次预检、导入账号与第三方绑定、撤销旧凭据并设置切换标记。旧用户保留 UUID 与账号状态。已被旧 OAuth 凭据使用的 subject 对应至同一个 UUID。导入账号的邮箱初始为未验证。历史 OIDC 绑定需要记录中的 issuer 与 subject 匹配旧受信配置，GitHub 绑定需要固定的官方 User API 和匹配的数字账号 ID。保留来源及映射用于对账。

数据库触发器在切换后阻止旧 `users` 和 `user_identities` 写入。多次执行成功命令会返回 `already_complete`。出现冲突或数据库约束失败时整个事务回滚。首次发布出现身份切换或授权问题时，保持维护模式并向前修复。恢复备份后在重新接入流量前，必须使用独立 epoch 或全量失效流程重新撤销旧网页会话和应用凭据。

### 后台访问与公开用户邀请

部署侧通过专用访问堡垒提供 Admin。开发和生产均可在没有 Backplane 用户的情况下直接访问后台。数据库迁移会停用早期开发版安装的内置后台 OAuth 客户端。

可从受信主机发出公开用户邀请。先在后台配置发件地址和邮件服务凭据。

```sh
mix auth.operator invite EMAIL
```

本地空测试库通过了源码预检，并在网关停机时执行 `mix auth.migrate_identities --confirm-maintenance`。后续预检返回 `cutover_complete: true`。发布包的 `migrate` 转发与 `eval` 命令沿用现有 release wrapper。

## 提供商设置

第三方提供商复用 `auth_providers`，由运维人员在后台 Auth → Sign-in Providers 管理。先将密钥保存为 System → Credentials 中的 service 凭据，再在提供商配置中选择该引用。保存时复制该版本的加密凭据。轮换时重新选择新的凭据，使配置版本随之更新。受信主机也可调用 `Backplane.Accounts.create_auth_provider/1`、`update_auth_provider/2` 和 `rotate_auth_provider_secret/2`。统一使用公开 API origin，加上表中的回调路径，域名和路径需与提供商完全匹配。

| 提供商 | slug | kind | issuer | 回调路径 | 凭据 |
| --- | --- | --- | --- | --- | --- |
| GitHub OAuth App | `github` | `oauth2` | `https://github.com` | `/login/providers/github/callback` | Client ID、client secret |
| Google Web application | `google` | `oidc` | `https://accounts.google.com` | `/login/providers/google/callback` | Client ID、client secret |
| Sign in with Apple Services ID | `apple` | `oidc` | `https://appleid.apple.com` | `/login/providers/apple/callback` | Services ID、PEM 私钥、Team ID、Key ID |

将 Apple Team ID 与 Key ID 存入 `metadata` 的 `team_id` 和 `key_id`，将 Sign in with Apple 的私钥交给服务作为 `client_secret` 加密保存。运行时为每次交换签发 ES256 client secret JWT。Apple 浏览器回调使用 `form_post`。原浏览器可以在本域顶层 GET 恢复关联，随后通过与密码账户相同的 MFA 流程。GitHub 请求身份与邮箱权限，从 User API 获取数字 ID，从邮箱 API 读取主邮箱的验证状态。Google 验证 Discovery 元数据和签名 ID token。三个适配器使用固定的供应商端点和最小登录 scopes。

配置可用性以启用状态、已知 issuer、可解密凭据以及 Apple 私钥和 JWT 配置为准。提供商是否接受凭据以实际授权和 token 交换为准。

第三方身份按 issuer 与 subject 绑定。相同邮箱的旧账号需要先完成登录，再从 Sign-in methods 显式绑定。首次注册应用本地邀请或公开注册策略。第三方没有可接受的已验证邮箱时，由现有邮件传输发送验证链接，用户需要在发起登录的浏览器中继续。默认邮箱验证只在成功完成账户创建时消费。

## 联调记录

测试环境使用实际签名的测试 JWT 与模拟提供商 HTTP 响应。真实 GitHub、Google、Apple 凭据及 Apple 跨站浏览器行为需要逐项记录。启用每个提供商后，在实际注册的 API origin 上分别验证正常登录、取消、错误反馈、先通过第三方后完成本地 TOTP、账号绑定与解绑。额外验证 Apple 首次授权姓名、relay 邮箱、跨域 POST 和原浏览器 continuation。

### 双网关撤权与共享 Memory 的历史记录

以下实测发生于角色 scope 参与 OAuth 策略时。现行实现将角色用于账号分组，应用访问由账号状态、client、consent、token scope、audience 和资源策略约束。现行跨节点复验可在 A 撤销写入方的 grant，再用原凭据检查 B 的对应响应。

在一次性 PostgreSQL 测试库中执行全部迁移。以相同的 `MIX_ENV=test`、`MIX_TEST_PARTITION`、签名设置和数据库启动两个独立 BEAM 进程。将 A、B 的 HTTP 监听分别设为 `127.0.0.1:48220` 和 `127.0.0.1:48221`，共享 issuer 和 `api_url` `http://127.0.0.1:48220`。通过 `iex -S mix run --no-start` 启动源码环境时，启动 `:backplane_api` 前设置 endpoint `server: true`、对应的 `http` 地址、`Backplane.Repo` 的 `pool: DBConnection.ConnectionPool`，并将 `:backplane_auth` 的 `:resource_auth_mode` 设为 `:required`。测试库的 loopback HTTP 依赖本仓库测试环境的显式允许。启动 `:backplane_api` 和 `:backplane_memory`。

1. 在 A 使用 `Accounts.create_user/1` 与 `Accounts.set_password/2` 创建两个测试用户，用 `OAuth.create_client/1` 创建两个独立的 confidential client。两者使用相同的指定测试回调 URI，允许 MCP resource 和 `openid memory::get memory::remember` scopes。给写入方的测试角色分配 `memory::get`、`memory::remember`，给读取方只分配 `memory::get`。通过 `RBAC.assign_user_role/2` 绑定角色。
2. 分别通过 A 的 `/oauth/authorize`、`/login` 和 consent 流程完成 Authorization Code + S256 PKCE，在 A 的 `/oauth/token` 兑换。请求资源为 issuer 加 `/mcp`。记录 callback 的 state 与 issuer 校验结果。测试中专用客户端启用 `trusted_first_party`，允许在服务器验证权限后完成自动 consent。将客户端凭据与令牌仅保留在测试进程内。
3. 在 B 刷新写入方凭据并保留新 access/refresh 对。对两个 access token 分别发送 `POST /mcp` 的 `initialize`，使用返回的 `Mcp-Session-Id` 继续操作。用写入方调用 `memory::remember` 并设置测试 host 来源。用读取方 `memory::get` 读取刚创建的同一个记录 ID，核对 provenance 与写入来源一致。读取方的 `memory::remember` 返回 403。
4. 在 B 用写入方 access token 请求 `/oauth/userinfo`，确认返回写入方 subject。以写入方 client 认证调用 `/oauth/introspect`，确认 `active:true`。
5. 在 A 调用 `RBAC.revoke_user_role/2`，等待数据库提交成功。保留 B 进程、原 MCP session 和客户端配置，在 B 重新验证此前的写入方凭据。以下是本地双 BEAM、HTTP 和 PostgreSQL 实测结果。

| B 上的请求 | A 撤权提交后的结果 |
| --- | --- |
| 写入方 `GET /oauth/userinfo` | HTTP 401 `invalid_token` |
| 写入方 `POST /oauth/introspect` | HTTP 200 `active:false` |
| 写入方 `POST /oauth/token` refresh | HTTP 400 `invalid_grant` |
| 写入方既有 MCP session 调用 `memory::get` | HTTP 401 |
| 读取方既有 MCP session 调用 `memory::get` | 成功，仍返回同一共享记录 |

这组实测覆盖跨进程角色撤权、当前请求重新鉴权，以及两个独立 OAuth 客户端对同一条 Memory 记录的 scope 控制。生产拓扑、网络分区和真实外部应用在各自环境验收。Memory 自动回归命令如下。

```sh
MIX_ENV=test mix test apps/backplane_memory/test/backplane/memory/{tools,records,records_list}_test.exs
```
