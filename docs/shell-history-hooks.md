# 自愿加入的 Shell 历史

Shell History 用于找回本人在已授权设备上执行过的命令。它与 Memory、主机快照、会话 capture 的开关和存储独立；启用历史不会自动创建 Records、Embedding 或模型任务。

Host Agent 的 `shell_history.enabled` 和 `shell_history.sync` 默认都为 `false`。安装包包含 `priv/shell_history/backplane-history` 及三个可手动 source 的脚本，不修改用户的启动文件，也不扫描或导入任何历史文件。

## 选择终端并启用

先为选定的本人本机账号启用 Host Agent 配置。`account` 必须与本机和共享授权采用的账号标识一致。只需要本地历史时保持 `sync: false`；跨主机共享还需要服务端的设备绑定和共享授权。

```yaml
shell_history:
  enabled: true
  account: my-local-account
  sync: false
```

CLI 依赖 Python 3，并只连接该账号拥有的私有 Unix socket。默认目录为 `~/.local/share/backplane/host_agent/shell_history`；使用其他工作目录时，将 `BACKPLANE_HISTORY_DIR` 指向实际 socket 目录。CLI 检查目录和 socket 的所有权、类型及权限。可先运行 `backplane-history status` 检查本地服务。

选择当前终端所需的脚本，使用实际安装路径。`BACKPLANE_HISTORY_CLI` 可指向 CLI 的绝对路径；未设置时从 `PATH` 查找 `backplane-history`。

```bash
# Bash 5.1+，只在选定的交互终端执行
export BACKPLANE_HISTORY_CLI=/absolute/path/backplane-history
source /absolute/path/backplane.bash
```

```zsh
# Zsh，使用相同的 CLI 路径设置
export BACKPLANE_HISTORY_CLI=/absolute/path/backplane-history
source /absolute/path/backplane.zsh
```

```fish
# Fish 3.6+，当前验证版本为 4.0.2
set -gx BACKPLANE_HISTORY_CLI /absolute/path/backplane-history
source /absolute/path/backplane.fish
```

重复 source 不会重复注册回调。每个新终端使用独立随机 session，同一终端每次执行分配递增 seq。相同命令文本被执行两次时保留两个身份。start/end 使用相同的 shell、session、seq、command、cwd 和开始时间；end 补充退出码和已知耗时。终端异常退出或 `exec` 替换 shell 后可能只有 start，此时结果保持未知。

### 兼容性与隐私边界

| Shell | 接入点 | 保留的行为与限制 |
|---|---|---|
| Bash 5.1+ | `PS0` 和 `PROMPT_COMMAND` 数组 | 不修改 `DEBUG` trap；保留已有 `PS0` 和 prompt 回调。要求 `promptvars` 开启、`PS0` 与 `PROMPT_COMMAND` 可写。macOS 系统自带 Bash 3.2 不启用，需另选支持的 Bash、Zsh 或 Fish。 |
| Zsh | `preexec_functions`、`precmd_functions` | 保留原来的函数和数组回调，使用 `zsh/datetime` 记录开始时间。Zsh 会将零和负的 `HISTSIZE` 调整为 1，因此 `HISTSIZE <= 1` 时暂停采集和搜索。 |
| Fish | `fish_preexec`、`fish_postexec` | 只注册自己的事件函数；保留其他事件处理函数。尊重原生 `fish_private_mode` 和空 `fish_history`。 |

Bash 使用当前交互历史中的命令，保持原来的 `HISTCONTROL`、`HISTIGNORE`、`cmdhist` 和 `lithist` 设置。被 `ignorespace`、`ignoredups`、`erasedups` 或 `HISTIGNORE` 抑制的记录不会从上一条历史伪造出来，因此这些设置可能产生明确的采集缺口。没有可靠的原始记录时不猜测执行文本。更改 `promptvars` 前应先卸载 Bash 集成。

三个脚本都会跳过非交互 shell、CI、前置空格或 tab 的命令及 `BACKPLANE_HISTORY_PRIVATE=1`。原生关闭历史或私密状态也按上表处理。正在开启/关闭私密变量的整条命令不采集。启用 shell tracing 时暂停采集；脚本不调整用户的 tracing 设置。它们不读取按键、标准输出、标准错误、环境变量集合或交互输入。

在 Bash/Zsh 可暂时设置 `BACKPLANE_HISTORY_PRIVATE=1`，结束后 `unset BACKPLANE_HISTORY_PRIVATE`。Fish 可使用 `set -gx BACKPLANE_HISTORY_PRIVATE 1` 和 `set -e BACKPLANE_HISTORY_PRIVATE`，也可使用其原生私密模式。默认策略和配置的命令、目录过滤由本地服务在 Backplane 持久化和上传前统一执行；导入走相同过滤器。过滤不能保证识别所有秘密，敏感会话应主动使用私密模式。

每次发送通过 stdin 的 NUL 分隔字段传递文本，命令正文不会放进 CLI 参数。发送在后台执行，CLI 对 `record` 使用短超时；所有后台 stdout/stderr 都明确丢弃，`nohup` 不生成 `nohup.out`，失败也没有原始文本备用日志。服务不可用时不阻塞提示符，可能形成缺口。`status` 反映本地队列和同步状态，不能证明每个未投递的 shell 命令都已捕获。

Bash/Zsh 的耗时是 shell 观测到的墙上时钟差，可能包含少量回调开销；检测到时钟倒退时留空。Fish 使用原生 `CMD_DURATION`。不能从 start 或导入记录推断执行成功。

## 搜索只填入编辑行

脚本注册搜索函数，但不覆盖任何现有按键。可选择一个空闲按键组合进行绑定；以下 `Ctrl-X Ctrl-R` 仅是示例，已有绑定时应先记录其内容或改用其他键。

```bash
bind -x '"\C-x\C-r":backplane_history_search'
```

```zsh
bindkey '^X^R' backplane_history_search
```

```fish
bind \cx\cr backplane_history_search
```

搜索使用编辑行中的单行片段。CLI 在终端显示候选的来源、时间、目录和已知结果，让用户选择；stdout 仅返回被选中的命令。Bash 写入 `READLINE_LINE`，Zsh 写入 `BUFFER`，Fish 使用 `commandline --replace`。没有 `eval`、`accept-line` 或自动执行。选中后可以继续编辑，只有用户随后确认才执行。

当前 CLI 的交互 picker 只展示单行命令；完整搜索与导入保留多行文本。取消、无结果、服务错误及当前查询片段包含换行时保留原编辑行。历史正文应按不可信文本核对，跨 shell 搜索也不会自动转换命令语法。

## 显式预览和导入

CLI 只接受用户指定的本人所有的普通文件，拒绝符号链接和其他账号的文件，单次选取上限为 8 MiB。不会读取默认的 `HISTFILE`、Fish 数据目录或其他用户目录。大型历史应由用户先导出为格式完整、有明确边界的选定快照。

首次接入时，先固定选定历史的已保存前缀，记录预览边界，再在选定终端启用实时 hooks。只导入这个边界以前的内容。原生 shell 尚未写盘的内存历史不能凭文件还原；多个活跃终端并发写同一历史文件时，应先创建稳定的显式快照。边界附近不能证明是同一次执行的重复保留供核对，不按命令文本去重。

```text
backplane-history import-preview bash /explicit/path
backplane-history import bash /explicit/path <preview-id>
```

将 `bash` 替换为 `zsh` 或 `fish`，显式选择对应的原生格式。预览只返回数量、未知时间数量、多行数量和解析警告，不返回命令正文。`preview-id` 绑定来源身份、文件代次、批准的字节数、前缀哈希和逻辑记录数。执行导入必须使用同一预览；预览之后追加的命令不进入本次导入。

**请先核对要导入的文件。** 暂停 Backplane 采集不会关闭 Shell 自己的历史记录。多个终端可能共用同一文件，文件也可能缺少开启私密模式的那一行。仅选择已经确认适合共享的片段。

预览和断点续传会对同一文件前缀执行以下检查。遇到这些情况时，整段拒绝导入，不会将正文拆成可查询的命令。

- Bash 中的 `<<` 可能开始 here-doc。正文也可能包含看似时间戳的 `#数字`，无法可靠恢复边界。带引号的字面量、位移和 `<<<` 也可能命中这条保护规则。
- 三种 Shell 中的 `BACKPLANE_HISTORY_PRIVATE`、Fish 的 `fish_private_mode` 或 Zsh 常见的停用历史设置表明文件可能包含私密区间。请单独导出已核对的公开记录并重新预览。

| 格式 | 支持范围 | 明确保留的未知或歧义 |
|---|---|---|
| Bash | `#epoch` 时间戳作为原生记录分隔；保留 `lithist` 多行；无时间戳的单行及显式反斜杠续行 | 无时间戳时无法可靠重建所有任意多行边界，返回 `bash_unmarked_boundaries` 警告。不猜测未保存的执行。 |
| Zsh | 扩展历史 `: epoch:duration;command`、普通历史、原生反斜杠换行、尾部填充空格、转义冒号和 Meta 字节编码 | 普通历史或原生时间戳 0 没有已知执行时间。扩展历史正整数 duration 按秒转换；0 同时可能表示未完成或不足一秒，因此保留为未知。 |
| Fish 2+ 文件格式 | `- cmd:`、`when:`，仅解码原生 `\\` 和 `\n` 转义 | 不执行 YAML。原生 `paths` 是命令所需路径，并非执行 cwd，故不导入。原生历史可能已折叠重复执行，返回 `fish_native_deduplication` 警告。 |

缺失时间保留 `null`，不使用导入时间替代。所有导入记录的 cwd、退出码保持未知；Bash/Fish 没有已知耗时。导入来源是 `import`，修订号初始为 1。

断点清单以源文件代次和逻辑记录位置推进。每一页经过过滤的事件与清单位置在同一个本地事务里提交；一页全被策略拒绝时也推进位置。重跑相同预览保持事件身份和 seq 不变；相同文本的不同记录位置仍是不同事件。

截断、前缀重写、格式损坏或未结束的记录会拒绝继续导入，不自动重置位置。文件轮转后必须重新预览新的代次。原地改写但 inode 不变的文件可能与已有清单冲突，此时应由用户另存明确的新快照再预览，不能强制复用旧清单。一个已批准的代次不会自动扩大到后续追加内容。

### 纯函数导入接口

`Backplane.HostAgent.ShellHistory.Import.preview(bytes, format, opts)` 的 `format` 为 `:bash | :zsh | :fish`。`source_id` 和 `generation` 是调用者提供的非空不透明字符串，只允许 `A-Za-z0-9_.:-`，长度不超过 128；不能传入原始路径。调用者负责取得稳定的选定文件代次。

成功返回 `{:ok, %{manifest: manifest, summary: counts, warnings: warnings}}`。清单是字符串键 map，包含 `version`、`source_id`、`generation`、`shell`、`position`、`record_count`、`boundary_bytes` 和 `boundary_sha256`。`position` 起始为 0，表示已经处理的原始逻辑记录数。

`pages(bytes, manifest, limit: 100)` 一次校验批准前缀并解析，返回 `{:ok, lazy_pages}`。每页为 `%{events: events, manifest: next_manifest, done?: boolean}`，按需生成事件，避免每一页重新解析全文件。`plan/3` 返回第一页面，供单步调用和测试使用。空文件及已处理完毕的清单会产生一页空事件并标记完成。

事件 UUIDv5 来自 source、generation、shell 和记录序号，不包含命令正文；同一来源的 session 稳定。纯模块不执行文件、数据库、时钟、环境或网络访问。调用者必须先执行本地策略过滤，再使用 `Local.import_page` 原子提交过滤后的事件和完整清单。模块默认允许最多 64 MiB、100 万逻辑记录，每页最多 1,000 条；当前 CLI 的 8 MiB 限制更严格。

## 暂停与卸载

本次终端临时暂停可使用私密变量。永久停止新终端采集时，从用户自己添加的启动配置中移除 source 行，并关闭所选 Host Agent 的 `shell_history.enabled`。关闭同步可单独设置 `sync: false`；这些操作不会恢复快照写入 Memory。

当前终端先移除自己选择的绑定，再执行 `backplane_history_uninstall`。例如，使用了上面的示例键时，Bash 执行 `bind -r '\C-x\C-r'`，Zsh 执行 `bindkey -r '^X^R'`，Fish 执行 `bind --erase \cx\cr`。如先前覆盖过用户自己的绑定，应恢复保存的原绑定。

卸载只移除 Backplane 自己的回调和编辑函数，并从 Bash `PS0` 去掉安装的前缀；其他已有或后来添加的 hooks 保留。不删除本地历史、原生历史文件或已经同步的事件。历史删除及设备撤销使用各自的显式管理流程。

## 隔离回归

```text
mix test apps/backplane_host_agent/test/backplane/host_agent/shell_history/import_test.exs
python3 apps/backplane_host_agent/test/backplane/host_agent/shell_history/test_hooks.py
```

Python 测试只用临时目录、合成命令和 stdin CLI 替身。Bash 使用 `--noprofile --norc`，Zsh 使用 `-df` 与临时 `ZDOTDIR`；Fish 使用 `--no-config`、临时 XDG 目录和独立历史命名空间，正向用例只在这个一次性测试 shell 内显式退出 `--no-config` 隐含的私密模式。Fish 生命周期和 Zsh/Fish 搜索 widget 在 PTY 中执行。测试不连接 Backplane 服务、网络或数据库；缺失的 shell 会明确显示 skip。可用 `BPH_TEST_FISH=/absolute/path/fish` 指定隔离安装的 Fish。

回归覆盖：重复 source、现有 hooks 和退出状态、重复文本的不同事件、多个 session、start/end 一致字段、多行、私密模式、前置空格、CI、非交互、服务失败、未完成执行、卸载，以及搜索确实只替换编辑行。纯函数测试覆盖各历史格式、Unicode 原生编码、未知元数据、分页、批准前缀、追加、截断、重写、非法输入和重入。

当前实际验证版本：GNU Bash 5.2.37、Zsh 5.9、Fish 4.0.2、Elixir 1.18.4 / OTP 28。macOS、其他 shell 版本及终端插件组合未在此测试环境验证。完整 umbrella、真实 Host Agent/socket 和双主机同步验收应分别运行对应 app 的集成测试，不能从脚本替身测试推断已通过。

原生格式依据：[Bash 历史](https://www.gnu.org/software/bash/manual/html_node/Bash-History-Facilities.html)、[Zsh history 实现](https://github.com/zsh-users/zsh/blob/master/Src/hist.c)、[Fish history 格式实现](https://github.com/fish-shell/fish-shell/blob/master/src/history/yaml_backend.rs) 和 [Fish 私密模式](https://fishshell.com/docs/current/interactive.html#private-mode)。
