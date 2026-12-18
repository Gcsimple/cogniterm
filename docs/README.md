# 文档索引

本目录同时存放两类内容，用途不同，先看状态再决定是否信任细节：

- **当前文档**：随代码同步维护，描述的是现在能用的行为。
- **历史设计记录**：写的是当时**为什么这样决定**，包含被否掉的方案与实证依据。
  它们不随实现逐行更新，读的时候以代码与 `CHANGELOG.md` 为准。

返回 [项目 README](../README.md)。

## 当前文档（维护中）

| 文档 | 内容 | 适用读者 |
|---|---|---|
| [releasing.md](releasing.md) | 维护者发布清单：版本、构建、签名、zip / DMG 与 `.sha256`、发布后验收 | 维护者 |
| [release-notes-v0.3.0.md](release-notes-v0.3.0.md) | v0.3.0 用户向发布说明：新特性、变更、安装与已知限制 | 所有人 |
| [troubleshooting.md](troubleshooting.md) | 按现象排查：安装与 Gatekeeper、Xcode 版本、模型端点、SSH、权限与审批 | 所有人 |
| [faq.md](faq.md) | 常见问题：支持范围、数据去哪、审批与沙箱语义、模型端点、会话行为 | 所有人 |

## 历史设计记录（保留决策依据，不保证与当前实现逐条一致）

| 文档 | 当时的状态 | 内容 |
|---|---|---|
| [dsh-as-agentic-core-proposal.md](dsh-as-agentic-core-proposal.md) | P1 已落地，P2 经实证后改判为不做 | 把 dsh 收编为 agentic core 的三条路线、profile 裁剪与决策记录 |
| [agent-terminal-fusion.md](agent-terminal-fusion.md) | 研究稿，结论已部分进入实现 | 两个执行平面的断层分析与缝合方案 |
| [terminal-interaction-upgrade.md](terminal-interaction-upgrade.md) | P0 四项已落地，其余仍为待办 | 终端交互现状盘点、开源对标与分层实施计划 |
| [ssh-remote-support-proposal.md](ssh-remote-support-proposal.md) | 评审稿，功能已落地（0.2.2 起） | SSH 会话的架构接缝、选项注入防线与分期计划 |
| [operational-roadmap.md](operational-roadmap.md) | 规划稿，部分条目已落地 | 从「一次任务的真实操作链路」盘点摩擦点与候选特性 |

判断一篇文档是不是历史记录，看正文开头的状态行（「研究稿 / 待评审 / 已落地」等）与
发布日期；新写文档请沿用同样的状态行写法。

## 素材

| 路径 | 内容 |
|---|---|
| [images/](images) | README 与文档引用的截图 |
| [brand/](brand) | App 图标源文件（SVG）与生成脚本 |

## 新增文档的约定

- **面向用户的操作说明**放本目录并进上表「当前文档」；只在评审期存在的方案稿标注状态，
  落地后保留原文并更新状态行，不要静默删除。
- 文档之间的链接一律用**相对路径**，`scripts/check-docs.sh` 会检查目标是否存在。
- 不在文档里写死测试用例数、版本号以外的易变数字；数字以脚本实跑输出为准。
- 用户可见文案不出现 `dsh` / `sidecar` / `ACP` / `MCP` 等实现名词（排错与设计记录除外），
  与 App 内的术语保持一致。
