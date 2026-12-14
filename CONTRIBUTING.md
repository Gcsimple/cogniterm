# 参与贡献

CogniTerm 是一个 macOS 原生终端：AI agent（`dsh`，独立进程 + ACP）与用户自己的 shell
共用同一个 PTY 执行平面，agent 提出的命令必须经 App 侧审批卡批准后才会注入用户可见、
可接管的终端会话。

欢迎提交 issue 与 pull request。开始改动前，请先读本文件与 [SECURITY.md](SECURITY.md)；
参与讨论与提交请遵守 [行为准则](CODE_OF_CONDUCT.md)。

## 支持矩阵

| 维度 | 支持范围 |
|---|---|
| 操作系统 | macOS 14 (Sonoma) 或更新 |
| 架构 | Apple Silicon (arm64) |
| 编译工具链 | Xcode 16+（完整 Xcode，Command Line Tools 不够） |
| Swift | Swift 6 工具链；`Packages/SwiftTerm` 为 `swift-tools-version:6.0`，其余本地包为 5.9 |
| Linux | **不构建 App、不跑测试**；只用于文档/脚本静态检查（`scripts/check-docs.sh`） |

没有跨平台计划。内置 runtime 只提供 darwin-arm64（node + dsh），Intel Mac 不在支持范围。

## 本地开发

```bash
git clone https://github.com/Gcsimple/cogniterm.git
cd cogniterm

# 1) 构建期把 node + dsh vendor 进 App/Resources/runtime（首次需要，约 50MB）
scripts/vendor-runtime.sh

# 2) 构建 + 硬校验（产物唯一：.build/xcode/Build/Products/Debug/CogniTerm.app）
scripts/build-app.sh

# 3) 安装到 /Applications（Finder / Launchpad 只认这一份）
scripts/install-app.sh --no-build

# 4) 启动
open -b com.cogniterm.app
```

模型 API Key 在 App 的 Settings 里填写，存 macOS Keychain。

### runtime 版本

node 与 dsh 的版本**只允许**在 [`scripts/runtime-versions.env`](scripts/runtime-versions.env)
里修改，两个安装脚本都 source 这一份：

- `scripts/vendor-runtime.sh`：构建期 vendor 到 `App/Resources/runtime/`，随 `.app` 发布；
- `scripts/fetch-runtime.sh`：开发机/用户级安装到
  `~/Library/Application Support/CogniTerm/runtime`，并铺 ACP profile 补丁，不参与发布。

目标目录里已有**不同版本**的 runtime 时，脚本会报错并给出清理命令，不会静默沿用旧版本。
升级版本时请同时检查 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) 与许可文件。

### 构建与测试

```bash
scripts/build-app.sh          # Debug 构建 + 产物/资源/LaunchServices 硬校验
scripts/run-tests.sh          # 5 个有测试的本地包 + App 目标
scripts/check-docs.sh         # 文档链接、脚本语法/执行位、JSON/YAML 解析
```

测试数字以 `scripts/run-tests.sh` 的实跑输出为准，不要把它写死进文档。
`scripts/build-app.sh` 与 `scripts/run-tests.sh` 会幂等写入一条 Xcode 默认项
（关闭 manifest 沙箱），这是沙箱环境里解析 SwiftPM 依赖所必需的。

`scripts/check-docs.sh` 的 YAML 解析依赖 PyYAML（CI 已预装）；本地可先
`python3 -m pip install --user pyyaml`，或在没有网络时用 `CHECK_DOCS_SKIP_YAML=1`
临时跳过该项，但提交前应以 CI 的结果为准。

### 演示模式（无需 API Key）

- 首次启动引导页 →「先进入演示模式」
- 侧栏底部「进阶」→「演示模式」

走 `LoopbackTransport` + `DemoPeer`，不依赖内置 runtime / Keychain / 真实模型请求，
但会跑完整的 UI 与 ACP 协议链路，适合做界面与审批流的手动验收。

DEBUG 构建还有几个外观回归抓手（`defaults write com.cogniterm.app <key> ...`，
见 `App/Sources/Views/MainSplitView.swift`）：`demoTranscriptOnLaunch`、
`demoApprovalOnLaunch`、`demoSettingsOnLaunch`、`demoNewSSHOnLaunch`、`demoPetLine`、
`demoSSHPort` / `demoSSHRemoteDirectory`。它们只是本地调试开关，不要依赖它们做产品行为。

## 仓库地图

```
App/
├── Sources/
│   ├── Models/      对话流、工具调用状态、Markdown 解析
│   ├── Services/    SidecarService（生命周期 + ACP）、TerminalMCPServer、
│   │                SessionManager（多会话 + 命令注入）、Keychain、策略与端点
│   └── Views/       主分栏、轨迹流、审批卡、终端面板、侧栏、设置、会话重放
├── Resources/
│   ├── patches/     dsh profile 覆盖层（cogniterm-core.patch.yml、no-telemetry.yml）
│   ├── sandbox/     seatbelt 档位（sidecar.sb、sidecar-writable.sb）
│   └── runtime/     构建期 vendor 的 node + dsh（不入库）
└── Tests/           App 层测试（MCP server、会话管理、集成、视图层）

Packages/
├── AcpClient/       JSON-RPC 分帧、会话配置、权限应答
├── TerminalCore/    PTY（C shim）、终端 profile、SSH 目标校验
├── PolicyEngine/    命令词法切分、风险标签、审批规则匹配
├── Persistence/     SwiftData 模型（会话、书签、规则）
├── SessionLogReader/dsh 会话 JSONL 解析与重放
└── SwiftTerm/       vendored 上游终端引擎（Package.swift 由脚本生成，见 VENDOR.md）

scripts/             唯一构建链与质量门
docs/                设计/决策记录与发布清单
.github/workflows/   docs-lint（Ubuntu）与 macos-ci（workflow_dispatch）
```

## 敏感区

以下区域的改动会影响安全边界或审批语义。改之前先读实现与既有注释，改之后必须有测试或
可复现的验证证据；不确定时先开 issue 对齐设计。

### 1. seatbelt 沙箱档位

`App/Resources/sandbox/sidecar.sb`（只读）与 `sidecar-writable.sb`（workspace-write）。
它们是 sidecar 的外层墙，必须 fail-closed：

- 路径参数（`WORKSPACE_ROOT`、`HOME_DIR`、`APP_BUNDLE`、`RUNTIME_DIR` 等）与
  `SidecarService` 注入的 `-D` 必须严格对应；
- 凭据目录（`~/.ssh`、`~/.gnupg`、Keychains、`~/.aws/credentials`、`~/.netrc`）保持 deny；
- 改动会被 `build-app.sh` 的锚点校验拦住（`APP_BUNDLE` 放行、HOME 写放行、五条凭据墙等），
  不要为了让构建通过而删校验。

### 2. MCP 契约

`App/Sources/Services/TerminalMCPServer.swift`：仅绑 `127.0.0.1` 的临时端口，
暴露 `run_in_terminal`，`POST /mcp`，每次 `tools/call` 必须经过 App 侧审批卡。
dsh 侧对 MCP 工具**没有审批逻辑**，所以这里的门是唯一执行门。

改动工具名、schema、`instructions`、审批超时或响应语义时，必须同步更新测试，
并确认没有绕过审批直接写 PTY 的路径。

### 3. dsh patch 覆盖层

`App/Resources/patches/cogniterm-core.patch.yml` 是 dsh profile 的覆盖层：

- `approval.policy` 必须保留 `!!js` 前缀与折叠标量，否则插件静默不激活；
- `acp` 行的 `config` 是**整体替换**而非深合并，覆盖时必须同时写回 provider；
- `DSH_COGNITERM_MODEL` / `DSH_COGNITERM_PROVIDER` 各需绑定两处
  （`agent-default-model` + `acp`），`build-app.sh` 会数锚点。

升级 dsh 后先跑 `scripts/dump-profile.sh` / 启动冒烟，再改 patch。

### 4. PolicyEngine

`Packages/PolicyEngine` 做命令词法切分与风险标签，是代码块「运行」与审批提示的判据。
新增/调整规则时补单测；不要用字符串 contains 猜命令语义（中文标点、引号、管道都要按词法处理）。

### 5. 其他

- `Packages/SwiftTerm/Package.swift` 由 vendor 脚本生成，**不要手改**；升级走
  `scripts/vendor-swiftterm.sh`，本地改动记录在 `Packages/SwiftTerm/VENDOR.md`。
- 不要生成第二份同 bundle id 的 `CogniTerm.app`；构建产物必须唯一。
- 不要把 `App/Resources/runtime/`、`dist/`、`.build/`、密钥或会话日志提交进仓库。

## 提交前检查

Linux 上可跑：

```bash
scripts/check-docs.sh
git diff --check
```

macOS 上还必须：

```bash
scripts/run-tests.sh
scripts/build-app.sh
```

PR 请说明：改了什么、影响范围、验证命令与结果。签名、公证、真实 macOS 构建等无法在
Linux 验证的项目，请明确标注“未验证”及所需环境，不要伪造结果。

## 发布

发布流程与检查清单见 [docs/releasing.md](docs/releasing.md)。发布由维护者执行。

## 许可

提交即表示你同意以本仓库的 [MIT License](LICENSE) 授权你的贡献。
