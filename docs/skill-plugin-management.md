# Skills 与 Plugins 的版本管理和升级

如果某个 Skill 发布了修复，先在 **Skills → Browse** 打开旧 revision，查看哪些插件包仍包含它。再从插件详情进入 **Craft**，选定基础版本和构建记录，只更新所需路径。比较差异并创建候选后，分别决定要切换哪些市场和托管客户端。原有安装不会自动跟随 Skill 更新。

## 从来源追踪到客户端

| 要确认的事 | 查看位置 | 判断标准 |
| --- | --- | --- |
| 来源最近有没有更新 | `/skills/upstream/history` 和 `/plugins/upstreams/history` | 查看最近结果和错误。新增 Skill 来源使用 GitHub，旧的通用 Git 来源需编辑迁移。插件来源支持其他 HTTPS Git 仓库。 |
| 哪个包包含这个 revision | [构建记录](plugin-builds.md) | 按 Skill ID、revision、包内路径追踪。相同字节可以来自多次构建。只有文件或同名线索时保留未验证状态。 |
| 用户会获取哪一版 | [市场预览](marketplace-preview.md) | 按所选版本清单中的名称和来源优先级选出实际分发项。查看替补、受影响目标及被停用的固定项。遇到并发冲突时刷新、重新应用，再复核。 |
| 已安装的是哪一版 | [托管安装](managed-plugins.md) | 在 `/plugins/installations` 对比客户端、指派实例、代号和实际回执。只有全局发布的版本可指派。仅下载 Git 或无回执的客户端状态未知。 |

暂停 Skill 来源会阻止继续同步。已打包的内容保留原版本。插件来源的暂停、停用和删除有不同影响，详见[来源同步](plugin-sync.md)。删除时默认选项 **Delete only** 清理服务端记录。**Delete and revoke** 会另存托管目标的停用请求。重连后的回执才能确认结果，外部安装和已启动的会话可能继续运行。

## 升级顺序

1. 一起备份 PostgreSQL 和 Skill 归档。记录现有 release 数量、摘要、频道及市场选择。在所有节点暂停调度、手动同步、导入和其他旧版写入，等待在途写入完成。确认 Git、Python 3、POSIX 临时目录和归档存储可用。逐项核对跨仓库凭据映射。
2. 按部署方式执行数据库迁移，源码环境用 `mix ecto.migrate`。确认四项迁移均已应用，再启动新版写入进程。

   | 迁移 | 内容 |
   | --- | --- |
   | `20261219110100` | 插件同步租约、运行记录和输入缓存 |
   | `20261219110200` | Skill 归档回收标记和引用索引 |
   | `20261219110300` | 插件构建及输入来源 |
   | `20261219110700` | 托管指派代号、回执和撤销记录 |

3. 按[历史扫描步骤](plugin-builds.md)分页执行 `Backplane.Plugins.Builds.backfill/1`，保存每页游标。核对升级前后的摘要、频道、市场选择和失败清单。可暂停续跑。历史来源无法核实时保留原包。
4. 先验证一条小来源的同步、暂停和恢复，再启用调度。将市场 Git 流量一起切换到已升级节点。生成的 JSON 键顺序固定后，旧客户端可能需要重新发现 refs。缓存上限、诊断和回退见[市场 Git 运维](marketplace-git.md)。
5. 托管轮询默认关闭。先给一个测试客户端配置独立凭据和安装目录，验证启用、升级、离线撤销和重连回执。归档清理也需手动执行，先用 `mix backplane.skills.blob_gc` 只读预览。仅在满足[独占存储、全部写入端升级和宽限期要求](skill-blob-gc.md)后考虑实际清理。

## 运行与回退

- Skill 检索使用节点内受保护的 ETS 索引，按已提交的变更日志增量更新，每五分钟完整核对一次。排查时区分来源同步结果、数据库已发布版本、节点索引和包内固定版本。
- Host Agent 使用 `skill_bundle.v2` 分块接收 Skill。每块最多 48 KiB，单次最多 128 MiB、8192 块和 180 秒。失败时检查版本、摘要、分块次序和传输耗时。
- 回退市场时重新选择仍可用的旧 release 并发布。托管客户端要独立调整目标并核对新代号回执。需要回退服务时，暂停轮询和同步，排空在途操作，保留新表、待处理撤销及存储。旧版无法识别暂停、租约和独立凭据映射，先按来源同步指南检查权限。避免让两代写入端同时工作。

## 验收路径

在隔离的测试库和客户端目录里准备两个版本，使用可区分的资源文件和带执行权限的脚本。

1. 从旧 revision 反查构建，只升级一个路径。确认 Compare 无写入，创建候选后既有市场和客户端保持原版本。
2. 两个编辑器修改同一固定项。确认冲突可恢复，搜索和分页保留选择，清空可选项能发布空市场。切换来源优先级后比对预览、catalog、resolve、artifact 和 Git。
3. 依次发布 A、B、A 并刷新客户端，核对资源、执行位、Skill 和 MCP 发现。[Codex 实测记录](marketplace-git.md#验证)列出命令和会话验证限制。对接 Sigma 或 Synapsis 时，在其独立的测试实例重复这组操作，再从新会话调用测试工具。
4. 让托管客户端离线，切换版本、撤销并重新指派。重连后核对当前实例和代号。分别验证两种删除操作，确保旧回执不能确认新指派。

界面截图包括 [Skill 引用](agent-plugins-evidence/management/skill-usage-desktop.png)、[构建比较](agent-plugins-evidence/management/craft-comparison-desktop.png)、[市场预览](agent-plugins-evidence/management/marketplace-preview-mobile.png)和[安装回执](agent-plugins-evidence/management/installations-mobile.png)。
