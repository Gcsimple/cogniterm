# CogniTerm 质量基线与第一阶段测试方案

- 基线版本：`0.2.2`（`774224d feat(ssh): 执行目录 / 连接复用 / 可选密码；终端面板按行自适应`）
- 分析对象：`main` 分支当前工作区
- 文档性质：**只做分析与测试方案，不修改代码**
- 执行状态：本次分析在 Linux x86_64 沙箱中完成，环境无 `swift` / `xcodebuild` / `xcrun`，**未执行任何测试**。下文“现有覆盖”均来自源码与测试文件静态核对；所有计数与结论需在 macOS 14+ / Apple Silicon + 完整 Xcode 上由 `scripts/run-tests.sh` 实跑后钉住。

---

## 0. 结论摘要

1. **测试资产总量与文档口径不一致**：源码可枚举 **324** 个 `func test`，README 与团队口径写的是 **270**。差异来自 `TerminalCore`（源码 67 / 文档 32）与 `App`（源码 160 / 文档 141），是 0.2.2 新增 SSH 与远程执行测试后未更新清单。质量基线必须以实跑输出为准，不能沿用 README 数字。
2. **基础层质量较好**：命令词法/规则匹配、ACP 分帧与配置项线格式、PTY 环境净化与真实 shell 回环、SSH argv 注入防线、会话日志解析/删除路径都有针对性用例，且多数断言落在“真实消费端结果”而非内部字段。
3. **主执行面的风险治理存在结构性缺口**：agent 的 `run_in_terminal` 审批卡（`TerminalCommandCard`）**不展示任何风险标签**，`RiskEvaluator` 只用于 ACP 审批卡、Markdown 代码块“运行”和终端精灵；MCP 审批路径本身不调用风险评级。README 宣称的“四层权限”在主路径上实际只有“审批门 + 沙箱”。
4. **审批目标与注入目标可能漂移**：审批时记录的是“当时活跃会话”，实际注入时 `SessionManager` 再取“当前活跃会话”。用户批准“本地”后切到 SSH，命令会落到远程——代码注释已自认“另案处理”，且无测试覆盖。
5. **规则沉淀闭环未被端到端验证**：`ApprovalCardView` 的“始终允许”只对 ACP 审批卡提供；`TerminalCommandCard` 没有该开关，因此 `run_in_terminal` 的 rules 自动放行只能靠测试手工塞规则触发，UI 路径不可达。规则从创建、落库、加载到命中的整条链没有测试。
6. **无 CI、无覆盖率基线**：`.github` 下没有 workflows；`scripts/run-tests.sh` 不采集覆盖率。质量门目前完全依赖本地手工执行。

---

## 1. 现有测试资产概览

### 1.1 测试 target 与用例分布

6 个测试 target（5 个本地包 + App），`Packages/SwiftTerm` 为 vendored 代码，无自有测试，`run-tests.sh` 也不在包测试循环中运行它。

| Target | 测试文件（用例数） | 小计 | 主要覆盖 | 依据 |
|---|---|---:|---|---|
| `AcpClient` | `AcpConnectionTests`(15)、`LineFramerTests`(4)、`SessionConfigOptionTests`(15)、`WorkspaceFileReaderTests`(8) | 42 | JSON-RPC 分帧、initialize/session/prompt/cancel、`set_config_option` 两种变体、反向审批路由、真实线格式解码、工作区文件读边界 | `Packages/AcpClient/Tests/AcpClientTests/` |
| `Persistence` | `PersistenceTests`(4)、`ModelEndpointTests`(19) | 23 | SwiftData 工作区/会话往返与级联删除、AppSettings、模型枚举回落、审批规则落库、端点规范化/patch 渲染/存储降级 | `Packages/Persistence/Tests/PersistenceTests/` |
| `PolicyEngine` | `PolicyEngineTests`(8) | 8 | 词法切分、引号/环境变量前缀、复合命令 fail-closed、规则精确匹配、workspaceScoped、6 类风险标签、只读判定 | `Packages/PolicyEngine/Tests/PolicyEngineTests/PolicyEngineTests.swift` |
| `SessionLogReader` | `JSONLFileTests`(3)、`SessionIndexTests`(8)、`SessionReducerTests`(7)、`SessionStoreTests`(6) | 24 | JSONL 坏行跳过与 tail、真实会话目录索引、标题回落、空会话过滤、排序、归约、废纸篓删除与路径越界拒绝 | `Packages/SessionLogReader/Tests/SessionLogReaderTests/` |
| `TerminalCore` | `PseudoTerminalTests`(3)、`RemoteDirectoryBrowserTests`(19)、`SSHConnectionSharingTests`(16)、`SSHTargetTests`(13)、`TerminalProfileTests`(16) | 67 | forkpty/退出码/信号、远程目录命令形状与错误分类、Control socket 命名与长度、SSH 目标校验与参数顺序、shell 白名单与环境净化 | `Packages/TerminalCore/Tests/TerminalCoreTests/` |
| `App`（CogniTerm） | `TerminalIntegrationTests`(27)、`TerminalMCPServerTests`(14)、`SessionManagerTests`(17)、`ConversationModelTests`(13)、`PetSuggestionTests`(35)、`MarkdownParserTests`(13)、`CoreProfilePatchTests`(9)、`SidecarEnvironmentTests`(9)、`RemoteExecutionTests`(9)、`SessionConfigOptionFlowTests`(4)、`SessionArchiveTests`(3)、`SSHPasswordStoreTests`(3)、`WorkspacePathMigrationTests`(3)、`DemoPeerFlowTests`(1) | 160 | MCP 审批门与队列、真实 PTY 端到端、多会话集合、会话现场持久化、审批策略归约、沙箱 profile 结构、远程执行目录、模型切换、zstd 解码、Keychain、DemoPeer 全链路 | `App/Tests/CogniTermTests/` |
| **合计** | 30 个测试文件 | **324** | — | `grep -rE '^\s*func test' App/Tests Packages/*/Tests` |

> 计数差异：README [README.md](../README.md#L165-L176) 写 270（AcpClient 42 / TerminalCore 32 / App 141 / Persistence 23 / SessionLogReader 24 / PolicyEngine 8）。其中 AcpClient、Persistence、SessionLogReader、PolicyEngine 与源码一致；TerminalCore 少 35，App 少 19。**这是文档漂移，不是用例丢失。**

### 1.2 已覆盖的关键路径（按质量价值排序）

| 关键路径 | 代表用例 | 断言落点 |
|---|---|---|
| MCP 协议面 + 审批门 | `TerminalMCPServerTests.testInitializeEchoesProtocolVersion`、`testToolsCallRejectedNeverExecutes`、`testGateTimeoutCancelsAndFails`、`testQueueSerializesCommands`、`testLateOutputIsRelayed` | 真实 HTTP 往返、是否注入、是否取消、迟到输出 relay |
| ACP 审批策略 | `ConversationModelTests.testRulesModeAutoAllowsMatchedCommand`、`testRulesModeFallsBackToCardWhenNoCommand`、`testClosedModeRejectsAll`、`testStrictModeShowsCard` | 应答 optionId、pending 状态、系统回执 |
| 终端命令审批门 | `ConversationModelTests.testTerminalGateStrictShowsCardAndAllows`、`testTerminalGateClosedRejectsImmediately`、`testTerminalGateRulesAutoAllows`、`testTerminalGateBeginSessionCancelsPending` | completion 决定、pending 清理、新会话 fail-closed |
| 命令注入与回喂 | `TerminalIntegrationTests.testRunCommandCapturedFeedsRealShellOutputBack`、`testRunCommandCapturedWithoutPtyReportsImmediately`、`testSkipAndFlushAreNoOpsWhenIdle` | 真实 zsh 输出进入捕获文本、状态机 |
| PTY 环境与终端语义 | `testShellSeesSanitizedEnvironmentAndItsOutputLandsInTheTerminalBuffer`、`testTerminalParsesControlSequencesInsteadOfStrippingThem` | 子进程实际环境、SwiftTerm 缓冲区、备用屏 |
| 风险与规则 | `PolicyEngineTests.testGitPushIsNotAllowedByGitStatusRule`、`testWorkspaceScopedRuleRejectsOutsideCWD`、`testRiskTags`、`testOutsideWorkspacePathRaisesRisk` | 规则是否命中、风险标签集合 |
| 多会话 | `SessionManagerTests.testOpenSSHAppendsSessionAndActivatesIt`、`testCloseSSHFallsBackToLocalAndRemovesSession`、`testExecutorDelegatesToActiveSession`、`testRunCommandCapturedFailsFastWhenActiveSessionNotReady` | 会话集合、活跃 ID、executor 委托 |
| 终端现场持久化 | `SessionManagerTests.testOpenSSHPersistsSnapshotWithoutLocalSession`、`testRestoreRebuildsSSHTabsAndIsIdempotent`、`testClosingTabUpdatesSnapshot` | 快照文件内容、恢复幂等 |
| 远程执行目录 | `RemoteExecutionTests` 全组、`TerminalCore.RemoteDirectoryBrowserTests`、`SSHConnectionSharingTests` | 执行目标摘要、待同步状态、远程命令包装与引号 |
| 会话轨迹 | `SessionLogReaderTests` 全组、`SessionArchiveTests` 三条 | 索引/标题/排序/删除路径安全、多帧 zstd 解码 |
| 沙箱与收编 profile | `SidecarEnvironmentTests.testEverySandboxParamIsInjected`、`testSandboxProfileNameMapping`、`testSandboxNetworkRulesDoNotUseRemoteFilters`、`CoreProfilePatchTests` | sb 参数一致性、档位映射、核心能力未误裁 |

### 1.3 明显空白（按风险）

| # | 空白 | 证据 / 说明 |
|---|---|---|
| G1 | **主执行面没有风险标签** | `TerminalCommandCard` 只渲染命令、目标、目录与说明（[ApprovalCardView.swift](../App/Sources/Views/ApprovalCardView.swift#L129-L214)）；全仓 `RiskEvaluator.assess` 仅出现在 `ApprovalCardView.swift:29`、`MarkdownMessageView.swift:233`、`TerminalPaneView.swift:701`，MCP server 与 `ConversationModel.requestTerminalCommand` 均未调用。 |
| G2 | **审批目标与注入目标可能不一致** | `TerminalMCPServer` 在审批前取一次 `commandExecutionTarget`（[TerminalMCPServer.swift](../App/Sources/Services/TerminalMCPServer.swift#L407-L415)），注入时 `SessionManager` 取**当时**活跃会话（[SessionManager.swift](../App/Sources/Services/SessionManager.swift#L247-L255)）。无测试覆盖“审批后切会话”。 |
| G3 | **终端命令规则沉淀不可达** | `TerminalCommandCard` 没有“始终允许”开关；`ApprovalCardView` 的 `rememberRule` 只对 ACP 卡生效（[ApprovalCardView.swift](../App/Sources/Views/ApprovalCardView.swift#L74-L118)），写入的 `tool` 是 `pending.toolName`，而终端门用 `TerminalMCP.toolName` 匹配（[ConversationModel.swift](../App/Sources/Models/ConversationModel.swift#L156-L194)）。无 UI→落库→加载→命中测试。 |
| G4 | **风险标签只测了 6 类，且存在误报** | `RiskTags` 有 8 类（[RiskEvaluator.swift](../Packages/PolicyEngine/Sources/PolicyEngine/RiskEvaluator.swift#L7-L14)）；`testRiskTags` 覆盖 compound/deletes/writesFiles/privilegeEscalation/outboundVCS/packageInstall，`outsideWorkspace` 由 `testOutsideWorkspacePathRaisesRisk` 单独覆盖，**没有显式 `.network` 用例**。`writeCommands` 含 `cat`（同文件 L37-L39），`cat` 会被标成写操作并要求审批；`testReadOnlyCommandInsideWorkspaceIsLowRisk` 只测了 `ls`。 |
| G5 | **MCP HTTP 边界未测** | 已测 initialize/ping/tools/未知方法/坏 JSON；未测 `GET → 405`、`DELETE → 200`、非 `/mcp` 路径、`413` 超大请求、未知工具名、`stop()` 进行中请求、重复 `start()` 幂等。实现见 [TerminalMCPServer.swift](../App/Sources/Services/TerminalMCPServer.swift#L292-L351) 与 L590-L682。 |
| G6 | **终端未就绪/忙时的等待路径未测** | `process()` Phase 2 轮询 `isTerminalReady` / `isCapturingCommand`（[TerminalMCPServer.swift](../App/Sources/Services/TerminalMCPServer.swift#L431-L445)），现有 Fake 默认 `isTerminalReady = true`，没有“永远不 ready → 超时失败”“忙 → 排队后执行”的用例。 |
| G7 | **时限契约未钉住** | `softDeadline = 55`、`gateTimeout = 50`、dsh 工具超时 60s 的关系只写在注释（[TerminalMCPServer.swift](../App/Sources/Services/TerminalMCPServer.swift#L226-L262)）；测试把两者改成 2/1，没有断言 `gateTimeout < softDeadline < 60`。 |
| G8 | **会话重放只测了解码，没有测“解码→归约→回放”** | `SessionArchiveTests` 验证内嵌 node 脚本与 `JSONLFile.parseAll`，未调用 `SessionArchive.replayState`（[SessionArchive.swift](../App/Sources/Services/SessionArchive.swift#L67-L72)），也没有多帧真实会话 → `SessionViewState` 的端到端断言。 |
| G9 | **恢复会话（resume）无测试** | `AcpConnectionTests` 覆盖 new/prompt/cancel/list，没有 `session/resume`；`SidecarService.resumeSession`（[SidecarService.swift](../App/Sources/Services/SidecarService.swift#L710-L722)）无测试。 |
| G10 | **多会话没有真实并发 PTY 测试** | `SessionManagerTests` 只建实例，未 `start`/`attach`，所有 `isTerminalReady` 分支都在“未就绪”侧；没有两个真实 PTY 同时存活、切换、关闭、捕获互不干扰的用例。 |
| G11 | **持久化只用内存容器** | `PersistenceTests` 全部 `inMemoryContainer`，没有“落盘 → 重启 → 迁移 → 读取”的用例；`AppSettings` 单例行唯一性没有测试。 |
| G12 | **SSH 成功路径与安全属性未测** | 两条真实 ssh 用例都指向关闭端口（必然失败），没有成功登录/复用断言；Control socket 目录权限（`~/.cogniterm/control`）、密码自动填充闩锁（[TerminalPaneView.swift](../App/Sources/Views/TerminalPaneView.swift#L282-L286)、`didAutoFillPassword`）无测试。 |
| G13 | **sidecar 生命周期未测** | `SidecarSupervisor` 的崩溃退避、`maxRestarts`、graceful shutdown（[SidecarSupervisor.swift](../Packages/AcpClient/Sources/AcpClient/SidecarSupervisor.swift#L100-L157)）无测试；缺 core patch/profile 的 fail-closed 分支（[SidecarService.swift](../App/Sources/Services/SidecarService.swift#L388-L433)）只通过文本断言间接覆盖。 |
| G14 | **Keychain 用例环境敏感** | `SSHPasswordStoreTests` 直接读写真实 Keychain；在锁屏、无 GUI 会话、CI 或未签名进程下会失败而非跳过。 |
| G15 | **测试链自身的不变量** | `run-tests.sh` 的陈旧 bundle 检查只监视 `.swift/.yml/.yaml/.plist/.sb/.pbxproj`（[run-tests.sh](../scripts/run-tests.sh#L110-L120)），`.json`/图片等资源变更不会触发“陈旧”判定；脚本无覆盖率采集；`.github` 无 workflows。 |

---

## 2. 核心用户路径与高风险面清单

风险等级：**P0** = 可能导致命令跑错机器/越权或发布阻断；**P1** = 功能正确性/可恢复性；**P2** = 体验与可维护性。

| # | 路径 / 风险面 | 主要风险 | 现有覆盖 | 缺口 | 等级 |
|---|---|---|---|---|---|
| R1 | **命令审批（ACP + MCP 双门）** | 拒绝后被绕过、超时不 fail-closed、双应答、审批后目标漂移、审批卡与真实执行不一致 | `TerminalMCPServerTests`（allow/reject/timeout/serial/late）、`ConversationModelTests`（strict/rules/closed/terminal gate）、`DemoPeerFlowTests` | 目标绑定、Approval 后切会话、真实 50/55s 时限、MCP 卡无风险标签、规则沉淀不可达 | **P0** |
| R2 | **策略与风险标签** | 规则被前缀/子串绕过、复合命令漏判、风险误报导致用户脱敏、风险漏报导致危险命令被放行 | `PolicyEngineTests` 8 条；`PersistenceTests.testApprovalRulesFeedPolicyEngine`；UI 侧无测试 | 8 类标签不全；`cat` 误报；`network` 未显式断言；`sudo` 之外的提权形态；`find -delete`/`xargs rm`/`git clean` 等未覆盖；规则“始终允许”语义与 UI 预期未对齐 | **P0** |
| R3 | **PTY 注入** | 命令未注入、注入到错误会话、输出捕获串台、ANSI 未剥净污染模型上下文、交互式命令永久挂起 | `TerminalIntegrationTests`（真实 shell 回环、无 PTY fail-fast、flush/skip、ANSI 剥离）、`PseudoTerminalTests` | 3 秒静默/300 秒硬超时只有间接覆盖；多行/引号命令；SSH 前缀 `cd` 与用户命令组合；4000 字符截断边界；注入失败（PTY 半关闭） | **P0** |
| R4 | **多会话** | agent 命令落到非预期会话、切换后状态串台、关闭活动会话丢命令、恢复标签重复或抢焦点 | `SessionManagerTests` 17 条（集合、切换、关闭、现场、键盘） | 无真实并发 PTY；无“捕获中切换/关闭”；无“审批中删除会话”；`executor` 始终取当前活跃会话的设计风险 | **P0** |
| R5 | **持久化** | 规则/设置/会话记录丢失、迁移失败、坏数据导致 App 起不来 | `PersistenceTests`（内存容器往返/级联/规则）、`ModelEndpointTests`（坏文件降级）、`WorkspacePathMigrationTests` | 无磁盘库重启/迁移；无单例唯一性；无多进程并发写；终端现场 JSON 损坏路径仅“跳过坏条目”间接覆盖 | P1 |
| R6 | **会话重放** | 回放内容缺帧、标题显示 UUID、坏会话导致崩溃、删除误删 | `SessionLogReaderTests` 24 条、`SessionArchiveTests` 3 条 | `replayState` 未测；真实多帧会话端到端未测；`SessionReplayView` 未验证；解压脚本损坏重写逻辑未测 | P1 |
| R7 | **远程 SSH** | argv 选项注入、密码泄漏/误填、Control socket 串目标或权限过宽、远程目录与实际执行目录不一致 | `SSHTargetTests`、`SSHConnectionSharingTests`、`RemoteDirectoryBrowserTests`、`RemoteExecutionTests`、`SSHPasswordStoreTests` | 成功连接路径；socket 目录 0700；自动填充闩锁；远程命令 `cd` 失败处理；远端输出标注与实际执行一致性 | **P0/P1** |
| R8 | **sidecar / dsh 生命周期** | 崩溃后静默失效、缺 patch 时以未收编策略启动、MCP 注册失败拖垮会话、代理变量导致 TRANSPORT | `SidecarEnvironmentTests`（代理剔除、sb 参数、档位映射）、`CoreProfilePatchTests`（patch 文本）、`SessionConfigOptionFlowTests`（DemoPeer） | Supervisor 退避/重启/关闭；真实 dsh 握手；MCP 未启动时 `session/new` 不带 `mcpServers` 的契约；缺 runtime/缺 profile 的 fail-closed 实跑 | P1 |
| R9 | **MCP server 自身安全边界** | 仅监听 loopback 并不等于可信：本机任意进程可调用 `tools/call`；无 token/origin 校验；超大请求/慢连接 | 协议面与工具面 14 条 | 无鉴权/来源校验测试；`413`/`405`/`DELETE`；并发连接；`stop()` 竞态 | P1 |
| R10 | **配置与模型端点** | 自定义端点 patch 写坏导致 dsh 起不来、模型选择器失效、Key 注入错位 | `ModelEndpointTests` 19 条、`SessionConfigOptionFlowTests` 4 条、`CoreProfilePatchTests` 模型绑定 | 真实 dsh 消费 patch 的集成验证（目前只有 `--dump-config` 脚本人工验证）；端点凭据读取失败路径 | P2 |
| R11 | **终端体验与精灵** | 补全误改写行、风险命令二次确认失效、快捷键误伤复制粘贴 | `PetSuggestionTests` 35 条、`TerminalIntegrationTests` 快捷键/焦点/面板高度 | 风险命令“二次点击”只有状态机，无端到端注入断言；UI 渲染无自动化 | P2 |

### 2.1 重点风险展开

#### R1-1 审批目标漂移（P0）

- 审批前：`TerminalMCPServer.process` 读取 `executor.commandExecutionTarget`，把 `label/directory/isRemote` 放进审批卡，并用于风险判定与结果标注（[TerminalMCPServer.swift](../App/Sources/Services/TerminalMCPServer.swift#L407-L415)）。
- 注入时：`SessionManager` 的 `commandExecutionTarget`、`runCommandCaptured` 都直接取 `activeSession`（[SessionManager.swift](../App/Sources/Services/SessionManager.swift#L247-L255)）。
- 代码注释明确承认“命令注入仍走活跃会话，见 SessionManager——这条差异另案处理”（[TerminalMCPServer.swift](../App/Sources/Services/TerminalMCPServer.swift#L409-L411)）。
- 后果：用户看到“目标终端：本地”并点允许，切到 SSH 标签后命令在远端执行；审批卡文案与实际执行不一致，属于安全语义缺陷。
- 现有测试没有任何用例在“审批挂起 → 切换活跃会话 → 允许”之间做断言。

#### R2-1 风险标签不在主执行面（P0/P1）

- `TerminalCommandCard` 只显示命令、目标终端、目录和“允许后会发生什么”（[ApprovalCardView.swift](../App/Sources/Views/ApprovalCardView.swift#L129-L214)）。
- `RiskEvaluator` 仅在 ACP 审批卡、Markdown“运行”按钮、终端精灵里调用；`ConversationModel.requestTerminalCommand` 只用 `RuleSet`，不做风险评级。
- 由于收编 patch 已关闭 dsh 自带 `tool-bash`（[CoreProfilePatchTests.swift](../App/Tests/CogniTermTests/CoreProfilePatchTests.swift#L127-L132)），agent 的 shell 执行主要走 `run_in_terminal`，恰好是风险标签缺席的那条路。
- README 的“四层权限”叙事与实现存在差距；测试若只验 `RiskEvaluator` 纯函数，会掩盖“主路径没接上”的事实。

#### R2-2 `cat` 被当作写操作（P1）

- `RiskEvaluator.writeCommands` 包含 `cat`（[RiskEvaluator.swift](../Packages/PolicyEngine/Sources/PolicyEngine/RiskEvaluator.swift#L37-L39)），因此 `cat` 任意文件都会带 `.writesFiles` 并 `needsHumanApproval = true`。
- `testReadOnlyCommandInsideWorkspaceIsLowRisk` 用 `ls` 通过，未覆盖 `cat`；这与 README“ls/cat/grep 等 shell 工作”的定位冲突，需产品确认是“刻意保守”还是缺陷。

#### R3-1 输出收敛启发式（P1）

- 默认“静默 3 秒”判定收敛，2 秒轮询，300 秒硬超时（[TerminalPaneView.swift](../App/Sources/Views/TerminalPaneView.swift#L857-L904)）。
- 现有 e2e 用 `echo` 快速收敛；没有“长构建中途停顿 3 秒被误判结束”“交互式命令 300 秒后回喂半截输出”“flush 与自然收敛竞态”的用例。
- `finalizeCapture` 4000 字符截断与“无输出”占位（同文件 L931-L945）只有间接覆盖。

#### R4-1 多会话状态隔离（P0）

- 每个会话独立 PTY、独立 `runState`；但 `SessionManager` 的 `isTerminalReady` / `isCapturingCommand` / `runCommandCaptured` 全部委托给“当前活跃会话”。
- 没有用例验证：会话 A 正在捕获命令时切到 B，A 的捕获是否继续、B 是否被误判忙、关闭 A 时 `terminate` 是否取消捕获并回调。
- `TerminalMCPServer` 的队列是全局单例，`processing` 标志也是全局；多会话下队列串行是刻意设计，但没有测试钉住“切会话不会让队列永久卡住”。

#### R6-1 重放链路（P1）

- `SessionArchive.plainJSONL` 依赖内置 node；找不到 node 时 `SessionArchiveTests` 直接 `XCTSkip`（[SessionArchiveTests.swift](../App/Tests/CogniTermTests/SessionArchiveTests.swift#L17-L27)）。这意味着在没有 runtime 的 CI 上，重放链路是**静默不验**的。
- `replayState` 把解码与归约串起来（[SessionArchive.swift](../App/Sources/Services/SessionArchive.swift#L67-L72)），但没有测试；`SessionReducerTests` 的输入是手工事件，不经过 zstd。

#### R7-1 SSH 安全属性（P0/P1）

- 已有较强防线：host/username/private key/jump host 拒绝前导 `-`，参数顺序有测试；Control socket 名用稳定 FNV-1a，超长返回 nil 不截断。
- 未验证：`~/.cogniterm/control` 目录的创建权限（若为默认 0755，其他本地用户可能连接或干扰 socket）；密码自动填充只填一次的闩锁；密码不会进入 `PetInputBuffer`（实现用 `pty.write`，但无测试）。
- `SSHPasswordStoreTests` 直接碰真实 Keychain，测试环境不满足时是失败而非跳过，容易在 CI 上制造假红。

---

## 3. 第一阶段测试方案

### 3.1 阶段目标与范围

**目标**：在不改动产品代码的前提下，把“命令到底在哪台机器、哪个目录执行”“拒绝/超时是否绝不执行”“规则沉淀是否真的生效”“会话切换是否串台”四条主链路的验收口径固化为可重复执行的测试，并建立可核对的质量基线。

**范围内**：
- 审批门与执行平面的目标一致性；
- 风险标签与规则沉淀闭环；
- MCP 协议/HTTP 边界与 fail-closed 矩阵；
- 多会话隔离与捕获状态机；
- 会话重放/恢复的端到端链路；
- 测试入口自身的可信度（计数、跳过、陈旧产物、Keychain 依赖）。

**范围外（本阶段不做）**：
- UI 截图/像素级回归与 XCUITest 自动化（当前环境 TCC 限制，且收益低于主链路）；
- 性能/压力测试、模糊测试；
- 真实远端 SSH 集群与大文件会话的规模化验证（作为可选环境项，不进发布门）。

### 3.2 P0 用例（发布阻断项）

> 环境标注：**A** = macOS 14+ / Apple Silicon + 完整 Xcode（App 测试走 `xcrun xctest`）；**P** = 同上，仅 `swift test` 包测试；**A+P** = 两者都需。所有 P0 用例都在 A 或 P 环境执行，Linux 沙箱不能替代。

| ID | 场景 | 步骤要点 | 验收口径 | 环境 | 落点 |
|---|---|---|---|---|---|
| P0-01 | 审批目标与注入目标一致 | 用可控 Fake executor：审批时 `commandExecutionTarget = 本地`，审批挂起后把活跃会话切成 `deploy@host`，再允许 | 要么命令注入仍落在“本地”，要么请求以明确错误失败并提示目标已变化；**不允许**静默注入到未批准的目标。日志/回执必须写明实际目标 | A | `App/Tests/CogniTermTests/TerminalMCPServerTests.swift` 新增用例；必要时抽 `SessionManager` 的目标绑定接口 |
| P0-02 | 规则沉淀闭环（ACP 卡） | 构造 ACP 审批 → 勾选“始终允许” → 断言 `ApprovalRule` 落库 → 重新 `loadRules()` → 同命令自动放行；再验证近似命令不命中 | 精确命令命中；多一个 token、改一个参数、`git status; rm` 均不命中；`workspaceScoped` 在 cwd 越界时不命中；规则重载后仍生效 | A | `App/Tests/CogniTermTests/ConversationModelTests.swift` + `PersistenceTests.swift`；UI 侧逻辑可抽纯函数测试 |
| P0-03 | 风险标签矩阵 | 表驱动覆盖 8 类标签：`sudo`、`rm/rmdir/unlink`、`curl/wget/ssh/scp/rsync`、`npm install/npm i/pnpm add/yarn add/pip install/brew install`、`git push`、`mkdir/touch/mv/cp/tee/chmod/chown/ln/dd/cat`、工作区外 `/` 与 `~`、`; | && $() \`` | 每个命令的标签集合与 `needsHumanApproval` 精确匹配；`cat` 的归类必须有明确产品结论并在测试中固化；复合命令一律 `compoundOrUnparseable` 且需审批 | P | `Packages/PolicyEngine/Tests/PolicyEngineTests/PolicyEngineTests.swift` 扩表；不改实现 |
| P0-04 | MCP fail-closed 矩阵 | 未知工具名、空 command、gate 超时、executor 为 nil、`isTerminalReady` 永远 false、终端忙、server `stop()` 时挂起请求、重复 `tools/call` | 全部返回 `isError: true` 或明确的“仍在执行”；**不得注入**、不得双响应、不得队列死锁；`stop()` 后挂起请求有终态 | A | `TerminalMCPServerTests.swift` 扩 Fake 状态位 |
| P0-05 | 多会话隔离 | 两个真实 `TerminalSession`（本地 + 第二个本地实例即可）各自 attach 到独立 view；A `runCommandCaptured` 捕获中切到 B、关闭 A、再在 B 注入 | 输出只进目标会话缓冲区；A 关闭时捕获回调必达（空或已捕获文本），B 不被误判 capturing；队列继续推进 | A | `App/Tests/CogniTermTests/TerminalIntegrationTests.swift` + `SessionManagerTests.swift` |
| P0-06 | 审批后会话被关闭 | 审批挂起时关闭目标 SSH 会话（或 `beginSession`） | 请求 fail-closed 结束，审批卡清空；不向已终止 PTY 写入；无崩溃/无挂起 continuation | A | `ConversationModelTests.swift` + `SessionManagerTests.swift` |
| P0-07 | SSH 目标与 socket 安全 | 扩展 `SSHTarget` 非法输入（前导 `-`、空白、`@`、超长、IPv6、端口边界、jump host 逗号）；Control socket 路径边界；检查 socket 目录权限 | 非法输入全部拒绝且不生成 argv；socket 目录权限为 `0700`（若产品未实现，记为缺陷）；超长路径返回 nil 不截断 | P（+ 可选真实 ssh） | `Packages/TerminalCore/Tests/TerminalCoreTests/SSHTargetTests.swift`、`SSHConnectionSharingTests.swift` |
| P0-08 | sidecar 启动 fail-closed | 缺 core patch / 缺 sandbox profile / 缺 runtime / MCP server 启动失败 | 前三种 `status == .failed` 且**不拉起** dsh；MCP 失败时 `terminalMCPServers == nil`，会话仍可建立但无终端工具，并在 diagnostics 留下原因 | A | `SidecarEnvironmentTests.swift`（需要可注入 Bundle/资源路径的测试接缝，或使用 app bundle 夹具） |

**P0 判定**：以上 8 项全部通过且无“未执行/跳过”才能进入发布候选；任何一项出现“静默执行到未批准目标”即阻断。

### 3.3 P1 用例（第一阶段补齐，非阻断但需有结论）

| ID | 场景 | 验收口径 | 环境 |
|---|---|---|---|
| P1-01 | 重放端到端 | 多帧 `.jsonl.zstd` 夹具 → `SessionArchive.replayState` → 消息/工具调用/计划条目数量与内容逐条匹配；无 node 时必须**显式报告跳过**而不是假绿 | A（需内置 node） |
| P1-02 | 恢复会话 | 用脚本化 ACP peer 验证 `session/resume` 请求形状、sessionId 切换、`configOptions` 应用、cwd 校验失败时的错误提示；`canResume` 对符号链接/尾斜杠的规范化 | P+A |
| P1-03 | 捕获收敛状态机 | 长输出中途静默 3 秒、持续输出、300 秒硬超时、flush 与自然收敛竞态、4000 字符截断、无输出占位 | A（可用 fake pump/短时限注入） |
| P1-04 | 持久化重启 | 临时磁盘 SwiftData 容器：写入 → 关闭 → 重开 → 读取；`AppSettings` 单例唯一；坏 store 降级；规则重载 | P |
| P1-05 | MCP HTTP 边界 | `GET → 405`、`DELETE → 200`、非 `/mcp` 路径、`413`、无 `Content-Length`/半截请求、未知工具名、`start()` 幂等 | A |
| P1-06 | SSH 密码闩锁 | 同一次连接只自动填一次；密码不进入 `PetInputBuffer`；`reset` 后重新可触发；提示分块到达仍能识别 | P（纯逻辑）/ A（PTY） |
| P1-07 | Keychain 环境隔离 | 用例在无 GUI/锁屏环境应 `XCTSkip` 而不是失败；测试目标使用独立 account 并在 tearDown 清理 | A（登录会话） |
| P1-08 | 测试入口可信度 | 实跑并记录 6 个 target 的真实用例数；与源码 324 的差异逐项解释；陈旧 bundle 检查覆盖 `.json` 资源；日志留存 `.build/xcodebuild-test.log` | A |

### 3.4 执行方式与环境

**必需环境（明确标注）**

- macOS 14+ / Apple Silicon。
- 完整 Xcode（含 SwiftPM、`xcrun xctest`、Swift 宏插件服务）；仅 Command Line Tools 不足以跑 App 测试。
- 登录中的 GUI 会话（Keychain 用例、AppKit/SwiftTerm 视图用例）。
- 真实 dsh 握手/自定义端点验证需要：内置 runtime（`scripts/fetch-runtime.sh` 或 `vendor-runtime.sh` 产物）+ DeepSeek API Key 写入 Keychain；无 Key 时用 `DemoPeer` 覆盖 ACP 线格式。
- SSH 真实成功路径需要可选测试主机（本机 sshd 或一次性容器）；不纳入发布门。
- **Linux 沙箱无法执行**：本次已确认无 `swift` / `xcodebuild` / `xcrun`；下文命令均需在 macOS 上运行。

**执行命令**

```bash
# 全量入口（包测试 + App 测试 bundle + xcrun xctest）
scripts/run-tests.sh

# 单包快速回归
cd Packages/PolicyEngine && swift test --disable-sandbox
cd Packages/TerminalCore && swift test --disable-sandbox

# 单包单用例
cd Packages/PolicyEngine && swift test --disable-sandbox --filter PolicyEngineTests/testRiskTags

# App 单类：先让 run-tests.sh 产出新鲜 bundle，再直接跑
xcrun xctest .build/xcode/Build/Products/Debug/CogniTerm.app/Contents/PlugIns/CogniTermTests.xctest \
  -XCTest CogniTermTests.TerminalMCPServerTests
```

**执行约束**

- App 测试必须走 `run-tests.sh` 的“编译 bundle + `xcrun xctest`”路径；直接 `xcodebuild test` 在受限沙箱会挂在 app host 连接阶段。
- 每次执行前确认 `.build/xcodebuild-test.log` 无 `BUILD FAILED` / `Testing failed`；`run-tests.sh` 已内置失败优先判定与陈旧 bundle 防护，但资源类变更（`.json` 等）需人工确认 bundle 新鲜度。
- 单例（`TerminalMCPServer.shared`、`SidecarService.shared`、`TerminalQuoteStore.shared`、`TerminalFocus.shared`）在用例间必须复位；新增用例沿用现有 `setUp/tearDown` 清理约定。
- 时间相关断言使用注入的短时限（如 `softDeadline = 2`、`gateTimeout = 1`），不真等 50/55 秒；但必须有一条纯契约断言钉住 `gateTimeout < softDeadline < 60`。

### 3.5 准入 / 准出标准

**准入（开始第一阶段验证前）**

- 工作区干净或变更范围明确；`git rev-parse HEAD` 与基线提交记录在测试报告中。
- 本机 `swift --version`、`xcodebuild -version`、`uname -m` 记录在案。
- 运行时与 Keychain 状态满足所选用例；不满足的用例必须标记为“未执行”，不得记为通过。

**准出（第一阶段完成）**

- 6 个 target 全绿；App 测试无“编译通过但 bundle 陈旧”情况。
- P0-01 ~ P0-08 全部通过；P1 用例通过或给出明确缺陷单与风险评估。
- 用例总数与源码枚举数可对账：当前源码 324；实跑输出若不同，必须解释（参数化、跳过、target 未包含等）。
- 无未声明的 `XCTSkip`；环境导致的跳过必须在报告中列出。
- 遗留缺陷有优先级、复现路径、证据与责任人对齐；P0 缺陷零开放。

### 3.6 回归范围建议

| 变更类型 | 必跑回归 |
|---|---|
| `PolicyEngine` / 规则 / 风险标签 | `PolicyEngineTests` 全量 + `ConversationModelTests` 审批策略 + `PersistenceTests.testApprovalRulesFeedPolicyEngine` |
| `TerminalMCPServer` / 审批门 | `TerminalMCPServerTests` 全量 + `ConversationModelTests` 终端门 + `DemoPeerFlowTests` |
| `SessionManager` / 多会话 | `SessionManagerTests` 全量 + `RemoteExecutionTests` + `TerminalIntegrationTests` 捕获相关 |
| PTY / SwiftTerm 接线 | `TerminalIntegrationTests` 全量 + `PseudoTerminalTests` + `TerminalProfileTests` |
| SSH / 远程目录 | `TerminalCore` 全量 + `RemoteExecutionTests` + `SSHPasswordStoreTests`（环境允许时） |
| 持久化 / 模型端点 | `Persistence` 全量 + `SessionConfigOptionFlowTests` + `CoreProfilePatchTests` |
| 会话日志 / 重放 | `SessionLogReader` 全量 + `SessionArchiveTests` + `SessionIndexTests` |
| 沙箱 / 收编 patch | `SidecarEnvironmentTests` + `CoreProfilePatchTests` + `scripts/dump-profile.sh` 人工核对 |

### 3.7 缺陷报告模板（本阶段统一口径）

```text
标题：[模块] 一句话现象
严重级别：P0/P1/P2
环境：macOS 版本 / 芯片 / Xcode 版本 / commit
前置条件：
复现步骤：
  1.
  2.
期望结果：
实际结果：
证据：
  - 测试名或最小复现脚本
  - 日志片段（.build/xcodebuild-test.log / diagnostics）
  - 对照实验（同条件只改一个变量）
影响面：
初步定位（文件:行）：
状态：新建 / 已确认 / 修复待验 / 关闭
```

### 3.8 需要产品/开发先对齐的 5 个问题

1. **审批后切会话**：命令应绑定“用户批准的目标”，还是“执行时的活跃会话”？前者需要在 `TerminalMCPServer` 把目标传给 `SessionManager` 并校验；后者需要在审批卡上明示“将在当前活跃会话执行”。
2. **`run_in_terminal` 是否提供“始终允许”**：若不提供，rules 模式对终端命令是否只是预留能力（当前 UI 不可达）；若提供，pattern 用精确命令还是允许前缀通配。
3. **`cat` 的风险归类**：当前归为写操作并要求审批。是刻意保守（保留），还是应改为只读（需改 `RiskEvaluator` 并补用例）。
4. **远程命令的规则作用域**：远程会话下 `workspaceRoot` 传 nil，`workspaceScoped` 规则默认不命中；是否允许非作用域规则自动放行远程命令，需要安全口径。
5. **会话恢复的语义**：`session/resume` 不回放历史，只提示“在该会话上下文继续”。是否需要先展示轨迹再允许恢复，以及 UI 如何阻止误恢复。

---

## 4. 第一阶段交付物

1. 本文件：质量基线与第一阶段测试方案（静态分析版）。
2. 实跑基线记录：6 个 target 的真实用例数、跳过数、失败数、耗时、环境信息、commit。
3. 新增/扩展测试文件（按 P0/P1 清单落地）：
   - `Packages/PolicyEngine/Tests/PolicyEngineTests/PolicyEngineTests.swift`（标签矩阵）
   - `App/Tests/CogniTermTests/TerminalMCPServerTests.swift`（目标绑定、fail-closed、HTTP 边界）
   - `App/Tests/CogniTermTests/ConversationModelTests.swift`（规则沉淀、审批后关闭）
   - `App/Tests/CogniTermTests/SessionManagerTests.swift`（多会话隔离、捕获中切换）
   - `App/Tests/CogniTermTests/TerminalIntegrationTests.swift`（收敛状态机、多 PTY）
   - `App/Tests/CogniTermTests/SessionArchiveTests.swift`（`replayState` 端到端）
4. 缺陷清单与风险接受记录。
5. 回归执行记录与准出结论。

> 本阶段不修改产品代码；若 P0 用例需要测试接缝（如可注入的 Bundle/资源路径、可替换的会话目标绑定），先提交设计说明并由开发确认，再进入实现。
