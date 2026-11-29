# Backplane 用户系统、公开登录与 OAuth/OIDC 设计实施文档

## 文档信息

| 项目 | 内容 |
| --- | --- |
| 版本 | 1.0 |
| 日期 | 2026-11-29（Asia/Shanghai） |
| 仓库 | https://github.com/gsmlg-opt/backplane |
| 项目标签 | project: backplane |
| 建议落库路径 | `docs/auth/user-system-design-implementation.md` |
| 状态 | 用户已确认功能方向并要求交由 Codex 实施；本文为待实施设计 |
| 详细源码审查基线 | `0cb154bbe90ae394fbf4c9d422bf2896fc90db36` |
| 成文时主分支复核 | `9a433e05a5bc538934dfa514a4d0b3288d81e511`；与详细审查基线相比新增 3 个提交，Auth/OAuth 核心未变；已核对 DESIGN.md 与 Admin router 差异 |
| 交付形式 | 一份文档，包含设计、实施任务、迁移、验收和 Codex 执行要求 |

**目标：让用户直接在 backplane_api 的公开网页登录、管理自己的账号与安全设置，并让 ChatGPT MCP 客户端及自有 App 通过 Backplane 的 OAuth/OIDC 服务登录和获得资源访问授权。**

用户明确要求：账号与密码、用户登录、TOTP 配置、GitHub/Google/Apple 登录、Backplane 作为 OAuth provider、ChatGPT 访问 MCP 时完成 OAuth 登录，以及其他 App 使用 Backplane 账号访问这里的数据资源。登录页面属于 `backplane_api`。运维人员从受信网络直接打开 `backplane_admin`（开发端口 4221），无需账号或应用内登录。

除第 2 节的源码基线外，本文新增模块、字段、路由、配置和验收均为目标设计，不代表已实现、已测试、已发布或已部署。本文中的默认值是本轮实施选择，可在有证据的兼容性约束下调整；调整须记录原因，并保持安全和用户体验契约。

---

## 1. 范围与必须交付的结果

### 1.1 功能要求

| 编号 | 必须交付 |
| --- | --- |
| R01 | 用户在全新浏览器中直接打开 API origin 的 `/login`，无需任何 OAuth 参数即可登录 |
| R02 | 普通登录成功进入 `/account`，拥有可操作的账号中心 |
| R03 | 本地邮箱和密码、GitHub、Google、Apple 最终归属同一个 canonical 用户体系 |
| R04 | 支持账号创建/邀请、可配置的公开注册、邮箱验证、密码修改与恢复 |
| R05 | 支持 TOTP 绑定、确认、登录验证、关闭、恢复码及近期认证 |
| R06 | 支持查看与撤销本人登录会话、绑定身份和已授权应用 |
| R07 | 自有 Web/原生 App 使用 OIDC Authorization Code + PKCE 登录 |
| R08 | ChatGPT 通过 discovery、授权登录、资源绑定的 token 访问 MCP |
| R09 | OAuth client、活跃账号、用户 consent 和 resource policy 共同约束应用访问 |
| R10 | 账号安全对象严格按用户隔离；共享业务资源按明确的实例策略授权 |
| R11 | 保留已有静态 OAuth client、稳定 subject、命名 endpoint 和机器凭据的兼容性 |
| R12 | 管理端保持受信网络入口，数据库中没有用户时也可直接访问 |
| R13 | 新界面使用现有 Phoenix、HEEx、Duskmoon 和资产链路，具备实际浏览器验收 |
| R14 | 提供数据库迁移、故障恢复与真实客户端联调说明 |

### 1.2 本轮默认决策

1. 以 `Backplane.Auth.Accounts` 和 `auth_users.id` 为唯一账号主体，保留现有 OAuth `sub` 的稳定性。
2. 公开门户第一版采用 **Phoenix Controller + HEEx + 原生表单**；登录、会话 cookie 写入和协议回调均在 controller 完成。
3. `backplane_api` 已有公开页面和资产入口，可直接扩展；不为账号页新增独立端口或前端工程。
4. 注册默认为邀请制，公开自助注册为可配置选项。公开用户的角色由运维人员分配，用于账号分组。没有选定角色时使用 `default_user`，界面显示 `default user`。
5. 本地密码是一种可选凭据；仅使用第三方登录的账号可以没有密码。
6. 本地 TOTP 对所有登录来源执行同一策略。第一版不凭未经明确认可的上游 MFA 声明跳过本地 TOTP。
7. 当前 memory、skills、plugins、模型和实例配置的上游工具保持既有共享语义。新增私有安全对象做 owner 校验。
8. 本轮不新增 organization/tenant/workspace 层级，不迁移全量 memory 为每用户私有，不建立每用户上游 MCP 凭据池。
9. 机器身份继续使用既有 `bp2_` 与 host-agent 认证，不要求无人值守任务进行 TOTP。
10. 支持静态客户端、CIMD 和按名称配置的动态客户端注册（DCR）。
11. 生产资源认证由显式 `required` 策略决定，不能因删除最后一个 client 自动开放。
12. 实现与测试在本仓库进行；提交、推送、发布、生产数据迁移和部署遵守当前用户授权及仓库规则，本文不授权自动执行这些发布动作。

### 1.3 文档与旧设计的关系

`2026-06-30-backplane-auth-service-design.md` 中本地账号/OIDC 的分层可继续沿用；其中“社交登录不在 v1 范围”等阶段性排除项，被本轮明确需求扩展。`2026-07-22-chatgpt-compatible-resource-oauth-design.md` 中 resource/audience 隔离继续保留；其不实现 CIMD 的阶段边界由本轮扩展。不得把旧计划的完成勾选或库能力当作用户可用功能已经落地。[B03] [B04]

---

## 2. 当前源码基线与需要修正的缺口

### 2.1 已存在、应复用的能力

| 能力 | 基线事实 | 主要位置 |
| --- | --- | --- |
| 本地账号与密码 | 邮箱登录、Bcrypt、用户启停、密码独立存储 | `Backplane.Auth.Accounts` |
| 浏览器 session | DB 中保存 token hash、有效期、撤销状态、IP/UA | `auth_sessions` |
| 登录/退出 | `/oauth/login` 简单 HTML 表单，成功后恢复 OAuth 或跳根页面 | API `Auth.LoginController` |
| OAuth/OIDC | code、S256 PKCE、public/confidential client、refresh、revoke、introspect、ID token、UserInfo、JWKS | `backplane_auth` / `backplane_oauth` |
| 资源认证 | MCP、LLM、命名 endpoint 的资源和 audience 绑定 | `Resources` / `TokenResources` / `ResourceAuthPlug` |
| RBAC | 角色、角色 scope、用户角色关联 | `Backplane.Auth.RBAC` |
| 外部登录领域引擎 | 旧用户体系上的 state/nonce/PKCE、token exchange、OIDC 验证 | `Backplane.Accounts.FederatedLogin` |
| 管理页面 | 用户、OAuth clients、roles、审计等运维界面 | `backplane_admin` |

依据：[B05] [B06] [B07] [B08] [B09] [B10]。仓库已有 OIDC 和 MCP OAuth E2E 测试，但本次成文没有执行测试，也没有用真实 ChatGPT 或三个登录提供商完成联调。[B19] [B20]

### 2.2 本轮必须处理的真实缺口

1. **两套用户表未统一。** 旧 federation 使用 `users/user_identities/auth_providers`，正式 OAuth 使用 `auth_users`。当前没有将旧 federation 接入正式登录的生产 HTTP 链路。[B05] [B07]
2. **公开登录不是完整门户。** `/oauth/login` 使用控制器拼接 HTML；无 pending OAuth 时跳 `/`，没有个人账号中心。[B06]
3. **邮箱可信度错误。** `ResourceOwners` 和 UserInfo 把 `email_verified` 写为 true；ID token 的额外 claims 没有遵循与 UserInfo 一致的 scope 过滤。[B11] [B12]
4. **第一因素与完整登录未分离。** 密码成功即写登录成功审计、建立 session、继续发 code。加入 MFA 后必须改变这个完成边界。[B05] [B06]
5. **待授权状态只有一个 cookie 槽。** `pending_oauth_authorize` 和 `pending_oauth_client_id` 不能可靠承载多标签页、多步骤登录。[B13]
6. **没有用户 consent/grant 生命周期。** 登录且权限校验通过后直接签发 code，不能查看或撤销个人对应用的授权。[B13]
7. **角色撤销不等于旧 token 撤权。** 当前 token 检查用户 active/client enabled，但不重新校验当前角色权限；refresh 继承旧 scope。[B09] [B14] [B15]
8. **CIMD 与响应 issuer 未接通。** client lookup 要求 UUID，metadata 无 CIMD/RFC 9207 支持，authorization response 无 `iss`。[B08] [B10] [B13]
9. **Skill Protocol 的 OAuth 签发仍未接通。** 虽有 metadata 和鉴权入口，`oauth_bindable?(:skill_protocol)` 仍为 false。[B16]
10. **管理端保持受信网络入口。** 访问控制由部署侧的专用访问堡垒承担。[B17]
11. **数据共享是既有设计。** memory 明确是全局共享，provenance 不授权。本轮不能把它误判为新增账号后的隔离实现。[B18]
12. **并发一次性消费需要验证和加固。** 当前 core 存在验证、创建 successor、撤销旧凭据分步执行的路径；应以真实并发和故障注入确认，并在数据库层保证原子性，不能只在 controller 外包一层 transaction 就宣称解决。[B15]

---

## 3. 架构与代码归属

### 3.1 应用边界

| 应用 | 本轮职责 |
| --- | --- |
| `backplane_auth` | 用户、外部身份、密码、TOTP、认证事务、浏览器会话、授权 grant、版本与撤销策略、通知编排 |
| `backplane_oauth` | 通用 OAuth/OIDC 协议内核、PKCE、code/refresh 原子消费、token、签名、认证事件传递、CIMD 协议标识 |
| `backplane_api` | 公开登录/账号中心/回调/consent 的 HTML 和 HTTP adapter；协议与资源入口 |
| `backplane_admin` | 受信网络上的运维 UI，管理公开账号、角色、OAuth 客户端和提供商 |
| `backplane_system` | 共享 Repo、迁移、加密基础设施、基础设置和必要的邮件传输基础设施 |
| 各业务 app | 继续拥有自己的资源操作和共享/私有策略，不把业务数据权限全部塞进登录 controller |

领域函数返回明确的结果数据，由 controller 决定 HTML、redirect 或 JSON。纯校验与策略计算和数据库/网络副作用分开，避免一个通用 Auth 模块承担所有职责。`backplane_oauth` 不直接依赖用户表、TOTP 或 Phoenix UI。

```mermaid
flowchart TD
    Browser["用户浏览器"] --> Portal["backplane_api 登录与账号页"]
    Provider["GitHub / Google / Apple"] --> Federation["外部身份适配"]
    Portal --> Auth["backplane_auth 身份与认证"]
    Federation --> Auth
    Auth --> Grant["会话与应用授权"]
    Grant --> Core["backplane_oauth 协议内核"]
    Client["ChatGPT 与自有 App"] <--> Core
    Client --> Resource["MCP / LLM / 数据资源"]
    Resource --> Policy["当前授权与资源策略"]
    Policy --> Grant
```

### 3.2 建议上下文

保持现有命名，按需要增加 `Identities`、`Federation`、`Authentication`、`LoginTransactions`、`MFA`、`Sessions`、`Grants`、`AuthorizationPolicy`、`Notifications`。这些是职责建议，不要求为了名称拆出大量空模块。

旧 `Backplane.Accounts` 只作为受控迁移兼容层；新功能不得继续向旧用户域写入。

---

## 4. backplane_api 的公开网页

### 4.1 必须同时支持的入口

**直接登录：** `GET /login` → 密码或第三方登录 → 必要的 TOTP → 正式 session → `/account`。

**应用登录：** `/oauth/authorize` → 校验并建立服务端事务 → `/login?transaction=<opaque-id>` → 同一认证流程 → consent/已授权策略 → 原应用 callback。

两种入口共享一个登录完成器。直接登录不能要求构造虚假的 client、redirect_uri 或 resource。

### 4.2 路由合同

以下路径相对于公开 API origin：

| 方法 | 路径 | 合同 |
| --- | --- | --- |
| GET | `/`、`/docs`、`/docs/:section` | 保留公开入口与文档；增加 Sign in / My account 导航 |
| GET | `/login` | 独立登录页；显示本地登录及已配置可用的第三方入口 |
| POST | `/login` | 验证第一因素，进入 MFA 或统一登录完成器 |
| POST | `/logout` | 撤销当前 API browser session，清理 cookie，303 返回登录页 |
| GET/POST | `/register` | 按注册策略提供注册；邀请制时显示明确的注册说明 |
| GET/POST | `/invitations/:token` | GET 展示；POST 接受并原子消费邀请 |
| GET/POST | `/email/verify/:token` | GET 展示确认；POST 验证邮箱并原子消费 |
| GET/POST | `/password/forgot` | 发起恢复；存在与不存在账号返回一致的公开结果 |
| GET/POST | `/password/reset/:token` | 展示重置表单；POST 消费凭据并修改密码 |
| GET/POST | `/login/mfa` | 仅用于有效、第一因素已通过的事务；验证 TOTP 或恢复码 |
| GET/POST | `/login/onboarding` | 新外部 identity 的准入与邮箱补全；不提供正式账号权限 |
| GET/POST | `/reauthenticate` | 为敏感操作或协议 step-up 完成近期认证 |
| POST | `/login/providers/:provider` | 用 CSRF 保护的请求建立 login/link 事务，再跳转第三方 |
| GET | `/login/providers/:provider/callback` | 验证适用 provider 的 GET 回调 |
| POST | `/login/providers/apple/callback` | Apple 专用 form_post 回调 |
| GET | `/login/resume/:continuation` | 完成需要恢复浏览器关联的 callback；不是凭 URL 就创建 session |
| GET | `/account` | 本人账号总览 |
| GET | `/account/profile` | 本人资料与邮箱状态 |
| GET | `/account/security` | 密码、TOTP、恢复码与安全操作 |
| GET | `/account/identities` | 已绑定登录身份及绑定/解绑 |
| GET | `/account/sessions` | 本人设备/会话及撤销 |
| GET | `/account/applications` | 本人 consent grants、资源、scope 与撤销 |
| GET/POST | `/oauth/consent` | 展示与确认服务器端已验证事务；拒绝也走 POST |
| GET | `/oauth/authorize` | 保留现有授权入口；本轮默认不额外扩展 POST 授权请求契约 |

账号变更操作使用具体 POST/PATCH/DELETE action：修改资料、改邮箱、重发验证、添加/修改密码、开始/确认/取消 TOTP enrollment、关闭 TOTP、重新生成恢复码、解绑 identity、撤销单会话/其他会话/全部会话、撤销 grant。不得用 GET 执行这些变更。

### 4.3 兼容入口

- 保留 `GET /oauth/login`、`POST /oauth/login`、`POST /oauth/logout`。
- GET 可规范化到 `/login`，只保留经过验证的服务器事务引用。
- POST 登录直接进入同一 action；禁止用重定向重新转发密码请求体。
- `POST /oauth/logout` 保持既有客户端所需的响应契约；新 `/logout` 提供网页跳转。
- 旧 cookie 字段通过明确的兼容读取或受控重新登录过渡，不制造第二套身份会话。

### 4.4 UI 交付要求

1. 登录页、错误页、MFA、恢复、consent 和账号页使用真实 HEEx 模板，不继续拼接整段 HTML 字符串。
2. 使用已安装版本的 `duskmoon_phoenix` 原生组件、Tailwind 语义 token、Duskmoon Bundler 与现有字体；不增加新设计系统。
3. 公开登录页使用简洁的表单布局；账号中心有 Profile / Security / Sign-in methods / Sessions / Applications 导航。
4. 公共门户是用户界面，属于 `backplane_api`。在 DESIGN.md 增加明确的适用说明，避免现有“业务管理 UI 在 admin”文字把账号页错误移入 admin。
5. 当前 DESIGN.md 已要求管理页用满主内容宽度；不要照旧基线的 `max-w-7xl` 约束重写管理页。公开认证表单可以有组件级可读宽度。
6. 使用现有 Gettext 习惯及英文 UI 文案；技术文档用中文。所有输入有 label，错误与对应字段关联。
7. 允许密码管理器、复制粘贴、密码显示切换；OTP 输入保留前导零，使用适当 autocomplete。
8. 未配置的 provider 不出现可点击但必定失败的登录按钮；“配置启用”与“凭据有效/可用”分别处理。
9. 基本认证流程在无客户端 JS 情况下可用；JS 仅增强交互。此方案不需要为了用户门户增加 API LiveView socket。
10. 验证桌面和约 390px 移动宽度、两种主题、键盘操作、错误恢复、真实静态资产加载。
11. 登录页和账号页不加载会接收账号、密码、OTP、token 的第三方分析脚本；二维码在本地生成。
12. 账号安全页面和认证回调设置适当的 `Cache-Control: no-store`，含恢复凭据的页面使用严格 Referrer-Policy。

---

## 5. 数据模型与核心不变量

字段名称可以按现有 Ecto 风格调整，但以下关系与语义必须存在。迁移继续放在 `apps/backplane_system/priv/repo/migrations`，schema/context 位于所属领域。

| 模型 | 必要职责与字段 |
| --- | --- |
| `auth_users` | 稳定 UUID、规范化登录邮箱/显示资料、active、真实邮箱验证事实、security_version、authorization_version；last_login_at 仅供展示 |
| 密码凭据 | 复用独立表；hash、changed_at、disabled_at；认证必须实际检查 disabled 状态 |
| 外部 provider 配置 | 类型、issuer/受控 endpoints、client 配置、凭据引用、启用状态、配置 revision |
| `auth_identities` | user_id、provider_id、稳定 issuer 与 subject、最小资料快照、验证来源、绑定时间；唯一约束防止一个外部身份归属两人 |
| `auth_login_transactions` | 随机 ID、purpose、browser_binding_hash、状态、expiry、消费时间、第一因素证据、目标用户、受控返回目标 |
| federation attempt | 关联 login transaction、provider、一次性 state、nonce、加密 PKCE verifier、回调处理状态、短期 continuation；允许独立表或有约束的子记录 |
| `auth_authorization_transactions` | 内部 client UUID/外部标识、精确 redirect、resource、requested_scopes/scope_omitted、认证后计算的 effective_scopes、downstream state/nonce/PKCE、prompt/max_age、browser/session/user 关联、状态与 expiry |
| `auth_sessions` | token hash、user_id、primary_authenticated_at、authenticated_at、mfa_verified_at、amr、security_version、expiry/revoked、设备信息 |
| TOTP factor | user_id、加密 secret、enrollment/active/revoked 状态、confirmed_at、last_accepted_step |
| recovery codes | factor/user 关联、随机 code 的摘要、created_at、used_at；代码只展示一次 |
| action challenges | invite/verify/reset/change-email 等 purpose、目标绑定、token 摘要、expiry、used_at、attempt 状态 |
| `auth_grants` | user × client × resource、用户同意的 scopes、revision、revoked_at、信任策略来源；身份登录也有相应的授权记录 |
| refresh families | 独立 family_id、grant_id、原始认证事件/设备关联、generation、状态、absolute/idle expiry |
| token 授权快照 | 关联 grant/family、用户/应用授权版本和安全版本、resource；与现有 oauth_tokens/token_resources 集成 |
| client 外部标识 | 不变的内部 UUID + 唯一 protocol/public identifier + 来源 static/cimd + metadata revision |
| audit | 复用现有 Auth.Audit，记录 actor、事件、结果、原因和非敏感关联 ID |
| migration mapping | 旧用户 ID → canonical ID、来源证据、处理状态、版本，用于可重复迁移和对账 |

约束：

- 普通 OAuth 应用不能通过 UserInfo 或业务 API 取得密码、TOTP secret、恢复码或上游登录 token。
- 新增登录事务凭据、邀请/邮件 action challenge、浏览器 session token 和恢复码只在凭据索引中保存摘要。
- 上述摘要规则不隐含重写现有 OAuth code/refresh/JWT 存储：当前 core 的 token value、refresh 与 predecessor lookup 有既定合同。本轮保留该存储兼容性，不声称 OAuth 存储已经全部 hash-only；除 core 必要记录外，不增加明文副本。若另行改变该合同，必须同时改造摘要查找、内部 lineage UUID 与 resource binding，并提供独立迁移和回归，不能顺手只替换某一列。
- 必须再次使用的 secret（TOTP、provider private key、PKCE verifier）使用现有加密基础设施，并限制读取路径。
- email 是可变属性，不作为外部身份主键。身份唯一键包含受信 provider/issuer 与 provider subject；不同 issuer 的相同 sub 不是同一身份。
- 所有账号私有对象从可信 session 的 user_id 查询；不接受客户端选择 owner。
- 旧 OAuth 存储与 token_resources 的兼容改造必须有迁移测试，不能只为统一表名破坏已有 token 验证。

---

## 6. 认证事务与会话

### 6.1 明确的认证阶段

```mermaid
stateDiagram-v2
    [*] --> Pending
    Pending --> PrimaryVerified: 密码或外部身份通过
    PrimaryVerified --> OnboardingRequired: 尚需准入或验证邮箱
    OnboardingRequired --> PrimaryVerified: 准入完成且认证证据有效
    PrimaryVerified --> MFARequired: 账号已启用 TOTP
    PrimaryVerified --> Authenticated: 无第二因素要求
    MFARequired --> Authenticated: TOTP 或恢复码通过
    Authenticated --> Completed: 会话建立并恢复目标
    Pending --> Terminated: 取消或失败
    PrimaryVerified --> Terminated: 过期或策略变化
    MFARequired --> Terminated: 过期或次数耗尽
    OnboardingRequired --> Terminated: 取消或过期
    Completed --> [*]
    Terminated --> [*]
```

1. 第一因素成功只产生短期事务证据，不创建正式登录态，不记录完整 `login.success`。
2. 完成当前用户要求的全部认证因素后，统一建立 session，轮换 session 标识，更新登录时间，记录完整成功审计。
3. 同一用户在其他设备登录，不能改变本 session 的 `auth_time`。刷新 token 也不产生新的认证时间。
4. 敏感操作的近期认证保存真实的方法和时间，不使用 user.last_login_at 推断。
5. 登陆过程中账号被禁用、密码/MFA 改变或 security_version 变化时，旧事务不能继续完成。

用户登录后可在 `/account/security` 设置 TOTP。首次设置需要近期认证，并在账号中心的确认步骤消费 TOTP 时间步。

### 6.2 浏览器关联与多标签页

- cookie 中仅保存浏览器关联值及适当的 session 引用；下游授权参数保存在服务端事务。
- 每次授权/登录操作有独立不可猜的 transaction ID，同一浏览器多个标签页互不覆盖。
- 事务 ID 不是单独足够的凭证；还必须校验浏览器关联、purpose、状态、TTL、必要的 user/session 绑定。
- 上游 provider 的 state/nonce/PKCE 与下游 App 的 state/nonce/PKCE 分别保存，不复用、不互相覆盖。
- 完成登录时轮换会话，但要按设计保留同一浏览器合法事务的关联；不能因刷新 cookie 让其他标签页串到错误用户。
- 已绑定用户的 link/reauth/consent 事务不能因其他标签页切换账号而静默改为新用户完成。
- 秘密不得出现在 return_to、日志、Referer、审计或错误文案中。

### 6.3 跳转规则

登录完成后的优先级：

1. 有效且仍允许的授权事务：进入 consent 或继续签发。
2. 已验证、保存在服务端事务中的本站返回路径。
3. `/account`。

本站返回目标只允许明确的相对路径，拒绝 scheme、host、`//host`、编码混淆和协议注入。OAuth callback 使用独立、已校验的 registered redirect，不经过普通 return_to 机制。

### 6.4 OIDC 交互要求

- `prompt=login`：产生新的认证事件，不能因已有 session 直接跳过。
- `prompt=none`：不得显示登录/MFA/consent 页面；需要交互时返回相应协议错误。
- `prompt=consent`：要求重新确认。
- `max_age`：基于本 session 的认证时间判断。
- unsupported prompt/acr 等参数按明确协议策略处理，不广告未实现能力。
- OAuth core 接收通用 authentication context；不要让 core 查询 Auth 用户/TOTP 表。

social-only 账号的 reauth 必须绑定当前 user/session，校验返回 identity 一致。重新得到 OAuth code 可能来自上游已有 SSO，不能据此声称用户刚重新输入了密码或完成更强认证。adapter 按已核验能力提供认证证据；敏感操作要求的强度无法满足时，使用本地 TOTP/恢复码或明确恢复策略，禁止伪造上游 auth_time。正常初次联邦登录仍可记录 Backplane 本次验证身份的时间，但不得把它宣传为上游刚完成密码/MFA。已登录用户在账号中心使用近期认证证据首次设置本地 TOTP。

---

## 7. 本地账号、邮件与恢复

### 7.1 创建、注册与邮箱

- 默认由后台运维人员邀请或创建账号。公开注册默认关闭。
- 所有创建 canonical 用户的入口共享注册准入策略，包括第三方 JIT provisioning。邀请制下陌生外部 identity 必须有有效邀请，或由已完整认证的现有账号显式绑定；provider 返回 verified email 不等于允许注册。关闭公开注册不影响已绑定用户正常登录。
- 新账号只获得账号中心和基本身份登录所需能力，不自动获得 memory、LLM、system 或管理员 scope。
- 活跃账号按客户端和资源策略授权已注册 scope 及标准 OIDC scope `openid/profile/email`。
- 本地邮箱只有在受控验证流程完成后标为 verified。
- 第三方已验证邮箱可作为该 provider 提供的证据，但不能自动验证另一个本地地址，也不能借此自动合并两个已有用户。
- 改邮箱先保存 pending 地址并验证；完成前继续使用原已验证地址，不中途锁死账号。
- GET 邮件链接仅展示确认页，不消费凭据，避免邮箱安全扫描器触发操作。POST 原子消费，并执行目的绑定和 CSRF 检查。

### 7.2 密码

新增和修改密码采用统一的长度规则，至少 8 个字符且最多 72 个 UTF-8 字节。使用现有 Bcrypt 验证和存量 hash，避免静默截断。UI 提供清楚的长度提示。

- 密码哈希只在设置或验证密码时执行；资源 API 不增加密码哈希计算。
- 验证 disabled_at、用户 active 和当前安全版本。
- 修改已有密码要求当前凭据或满足策略的近期重新认证；仅有普通 bearer token 不足以修改密码。
- 社交登录用户添加密码需要有效的账号控制权和已验证恢复邮箱。
- 密码恢复不自动移除 TOTP；重置后用户仍须满足 MFA。
- 对未知用户和错误密码使用统一公开错误；保留等价校验和分层速率限制。

### 7.3 邮件交付

基线相关 Auth 路径没有完整的验证/恢复邮件交付，因此它是实际交付项。

- 定义 Auth 通知接口，生产配置可用的 SMTP 或受控邮件服务 adapter；使用可靠现成传输实现，不自造 SMTP 协议。
- 按现有项目习惯复用 Styx 做投递重试/清理，不额外引入另一套任务框架。
- challenge 与通知投递状态需具有可靠关联；需要异步保留邮件内容时，对其中一次性凭据加密，发送后或到期删除。
- production 不把验证码或重置链接输出到 console 当作邮件发送成功。
- dev/test 使用受控 mailbox adapter；开发收件箱不得出现在生产公开端点。
- 未配置邮件时明确禁用依赖邮件的自助流程并显示可操作状态，不能伪称注册验证/恢复已经可用。
- 发件域、地址、provider credentials 属于部署配置；Codex 不编造真实值或替用户发送测试邮件。

---

## 8. TOTP、恢复码和安全会话

### 8.1 TOTP enrollment

1. 用户完成近期认证后创建短期 pending enrollment。
2. 用密码学随机数生成独立 secret，服务端加密暂存。
3. 显示本地生成的二维码和可复制 setup key。
4. 用户提交有效 TOTP 后，原子激活 factor，记录已消费时间步。
5. 展示一组恢复码，仅此一次；确认后不再返回明文。
6. 取消或过期清理 pending secret，不把未确认 factor 当作已启用。

操作员也可通过堡垒进入 4221 的 Auth → RBAC → Users，在用户行点 **Set up** 为该账户绑定验证器。此操作沿用同一套验证码确认、会话撤销和一次性恢复码流程。后台单独记录操作员审计。有效的绑定流程由发起方确认或取消，已启用的验证器不能被此入口覆盖。

建议复用 NimbleTOTP 等已审查的实现；锁定与项目兼容的版本并使用 RFC 测试向量验证。算法库只能校验验证码，跨请求/跨节点的一次性消费仍由本项目数据库保证。[S04] [S13]

### 8.2 验证与防重放

- 默认 6 位、30 秒步长；允许有限时钟偏差，建议最多前后一个步长。
- 保存实际匹配的时间步；只有比 last_accepted_step 更新且在允许窗口内才接受。
- TOTP factor 行用锁或 CAS 更新；两个并发请求不能都接受同一个已成功使用的时间步。
- 一个验证码对应多个可能匹配步时采取确定性策略，不能因碰撞突破重放限制。
- 恢复码使用高熵随机值，摘要保存，原子从 unused 变为 used。
- 第一次使用恢复码应发安全通知；用尽后提供可行的重新生成路径。
- 限速按账户、事务和来源组合执行，避免只封 IP 导致共享网络误伤，或只封账户导致无限锁号攻击。
- 不在 Logger、Telemetry、Diagnostics 中记录输入的 OTP、setup key 或恢复码。

### 8.3 关闭、更换与恢复

关闭 TOTP、重建恢复码、身份解绑、改密码/邮箱等要求近期认证。尚有 TOTP 时，相关敏感操作按策略验证第二因素；不能用普通密码重置直接关闭 MFA。

丢失第二因素时，使用已生成的恢复码完成认证。密码恢复保留原有 TOTP，关闭或更换 factor 仍须满足近期认证及现有第二因素校验。

### 8.4 Session 契约

- API browser session 只授予账号门户权限；它不自动被 `/mcp` 或 `/v1` 当作 OAuth bearer。
- session token 为高熵随机值，DB 存摘要，cookie 使用 HttpOnly、生产 Secure、明确 SameSite 和适当 path。
- 登录、重新认证以及保留当前会话的安全变更需要轮换 session token。
- idle expiry 与 absolute expiry 分开；活动更新时间做有界合并，不为每个 API 请求写 SQL。
- 设备列表只展示合理的 IP/UA/时间信息，不声称能可靠唯一识别物理设备。
- 撤销单会话只撤销该会话；“其他设备”“全部设备”“全部授权 token”是不同操作，界面说明影响。
- 当前浏览器 logout 与第三方 App 的 OAuth grant 撤销分开；退出一个网页不默认删除所有应用授权。

### 8.5 初始可配置默认值

| 项目 | 建议初值 |
| --- | --- |
| 登录/授权/federation transaction | 10 分钟 |
| MFA challenge | 5 分钟，且不超出所属事务绝对期限 |
| 待确认 TOTP enrollment | 10 分钟 |
| 近期认证窗口 | 5 分钟 |
| 邮箱验证 | 24 小时 |
| 密码重置 | 20 分钟 |
| 邀请 | 72 小时 |
| API browser session | absolute 24 小时，idle 12 小时 |
| 管理 session | absolute 8 小时，idle 30 分钟，敏感操作另查近期认证 |
| 授权码 | 60 秒，一次性 |
| Access token | 10 分钟 |
| Refresh family | inactive 30 天、absolute 90 天 |
| 恢复码 | 每组 10 个，每个至少 128 bit 随机性 |

上述默认值只用于新配置或明确的迁移，不无说明重写已有 client TTL。实际 client TTL 不得突破系统上限；重试不能无限延长事务。

---

## 9. GitHub、Google、Apple 联邦登录

### 9.1 统一 provider adapter

通用状态机接收规范化且已经验证的身份结果：provider/issuer、subject、必要的 profile、邮箱及验证证据、认证方法、上游时间信息。provider-specific HTTP/claim 处理不散落到 UI controller。

只保存登录所需最小信息。上游 access/refresh token 不直接签发给下游 App，不作为 Backplane 资源 bearer。若登录后没有业务需要，交换与身份读取结束后不长期保留上游 token。

### 9.2 提供商差异

| Provider | 配置与适配要求 |
| --- | --- |
| GitHub | 使用官方 OAuth code flow 和 PKCE；以稳定用户 ID 作为 subject；必要时通过用户邮箱 API 获取 verified/primary 信息；不要假设公开 profile 一定有邮箱或 email_verified |
| Google | 使用 OIDC discovery/JWKS、issuer/aud/exp/nonce 等验证；以稳定 sub 识别用户；email 是属性；不能仅凭邮箱域推断组织归属 |
| Apple | 配置 App/Services ID、Team ID、Key ID 和私钥引用；生成及轮换 client_secret JWT；支持要求的 form_post、nonce/ID token 验证、首次 user 数据持久化和 relay 邮箱 |

上述平台行为依据官方文档；实施时以实际注册类型及最新官方契约复核，不把 mock 测试当真实联调。[S06] [S07] [S08] [S09] [S10]

### 9.3 账号绑定

- login 与 link 使用不同 purpose，link 事务绑定已登录 user/session 并要求近期认证。
- 同 issuer/subject 已绑定其他用户时拒绝绑定。
- 同邮箱但不同 subject 不自动合并。
- 创建新用户后 default permissions 最小化，不继承历史 bootstrap email 提权逻辑。
- 首次创建前必须通过第 7.1 节的统一注册准入，不保留旧引擎的无条件 JIT 注册。
- 禁用账号的所有登录方式统一拒绝，不能从另一 provider 重新创建同一身份绕过。
- 解绑最后一种可用登录方式前要求建立替代方式；不能把账号留在不可恢复状态。
- provider 后续缺失 profile 字段不能清空先前确认的数据。

**同邮箱冲突的可操作流程：** 未绑定 identity 的邮箱与既有账号冲突时，不合并、不返回原始数据库错误。展示中性说明，让用户通过已有方式完整登录（包括必要 MFA）后，到账号设置显式绑定。失败 login 事务不能直接改写成已授权 link 事务；新的 link 必须绑定当前已认证账号。

**缺失邮箱：** 本轮保留 canonical 用户的有效登录/恢复邮箱要求。新 identity 没有可接受的已验证邮箱时，进入受限 onboarding，收集邮箱并完成本地验证和邀请检查；不得构造假邮箱或用 username 填充。满足条件后原子创建用户和 identity，处理并发唯一约束；在此前不建立正式 session、不签发 code。流程超出认证证据有效期时重新进行 provider 登录，邮件验证本身不能无限延长原认证。已绑定 identity 后续登录不因 provider 暂时省略 email 而失败或擦除资料。无邮件配置时明确说明该首次注册路径不可用，已绑定登录仍正常。

Apple 首次返回的 user 姓名视为浏览器输入，校验并转义；身份及邮箱可信度以验证过的 token/受信证据为准，不信任 unsigned profile 对象中的任意字段。

### 9.4 Apple form_post 与浏览器关联

正常 API session 可继续使用 SameSite=Lax；跨站 POST 回调不能假定它会被发送。[S09]

第一版采用下面的服务端 continuation 方案：

1. Apple callback 单独定义 route/pipeline，不要求普通表单 _csrf_token。
2. 使用一次性 upstream state 定位并锁定 attempt，验证 provider、nonce/ID token、回调内容与超时；交换结果短期加密暂存。
3. 此 POST **不创建正式 session、不绑定 identity、不签发下游 code**。
4. 303 跳转到本站 `/login/resume/:continuation`；浏览器在顶层 GET 恢复发送正常关联 cookie。
5. resume 验证原 browser_binding、purpose、必要的既有用户以及一次性 continuation 后，才进入统一登录/绑定状态机。
6. 关联 cookie 缺失或不匹配时 fail closed，提示从登录页重新发起；禁止仅凭 state/continuation URL 恢复登录。
7. 专用 callback 的 CSRF 例外不能扩散到其他登录、安全设置或 consent 路由；对 body、速率、TTL 作界限。
8. 用真实浏览器跨站 POST 场景验收，不能只用 ConnCase 手工塞 session 证明。

若浏览器部署条件迫使改用专用 Secure/SameSite=None 关联 cookie，应单独记录理由和测试，不把整个应用 session 全局改为 None。

---

## 10. OAuth/OIDC provider 与应用授权

### 10.1 保留并完善协议能力

- 保留 Authorization Code + S256 PKCE、public/confidential clients、discovery、JWKS、UserInfo、revoke、introspection 和 refresh。
- 对本轮支持的授权码 client 强制 S256 PKCE，包括 confidential client；不能只在表单要求 challenge、却允许 core 的 pkce=false 配置跳过验证。
- 不开放 implicit/password grant；本地密码登录是浏览器认证流程，不是 OAuth password grant。
- 区分 ID token 的登录身份用途与 access token 的资源用途。ID token 不被资源 API 接受。
- resource token 一次对应一个 canonical resource audience；不因一个应用访问多个资源就把 audience 变为无边界通配。
- 无 resource 的第一方身份登录保持兼容；其 token 不因此获得 MCP/LLM/Skill 资源访问能力。
- 固定 issuer，继续使用配置的 WebOrigins；不根据不可信 Host/Forwarded headers 动态生成 issuer/redirect。

### 10.2 Authorization transaction 与 consent

授权入口先验证 client、redirect 和参数形状，再创建事务。事务冻结 client、resource、requested_scopes（或明确的 scope_omitted 标记）、state、nonce、PKCE、prompt/max_age。登录表单和 consent POST 仅提供事务引用，服务端从事务读取这些字段。确认用户状态和 MFA 后按请求、client 和 resource 策略计算最终 scope，随后冻结 consent 展示的范围。

确认页显示：

- 当前登录账号和切换账号入口。
- 应用显示名、受控来源信息。
- 目标资源及将被授予的确切操作权限。
- 共享资源范围的说明，例如“访问此实例允许的共享记忆”，不虚构“仅你的个人记忆”。
- Allow / Deny；拒绝返回经过验证的 callback，携带原 state 和正确错误。

若请求省略 scope，服务器可以按既有策略计算默认集合，但 consent 展示的是最终集合。签发前再次核验用户、client、resource、redirect 配置和权限；集合扩大或安全相关配置变化时重新确认，不能在用户确认后悄悄增加权限。

运维人员可为明确受信的 first-party client 配置自动 consent。其他客户端须由用户确认。

### 10.3 ConsentGrant 与 RefreshFamily

ConsentGrant 表示用户对应用/资源的授权；RefreshFamily 表示某次授权或设备的一条刷新链。同一个 grant 可有多个 family。

- 用户撤销应用授权：撤销对应 grant 及其所有 token families。
- 撤销一个设备 family：只影响该 family。
- 不能沿用“相同 client_id + sub 的所有 token 都算一个 family”的隐含定义。
- 扩大应用授权时创建新的授权事务，按客户端策略取得同意。
- 普通 session logout、单设备撤销、应用撤权、全局紧急撤销在 UI 和 API 中明确区分。

### 10.4 ID token、UserInfo 与认证证据

建立单一 claim release policy：

- `sub` 稳定；
- `email/email_verified` 仅在获得 email scope 且符合真实状态时返回；
- name 等 profile 字段遵守 profile scope；
- `auth_time` 来自本次授权使用的认证事件；
- nonce 与授权请求匹配；
- amr 反映真实执行的方法，恢复码与 TOTP 不混为未经证实的相同因素；
- refresh 保留原认证时间，不将刷新当作重新登录；
- 不广告尚未验证的 acr/claims 能力。

ID token audience 对应协议 client 标识；resource access token audience 对应 resource。JWT 验证继续执行 signature、算法、issuer、时间、subject、client、resource 和持久状态校验。

### 10.5 授权码与 refresh 的原子消费

必须在 DB 权威状态上保证，不依赖节点内锁或 ETS cache：

1. 验证 client authentication、PKCE 与绑定条件。
2. 在事务中锁定或 CAS 检查输入凭据未消费、未撤销、未过期。
3. 消费输入，建立唯一 successor、grant/family 关联和 resource binding。
4. 所有状态成功提交后才能返回响应或发布缓存。
5. 签名、插入、binding 或 commit 失败应回滚消费与产物，不能返回未持久化 token。
6. 缓存不能使已消费凭据再次通过，也不能让另一个节点绕过数据库约束。

用数据库唯一约束/版本条件保证每个 refresh generation 至多一个 successor；审查 core adapter/cache 及 controller 的完整链路。

### 10.6 Refresh replay

第一版采用严格轮换，grace 默认关闭：

- 已消费 refresh credential 被确认重放时，撤销具体 family。
- 必须先确认请求所属 client 和相关绑定；错误 client secret、其他 client 的 token、错误 resource 或无关无效输入不能触发别人的 family 撤销。
- public client 无 secret 时仍校验 client identity/resource/family 的绑定；不能声称能够区分持有同一 bearer 的不同发送者。
- 客户端文档要求串行刷新；严格模式下重放导致重新登录是明确行为。
- 将来若提供重试 grace，只能在有限窗口重放同一份保存响应，不能再产生新 successor；须明确承认其重放窗口取舍。

### 10.7 撤权与版本

建议区分：

| 事件 | 目标效果 |
| --- | --- |
| 用户禁用 | 拒绝所有用户 session、授权、资源 token 和 refresh |
| 密码恢复、账户恢复、关键 MFA 重置 | 增加 security_version；撤销旧 browser sessions 与 token families；经过完整重验可建立新当前 session |
| 正常密码/安全设置变更 | 明确执行同样的安全版本策略；如保留当前 session，必须重新认证并轮换后保留 |
| 用户角色增删 | 更新后台账号分组 |
| client 减少 scope/resource 或禁用 | 更新 client policy version，撤销旧凭据对应的权限 |
| 用户撤销 consent | 撤销 grant、全部关联 families 和 access/code |
| 扩大应用授权 | 需要新的授权事务及同意 |

OAuth 从权威 DB 验证用户、client 及 grant 的状态与版本。用户安全状态、客户端策略及授予的同意决定旧 bearer 或 refresh 是否继续有效。

资源 admission、UserInfo、introspection 和 refresh 必须使用同一套用户/client/grant/security_version/authorization_version 有效性策略。版本已失效但 token row 尚未逐个标记 revoked 时，introspection 仍返回 `active:false`，UserInfo 必须拒绝；不能只在 MCP/LLM Plug 加检查。

一致性承诺：在撤权事务成功提交后，新进入 Backplane 的受保护请求必须遵循新状态；已经被授权并执行中的请求可能结束。长连接/订阅在相关事件或下一次敏感操作处重新检查并关闭失效会话。

外部应用可使用短 TTL 或 introspection 来限制已签发 JWT 的使用窗口。即时撤销取决于在线验证。[S03]

### 10.8 自有 Web 与原生 App 的接入合同

| App 类型 | Client 与登录方式 | 凭据和回调 |
| --- | --- | --- |
| 有受控服务端的 Web App | confidential client，code + S256 PKCE | secret 留在服务端，固定 HTTPS callback；应用建立自己的 session |
| Flutter/其他原生 App | public client，code + S256 PKCE，通过系统浏览器 | 不内置共享 client secret；优先 claimed HTTPS，或显式注册的应用 scheme/受限 loopback callback |

原生回调遵循 RFC 8252；loopback 动态端口例外须仅限已允许的 loopback 类型，不能扩展为通配 redirect。普通 HTTPS/app scheme 回调按注册策略精确匹配。App 自己验证 state/nonce/issuer；ID token 用于身份，访问 Backplane 资源使用 audience 正确的 access token。令牌存储使用平台安全机制，不经任意页面 URL/日志传递。[S12]

本仓库交付可复现的 client 配置和接入说明；至少完成一个真实自有 App 的登录与资源调用验证，若需修改另一个仓库则作为明确上游任务报告，不无范围修改其他项目。

---

## 11. ChatGPT MCP、CIMD 与客户端兼容

### 11.1 ChatGPT 必须验收的链路

未认证 MCP 请求 → 401/WWW-Authenticate → RFC 9728 resource metadata → authorization server metadata → 用户在 API 页登录/MFA → consent → code + PKCE exchange → audience 正确的 access token → 真实 MCP 工具调用。

继续覆盖主 `/mcp` 和命名 endpoint；不得把“测试名字包含 ChatGPT”当作真实客户端成功记录。回调 URI 由实际连接管理界面获取并精确配置。[S01] [S02]

### 11.2 RFC 9207

- 成功以及允许重定向的错误授权响应返回正确 `iss`。
- 未通过 client/redirect 校验的请求本地报错，不能为了返回 iss 而重定向到不可信 URL。
- metadata 仅在真正支持后设置 `authorization_response_iss_parameter_supported`。
- discovery issuer、resource metadata authorization_servers 与响应 iss 必须保持精确一致，不依赖宽松 URL 归一化。[S05]

### 11.3 CIMD 的可行集成

当前 core 的 client 主键为 UUID；不能只取消 get_client 的 UUID 校验。

1. 增加唯一外部协议标识。静态 client 默认 external_id 等于现有 UUID 字符串；CIMD client 使用其 HTTPS 文档 URL。
2. DB FK、allowlist、grant、内部 cache 继续用内部 UUID。
3. 明确区分 resolve_protocol_client(external_id) 与 get_client_by_id(uuid) 的职责。
4. 审查 authorize/token/introspection、ID token aud、access token client_id、无 resource token aud、日志和错误输出：对外使用正确 external_id。
5. metadata 按规范读取并验证；只使用白名单字段，不把任意文档转存为执行配置。
6. metadata 不授予权限；remote scopes/resources 不能创建全局 public scope，也不能自动得到 admin/system/credential 管理能力。
7. 服务器定义可接入 CIMD 的来源策略、资源范围及最大 scopes。最终授权还要求活跃账号和相应的 consent。
8. 对静态 UUID client 的所有既有流程做兼容回归。[S11]

### 11.4 元数据获取边界

本轮默认使用明确允许的 HTTPS client metadata 来源；支持扩展可信来源的配置，但不默认允许任意地址访问。

- 验证 URL、JSON 文档 client_id 与请求标识精确一致、redirect_uris、必要字段和认证方法。
- 限制响应大小、总超时、并发与缓存容量。
- 禁止凭据/userinfo URL、私网/loopback/link-local/云元数据地址；重定向每一跳都重新校验，防止 DNS rebinding/重定向绕过。
- 固定或受控 HTTP client fetch 策略，不能以简单字符串过滤替代实际连接目标验证。
- 仅从可信经过校验的 metadata/JWKS 取 key，不根据任意 JWT header 的 jku/x5u 发请求。
- 缓存遵循有界有效期；安全相关 metadata 变化触发重新核验、policy version 更新及必要的再授权。
- public none + S256 可作为第一条实现路径；若支持 private_key_jwt，则必须完成签名/issuer/subject/audience/exp/jti 重放校验后才广告，不能只转发字段。[S01] [S11]

在 4221 的 Auth → OAuth → Clients 通过 Add 或 Edit 弹窗管理客户端。静态客户端可指定 Client ID，机密客户端还可设置 Client Secret。两类客户端均使用 S256 PKCE。已有客户端保留原有标识。

动态注册配置只需填写应用名称。存在启用的配置时，4220 的发现文档发布 `registration_endpoint`。应用向 `POST /oauth/register` 提交匹配的 `client_name` 和自己的精确回调 URI，获得独立的公开 Client ID。名称用于匹配配置，用户仍须登录并同意授权。新注册实例默认只具备身份范围，操作员可在核对其回调地址后，单独分配 MCP、LLM 等资源和相应范围。停用注册配置会停止该名称的新注册，已签发的客户端可单独停用。

---

## 12. 资源访问与机器身份

### 12.1 统一授权原则

一次请求的有效权限同时受以下上限约束：

已认证的活跃账号访问资源时，服务端校验 token audience。操作范围由 **client 允许范围 ∩ 用户同意范围 ∩ token scope ∩ resource/endpoint policy** 共同确定。

账号私有对象再检查 owner。scope 说明允许的操作，不自动证明对象属于该用户。

### 12.2 本轮资源范围

| 资源 | 本轮行为 |
| --- | --- |
| MCP 主入口与命名 endpoint | 保留 audience 绑定、tool list/call 双重检查，纳入 grant/revision |
| LLM 主入口与命名 endpoint | 保留 models/invoke/manage 等权限和模型限制，纳入 grant/revision |
| Skill Protocol | 完成 authorize → exchange → refresh → resource read/write 的真正 OAuth 链路；修正 bindable 限制并补 E2E |
| 现有 Plugin API | 复核现有 mcp resource 绑定和操作 scope，纳入 grant/revision；如调整 audience 必须另列兼容迁移 |
| UserInfo | 只释放获准的身份字段 |
| 账号中心安全操作 | 仅本人受保护 browser session + 近期认证；普通 App token 不可管理凭据 |
| memory、skills、plugins 业务内容 | 保持实例共享策略，不引入隐式 owner |
| 已配置上游 MCP 服务 | 继续使用实例配置的连接与凭据；社交登录不自动产生个人工具连接 |
| bp2_/host-agent | 保持现有机器身份、scope、认证与性能边界 |

新 App 数据端点若被加入交付，必须明确资源标识、scope、共享/私有性和对象权限；禁止用一个任意 `/api/*` 通配授权代表全部数据。

不得把 memory 的 host/repo/project/agent 来源标签或既有 client_id 来源字段改成 ACL。该边界也符合已有 Agent Note 决策：`aa6150e4-284b-4fb8-a32a-ae39e27e3e06`，本轮已与代码对照。[B18]

### 12.3 生产认证模式

为资源访问引入显式 required 策略：

- 生产受保护入口缺凭据始终拒绝，和 client 数量无关。
- 最后一个 client 删除/禁用仍保持保护。
- required 模式中既有 auth_bypass 不生效；迁移预检报告冲突配置并给出修正说明。
- discovery、JWKS、登录页、回调按协议保持公开/专用校验，不被全局 bearer plug 错误拦截。
- 匿名开发模式必须显式配置，仅适用于支持该模式的资源入口。账号安全页和命名 endpoint 使用各自的认证策略。
- DB/策略查询失败返回受控错误，不降级匿名。
- 不修改 host-agent 的独立机器认证链路。

### 12.4 性能

保留 `bp2_` 已有的服务端签发和摘要索引快速路径，不重新引入遍历 client 或每请求密码哈希。OAuth 本轮优先使用已有权威状态查询合并读取版本；不要新增一个无法证明失效时限的节点本地授权缓存。

运行范围内的 token/auth 回归或现有 benchmark 以确认没有把账号登录成本带入每次 LLM/MCP 请求，不需要重做整个系统性能工程。

---

## 13. 管理端访问

运维人员通过部署侧的专用访问堡垒进入 Admin。开发和生产的 HTTP 页面与 LiveView 均无需 Backplane 用户或应用登录。空用户库也可打开后台、管理公开用户及其角色，以及配置 OAuth 客户端和第三方提供商。公开账号管理操作在 Auth 审计中归于 `admin_ui`，标识为 `backplane_admin`。

公开 API origin 负责用户登录、MFA、账号中心和 OAuth 授权。后台角色用于账号分组。Users 列表提供新增、资料和角色编辑以及独立密码操作。Roles 列表提供角色名称和显示标签的新增表单。后台沿用 Phoenix 的浏览器安全机制及用于上游凭据连接的 `/oauth/callback`。

---

## 14. 数据迁移与发布准备

### 14.1 Preflight 必须先交付

只读报告：

- 两套用户及 identities/providers 的数量；
- normalized email/UUID/issuer+subject 冲突；
- 缺失引用、不能确认 issuer 的旧 identity；
- 可能改变 OAuth subject 的映射；
- 现有 OAuth clients、授权资源和 bypass 配置；
- 存量 `pkce=false`、不支持的 token authentication method、超过新上限的 TTL 及其对接升级要求；
- 需要重新认证的旧 sessions/refresh 与受影响 App。

报告不得包含密码 hash、完整 token、secret 或未经筛选的 raw claims。

### 14.2 迁移规则

1. 现有 `auth_users.id` 不变。
2. 旧 users 在无冲突且可证明一对一时迁入，必须原样保留 UUID，不能为了 insert 方便重新生成；明确保存旧到新映射。
3. 不能按 email 自动合并；存在冲突时停止该冲突组的自动迁移并报告，而不是选“较新”记录覆盖。
4. subject 映射必须以实际旧 token/consumer 使用情况为依据，不从表名猜测。
5. 必须改变历史 sub 的显式合并，要列出受影响 RP/client，撤销旧 session/code/access/refresh，并提供外部 App 账号重新映射方案。仅让用户重新登录不保证 RP 能认识新 sub。
6. 旧会话缺少 MFA/认证时间证据时，不能默认升级为已经 MFA；要求一次重新登录或受控失效。
7. 安全版本、grant/family 引入后，旧 token 的处理必须显式：旧 browser session 重新认证；旧 token families 在切换时撤销并重新授权，或实施有界且可证明的兼容策略。不得无限期绕过新撤权检查。
8. 历史 email_verified=true 无法证明真实验证时，迁移为未验证，并记录对外 claim 行为变化。
9. 不影响无须映射的 canonical IDs、机器 client 格式及来源数据。
10. 初版保留旧表只读与 mapping 供核查；不改写历史 migration，不立即 drop 旧身份数据。

任何会影响有效用户、identity 或 token 的 unresolved 冲突都阻塞全局 canonical cutover。预检可以继续收集全部冲突，但 partial migrated 不等于可上线；仅维护者明确批准的隔离/停用名单可作为例外并进入影响报告。

静态 client 的 ID、secret、已注册 redirect 保持稳定；强制 PKCE、认证方法及 TTL 上限是本轮明确收紧的策略，不承诺不报告的静默兼容。必须给存量不符合策略的 App 升级步骤，不能无限期保留 pkce=false 绕过新要求。

### 14.3 顺序与回滚

Preflight → expand schema → 暂停旧身份写入/受控切换 → 事务迁移与对账 → 启用新门户和授权检查 → 运行验收 → 后续版本清理旧表。

- 新旧节点同时运行时，不能继续向两个用户体系写入；设计明确切换门禁。
- 迁移幂等、可重新执行；失败有检查点和差异报告。
- 回滚目标须理解新增字段和授权版本，同时保留生产资源认证与已撤销凭据的状态。后台继续由部署侧限制访问。
- 发布手册必须指定并验证实际的兼容回滚版本及命令。首次发布若无安全回滚版本，暂停入口并在维护模式下向前修复。恢复数据库备份后，通过独立安全 epoch 或全量失效步骤保持旧 sessions/tokens 无效。生产安全回滚需要在对应环境单独验收。
- 成文是方案，不包含生产备份或生产迁移已完成的声明。

---

## 15. 配置、审计和错误契约

### 15.1 配置分组

复用现有 Settings 和加密凭据引用：

| 分组 | 内容 |
| --- | --- |
| Accounts | 注册模式、邀请、邮箱与密码 policy |
| Authentication | session/transaction TTL、近期认证、MFA policy、限速 |
| Federation | 三个 provider 的公开配置、凭据引用和配置 revision |
| OAuth | 固定 issuer、client TTL 上限、静态/CIMD 策略、允许资源 |
| Resources | required/显式开发匿名模式；与旧 bypass 的冲突处理 |
| Notifications | 发件信息、邮件 adapter、重试及模板 |

秘密不经普通配置 list/get 返回明文。provider 创建表单遵循 DESIGN.md 的启用约定；缺少有效配置时不得把它展示为“已连接”。新增相关默认设置使用新 migration/初始化逻辑，不全库重写配置。

### 15.2 审计与可观测性

事件覆盖第一因素成功和失败、MFA challenge 及其结果、完整登录、session 撤销、密码和邮箱变更、provider 绑定和解绑、consent 允许和拒绝及撤销、token 刷新和重放，以及后台运维操作。

- actor、target、transaction/grant/family/request ID 和 outcome 足够用于分析；
- password、OTP、恢复码、client secret、授权码、完整 access/refresh token、provider token、TOTP QR 内容全部脱敏；
- 复用 Auth.Audit 和现有 Observability 接口，不单独建立遥测系统；
- 清理过期事务、pending enrollment、challenge 和短期 callback 内容，任务重启后可继续；
- 限速与安全失败有指标，但不因日志大量写入拖垮登录路径。

### 15.3 响应约定

- 账号不存在与密码错误使用相同公开提示；
- 账号对象越权采用一致的 403/404 策略，不泄漏其他人的数据；
- OAuth 的 invalid_client、invalid_grant、invalid_scope、invalid_target、access_denied 等遵循协议；
- 无效 client/redirect 本地报错，不能跳转；
- UI 显示错误、过期、取消和重新开始入口，不把错误转为空数据或成功提示；
- 隐藏第三方原始敏感错误，可用 request ID 关联内部审计。

---

## 16. Codex 实施阶段

阶段为工作分解，不是默认每个阶段都停下等待用户确认。按依赖推进至本轮要求完成；遇到真实凭据/环境阻塞，完成其余可做部分，并精确说明未验证项。

### P0：复核基线、确定迁移和协议边界

- [ ] 阅读当前 AGENTS.md、DESIGN.md、相关 Auth/OAuth 代码及本文件。
- [ ] 对照当前 HEAD，确认本文基线后新增变更；已有实现复用，不重复建表/端点。
- [ ] 列出两套用户的数据/调用路径、OAuth subject 来源、client 标识用途。
- [ ] 形成 preflight 命令与冲突报告格式。
- [ ] 明确 canonical 用户、required 模式、旧 session/token 的切换方案。
- [ ] 在仓库加入本文或等价的规范文档，记录需要替换的旧阶段性说明。

完成条件：有可执行 preflight、迁移顺序与测试 fixture；不能只给出“后续迁移”占位说明。

### P1：统一身份和公开登录基础

- [ ] 增加 canonical identities/provider 边界和必要迁移，关闭旧域新写入。
- [ ] 拆分第一因素与完整认证；实现服务端事务、session 证据、统一完成器。
- [ ] 实现真正的 `/login`、`/account`、`/logout` 与入口导航。
- [ ] 保留 `/oauth/login` 等兼容 alias，替换单槽 pending 参数。
- [ ] 建立本人对象查询和基本身份 scope 策略。
- [ ] 修正真实 email_verified 和一致 claim policy。
- [ ] 在 DESIGN.md 写明 public account UI 的归属与样式规则。

完成条件：没有 OAuth 参数也能登录和使用账号主页；两条入口共享认证逻辑；旧 identity/sub 与来源记录有测试保护。

### P2：账号生命周期、邮件和 MFA

- [ ] 实现邀请/可配置注册、验证邮箱、改邮箱、密码修改/恢复、邮件投递。
- [ ] 实现 TOTP pending enrollment、确认、challenge、关闭与恢复码。
- [ ] 原子消费 OTP 时间步、恢复码、action challenge。
- [ ] 实现近期认证、安全版本、会话列表/撤销和关联安全操作。
- [ ] 账号安全页面全部可操作，具有错误/过期/取消分支。
- [ ] 登录失败/MFA 限速与审计正确，敏感数据不外泄。

完成条件：所有认证入口都无法绕过 MFA；恢复不会静默关闭 MFA；真实 UI 和领域状态一致。

### P3：三个第三方登录适配

- [ ] 复用旧 federation 的可用验证逻辑，迁入当前 Auth 身份域。
- [ ] 实现 GitHub/Google/Apple adapter 和 provider 管理。
- [ ] 实现 login/link/reauth 的区分、浏览器绑定、取消和重试。
- [ ] 实现 Apple form_post continuation，并验证真实 cookie 行为。
- [ ] 保留 provider subject 绑定、防自动邮箱合并、最后登录方式保护。
- [ ] 在具备各 provider 凭据时真实联调；缺凭据时交付准确配置说明和待执行步骤。

完成条件：三个适配器功能完成、自动测试通过；真实联调状态逐项记录，不能合并声称全部已验证。

### P4：应用授权、协议和资源接入

- [ ] 实现 AuthorizationTransaction、ConsentGrant、RefreshFamily。
- [ ] 实现 OIDC prompt/max_age/auth_time 语义和授权页面。
- [ ] 改造 core 的 code/refresh 原子消费、缓存提交时序和重放副作用。
- [ ] 实现 user/client/grant 的版本与撤销策略。
- [ ] 接通 Skill Protocol 的完整 OAuth 签发链路，复核既有资源兼容。
- [ ] 实现 RFC 9207 iss；实现 CIMD 内外标识分离与安全 metadata 获取。
- [ ] 生产 required 模式删除最后一个 client 仍 fail closed。
- [ ] 保留静态 client、命名 endpoint、bp2_/host-agent 行为。

完成条件：用户可查看/撤销具体应用授权；权限变化不能被 refresh 恢复；静态/CIMD 的协议字段和内部关联一致。

### P5：Admin、迁移演练与整体验收

- [ ] 在无用户和登录 Cookie 的情况下验证后台 HTTP 入口、LiveView 事件和运维审计。
- [ ] 验证公开账号权限变动和第三方配置维护，覆盖后台已有的上游凭据回调。
- [ ] 在含两套旧用户、冲突和旧 token 的测试库演练迁移与回滚限制。
- [ ] 完成两个用户/两个 App/一个机器 client 的资源验收。
- [ ] 真实 ChatGPT MCP 与一个自有 Web/原生 App 联调，或明确列出外部阻塞。
- [ ] 完成配置/运行手册、实施说明和可重现测试结果。

完成条件：满足第 17 节；缺少 live provider/client 凭据时，代码/模拟验证与真实待验证项目分别交付，不能把缺凭据当作整轮只写方案的理由。

### 并行边界

P0/P1 的 schema 和认证契约先统一。此后可并行做账号 UI/MFA、三个 provider adapters、OAuth 协议加固，但 migration 编号、用户模型、session/authentication context、grant 与 token 字段必须由一个负责人合并。每条分支有明确文件所有权；遵循项目 .trees 工作树和提交规则。

---

## 17. 验收矩阵与测试要求

### 17.1 必须覆盖的场景

| ID | 场景 | 通过条件 |
| --- | --- | --- |
| A01 | 全新浏览器直接 `/login` | 无 client_id 等参数也可登录，进入可用 `/account` |
| A02 | 公开首页/文档 | 登录/账号导航正确，已有公开入口正常 |
| A03 | 旧 OAuth 登录入口 | GET/POST alias 正常，不复制登录逻辑、不丢 pending 事务 |
| A04 | 两标签页、两应用 | client/redirect/state/resource/PKCE 不串线 |
| A05 | 密码正确、MFA 未完成 | 事务停留在第二因素 challenge，完成后才建立会话并继续 |
| A06 | 三种社交登录 + TOTP | 全部受同一 MFA policy 约束 |
| A07 | TOTP 并发与漂移 | 一个时间步只成功一次，超出窗口拒绝 |
| A08 | 恢复码/邮件凭据并发 | 单次消费；GET/扫描不会消费 |
| A09 | 密码恢复 | 不移除 TOTP；旧会话/授权按安全版本失效 |
| A10 | identity 绑定 | 同邮箱不自动合并、已绑定身份不转移、最后方式保护 |
| A11 | Apple 跨站 POST | 正常关联成功，缺失/错误关联不创建登录态 |
| A12 | 用户 A 操作 B 的对象 ID | session/identity/grant/profile 均不可越权 |
| A13 | consent 拒绝/取消 | 仅回到受信 callback，保留原 state，响应错误正确 |
| A14 | scopes 变化 | 展示与签发一致，旧 grant/token 不自动扩权 |
| A15 | OIDC claims | email_verified 真实，ID token/UserInfo 同一披露规则 |
| A16 | prompt/max_age/auth_time | 已登录、强制重登、无交互、刷新分别语义正确 |
| A17 | 同 code 并发兑换 | 不产生两个有效 token lineage |
| A18 | refresh 并发/重放 | 一个 successor；错误 client 不可触发他人撤销；只撤目标 family |
| A19 | DB/签名/binding 故障 | 无未提交 token 返回，无已消费但无成功产物的不一致 |
| A20 | client/grant 或用户安全状态撤权 | 后续请求/refresh/UserInfo 拒绝，introspection 为 inactive，覆盖另一节点 |
| A21 | resource/audience | MCP、LLM、Skill、named endpoint token 不混用 |
| A22 | Skill OAuth 完整链 | 从实际 authorize/exchange 获取 token，完成允许的 read/write |
| A23 | 静态 client | ID/secret/redirect 稳定；明确收紧的 PKCE/TTL 策略有预检与升级说明 |
| A24 | CIMD | 外部 URL 标识正确，内部 FK 仍 UUID；恶意 metadata 不自授权限/SSRF |
| A25 | RFC 9207 | 成功与可信错误回调 iss 正确，metadata 与实现一致 |
| A26 | shared memory/skills | 共享语义和 provenance 不变，scope 仍控制操作 |
| A27 | bp2_/host-agent | 原机器身份、scope、缓存/验证行为无回归 |
| A28 | 空 client/最后 client/DB 故障 | production 不意外开放，必要协议公开端点仍可达 |
| A29 | Admin 访问 | 空用户库的全新浏览器可直接访问后台首页和用户管理页 |
| A30 | Admin LiveView | 无登录会话时可执行后台表单操作，Auth 审计记录 `admin_ui` 操作者 |
| A31 | 迁移冲突/sub 稳定 | 未解决冲突阻塞 cutover；原 UUID/sub 稳定；重跑幂等；旧安全状态不误升级 |
| A32 | UI | 桌面/移动、主题、键盘、真实资产、错误恢复全部验证 |
| A33 | 日志与清理 | 敏感值不进日志/审计/遥测；过期事务与 pending secret 有界清理 |
| A34 | 真实外部客户端 | ChatGPT 与自有 App 的实测记录可复现，未执行项明确标注 |
| A35 | 第三方 JIT 与邮箱 | 邀请策略无法绕过；同邮箱冲突有安全绑定路径；无邮箱可受限补全 |
| A36 | social-only step-up | 上游静默回调不伪造更强认证；换账号拒绝；本地 MFA 可完成敏感操作 |
| A37 | 用户状态与后台访问 | 角色用于账号分组，账号启停与 TOTP 按公开策略生效，后台由堡垒接入 |
| A38 | 回滚条件 | 有具体已验证安全目标，或明确只支持维护模式和 forward-fix |

### 17.2 测试分层

- 领域测试：状态机、策略交集、owner、版本、TTL、加密/摘要存储及纯校验。
- 数据库集成：真实约束、事务、并发 code/refresh、OTP/恢复码、迁移对账。
- HTTP/协议：从路由开始走真实登录/authorize/token/resource 流程，不只手工插入“已正确签发”的 token。
- 浏览器：真实页面、cookie、跨站 callback、CSRF、双标签页、移动和键盘。
- 外部联调：真实 provider 配置、ChatGPT callback、Web/Flutter App；独立标注环境和结果。

并发测试需要能产生真实数据库竞争的连接/进程安排，不能因 SQL sandbox 共享串行连接而制造“并发通过”的假象。多节点保证若只模拟，报告应说清范围。

### 17.3 验证命令与边界

进入项目既有 Nix/devenv 环境。按当前 AGENTS.md 使用 scoped test 路径，例如 Auth app 全部测试、API auth 测试、修改过的 admin 页面、OAuth core 中相关 grant/adapter 测试，以及受影响 resource tests。

执行顺序：

1. 修改文件的 formatter / diff 检查；
2. 受影响 app 的编译（warnings as errors）；
3. 本阶段领域/HTTP/并发测试；
4. 受影响资源和机器认证回归；
5. 页面资产构建与浏览器检查；
6. 仓库要求的 scoped Credo/Dialyzer 与既有 CI 门槛；
7. 有凭据时执行真实客户端联调。

选择当前仓库真正存在的测试文件和 alias，不照抄假设的命令。不要为文档中一个路径不存在就跳过相关验证，应新增合适测试再运行。

遵守项目范围规则：不为了通过本轮修改不相关模块；遇到范围外失败，按 AGENTS.md 报告与停止要求处理，不声称全仓测试通过。未执行的测试、真实 provider 或部署必须列为未验证。

---

## 18. 给 Codex 的执行要求与最终交付

执行仓库：`gsmlg-opt/backplane`。

请把本文件作为本轮设计和验收依据，在当前主分支实际代码上完成实现。先读取仓库 AGENTS.md、DESIGN.md 和相关 Auth/OAuth 源码，复核本文件基线后的变化。交付公开用户门户、统一身份、账号生命周期、TOTP、GitHub/Google/Apple 登录、OAuth/OIDC 授权、资源门禁和迁移，保留受信网络的后台访问方式。

用户明确要求公开登录页在 `backplane_api`。必须交付可独立打开的 `/login` 和登录后 `/account`，不能只修改 Admin 用户管理页，不能只增加 JSON API，不能交付占位按钮或“登录成功”静态页面。

核心实现顺序是：统一身份与认证事务 → 公开登录与账号中心 → MFA/恢复/第三方登录 → consent/token 生命周期/资源授权 → 管理端与迁移验收。可以在契约稳定后并行独立模块；不因阶段拆分而默认等待重复批准。

缺少真实 GitHub/Google/Apple/ChatGPT 凭据时，仍应完成代码、配置入口、自动测试和操作文档，明确列出需要提供的配置以及尚未执行的真实联调。不能伪造成功结果，不能用“已有协议库”替代端到端集成。

完成后提交给维护者的工作成果应包含：

- 源码修改与 forward migrations；
- 本文对应的最终实现文档和有证据的设计偏差；
- provider/邮件/client/issuer/回调配置说明；
- preflight、恢复和迁移操作说明；
- 当前账号/授权数据模型和正常、取消、失败、恢复流程；
- 逐项验收结果、命令、已验证范围与未验证项；
- 对外兼容性、旧 subject/token/session 的处理说明；
- 真实登录页、MFA、consent 和账号中心的浏览器验证记录；
- 若维护 Agent Note，更新 project=backplane 下的人类可评审实现说明，清楚区分已实现、已测试、已发布和已部署。

严格遵守当前授权：不自动提交、推送、发布或部署；不清空生产数据；不按 email 自动合并账号；不重写 memory provenance/共享语义；不绕过失败的测试、MFA、CSRF 或 token 验证来展示成功。

---

## 19. 依据与参考

### 19.1 仓库与审查证据

源码链接固定在详细审查 commit，便于复现；成文时新增提交的差异另列。[B01] [B02]

- [B01] 详细审查 commit：`0cb154b`。
- [B02] 至 `9a433e0` 的比较：主要是管理布局、skills 和 host-agent 配置；Auth/OAuth 核心未改。
- [B03] [B04] 旧 Auth service 与 MCP resource OAuth 设计。
- [B05] 本地账号、密码和 session。
- [B06] 现有公开登录控制器。
- [B07] 旧 federation 与旧身份域。
- [B08] [B10] 当前 OAuth client 与 metadata。
- [B09] [B14] [B15] token 验证、RBAC 和 OAuth core 生命周期。
- [B11] [B12] OIDC claims 与 UserInfo。
- [B13] 当前授权入口及 pending 状态。
- [B16] 资源目录与 bindable 限制。
- [B17] Admin router。
- [B18] memory 的共享/provenance 契约。
- [B19] [B20] 当前项目内 OAuth/OIDC E2E 测试。
- [B21] [B22] API router、endpoint 与 cookie/页面基线。
- [B23] 成文时 DESIGN.md。

### 19.2 官方协议与平台资料

- [S01] OpenAI：MCP OAuth、客户端注册、issuer response 与回调契约。
- [S02] [S11] MCP 2026-07-28 授权与客户端注册。
- [S03] OAuth 2.0 Security BCP。
- [S04] [S13] TOTP 算法与 Elixir 实现参考。
- [S05] OAuth authorization response issuer。
- [S06] [S07] GitHub OAuth 与用户邮箱。
- [S08] Google OIDC。
- [S09] [S10] Apple 授权请求与 token exchange。
- [S12] 原生 App OAuth。

[B01]: https://github.com/gsmlg-opt/backplane/commit/0cb154bbe90ae394fbf4c9d422bf2896fc90db36
[B02]: https://github.com/gsmlg-opt/backplane/compare/0cb154bbe90ae394fbf4c9d422bf2896fc90db36...9a433e05a5bc538934dfa514a4d0b3288d81e511
[B03]: https://github.com/gsmlg-opt/backplane/blob/0cb154bbe90ae394fbf4c9d422bf2896fc90db36/docs/superpowers/specs/2026-06-30-backplane-auth-service-design.md
[B04]: https://github.com/gsmlg-opt/backplane/blob/0cb154bbe90ae394fbf4c9d422bf2896fc90db36/docs/superpowers/specs/2026-07-22-chatgpt-compatible-resource-oauth-design.md
[B05]: https://github.com/gsmlg-opt/backplane/blob/0cb154bbe90ae394fbf4c9d422bf2896fc90db36/apps/backplane_auth/lib/backplane/auth/accounts.ex
[B06]: https://github.com/gsmlg-opt/backplane/blob/0cb154bbe90ae394fbf4c9d422bf2896fc90db36/apps/backplane_api/lib/backplane/api/controllers/auth/login_controller.ex
[B07]: https://github.com/gsmlg-opt/backplane/blob/0cb154bbe90ae394fbf4c9d422bf2896fc90db36/apps/backplane_system/lib/backplane/accounts/federated_login.ex
[B08]: https://github.com/gsmlg-opt/backplane/blob/0cb154bbe90ae394fbf4c9d422bf2896fc90db36/apps/backplane_auth/lib/backplane/auth/oauth.ex
[B09]: https://github.com/gsmlg-opt/backplane/blob/0cb154bbe90ae394fbf4c9d422bf2896fc90db36/apps/backplane_auth/lib/backplane/auth/tokens.ex
[B10]: https://github.com/gsmlg-opt/backplane/blob/0cb154bbe90ae394fbf4c9d422bf2896fc90db36/apps/backplane_auth/lib/backplane/auth/metadata.ex
[B11]: https://github.com/gsmlg-opt/backplane/blob/0cb154bbe90ae394fbf4c9d422bf2896fc90db36/apps/backplane_auth/lib/backplane/auth/resource_owners.ex
[B12]: https://github.com/gsmlg-opt/backplane/blob/0cb154bbe90ae394fbf4c9d422bf2896fc90db36/apps/backplane_api/lib/backplane/api/controllers/auth/userinfo_controller.ex
[B13]: https://github.com/gsmlg-opt/backplane/blob/0cb154bbe90ae394fbf4c9d422bf2896fc90db36/apps/backplane_api/lib/backplane/api/controllers/auth/authorize_controller.ex
[B14]: https://github.com/gsmlg-opt/backplane/blob/0cb154bbe90ae394fbf4c9d422bf2896fc90db36/apps/backplane_auth/lib/backplane/auth/rbac.ex
[B15]: https://github.com/gsmlg-opt/backplane/blob/0cb154bbe90ae394fbf4c9d422bf2896fc90db36/apps/backplane_oauth/lib/backplane/oauth/authorization.ex
[B16]: https://github.com/gsmlg-opt/backplane/blob/0cb154bbe90ae394fbf4c9d422bf2896fc90db36/apps/backplane_auth/lib/backplane/auth/resources.ex
[B17]: https://github.com/gsmlg-opt/backplane/blob/0cb154bbe90ae394fbf4c9d422bf2896fc90db36/apps/backplane_admin/lib/backplane/admin/router.ex
[B18]: https://github.com/gsmlg-opt/backplane/blob/0cb154bbe90ae394fbf4c9d422bf2896fc90db36/apps/backplane_memory/lib/backplane/memory/record.ex
[B19]: https://github.com/gsmlg-opt/backplane/blob/0cb154bbe90ae394fbf4c9d422bf2896fc90db36/apps/backplane_api/test/backplane/api/auth/oauth_e2e_test.exs
[B20]: https://github.com/gsmlg-opt/backplane/blob/0cb154bbe90ae394fbf4c9d422bf2896fc90db36/apps/backplane_api/test/backplane/api/auth/resource_oauth_e2e_test.exs
[B21]: https://github.com/gsmlg-opt/backplane/blob/0cb154bbe90ae394fbf4c9d422bf2896fc90db36/apps/backplane_api/lib/backplane/api/router.ex
[B22]: https://github.com/gsmlg-opt/backplane/blob/0cb154bbe90ae394fbf4c9d422bf2896fc90db36/apps/backplane_api/lib/backplane/api/endpoint.ex
[B23]: https://github.com/gsmlg-opt/backplane/blob/9a433e05a5bc538934dfa514a4d0b3288d81e511/DESIGN.md
[S01]: https://developers.openai.com/plugins/build/auth
[S02]: https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization
[S03]: https://www.rfc-editor.org/rfc/rfc9700.html
[S04]: https://www.rfc-editor.org/rfc/rfc6238.html
[S05]: https://www.rfc-editor.org/rfc/rfc9207.html
[S06]: https://docs.github.com/en/apps/oauth-apps/building-oauth-apps/authorizing-oauth-apps
[S07]: https://docs.github.com/en/rest/users/emails
[S08]: https://developers.google.com/identity/openid-connect/openid-connect
[S09]: https://developer.apple.com/documentation/signinwithapplerestapi/request-an-authorization-to-the-sign-in-with-apple-server.
[S10]: https://developer.apple.com/documentation/signinwithapplerestapi/generate-and-validate-tokens
[S11]: https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization/client-registration
[S12]: https://www.rfc-editor.org/rfc/rfc8252.html
[S13]: https://hexdocs.pm/nimble_totp/NimbleTOTP.html
