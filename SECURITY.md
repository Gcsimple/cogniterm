# 安全策略

CogniTerm 会把 AI agent 提出的命令注入用户真实、可见的终端，安全边界比普通 GUI 应用更敏感。
感谢你帮助我们发现并修复问题。

## 支持矩阵

| 版本 | 支持状态 | 环境 |
|---|---|---|
| `0.2.x`（当前） | 接收安全报告 | macOS 14+ / Apple Silicon / Xcode 16+ |
| `0.1.x` 及更早 | 不再支持 | — |

只支持 Apple Silicon；Intel Mac、非 macOS 平台与自行修改的构建不在支持范围。
发布包是 **ad-hoc 签名、未公证**，请用 Release 附带的 `.sha256` 校验下载完整性。

## 私密披露渠道

**请不要为安全漏洞开公开 issue、PR 或讨论区帖子。**

请使用 GitHub 的私密漏洞报告：

1. 打开 <https://github.com/Gcsimple/cogniterm/security/advisories>
2. 点击 **Report a vulnerability**，填写复现与影响。

如果该入口不可用，请通过仓库维护者的 GitHub 主页所列联系方式私信，并注明“security”。
报告中请尽量包含：

- 受影响版本 / commit、macOS 版本与芯片；
- 复现步骤或最小 PoC；
- 实际影响（例如审批绕过、沙箱逃逸、凭据泄露、任意命令执行）；
- 是否已在公开渠道出现。

我们会在确认后通过 GitHub Security Advisory 协作修复与披露。修复发布前请不要公开细节。
本项目不提供漏洞赏金。

## 安全模型摘要

### 受保护资产

- 用户本地文件与工作区；
- 模型 API Key、SSH 登录密码 / 私钥口令；
- 用户终端里的输入输出与会话轨迹；
- 远程主机上的执行结果与目录。

### 信任边界

| 边界 | 假设与措施 |
|---|---|
| **模型 / agent 输出** | 不可信。agent 只能通过 `run_in_terminal` 请求执行；每次调用先弹审批卡，批准后才写入活跃 PTY。风险标签与代码块「运行」前的二次确认由 `PolicyEngine` 提供。 |
| **dsh sidecar 进程** | 独立进程，经 ACP（stdio）通信；运行在 seatbelt 沙箱内（`sidecar.sb` / `sidecar-writable.sb`），profile 缺失时 fail-closed 拒绝启动。 |
| **App 内嵌 MCP server** | 只绑 `127.0.0.1` 的临时端口，只服务本机 dsh。**没有额外鉴权 token**：本机其他进程也能访问，但 `tools/call` 仍必须经过 App 侧审批卡，不能静默执行命令；把它当作不可信输入解析。 |
| **远程 SSH 会话** | 命令可能在远端执行；审批卡展示目标主机与目录，工具结果带 `[执行环境]` 抬头。文件工具始终只作用于本地，不作用于远端。 |
| **Keychain** | 模型 API Key 与用户选择保存的 SSH 密码存 macOS Keychain，不写配置文件；日志与仓库不应出现明文凭据。 |
| **第三方 runtime** | node 与 dsh 由固定版本 vendor（`scripts/runtime-versions.env`），下载时校验 node 官方 SHA-256；它们是第三方代码，漏洞按上游处理并随版本升级。 |

### 明确不在防护范围

- 已经能控制当前用户会话的恶意软件 / 本机攻击者（可读 Keychain、注入进程、模拟点击）；
- 用户自己批准了一条恶意命令——审批卡是人的决策点，不是内容审查；
- 用户主动配置的第三方模型端点、代理或 SSH 主机的可信度；
- 已停止支持的版本与自行修改的构建。

## 发布与供应链

- 发布产物由 `scripts/make-release.sh` 生成，ad-hoc 签名并做完整性自检；
- Release 同时提供 `.zip` 与 `.zip.sha256`，安装前应校验；
- `Contents/Resources/Licenses/` 随包携带本项目与第三方许可文本；
- 签名 / 公证 / 真机 Gatekeeper 行为只能在 macOS 上验证，Linux CI 不覆盖。

## 处理原则

- 先确认影响范围与最小复现，再讨论修复；
- 修复优先落在审批门、沙箱或凭据边界，不用“文档提示”代替代码约束；
- 修复后补回归测试，并在 Advisory 中说明受影响版本、修复版本与缓解方式；
- 在修复发布前不公开细节；发布后可在 Advisory 中致谢报告者（除非你要求匿名）。
