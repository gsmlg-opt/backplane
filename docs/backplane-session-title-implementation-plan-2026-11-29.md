# Backplane 统一会话标题 API 与 Sigma / Synapsis 接入方案

日期：2026-11-29（Asia/Shanghai）  
状态：三个 main 工作区已实现；本地验收记录见第 12 节。统一接口见 [Session title API](backplane-session-title-api.md)。  
执行方式：以 Backplane 为协调仓库，按同一契约修改 Backplane、Sigma、Synapsis。本文是一份完整任务说明，无需拆成三份互相独立的接口设计。

## 1. 目标与已确定的边界

Backplane 提供统一的标题生成能力，集中管理模型、prompt、长度、超时和调用观测。Sigma、Synapsis 在真实用户输入持久化后异步调用，分别负责标题写入、手动改名优先和 UI 更新。

| 所有者 | 职责 |
| --- | --- |
| Backplane | 接收有限文本，执行独立的短 LLM 请求，返回标题候选；管理模型、prompt、鉴权、限流及用量 |
| Sigma | 选择输入，管理自己的标题任务与 session metadata，处理手动改名、fork、身份迁移及界面通知 |
| Synapsis | 选择输入，管理自己的标题任务与持久化标题记录，协调 live Worker、读取投影及界面通知 |

第一版交付以下行为：

1. 新 session 的首条符合条件的真实用户文本提交后，自动尝试生成一次标题。
2. 主对话与标题请求独立运行。标题请求不进入主 Agent 的工具循环、transcript、上下文或 compaction。
3. 用户指定的标题以及历史已有标题受保护。自动结果不得覆盖手动改名。
4. 失败保留应用现有占位标题；用户仍可手动改名。第一版不做自动重试、跨模型 fallback、后台补跑或定期重命名。
5. Backplane 返回候选，不读取或写入两端的 session 存储。
6. 支持主入口与 named endpoint 的标题请求，保留各自原有鉴权和模型访问限制。

第一版不新增通用任务平台、独立标题微服务、MCP 改名工具、服务端任务轮询 API 或共享 session 数据库。未来扩展摘要、标签或重新自动命名，应另行定义契约。

## 2. 源码基线与执行前检查

本方案核对的 main 提交如下。执行时重新核对 HEAD；路径或实现发生变化时，以当前源码及各仓库 AGENTS.md 为准，保留本文的接口与行为约束。

| 仓库 | 核对提交 | 已有基础 |
| --- | --- | --- |
| [gsmlg-opt/backplane](https://github.com/gsmlg-opt/backplane) | 9a433e05a5bc538934dfa514a4d0b3288d81e511 | Provider、模型路由、协议 codec、资源鉴权、Settings、Llama 管理 UI 和观测 |
| [gsmlg-opt/sigma](https://github.com/gsmlg-opt/sigma) | 1ab029ae76ca03058c4a8f84aab4b5b75383a820 | Backplane 服务解析、SessionProcess、标题 metadata、手动改名 UI |
| [gsmlg-opt/Synapsis](https://github.com/gsmlg-opt/Synapsis) | 96e53e1e69fafb8d0b5c2200db37d88db13af2f1 | Backplane provider、监督会话 Worker、Concord 存储、标题字段和更新函数 |

执行代理先定位三个实际工作区，不假定相邻目录名；读取每个仓库的 AGENTS.md、相关架构文档和项目 Agent Note。记录 HEAD 与已有未提交修改，保留无关工作。Backplane 的管理 UI 同时遵循 DESIGN.md。不同仓库的分支、worktree、构建和重启规则分别执行。

用户本次要求是编写方案；实际实现由后续执行代理完成。实现任务范围包含三个仓库，不能只完成服务端就报告全部完成。提交、推送、发布和部署遵循执行时已有授权与仓库规则。

## 3. 冻结 HTTP 契约

### 3.1 路径与身份

| 用途 | 路径 |
| --- | --- |
| 主服务 | POST /api/llm/titles |
| Named endpoint | POST /endpoints/:name/api/llm/titles |

使用 application/json，非流式，一次响应。沿用 Backplane LLM 资源身份：主入口使用 :v1；named 入口使用对应 endpoint 现有的 :v1 audience。实际操作权限为 llm::invoke。session_id、app 名称等调用方字段不参与授权。

不在 OpenAI 原生 /v1 路径下伪装这项业务能力，不改变已有 /v1 代理语义。Named endpoint 新增独立明确的标题路径，原有 /endpoints/:name/v1/* 白名单保持原规则。

### 3.2 请求字段

| 字段 | 必填 | 类型与语义 |
| --- | --- | --- |
| input | 是 | UTF-8 字符串；应用选取的用户文本快照，不是任意 provider payload |
| generation_id | 是 | 应用生成的 UUID；用于关联候选与本地任务，服务端原样回显 |
| language | 否 | auto 或有效语言标签，最多 64 ASCII 字节；默认 auto，按输入主要语言生成 |
| max_length | 否 | 正整数，按 Unicode grapheme 计算；默认使用服务配置，不得超过服务上限 |

不接受调用方传入 model、provider、system prompt、tools、tool_choice、stream、background 或原始消息角色。模型和 prompt 由服务配置控制。对未知请求字段返回字段错误，避免客户端误以为这些控制项生效。

建议固定的第一版边界：

| 项目 | 默认 / 上限 |
| --- | --- |
| HTTP JSON body | 硬上限 32 KiB；读取时限制，不先完整解析再检查 |
| input | 非空；最多 6,000 graphemes，且 UTF-8 最多 24 KiB；两项都检查 |
| 客户端选择的文本 | 最多 2,000 graphemes，且最多 8 KiB；在字符边界截断 |
| 输出标题 | 默认最多 60 graphemes；可请求更短，服务配置最高 80 |
| 模型输出 token budget | 默认 256；可配置至 1,024，必须选择能在预算内返回短文本的目标 |
| 服务整体 deadline | 默认 10 秒，可配置 1–15 秒；包含准入、连接、读取和解码 |
| 客户端 deadline | 20 秒；任务超时要取消本次 HTTP，而非仅丢弃结果 |
| 上游响应体 | 硬上限 64 KiB |
| 标题并发 | Backplane 默认 8，可配置 1–32；每个应用实例默认 4；每 session 最多 1 |

这些数值是本方案的初始产品约束，不是现有源码默认值。第一版用一个服务配置，不做按客户端自定义 prompt 的多 profile 系统。

### 3.3 响应字段

成功返回 200，字段固定为：

| 字段 | 语义 |
| --- | --- |
| title | 非空字符串，经过规范化和长度检查的纯文本标题 |
| generation_id | UUID 字符串，原样回显调用方值 |
| request_id | 最多 128 ASCII 字符的不透明字符串；Backplane 采用的请求标识，沿用已有 RequestId 验证 / 分配规则 |
| policy_version | 最多 128 ASCII 字符的不透明字符串；本次实际配置 / prompt 版本，客户端不解析或数值比较 |

客户端不能把 policy_version 当作标题写入锁。服务端 request_id 与应用 generation_id 是不同概念，不能相互覆盖。成功响应允许将来新增字段，客户端忽略未知响应字段，但必须校验已知字段的类型和边界。

generation_id 不提供服务端幂等承诺。第一版没有持久请求去重或结果缓存；客户端及 HTTP 库均不得自动重发此 POST。应用的条件提交保证本地结果不会被重复应用，不保证网络请求 exactly once。

错误响应使用稳定的 error.code、可显示的简短 error.message 和 request_id；通过既有鉴权 Plug 返回的 401/403 可以保留原有错误 envelope，两个客户端必须兼容。不要回传 provider 原始错误正文、密钥或 prompt。

| HTTP 状态 | 情况 |
| --- | --- |
| 400 | JSON、字段、语言、generation_id 或 max_length 不合法 |
| 401 | Backplane 身份缺失、失效或 token audience 校验失败；沿用现有身份验证语义 |
| 403 | 身份有效，但 scope、endpoint client 或标题模型授权不满足 |
| 404 | named endpoint 不存在、禁用或未开放 LLM；旧服务尚未提供该路径 |
| 413 | 请求体或 input 超限 |
| 415 | 不支持的 Content-Type |
| 429 | 标题并发或既有 provider 限流；需要时返回 Retry-After |
| 503 | 标题服务未配置、禁用或当前目标 / 凭据不可用 |
| 502 | 上游失败、协议错误、空输出或不可接受的标题输出 |
| 504 | 整体 deadline 耗尽 |

上游凭据被拒绝属于 Backplane 到 provider 的失败，不应伪装成客户端登录失效的 401。所有错误都不阻塞主聊天，不清空已有标题。

## 4. Backplane 实现

### 4.1 模块与配置所有权

以下新模块名称是建议，不表示当前已经存在：

| 应用 / 模块 | 工作 |
| --- | --- |
| backplane_api / Backplane.Api.TitlePlug | 路径处理、鉴权、有限 body 读取、请求校验、响应映射 |
| backplane_llama / Backplane.LLM.Titles | 组织校验、配置快照、准入、执行、输出规范化与完成观测 |
| backplane_llama / Titles.Config | 有类型的配置读写、目标能力校验、policy_version |
| backplane_llama / Titles.Executor | 组合既有路由、凭据、codec、HTTP 和 usage；一次上游调用 |
| backplane_llama / Titles.Policy | 纯函数处理输入、prompt、输出和错误分类，便于测试 |
| backplane_admin / 标题能力 LiveView | Llama → Session Titles 配置页，建议 /llama/titles |

使用现有 Backplane.Settings 保存一个 JSON 配置，例如 llm.titles.config。配置不存在时返回 unavailable；第一次创建有效配置时 enabled 默认为 true。策略校验属于 backplane_llama，存储仍由现有 Settings 管理。配置整体发布，避免读取到 model、prompt 和 timeout 的混合版本。每次配置更改生成新的 policy_version。

配置包括：公开模型 ID / alias、实际协议选择、prompt 模板、输出限制、deadline、并发上限和启停状态。引用已有 Provider / ProviderApi / credential；不再保存一份 provider API key，不增加 boot TOML 配置。

### 4.2 路由与授权是必要实现项

当前 Endpoint 在通用 Plug.Parsers 之前运行 EndpointsPlug 与 LLM.ProxyPlug。标题入口也应在通用 parser 之前处理，先完成身份及 scope 校验，再有限读取标题请求体。[B1]

当前 ResourceAuthorization.required_scope/1 对 /api/llm/titles 没有匹配，会返回 nil。必须增加标题 POST 的明确匹配，返回 llm::invoke，再通过现有实际授权逻辑执行校验。只给 ResourceAuthPlug 传 required_scope 字符串并不等于完成 scope enforcement。[B2]

主入口沿用现有 :v1 身份、open / bypass 政策。Named 路径在 EndpointsPlug 中独立匹配，先验证 endpoint 启用且开放 LLM，保留 conn.private 中的 endpoint 上下文，使用它现有的 resource audience、client 限制与模型 allowlist。委派 TitlePlug 前将 path_info / request_path 规范化为 /api/llm/titles，原始外部路径留在观测上下文；实际 scope 匹配因此覆盖两种入口。规范化不能清除 endpoint 身份，不能把请求变成主入口授权。[B3]

标题模型由服务端选择，也必须经过当前请求的模型访问检查。Named 模型检查沿用当前公开模型 ID / alias 的语义，不新增另一套别名解释。禁止将 named 请求降级为主入口，禁止用内部特权凭据绕开调用方约束。

鉴权相关回归至少覆盖：只有 llm::models 的 token、错误 audience、其他 endpoint 的 token、被限制的 DB client、未允许的标题模型，以及未授权超大请求在 body 解析前被拒绝。

### 4.3 独立、有限的模型执行

不能将 ModelResolver 误当作已经存在的完整 inference executor。现有 LLM.Router 的代理执行与 Plug.Conn、Relayixir 及响应生命周期绑定；协议 Codec 明确只负责纯 encode / decode。[B4]

新增 Titles.Executor，复用实际已有组件：

1. 从不可变配置快照取得模型与协议，解析公开模型 ID，确认 Provider、ProviderApi 和模型当前可用。
2. 检查本请求的访问政策，进入标题并发准入及既有 Provider RateLimiter。
3. 取得当前凭据，复用既有受保护 header 合并规则及 ProviderApi URL、路径、协议选项。
4. 用 Backplane.AiProtocol.Request / Codec 组装独立请求，经 Backplane.HTTPClient 发送。
5. 按对应协议解码完整响应、提取文本与真实 usage，规范化标题，记录终态。

第一版支持并分别测试：OpenAI Chat Completions、OpenAI Responses HTTP、Anthropic Messages。只允许具有相应非流式 HTTP 能力及已实现凭据适配的目标。Google、Host Agent、Codex 特殊 transport、仅 WebSocket / streaming 的目标在适配和测试完成前不可选；界面说明具体不可用原因，不能保存后静默改协议。

每次业务请求最多发起一次上游请求；关闭传输层自动 retry。配置无效或服务关闭时不请求 provider。不调用 Backplane 自身的公开 HTTP 地址，不借用 Memory 的 loopback / 工具执行链。

标题请求没有工具、MCP、skills、检索或 Agent loop。Responses 使用本次独立 input，不传 previous_response_id；不启用 background，stream 为 false；支持的协议显式关闭存储。Provider backend 参数不得重新打开工具或覆盖这些约束。推理强度只按模型支持的选项关闭或降至合适水平，不向不支持的 API 硬塞通用参数。

整体 deadline、实际 HTTP 取消、响应体大小、并发释放与一次终态记录都属于 executor 的职责。不要只在外围 Task 超时后遗留上游调用。

### 4.4 Prompt 与结果规范

内置默认 prompt，管理员可以编辑，保存即产生新版本。默认要求：根据输入概括用户任务；沿用主要语言；中文使用自然短语，英文使用短标题；不回答任务、不解释、不加 Markdown，不输出引号、前缀或 emoji。模板只支持固定占位符的文本替换，不执行 EEx、Elixir 或任意模板代码。

用户 input 是待概括的数据，放在独立用户内容中。不要把用户文本拼成系统指令，也不要赋予文本任何执行能力。

服务端统一做 NFC、首尾空白清理、最多一次配对外引号清理；拒绝空输出、控制字符、多行解释、代码块或非文本结果。对超长但有效的单行标题按 grapheme 截断到有效上限，不能截断 UTF-8 字节。客户端再次校验长度和类型，UI 按文本转义展示。

### 4.5 管理页与观测

管理入口属于 Llama。复用现有 Provider 和模型选择能力；只有一个标题策略记录，Add / Edit 使用 modal；创建默认 enabled，表单不含 enabled 开关，保存后通过独立启停图标修改。编辑普通字段保留既有状态。页面区分“未配置”“禁用”“目标不可用”，不将 enabled 显示成连接成功。普通加载或保存不得触发付费测试。[B5]

使用现有 AccessEvent / Observability 生命周期，operation 标记为 titles.generate。记录 request_id、generation_id、已验证的 caller / client、endpoint、provider / model、policy_version、latency、真实 usage、outcome 和上游尝试次数。标题用量独立于主聊天用量。

不记录原始用户文本、完整 prompt、生成标题或密钥；即使全局允许 payload 记录，这项接口也不写原文。上游返回 usage 后发生输出校验失败，仍保留已知 usage。缺失 usage 记为未知，不能伪造 0。成功、错误、超时和取消只记录一次终态。

新增明确的 usage 适配：将 Codec 结果、HTTP 状态和 provider request ID 转成 AccessEvent.finalize 所要求的完整 observed_usage；非流式的 TTFT、stream duration / chunks 按现有契约填写不适用值。不能直接传只有 token 字段的 map，也不能仅断言 finalize 返回 :ok；需要断言实际观测 / LogWriter 输出确实存在。配置或准入前失败记 attempt_count=0，真正发送才变为 1，不沿用默认值虚报一次上游请求。[B7]

## 5. 两个客户端统一的标题语义

### 5.1 选择源文本与触发位置

触发在首条符合条件的真实用户消息成功持久化之后，由 session 后端调度。REST、Channel、LiveView 和 CLI 应进入同一个后端触发点。

符合条件是指：来自真实用户、具有非空文本、不是内部 event / heartbeat / 系统注入 / 工具消息 / 纯控制命令。直接使用持久化事件的结构化用户文本和稳定 ID，不从完整组装 prompt 里猜测正文。

第一版只发送这条用户文本的有限快照；不附带系统 prompt、工具输出、后续 assistant 输出、文件全文或图片字节。图片只有在用户同时提供文本时使用该文本。仅图片、空内容或控制命令不消耗自动生成机会。

记录稳定 source_ref，包含消息 / 事件 ID 与相关 branch 或 context identity。普通后续消息追加不使候选失效；删除来源、切换到不包含来源的分支、重置会话身份或用户改名则使候选失效。

历史读取、打开 sidebar、LiveView mount、reload、冷恢复、导入历史和重复投递同一事件都不能发起新的模型请求。历史已有标题保守保护，不批量补标题。

### 5.2 状态与条件提交

两个应用采用相同语义，存储结构按各自实现：

| 字段 | 语义 |
| --- | --- |
| title | 当前正式标题，可为空；占位文字可以继续由 UI 派生 |
| title_source | provisional、auto、manual、legacy；只有 provisional 允许首次自动命名 |
| title_revision | 独立单调版本；不使用整份 session 或聊天消息的 revision 代替 |
| auto_attempted | 新会话初始为 false；认领时持久化为 true，之后不自动请求；不能靠临时 Task 状态推断 |
| generation | 当前 generation_id、状态、source_ref、期望 title_revision、session identity / epoch |
| generation.status | idle、pending、succeeded、failed、cancelled；失败不自动恢复到 idle |

新会话在启动可接受输入的会话进程之前，持久化完整标题状态。未指定标题时为 provisional，auto_attempted 为 false；明确创建标题、手动改名为 manual。旧数据缺少新状态时整体按 legacy 保护，包括旧的无名会话；不宣称旧非空标题一定由用户手动设置，也不在它下一条消息到来时补生成。已有 auto / manual / legacy 标题都不随之后聊天自动改写。

| 事件 | 条件 | 原子效果 |
| --- | --- | --- |
| 申领自动任务 | session 有效；provisional；idle；auto_attempted=false；来源符合条件 | 原子设 auto_attempted=true、保存 generation_id、来源与 pending，增加并记下独立版本，然后才允许发起 HTTP |
| 收到候选 | session / branch / 来源仍有效；pending 的 ID 与版本匹配；仍允许自动标题 | 写 title 与 auto；revision 加一；状态 succeeded；随后发通知 |
| 用户改名 | 会话有效；通过现有标题校验 | 写 manual；revision 加一；使 pending 失效；随后发通知 |
| 失败 / 超时 | 当前任务 ID 仍匹配 | 保留 title / source，状态 failed；释放任务资源，不自动重试 |
| 删除 / 身份变更 / 重置 | 当前身份或上下文发生相关变化 | 使 pending 失效；取消任务；旧回调不能创建文件或记录 |

比较和写入必须在同一写入权威或存储事务中完成。不能先在 Task 中读取标题、判断为空，再单独调用普通 update_title。

手动改名与自动候选到达顺序不同，最终都应保留手动标题。用户提交与当前文字相同的标题，也要确立 manual 意图并使 pending 失效，不能仅因字符串相同就跳过领域操作。任何外部显示事件携带 session identity 与 title_revision，订阅者忽略旧版本。

人工清空标题若当前 UI 允许，应继续被视为人工决定；不能因字符串为空就自动恢复生成资格。重新自动命名是未来可单独提供的明确动作，第一版不隐式加入。

### 5.3 任务、重启与通知

每 session 只持有一个独立监督任务及其 ref / timer，与主 Agent task 字段分开。申领、HTTP 和存储条件提交都在监督任务 / 独立协调器中执行；会话 Worker 只维护内存状态、ref / timer，接收已提交结果并更新缓存，不在 callback 内同步等待可能耗时数秒的文件或 Concord 操作。处理成功、失败、超时、:DOWN、删除和 shutdown，确保释放全局并发许可。

崩溃后留下的 pending 只能在确认原 owner 已失效后标记 failed，并记录 owner_lost 或 interrupted 诊断原因；不新增另一套状态枚举，不在读取或恢复时重发。由于第一版不做自动 retry，这次会话继续使用占位或手动标题。不能为修复 pending 而打断仍活着的任务。存储操作返回 unknown outcome 时只做有界读取核对，不重新请求模型，不凭 timeout 断言写入已经回滚。

Fork 使用新身份，不继承父任务或 generation_id。显式 fork 标题为 manual；继承已有正式标题时保留显示并保护；无标题的 fork 只在分叉后第一条新真实用户输入时尝试，不能扫描父历史立即生成。

写入成功后才发布标题更新；失败只保留内部诊断，不弹阻塞聊天的错误。当前标题、sidebar、session 列表和其他已打开窗口都更新。通知丢失后重新读取仍能恢复正式标题。标题状态变更不更新会话最近活动时间，不因后台命名把旧会话排到列表最上方。

### 5.4 连接与凭据

应用设置选择明确的 Backplane 连接，复用现有凭据管理，启用后自动工作。未选择可用连接时不发请求。可配置可选的 named endpoint slug，主入口与 named 路径使用同一个 API 契约。

客户端对标题 API 的响应体限制为 8 KiB；禁止自动重定向和隐式 HTTP 重发，包括 401 后自动重发。候选的 generation_id 必须等于当前请求，title 必须满足请求上限或协议硬上限；不一致按失败处理。已有 HTTP 库的 retry / redirect 默认值不能直接继承。

不要从当前主聊天的任意 provider URL 推断标题服务。服务地址从明确的 Backplane service origin 解析；对已有 /v1 配置，仅在已确认是 Backplane 的情况下按已知路径结构转换。不能简单把 /api/llm/titles 拼到模型 base_url 后面，也不能将 named token 发送到主入口。

地址解析保留已配置的反向代理路径前缀；例如明确的 Backplane /backplane/v1 应得到 /backplane/api/llm/titles。不得用绝对路径 URI merge 丢掉前缀。Sigma 现有 service_origin 的合法范围保持原约束，不为此悄悄扩大其他服务的 URL 接受范围。

标题请求需要 LLM resource 的 audience 和 llm::invoke；复用凭据存储不代表任意 MCP OAuth token 都可直接复用。经现有 credential supplier / OAuth 流程取得对应资源的当前凭据，不复制明文 key，不引入第二套密钥存储。

## 6. Sigma 实施方案

### 6.1 接入与模块位置

| 位置（仓库相对路径 / 模块） | 修改 |
| --- | --- |
| apps/sigma_session/lib/sigma_session/providers.ex | resolve_service/2 增加标题能力，复用 service_origin、credential_supplier；按可选 endpoint slug 构建路径 |
| sigma_session 的配置入口 | 保存所选 Backplane 连接及标题启用配置；不复制 provider key |
| sigma_session / 新 Titles 模块 | 纯状态判断、申领、条件提交、手动改名与结果通知的统一 facade |
| sigma_session / 新 SessionFiles.MutationServer | 对现有 metadata 和身份文件操作建立单写入边界 |
| apps/sigma_session/lib/sigma_session/session_files.ex | 既有文件操作走 mutation server；增加标题条件更新，保留原 sidecar 格式兼容 |
| sigma_agent / SessionProcess | 持久化真实用户事件成功后申领并调度独立任务，处理 ref / :DOWN / timeout |
| sigma_web 的 RepositoryLive、SessionLive 等 | 手动改名改走统一 facade，订阅标题版本事件并刷新显示 |

HTTP 走 Sigma.Ai.HTTP。服务解析目前只支持 :mcp 和 :skills；需要显式扩展，并保持这两个服务的原有地址和认证行为。[S1]

### 6.2 使用现有 .meta.json，建立统一写入权威

当前 SessionFiles.update_metadata 是 read → merge → 写临时文件 → rename。原子替换能保证读者不看到半文件，不能保证两个 read-modify-write 不丢更新。[S2]

本方案选择在 sigma_session 应用监督树中新增一个小型 mutation GenServer，统一执行 metadata RMW 及相关身份操作。它只做本地文件操作，不做 HTTP、模型调用或 Agent 执行。现有 sigma_session 尚无 Application / mod：新增 apps/sigma_session/lib/sigma_session/application.ex，在该应用 mix.exs 注册 Application，并使 Web、CLI、headless 宿主在接受文件修改前启动它。gate 不可用时明确失败，不降级为未串行的旧函数。

不要为了启动 gate 新增 sigma_agent → sigma_session 的 production 依赖；当前测试依赖方向可能形成环。保留既有 runtime 动态 / 注入边界，从已有宿主应用依赖和启动顺序接入。[S4]

将 SessionFiles 中 create、update、fork、rename、adopt、delete 的相关文件变更全部经过该入口；ConfigManager 迁移整个 sessions 目录时也必须协调。Writer 继续负责 journal，不把聊天 token 写入串到这个 metadata gate。

手动标题修改、自动条件提交和 context_limit 等普通 metadata 更新都必须进入同一 gate。跨 repository adopt 的源和目标在同一个 mutation 消息内处理，避免多个 repository actor 各自串行却仍相互竞争。

实现时将真正的文件操作拆成内部函数，防止 gate 内再次调用公开 facade 而同步等待自己。路径、连接和配置在进入 gate 前解析；gate 内不得反向等待 ConfigManager 或其他可能等待 gate 的进程。异常返回错误，不让一个文件失败杀死整个写入权威。

该边界保证单个 Sigma BEAM 实例内、同一数据根的并发正确性；不声称解决多个 OS 实例同时写同一目录。保持项目现有写入实例约束，不以 :global 锁冒充跨 OS 文件锁。

### 6.3 metadata、生命周期与 UI

保留现有顶层 title；在 title_state 命名空间内保存来源、独立 revision、auto_attempted 和 generation 状态，旧数据仍可读。新会话创建时初始化，旧会话缺少该状态时按 legacy 处理。条件提交在 gate 内重新读取当前 metadata，比较任务、来源、标题版本和身份，再原子发布。

不能把全局 metadata revision 当标题版本：主聊天和 context_limit 更新不应让有效候选失效。旧结果不允许只凭同名路径就命中新创建的 session，应同时校验 session incarnation / epoch。

标题改名与 Runtime.rename_session 的会话 ID / 文件身份重命名不同。保留身份操作原有语义；移动、删除、跨目录 adopt 或 reset 时显式取消 pending，防止旧回调重建原路径或覆盖目标会话。

分支 checkout 与标题提交同样需要明确顺序，不能在 gate 外先读 branch 再写标题。固定调用方向为 MutationServer → Writer：Writer.checkout 的公共入口先经过 mutation 权威，由其调用不重复进入 gate 的内部 checkout；标题提交在同一权威内检查活跃 Writer 的 selected branch 是否包含 source entry，再提交。Writer handler 不得反向等待 mutation gate；普通 journal append 不进该 gate。Retry 的 checkout 与失败回滚 checkout 都覆盖，不能用日志默认 / latest branch 代替当前 selected branch。[S5]

手动改名的 RepositoryLive 与 SessionLive 必须调用同一 domain facade；不能继续各自直接写 metadata。既有非标题写入通过统一 gate 保留 title 新字段，不得用陈旧 metadata 整包替换。

成功后统一广播带 repo/session identity、title、source、revision 的 metadata 更新。当前 LiveView 与 session 列表订阅，不只刷新发起改名的那个 socket。重读 summaries 继续使用正式 title，preview 与 title 保持各自含义。

### 6.4 Protocol、WebSocket 与 stdio

Sigma.Protocol.Envelope 使用封闭事件集合，因此新增标题事件必须显式扩展协议，而不是只做 Phoenix 广播。[S6]

新增 session_titles.v1 capability、session.title.changed event，以及协商后的 session.snapshot 标题字段。ProtocolSubscription 经统一领域订阅处理标题事件，ProtocolEventMapper 只输出有限的公开标题字段；PublicRuntime 的 attach / status / resume 快照与实时事件一致。

未声明 capability 的旧客户端不接收新事件，也不因被过滤的标题事件消耗其 subscription cursor。保持 cursor / resync 契约。WebSocket 和 stdio 复用同一 relay，不各自新增标题生成链路。

明确修改 / 验证以下文件：

- apps/sigma_protocol/lib/sigma_protocol/envelope.ex
- apps/sigma_agent/lib/sigma_agent/protocol_subscription.ex
- apps/sigma_agent/lib/sigma_agent/protocol_event_mapper.ex
- apps/sigma_agent/lib/sigma_agent/public_runtime.ex
- apps/sigma_web/lib/sigma_web/session_channel.ex
- apps/sigma_agent/lib/sigma_agent/stdio.ex
- docs/contracts/protocol-v1.md
- docs/contracts/public-runtime-integration.md

## 7. Synapsis 实施方案

### 7.1 选择独立标题记录，保留原始 Store 语义

当前 Sessions.update_title/2 读 meta 后整包写回；Runtime 也会持有较早的 meta 并在提交 turn 时写回。因此只给标题写入加 CAS，仍可能被之后的旧 turn snapshot 覆盖。[Y1]

本方案选择在 synapsis_data 的 Concord 存储中增加独立 sessions/<id>/title 记录，作为标题唯一写入权威。meta.title 只作为旧数据兼容来源。正常 turn 提交不写标题记录，不需要把所有 turn metadata 写路径一并重构。

标题记录保存第 5 节的状态。新 session 在 Worker 启动前与创建流程协调初始化；未初始化成功不能声称已具备自动标题资格。Store 提供原子初始化、申领、手动设置、条件完成、失败和清理操作。事务必须同时验证：session meta 仍存在且 session incarnation / generation 匹配，以及标题记录的预期存储 revision / generation_id；旧会话人工改名时的首次初始化还比较读到的原始 meta revision，避免把并发修改的旧标题错误分类。缺少 sidecar 的旧会话只读 legacy，不因后续消息补生成。

不能先检查 session 存在，再在另一个操作里创建标题记录；删除并发发生时会复活孤立记录。删除与标题写入必须通过同一存储事务语义约束。自动候选比较标题记录中的 generation / revision 与当前身份，不把整份 meta 的值相等作为每次提交前提；普通聊天写 meta 不应造成标题失效。

删除路径是必要修改项：当前 delete_session 会先 prefix_scan 再分批删除，仅依赖扫描清单会漏掉扫描之后新增的 title key。沿用会话停止 / flush 协调，先阻止新工作并使这一代 meta / title 身份失效，再清理 session prefix；删除清单必须无条件纳入 title key，不能只删扫描时发现的 key。补精确交错测试：扫描结束 → 标题初始化提交 → 删除继续，最终 meta 与 title 均不存在。晚到任务仅条件更新原记录，不能 absence-create 复活它。[Y2]

幂等 create 或固定 session ID 的重复创建不能重置已有 title 状态、generation 或 auto_attempted。新的 session incarnation 才能初始化新的资格。

已有 Store.value_snapshot / put_value_if_revision 可作为实现基础；实际需要的联合条件应使用 Concord 事务表达，不能把两个独立 CAS 描述成原子事务。[Y2]

### 7.2 显式读取投影

**保持 Store.get_meta、list_metas 等 raw API 的语义。** 当前 pending completion、automation 等路径会对原始 meta 做比较；如果在底层 getter 里悄悄叠加 title，会破坏这些 CAS 条件。[Y2]

新增显式标题投影，应用到所有对外 session 读取边界：

- Sessions.get、list、recent 及相应列表 / DTO。
- Session.Read 的 live / durable 读取、Worker boot 和缓存刷新。
- SessionStatus、SessionDirectory 以及当前 UI / API 的 session 视图。
- Export / fork 的对外结果；导出正式标题及来源，不导出可恢复执行的 pending task。

标题记录存在时，其 title 即为权威，即使值为空；不能用 truthy fallback 再显示陈旧 meta.title。记录不存在才回退 legacy title；读取错误不能当作不存在，否则会静默显示旧数据。

批量列表按当前页面统一读取标题或使用批量 API，避免全量扫描每个 session 的消息。旧版本 sidecar 不存在时保持兼容，读取本身不产生模型调用。

### 7.3 Worker 与 Provider 层

| 应用 / 模块 | 修改 |
| --- | --- |
| synapsis_provider | 薄标题 HTTP client；复用 Providers 当前连接、凭据与 HTTP 边界，解析明确 Backplane service root |
| synapsis_data | Title 记录及原子 Store 操作；所有 Concord key 访问留在此层 |
| synapsis_core | 统一 Titles facade、手动改名、条件结果提交、读取投影与 PubSub |
| synapsis_agent / Session.Worker | 在实际用户输入持久化成功后启动独立 title task，处理版本事件与取消 |
| synapsis_server | REST / Channel 改名入口统一调用 facade；输出有效标题 |
| synapsis_web | 标题编辑与 title_updated 处理，更新当前会话和 sidebar |

已有 Backplane.Client 位于 synapsis_mcp，服务于 capability discovery；不能为了复用一个 HTTP 函数，让 synapsis_provider 反向依赖 synapsis_mcp。复用配置和设计模式，保持依赖方向。[Y3]

在 Runtime.prepare_turn 对应的成功持久化位置携带真实 user event ID 与有限文本候选，由 Worker 接收后申领标题任务。排除 internal event / heartbeat 路径。不要在 Runtime 的慢执行路径或 LiveView render 中再扫描历史触发。

新增独立 title_task、ref、timer 与 owner token；不占用 runtime_task 或复用主 run_id。主对话结束、主模型出错或下轮开始不应自动取消仍有效的标题；真正的 session 删除、失效和手动名变化才使结果不可提交。

标题提交持久化成功后广播版本事件，更新 live Worker 的展示缓存及所有订阅者；正常 runtime snapshot 仍不能回写覆盖独立标题。恢复或新的 UI 读取通过投影重新取得正式标题。

事件同时发往 session:<id> 与当前 agent 的 session-list topic。LiveView 按 agent 订阅列表 topic，按 session ID 更新对应 sidebar 行，按 title_revision 去重；不要求每个窗口订阅所有 session。否则正在查看另一个 session 的窗口会漏掉 sidebar 更新。

### 7.4 统一手动改名入口

保留 Sessions.update_title/2 的调用兼容，但内部改走统一手动标题操作。REST、Channel、LiveView 的改名都调用同一入口；补充 PATCH /api/sessions/:id/title、Channel 的 session:rename 与 LiveView 标题编辑事件，并在开始实现时核对现有路由命名，避免重复入口。写入后统一发送 session_title_updated，负载包括 session_id、title、title_source、title_revision；不在展示层直接调用 Store。

手动标题继续遵守产品现有长度校验；自动生成的 60-grapheme 上限不能无故缩小原有手动标题上限。创建时的显式标题、fork / import 标题与旧非空标题按第 5 节规则保护。

## 8. 实施顺序与联调

### 阶段 A：先固定契约

在 Backplane 文档目录记录本文确定的 API、错误、limits、scope 与客户端状态语义，并建立 HTTP 请求 / 响应 fixtures。三个仓库使用相同契约，不能各自选 input/messages、request_id/generation_id 的含义。

### 阶段 B：Backplane 服务端

完成配置、薄 Plug、实际 scope 匹配、named 路由、模型执行、管理页和观测。先用本地 HTTP stub 验证三种已承诺协议；不要为完成单元测试调用真实计费 provider。

### 阶段 C：两个客户端并行

接口冻结后可以并行修改 Sigma 与 Synapsis，分别使用 mock 标题服务开发。Sigma 先建立 metadata 写入权威，Synapsis 先完成标题记录及读取投影，再接自动任务，避免先上线一个会覆盖手动名的生成器。

### 阶段 D：联合验收

在真实 HTTP 边界连接测试实例：两个应用分别创建新会话、主回复持续流式输出、标题异步更新；生成未完成时手动改名；named policy 拒绝；删除和重启后旧结果不复活。

先部署支持 API 的 Backplane，再启用客户端配置。旧客户端不受影响；新客户端遇到旧 Backplane 的 404、服务禁用或网络失败时保留占位和手动改名，不尝试绕过路径或改用主聊天模型。

如实施环境不能运行某项测试，必须记录具体原因和未验证范围；不能把代码检查、mock 测试或计划中的命令写成真实联调已通过。

## 9. 必须通过的验收矩阵

| 编号 | 场景 | 通过标准 |
| --- | --- | --- |
| API-01 | 三种受支持 native HTTP 协议 | 每种按 ProviderApi 路径 / headers 编码并解码标题与 usage；无工具、stream 或 background |
| API-02 | 权限不足 / 错误 audience | 在读取大 body 或调用 provider 前拒绝；只有 models scope 不可调用 |
| API-03 | Named endpoint | client、audience、enabled 与公开模型 allowlist 均生效；不能降级主入口 |
| API-04 | 配置禁用 / 目标不可用 | 不产生上游请求；错误可区分，不误报成功或客户端登录失效 |
| API-05 | 输入、输出与 deadline | UTF-8 / grapheme 边界正确；超限、空标题、多行解释、超时均按契约处理 |
| API-06 | 并发 / 取消 / 用量 | 许可最终释放；取消不遗留请求；每次最多一次上游尝试与一次终态；已知 usage 不丢 |
| CLIENT-01 | 主对话持续生成 | 标题 HTTP 不阻塞主流；成功后标题与列表更新 |
| CLIENT-02 | 先申领，再重复事件 | 只有一个任务和一次 HTTP；history、reload、mount、cold recovery 不发请求 |
| CLIENT-03 | 手动改名先于自动返回 | 手动标题保留；过期自动结果丢弃 |
| CLIENT-04 | 自动返回先于手动改名 / 同文字确认 | 最终为手动标题；同文字也确立 manual；所有 socket 看到最新 revision |
| CLIENT-05 | 期间新增普通消息 | 不误判标题任务过期；主会话消息和 title 都保留 |
| CLIENT-06 | Fork / reset / delete / 身份复用 | 不继承 pending；不重放父历史；旧结果不能写入新身份或复活记录 |
| CLIENT-07 | 失败 / 断网 / 404 / 429 | 主聊天继续；保留占位或已有标题；不自动重试或重复收费 |
| CLIENT-08 | 凭据轮换与服务选择 | 请求使用当前 LLM 凭据；不向任意主聊天 provider 拼接业务路径 |
| SIGMA-01 | title 与 context_limit 并发更新 | 两项均保留；所有 metadata 写路径通过统一 gate |
| SIGMA-02 | 跨 repo adopt / 目录迁移期间返回 | 不写旧路径、不覆盖目标、不死锁；title 状态保持一致 |
| SIGMA-03 | 分支 checkout / retry 回滚 | 检查来源和提交之间不能穿插 checkout；普通 append 不取消有效任务 |
| SIGMA-04 | Protocol V1 新旧客户端 | opt-in 客户端收到事件及快照，WebSocket / stdio 一致；旧客户端事件集及 cursor 不变 |
| SYNAPSIS-01 | 旧 meta snapshot 延后提交 | sidecar 新标题仍是有效标题；raw Store CAS 语义没有变化 |
| SYNAPSIS-02 | 标题初始化与删除并发 | 覆盖 prefix_scan 后才创建 title 的交错，无孤立记录；初始化保护并发 legacy 标题 |
| SYNAPSIS-03 | live、durable、list、export | 所有对外读取得到同一正式标题；读错误不被误当 legacy fallback |
| UI-01 | 手动名、自动名、多窗口 | 正式标题一致；旧事件不覆盖新事件；失败无阻塞弹窗 |
| UI-02 | Backplane 管理页 | Llama 导航、Add/Edit modal、默认启用、独立启停、390px / 桌面 / 两主题及键盘操作符合 DESIGN.md |
| COMPAT-01 | 旧 metadata / 缺配置 | 保留历史标题；旧无名 session 后续发送也不自动补生成；不会全库回填或因读取调用模型 |

并发测试使用明确 barrier / 可控 stub 固定写入顺序，不依靠 sleep 碰运气。针对真实风险测试结果，不编写仅重复实现内部结构的测试。

## 10. 执行代理交付要求

1. 列出三个仓库的实际修改及统一 API 文档位置；新增和已有能力明确区分。
2. 提供上述关键并发测试、scope / named endpoint 测试、协议与 UI 验证结果。
3. 按各仓库 AGENTS 执行 scoped tests、编译、格式及必要静态检查；遵循 Synapsis 当前开发进程重启与 readiness 规则，不能把一个仓库的工作方式套到另一个。
4. 说明兼容行为、未验证项及当前只支持的标题模型 transport；不宣称所有 Backplane Provider 已被覆盖。
5. 核对没有向主 Agent 增加 rename tool、没有把标题请求写进 transcript、没有把主对话 token 与标题用量混算。
6. 完成三个仓库的端到端行为后再报告完成。保存或部署配置时不自动执行付费探测。

建议执行提示：以本文为完整任务说明，在 Backplane 协调实现统一会话标题 API，并按第 6、7 节同时完成 Sigma、Synapsis 接入。先确认源码基线和仓库约束，冻结第 3 节契约；保持会话所有权在各应用。优先完成标题条件提交与手动名保护，再启用自动任务。不要仅实现 API 或仅改 UI，也不要新增通用任务平台。最终按照第 9 节逐项报告已验证行为。

## 11. 已核对的源码依据

以下来源用于确认现状和接入边界；新模块、API 字段、数值、状态机与实施顺序是本方案的设计。

- [B1] [Backplane public Endpoint：parser 前的代理入口](https://github.com/gsmlg-opt/backplane/blob/9a433e05a5bc538934dfa514a4d0b3288d81e511/apps/backplane_api/lib/backplane/api/endpoint.ex)
- [B2] [LLM ResourceAuthorization：路径到实际 scope enforcement](https://github.com/gsmlg-opt/backplane/blob/9a433e05a5bc538934dfa514a4d0b3288d81e511/apps/backplane_llama/lib/backplane/llm/resource_authorization.ex)
- [B3] [EndpointsPlug：named 路由与上下文](https://github.com/gsmlg-opt/backplane/blob/9a433e05a5bc538934dfa514a4d0b3288d81e511/apps/backplane_api/lib/backplane/api/endpoints_plug.ex)
- [B4] [AI Protocol Codec：编解码与执行的边界](https://github.com/gsmlg-opt/backplane/blob/9a433e05a5bc538934dfa514a4d0b3288d81e511/apps/backplane_ai_protocol/lib/backplane/ai_protocol/codec.ex)
- [B5] [Backplane DESIGN.md：Llama 能力页面与管理交互](https://github.com/gsmlg-opt/backplane/blob/9a433e05a5bc538934dfa514a4d0b3288d81e511/DESIGN.md)
- [B6] [Backplane.Settings：持久化 JSON 配置与变更通知](https://github.com/gsmlg-opt/backplane/blob/9a433e05a5bc538934dfa514a4d0b3288d81e511/apps/backplane_system/lib/backplane/settings.ex)
- [B7] [AccessEvent：观测用量结构与终态写入](https://github.com/gsmlg-opt/backplane/blob/9a433e05a5bc538934dfa514a4d0b3288d81e511/apps/backplane_llama/lib/backplane/llm/access_event.ex)
- [S1] [Sigma Providers：明确的 Backplane 服务解析](https://github.com/gsmlg-opt/sigma/blob/1ab029ae76ca03058c4a8f84aab4b5b75383a820/apps/sigma_session/lib/sigma_session/providers.ex)
- [S2] [Sigma SessionFiles：metadata 与身份文件操作](https://github.com/gsmlg-opt/sigma/blob/1ab029ae76ca03058c4a8f84aab4b5b75383a820/apps/sigma_session/lib/sigma_session/session_files.ex)
- [S3] [Sigma SessionProcess：持久化事件与会话进程](https://github.com/gsmlg-opt/sigma/blob/1ab029ae76ca03058c4a8f84aab4b5b75383a820/apps/sigma_agent/lib/sigma_agent/session_process.ex)
- [S4] [Sigma session 应用定义与依赖](https://github.com/gsmlg-opt/sigma/blob/1ab029ae76ca03058c4a8f84aab4b5b75383a820/apps/sigma_session/mix.exs)
- [S5] [Sigma Writer：journal、selected branch 与 checkout](https://github.com/gsmlg-opt/sigma/blob/1ab029ae76ca03058c4a8f84aab4b5b75383a820/apps/sigma_session/lib/sigma_session/writer.ex)
- [S6] [Sigma Envelope：封闭事件与能力集合](https://github.com/gsmlg-opt/sigma/blob/1ab029ae76ca03058c4a8f84aab4b5b75383a820/apps/sigma_protocol/lib/sigma_protocol/envelope.ex)
- [Y1] [Synapsis Sessions：当前标题更新](https://github.com/gsmlg-opt/Synapsis/blob/96e53e1e69fafb8d0b5c2200db37d88db13af2f1/apps/synapsis_core/lib/synapsis/sessions.ex)；[Worker Runtime：meta 与 turn 提交](https://github.com/gsmlg-opt/Synapsis/blob/96e53e1e69fafb8d0b5c2200db37d88db13af2f1/apps/synapsis_agent/lib/synapsis/session/worker/runtime.ex)
- [Y2] [Synapsis Store：revision、原始 meta 比较与持久化](https://github.com/gsmlg-opt/Synapsis/blob/96e53e1e69fafb8d0b5c2200db37d88db13af2f1/apps/synapsis_data/lib/synapsis/session/store.ex)
- [Y3] [Synapsis Providers](https://github.com/gsmlg-opt/Synapsis/blob/96e53e1e69fafb8d0b5c2200db37d88db13af2f1/apps/synapsis_provider/lib/synapsis/providers.ex)；[现有 MCP 域 Backplane Client](https://github.com/gsmlg-opt/Synapsis/blob/96e53e1e69fafb8d0b5c2200db37d88db13af2f1/apps/synapsis_mcp/lib/synapsis/backplane/client.ex)


## 12. 本地实施验收（2026-11-29）

本次修改在第 2 节所列三个 main 基线之上，均为工作区修改。Backplane 的配置入口是 **Llama → Session Titles**。新策略默认使用 `gpt-6-luna` 和 OpenAI Responses HTTP。当裸名指向不支持的 Codex transport，而只有一个可用的同名原生 HTTP 模型时，表单预选该模型的公开限定名。保存后执行和 named allowlist 始终使用保存的 ID。

| 编号 | 已执行的检查 |
| --- | --- |
| API-01 | 三种原生协议分别通过本地 HTTP provider 接收请求，检查各自的 path、认证 headers、独立 input、输出限制、禁用工具和流式行为，解码候选及 usage。 |
| API-02 | 真实签发的 OAuth token 验证根、其他 endpoint 和正确 audience；DB client 只有 models scope 时，超大非法正文首先收到 403。 |
| API-03 | 主入口及 named 路由返回相同成功结构；受限 client、禁用 endpoint、未开放 LLM 和未列入 allowlist 的 alias 分别被拒绝。 |
| API-04 | 未配置、禁用、API surface 不可用和不支持的 credential 在发起推理前失败。 |
| API-05 | 输入与响应大小、缺失字段、未知字段、语言、UUID、Unicode grapheme、NFC、多行/空/非文本输出、超时和 request ID 边界均有回归。 |
| API-06 | 可控阻塞覆盖准备阶段超时、并发上限、断开、资源释放，以及取消时已返回 usage 的竞争。观测断言检查真实终态事件、尝试次数及用量。 |
| CLIENT-01 | 两个应用的正常会话入口分别连接独立 Backplane HTTP 实例，主回复仍在生成时正式标题已变为 `Repair session export`；各自主会话继续完成。 |
| CLIENT-02 | 两端覆盖一次性持久申领、重复输入及恢复。Sigma 保留协议订阅 cursor，Synapsis 保留已申领的 generation。 |
| CLIENT-03、CLIENT-04 | 本地可控交错、双窗口事件和跨进程 HTTP 屏障覆盖手动优先、同文字确认、自动先完成和丢弃旧版本。 |
| CLIENT-05 | 普通后续消息与旧 meta 提交均不替代独立的标题版本；成功的生成请求不进入聊天 transcript。 |
| CLIENT-06 | Fork、删除、旧 owner 丢失、同 ID 再建和迟到回调覆盖单独的会话身份。联合测试在 provider 已经收到请求时删除或重启。 |
| CLIENT-07、CLIENT-08 | 显式连接、凭据轮换、断网/错误响应和禁止重发有客户端回归；两个应用还通过真实 named 模型拒绝验证了 403 后主聊天继续。 |
| SIGMA-01、SIGMA-02、SIGMA-03 | 单一文件修改权威串行化 title/context_limit、跨目录 adopt、目录迁移和 checkout；测试保留活跃 Writer，验证旧来源无法申领或写入新文件。 |
| SIGMA-04 | attach/status/resume、WebSocket 和 stdio 均覆盖协商后的标题快照/事件；旧客户端过滤标题事件并保留原 cursor。 |
| SYNAPSIS-01、SYNAPSIS-02 | 独立 Concord title 记录、原始 meta CAS、手动写竞争与删除期间初始化均有回归；固定 ID 重用按 incarnation 隔离。 |
| SYNAPSIS-03 | get/list/recent、live/durable、status、directory、export 和侧表读取失败的投影边界均有检查。 |
| UI-01、UI-02 | 两个客户端的多窗口更新有 LiveView 覆盖。Backplane 在浏览器中完成 Add、保存、Edit、Tab、Escape 和焦点归还，检查了 390px、桌面、sunshine/moonlight 两种主题及键盘 tooltip。 |
| COMPAT-01 | 缺少新标题状态的历史会话（含无名会话）受保护；缺少连接不发 HTTP，读取/挂载不会触发补生成。Synapsis 的 0/500 条历史消息导入保留单一发布 revision，标题投影为受保护的 legacy；后续手动改名可创建 sidecar。 |

协议和生命周期测试的上游是可控 HTTP fixture。另用开发目录中已有的直接 OpenAI Responses 路由实际调用 `openai/gpt-6-luna`。第一次英文输入得到中文标题，随后明确默认 prompt 的语言规则。相同输入 `Repair session export after restart` 在默认 10 秒 deadline 内得到 **Repair Session Export After Restart**。第二次实测 usage 为 102 input、44 output（其中 33 reasoning）、146 total、一次上游尝试。真实模型实测使用只读开发数据库连接和临时内存策略，未更改现有开发策略或凭据。其余两种协议用本地 HTTP provider 验证。完整公共字段及运维用法见 [Session title API](backplane-session-title-api.md)。
