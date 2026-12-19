# Shell History：经授权的摘要与记忆提炼

本功能为独立的、默认关闭的 P2 流程。它依赖原生 Shell History 的设备、账号、共享组及 `:distill` 授权，但不依赖历史采集触发模型。普通命令、历史导入和环境快照均不会创建提炼任务或 Memory Records。

实现入口为 `Backplane.Memory.ShellHistory.Distillation`。首版仅提供受信 operator 的 IEx API，没有向普通 Memory、History Agent 查询工具或模型暴露提炼、确认、替换、遗忘接口。使用这些 API 的服务端调用者必须已经完成实际用户的选择与确认；不得根据模型生成的布尔值代替人工批准。

## 三次独立操作

1. `authorize_summaries/3`：用户选择有限的历史事件版本，并批准手工编写的最小公开摘要、适用范围及验证说明。此时没有模型请求和作业。
2. `authorize_model/4`：用户另行批准特定模型、该任务的摘要 digest、模型授权截止时间和调用次数预算。授权与 Styx 入队同事务提交。
3. `confirm/4`：模型只能提出候选。用户查看候选正文、证据摘要与 digest，明确同意公开到现有全局 Memory 后，服务端再次校验来源并尝试发布。

模型禁用、不可用、预算耗尽、没有候选或候选被拒绝，都不影响历史的采集、查询与同步。

```mermaid
flowchart TD
  S["选中历史版本"] --> A["批准公开摘要"]
  A --> G["单独授权模型与预算"]
  G --> W["异步提炼"]
  W --> V["证据与公开文本校验"]
  V --> C["待人工确认候选"]
  C --> P["插入、复用或冲突复核"]
  R["过期、撤销或删除"] --> V
  R --> P
```

## 证据和数据边界

`shell_history_distillation_tasks` 保存任务范围、发起设备授权代次、摘要 digest、有效期、模型授权版本、预算和运行 token。`shell_history_distillation_evidence` 是该任务私有的证据事件：只保存已批准公开的摘要、摘要版本、证据类别及验证说明。它不属于 `bpm_events`，不广播，不进入现有会话投影或旧 Distill ToolBackend。

`shell_history_distillation_sources` 单独保存证据与受限 History 来源 ID、来源主机、原始版本的关系。该表不存命令。来源引用不出现在普通 Memory 返回值、模型输入或 Styx 参数中。`shell_history_distillation_candidates` 保存已通过校验的公开候选和任务内证据 ID，也充当经人工确认后的私有支持关系。

模型只能看到已批准的摘要、摘要版本、验证说明、服务器固定的公开 subject/property 范围，以及新生成的任务内证据 UUID。它看不到原命令、命令引文、History event ID、原始来源主机、系统账号或共享组。模型没有工具。未知字段、其他任务的证据 ID、`source_event_ids`、worklog 和超出范围的候选均被拒绝。候选的 subjects/property 来自用户批准的任务，模型不能扩大范围。

History 在服务端检查来源属于相同共享组、来源主机仍有有效的提炼授权、来源版本一致且尚未删除。只有已经完成、不可再修改的 `live` 事件可作为来源，import 不可作为证据。命令出现和退出码为零都不能独立证明稳定事实。摘要必须声明 `user_confirmation`、`verified_result`、`repeated_verification` 或 `configuration` 之一，并有实际验证说明；稳定 fact 还需要用户确认或配置证据。

公开文本检查同时应用于摘要、适用范围、候选标题和正文：拒绝常见秘密模式、命令代码块、命令引文和源 ID 回显；History context 还会把公开文本与选中来源中的实际命令比较。原命令不被复制到 P2 表供检查。过滤器不能替代用户对公开摘要的审阅，也不能证明模型结论正确。

发布的 Record 使用 `writer=memory_agent`、`integration=shell_history_distillation`，只允许 `procedure` 和 `fact`，`source_event_ids=[]`。可追溯关系保留在上述私有表，而不是把 Shell History ID 冒充 Memory Event ID。所有 P2 数据库操作关闭参数日志；持久化错误为有限原因码，既不保存也不记录模型错误正文。Styx 参数仅有 task ID 和模型授权版本。

## 配置

配置存入现有 Settings，立即作用于新调用和提交前复核。启用配置本身不会创建任何历史或提炼任务。

| Setting | 默认值 | 范围和作用 |
|---|---:|---|
| `shell_history.distillation.enabled` | `false` | 独立开关；关闭后不能授权模型或发布候选 |
| `shell_history.distillation.model` | 未设置 | 明确选择现有 LLM 路由，最多 256 字节；不隐式沿用其他模型授权 |
| `shell_history.distillation.max_summaries` | 20 | 每任务 1–50 个摘要 |
| `shell_history.distillation.max_candidates` | 3 | 每次响应 1–10 个候选上限，零候选有效 |
| `shell_history.distillation.max_calls` | 2 | 每次独立授权允许的调用次数上限，1–5；重试也计数 |
| `shell_history.distillation.max_age_seconds` | 86400 | 任务和模型授权的最长有效期，60–604800 秒 |
| `shell_history.distillation.timeout_ms` | 60000 | 一次模型调用的本地等待期限，100–120000 毫秒 |

固定限制：单个公开摘要和验证说明各 1024 字节；一个摘要最多引用 10 个来源；候选正文最多 4096 字节；处理的模型响应最多 65536 字节。调用次数、输入规模、响应处理和等待时间都有上限。这些限制不是上游供应商账单的 token 硬限，也不能撤回已经发送给模型的已批准公开摘要。

实际模型适配器复用 `Backplane.Memory.LLM.ChatClient.complete/3` 及其现有路由、协议和 capture-skip 请求头，传入空工具列表。单次超时之外的供应商行为仍遵循现有客户端契约。测试可通过应用环境 `:shell_history_distillation_model_adapter` 注入实现 `propose/1` 的假模型；该选项只能由服务端配置，不接受客户端传参。

## Operator 使用示例

以下仅展示 API，不应在未获授权的安装上执行。所有 ID 和文本都应来自用户明确选择的合成测试数据或实际允许处理的记录。不要读取 Shell 历史文件来隐式构造任务。

在已有 History 设备授权上明确给予 `:distill` 权限；普通 `:pull`、`:agent`、`memory.read` 和 `host_agent.capture` 都不隐含此权限。来源设备也必须具有有效的提炼授权。重新 grant 会使用新的设备授权代次，旧任务不能随之复活。

```elixir
alias Backplane.Memory.ShellHistory.Distillation, as: D

Backplane.Settings.set("shell_history.distillation.enabled", true)
Backplane.Settings.set("shell_history.distillation.model", "provider/model")

host_id = "explicitly-authorized-host"
account = "explicitly-authorized-account"
source_id = "00000000-0000-4000-8000-000000000001"

selection = %{
  "request_key" => Ecto.UUID.generate(),
  "expires_at" => DateTime.add(DateTime.utc_now(), 1800, :second),
  "subjects" => [%{"type" => "repo", "key" => "example/project"}],
  "property" => "release_workflow",
  "summaries" => [
    %{
      "public" => true,
      "version" => 1,
      "summary" => "The owner verified that compilation precedes the isolated regression suite for release validation.",
      "basis" => "user_confirmation",
      "validation" => "The owner inspected the final report and confirmed this reusable release procedure.",
      "sources" => [%{host_id: host_id, event_id: source_id, revision: 2}]
    }
  ]
}

{:ok, task} = D.authorize_summaries(host_id, account, selection)
```

保留同一个 `selection` 供网络重试使用。相同 request key 和内容返回同一任务。同一 key 但摘要版本、范围、来源或截止时间改变会返回 `:request_conflict`。任务和模型授权的截止时间可用 DateTime 或带时区的 ISO 8601 字符串。计算 digest 和保存前统一转换为 UTC 微秒精度，因此不同格式表示的同一时刻可幂等重试。需要修改公开摘要时创建新任务并重新授权，不能静默修改已审批版本。

取得独立的模型授权后，提交用户审阅时的版本和批准的预算。

```elixir
model_grant = %{
  "task_digest" => task["digest"],
  "expected_version" => task["model_authorization_version"],
  "model" => "provider/model",
  "max_calls" => 1,
  "expires_at" => DateTime.add(DateTime.utc_now(), 600, :second)
}

{:ok, queued} = D.authorize_model(host_id, account, task["id"], model_grant)
{:ok, review} = D.review(host_id, account, queued["id"])
```

首次授权的 `expected_version` 为 0，省略时也按 0 处理。网络重试必须原样提交上次批准的参数。需要重新授权时，先用 `D.review/3` 读取当前任务，并由用户重新批准。新请求的 `expected_version` 应与审阅结果中的 `model_authorization_version` 一致。旧请求在后续授权生效后重放会得到 `:stale_authorization_version`，不会重置调用次数，也不会入队。遇到版本冲突应重新审阅，禁止自动替换版本号后重试。

作业在 Memory 队列执行。不要手动把 `run/2` 或 worker 放进一个数据库事务。模型调用发生在授权事务提交之后；响应回来时重新进入授权事务，检查设备代次、来源版本、有效期、开关、模型和运行 token。已撤销或过期的结果不能创建候选。

`review["candidates"]` 可能为空，任务可能仍为 `authorized/running`。待状态变为 `ready` 后，由人查看候选正文、适用范围和证据摘要，再对选中的候选明确确认：

```elixir
{:ok, review} = D.review(host_id, account, task["id"])
candidate = Enum.at(review["candidates"], 0)

approval = %{
  "digest" => candidate["digest"],
  "publish_publicly" => true,
  "withdraw_if_unsupported" => true
}

{:ok, result} = D.confirm(host_id, account, candidate["id"], approval)
```

`publish_publicly=true` 表示接受现有全局 Memory 的读取范围。`withdraw_if_unsupported=true` 表示允许本流程在失去最后一份独立确认支持后，自动遗忘由它创建且此后未被修改的记录。所有复用同一记录的确认都必须同意自动撤回。任一确认选择 `false` 时，失去最后支持后仅标记 `review_required`，即使该份证据最早被删除也一样。

候选视图的 `withdraw_if_unsupported` 在确认前为 `nil`，确认后显示实际选择。相同确认可原样重试。若同一候选重试时变更该选择，接口返回 `:confirmation_conflict` 并保留原决定。模型响应不能替代人工批准。

不采纳候选时调用：

```elixir
D.reject(host_id, account, candidate["id"], candidate["digest"])
```

## 去重、冲突和并发

相同 kind、标准化 subjects、property 和正文生成跨任务指纹。只折叠正文的 Unicode/空白差异，不把不确定的语义相似度当作相同结论。

人工确认时短暂使用 `LOCK TABLE memory_records IN SHARE ROW EXCLUSIVE MODE NOWAIT`。现有人工写入不获取 P2 的 advisory lock，因此这里使用表锁，使同槽检查与插入同现有写入互斥。锁只覆盖确认或撤回的短事务，绝不覆盖模型调用。竞争返回 `:busy`，整个事务回滚，operator 可用同一批准重试。

- 同槽只有一条内容相同的 active 记录：复用其 ID，只增加私有确认支持，不改正文、writer、时间或状态。
- 存在内容不同、类型不同或不明确的 active 同槽记录：候选变为 `conflict`，人工记录保持不变。
- 相同结论曾被 forgotten/superseded：进入 `previously_withdrawn` 冲突，不通过换任务或重试恢复。
- 没有冲突：用 `Record.changeset` 插入新记录。这里刻意不调用会自动 supersede 其他 fact 的通用 `Records.remember/1`。

property 是用户选择的稳定结论槽位，必须在重复验证中保持一致。不同 wording 落在同一槽位会进入复核，不自动新增两条。不同 subject/property 的语义等价性无法由这个确定性流程证明，仍需用户审阅。

每个作业携带模型授权版本。每次实际调用前先扣除调用预算并分配运行 token；有效租约内的重复 worker 返回 busy，不清除已经使用最后一次预算的在途任务。租约过期后，可以通过新的明确模型授权批准新截止时间/预算，生成新授权版本；旧作业和旧响应不能回写。相同模型授权的重试不会刷新预算。

## 撤销、删除和恢复

仅延长有效期时，应在设备授权到期前调用 `ShellHistory.renew/4`，保留现有授权代次和证据。重新执行 `ShellHistory.grant/1` 会替换授权，旧证据随之失效，已发布的结论会按下文规则处理。

任务拥有者可调用 `D.revoke(host_id, account, task_id)`。History 的设备撤销和事件删除在共享组锁及同一事务中调用 `D.invalidate(group_id, host_id, event_ids)`；设备撤销使用 `:all`。该内部 hook 不能作为普通工具暴露，也不能绕过 History 事务独立调用。

失效处理会清除相关摘要正文、验证说明、候选正文和私有来源引用，并撤销有关确认支持。没有受影响来源的另一份已确认候选可以继续独立支持同一 Record。失去最后支持时：

| 记录情况 | 处理 |
|---|---|
| 本流程新建、全部确认均同意自动撤回、仍 active 且创建后的内容/版本未变化 | 改为 forgotten，刷新同步时间，保留记录历史 |
| 任一已确认候选要求人工复核 | 保留原记录，标记 `review_required` |
| 原本已存在的 user/agent/其他记录 | 保留原记录，标记 `review_required` |
| 发布后被人工编辑 | 保留修改，标记 `review_required` |
| 已被用户遗忘、替代或删除 | 不恢复、不重建 |
| 仍有其他有效的独立确认支持 | 保持 active |

模型请求已经在途时，撤销使结果失去回写资格；已经提交给供应商的公开摘要不能被远程“收回”。本地等待有超时上限。模型授权或任务到期阻止后续处理和发布，不自动撤销此前已经明确批准公开的长期结论；要撤回这些结论，应撤销任务或删除对应历史来源。

如果 NOWAIT 锁竞争导致撤回失败，History 删除/撤销事务也失败并可重试，避免出现“历史删除已 ACK，但关联支持仍有效”的部分提交。

恢复需要重新选择当前可授权的来源版本并作出新的批准。失效任务不会因重新授权设备或重放旧 outbox 复活。不要清空证据表、修改运行 token 或手工恢复 Record 状态来重试。

## 停用与回滚

将 `shell_history.distillation.enabled` 置为 false 即可停止新的模型授权和候选发布。保留 P1 的 invalidate 接线、P2 表和撤回 API，继续处理用户删除与撤销。需要恢复时重新开启，并对 deferred/过期任务按上述契约重新批准；不要批量扫描 History 补提炼。

迁移只新增四张 P2 表，不改现有 Records 或 History 表。已有发布关系时，直接 down migration 会丢失证据和撤回依据，因此日常回滚使用开关，不删除这些表。完整卸载必须先由 operator 处理未完成任务及公开记录，再停止作业和 hook；不是自动数据清理。

P2 停用、失败或卸载均不得重新启用 `host_collector` 快照写入，P0 的禁止写入与默认召回规则继续生效。

## 回归与验证边界

`apps/backplane_memory/test/backplane/memory/shell_history/distillation_test.exs` 使用合成 History、隔离数据库和注入的假模型。测试中的模型授权明确使用 `Styx.Testing.with_testing_mode(:manual, ...)`，避免仓库的 inline 测试模式提前执行异步作业。

覆盖 R8/R10：1000 条普通命令零任务/零 Records；独立摘要与模型授权；明确人工确认；跨账号/共享组/来源版本拒绝；原命令与伪造来源回流拒绝；零候选；worklog 和退出码单独作证拒绝；候选与写入幂等；过期及在途撤销；多份独立支持；人工冲突、编辑、遗忘保护；调用预算；重复 worker 与过期租约恢复。测试同时检查 Events 无投影、Record 没有历史引用、模型输入没有原文和来源身份。

在完整开发环境中执行：

```text
mix test apps/backplane_memory/test/backplane/memory/shell_history/distillation_test.exs
```

实际外部模型、生产供应商的超时/账单行为、生产队列和部署尚未在这些假模型回归中验证。真实模型适配器使用现有 ChatClient；新增逻辑不宣称完成了外部模型实测。P1/P0 回归、集成执行命令与结果应随本次变更一同报告。
