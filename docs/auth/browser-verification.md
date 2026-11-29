# 公开登录与 OAuth 浏览器验收

2026-11-29 在本机使用 Chrome DevTools MCP、Elixir 1.18.5、OTP 28 和独立 PostgreSQL 测试库。公开门户、OAuth 回调、表单和会话均走真实 HTTP。浏览器使用一次性测试账号。

| 范围 | 实测结果 |
| --- | --- |
| 桌面和移动 | Sunshine 1280 × 900 与 Moonlight 390 × 844。登录和账号页无横向溢出。CSS 和 JavaScript 指纹资产均返回 200。|
| 登录和账号 | 无 OAuth 参数打开 `/login`。键盘 Tab、空格和 Enter 可操作主题、密码显示与提交。密码错误返回 401，错误关联到两个字段。修正密码后进入 `/account`。|
| MFA 和同意页 | 测试应用发起带 S256 PKCE 的授权，密码验证后进入 `/login/mfa`。输入有效 TOTP 后显示应用、账号、回调及 `openid email`。拒绝回到登记的回调并保留 `state` 与 `iss`。允许返回授权码、`state` 与 `iss`。账号页能撤销应用授权。|
| 脚本关闭 | 本机代理附加 `Content-Security-Policy: script-src 'none'`，Chrome 确认没有执行页面脚本。原生表单完成 Apple 模拟登录、密码和 TOTP 验证、允许授权及撤销全部应用。撤销后浏览器会话仍可用。公开注册用短密码返回 422，修正后进入邮箱确认提示并命中测试邮箱。忘记密码对未知邮箱显示统一提示。|

## Apple 跨站 POST

公开门户使用 `http://127.0.0.1:41420`，模拟提供商使用 `http://localhost:41422`。代理把发往 Apple 的授权跳转改到本机模拟站。服务端通过测试 HTTP adapter 取得具备预期 issuer、audience 和 nonce 的签名 ID token 及对应 JWKS。实际的回调和续接路由由 Backplane 处理。

| 操作 | 实测结果 |
| --- | --- |
| 模拟站原生表单 POST | Chrome 报告 `Sec-Fetch-Site: cross-site`，请求未携带 `_backplane_api_key`。回调返回 303，响应未写入会话 cookie。|
| 顶层续接 GET | Chrome 携带原有 SameSite=Lax cookie，续接返回 303 并更新 cookie。随后 `/account` 返回 200，展示绑定的测试账号。|
| 缺少关联 cookie | 重新发起登录，在模拟站提交前清除测试源 cookie。回调返回 303，续接返回 400 并显示重新登录提示。访问 `/account` 返回 303 并跳转至 `/login`。|

## 复验步骤

后台使用独立的复验步骤。在受信环境启动开发服务，每次使用新的浏览器会话直接访问 `http://localhost:4221/` 和 `http://localhost:4221/auth/rbac/users`。即使开发库没有公开用户，也应显示后台页面。然后访问 `http://localhost:4220/account`，确认公开账号页仍将未认证的请求跳转到 `/login`。

1. 在仓库的 Nix/devenv 环境中为本次复验创建独立测试库并生成公开静态资产。聚焦测试覆盖原生表单、CSRF、邀请消费、TOTP 设置和恢复码、资源授权及 token 回滚。

   ```sh
   export MIX_ENV=test
   export MIX_TEST_PARTITION=_auth_browser
   mix do --app backplane_system cmd mix ecto.create
   mix do --app backplane_system cmd mix ecto.migrate
   mix duskmoon_bundler.build backplane_api --tailwind
   mix test --warnings-as-errors \
     apps/backplane_api/test/backplane/api/auth/account_portal_test.exs \
     apps/backplane_api/test/backplane/api/auth/login_controller_test.exs \
     apps/backplane_api/test/backplane/api/auth/token_controller_test.exs \
     apps/backplane_api/test/backplane/api/page_controller_test.exs
   ```

2. 将测试 API endpoint 的 `server` 设为 true，并绑定到独立的 loopback 地址。把 `Backplane.WebOrigins` 使用的公开 API origin 配置为浏览器访问的地址。创建测试账号及启用 TOTP 的测试账号。直接访问 `/login`，检查错误恢复和账号导航。用 Chrome Device Emulation 检查 1280 × 900、390 × 844、两种主题和横向溢出。
3. 注册一个测试 OAuth 客户端，允许 `openid email`，登记精确的 loopback 回调。用独立 `state` 与 S256 challenge 发起授权。检查同意页和回调的 `state`、`iss`、`code` 或 `error`。在 Applications 里撤销单个授权和全部授权。复验无脚本行为时，仅对该测试源附加 `script-src 'none'`，确认密码显示增强隐藏，并用原生表单重复提交。
4. 使用 [FederationTest](../../apps/backplane_auth/test/backplane/auth/federation_test.exs) 的 Apple 签名 fixture 作为参考，配置测试 Apple identity 和 `:federation_http_options` 的测试 adapter。把授权跳转转到独立 loopback 主机名，由模拟站将一次性 `state` 和测试 `code` 通过原生表单 POST 到真实回调。在 Network 面板验证 POST 和续接 GET 的 cookie 有无与状态码。清除测试源 cookie 后重新提交另一轮授权的表单，验证续接失败和账号访问门禁。

## 验收边界

以上记录覆盖 Chrome、本机测试账号、模拟 Apple 提供商和测试邮箱。真实 GitHub、Google、Apple、ChatGPT、生产部署及其他浏览器的联调仍待完成。脚本关闭时，门户隐藏主题切换和密码显示控件。授权码、会话 cookie、TOTP 和恢复码只在测试交互中使用，记录省略其值。
