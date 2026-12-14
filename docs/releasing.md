# 发布清单

本文只覆盖**维护者发布**流程。开发构建与测试见 [CONTRIBUTING.md](../CONTRIBUTING.md)。

## 0. 支持矩阵

| 项 | 要求 |
|---|---|
| 系统 | macOS 14 (Sonoma)+ |
| 架构 | Apple Silicon (arm64) |
| 工具链 | Xcode 16+ |
| 产物 | ad-hoc 签名、未公证；`.zip` 与 `.dmg` 两种分发包，必须各自同时上传 `.sha256` |

发布只能在 macOS + Apple Silicon 上完成；Linux 只能跑文档/脚本静态检查。

## 1. 发布前

- [ ] `git status` 干净，当前分支与远端一致；不要在 detached HEAD 上发布。
- [ ] `App/CogniTerm.xcodeproj` 的 `MARKETING_VERSION` 与计划 tag 一致。
- [ ] 更新 [`CHANGELOG.md`](../CHANGELOG.md)，写清新增 / 修复 / 已知限制。
- [ ] 核对 [`THIRD_PARTY_NOTICES.md`](../THIRD_PARTY_NOTICES.md) 与
      `Packages/SwiftTerm/LICENSE-SwiftTerm.txt` 是否存在且内容未过期。
- [ ] 核对 [`scripts/runtime-versions.env`](../scripts/runtime-versions.env)：
      node / dsh 版本是本次要发布的版本，且两个安装脚本都会读取它。
- [ ] 跑静态检查：`scripts/check-docs.sh`（Linux 可跑）。
- [ ] 跑全量测试：`scripts/run-tests.sh`，记录**实跑输出**中的用例数与结果；
      不要把数字写死进 README / 发布说明。
- [ ] 跑开发构建：`scripts/build-app.sh`，确认产物唯一、core patch / 沙箱档位均通过校验。

## 2. 构建 Release 分发包

```bash
scripts/make-release.sh
```

脚本会：

1. Release 构建到 `.build/xcode-release/`；
2. 在 **codesign 之前**把以下文件复制到 `Contents/Resources/Licenses/`：
   - `LICENSE`（本项目）
   - `THIRD_PARTY_NOTICES.md`（第三方组件汇总）
   - `LICENSE-SwiftTerm.txt`（vendored SwiftTerm）
3. `xattr -cr` + `codesign --force --deep --sign -`，并 `codesign --verify --deep --strict`；
4. 校验 core patch、内置 node、dsh runtime、bundle id、版本号、许可文件；
5. 用 `ditto` 打包 zip，并生成/自检 `.zip.sha256`；
6. 制作 DMG 并生成/自检 `.dmg.sha256`：
   - 暂存目录放 `.build/dmg-stage`（不污染 `dist/`）：`CogniTerm.app` + 指向
     `/Applications` 的快捷方式；
   - 卷名 `CogniTerm <version>`；
   - `hdiutil create -fs HFS+ -format UDZO`（zlib 压缩的只读镜像）；
   - `hdiutil verify` 自检，挂不上的镜像不会留在 `dist/`。

产物：

```
dist/CogniTerm-<version>-macos-arm64.zip
dist/CogniTerm-<version>-macos-arm64.zip.sha256
dist/CogniTerm-<version>-macos-arm64.dmg
dist/CogniTerm-<version>-macos-arm64.dmg.sha256
```

只打现有 Release 产物（不重新编译）：

```bash
scripts/make-release.sh --no-build
```

### 2.1 用 CI 打包（可选，不发布）

[`release-dispatch.yml`](../.github/workflows/release-dispatch.yml) 可手动触发：在
`macos-15`（Apple Silicon）上跑同一条 `scripts/make-release.sh`，把 zip / dmg 与两个
`.sha256` 作为 **workflow artifacts** 上传，保留 14 天。

1. Actions → **release-dispatch** → Run workflow；
2. 可选填 `version`：填了会与工程的 `MARKETING_VERSION` 比对，不一致直接失败；
3. 跑完在该次运行的 Artifacts 里下载 `cogniterm-macos-arm64-<run-number>`。

它**不创建 GitHub Release、不签名、不公证**。artifacts 里的 `.sha256` 用于校验下载完整性；
正式发布仍按第 4 节在本机执行（或把 artifacts 下载到本机后手动上传）。它也**不跑测试**：
打包成功只证明 Release 构建能过，发布前仍要先跑 `scripts/run-tests.sh`（本机或 macos-ci）。

## 3. 本机验收

- [ ] `codesign --verify --deep --strict .build/xcode-release/Build/Products/Release/CogniTerm.app`
      （make-release 已自检；此处为复核）。
- [ ] 校验两个分发包的 sha256：

```bash
cd dist
shasum -a 256 -c CogniTerm-<version>-macos-arm64.zip.sha256
shasum -a 256 -c CogniTerm-<version>-macos-arm64.dmg.sha256
```

- [ ] 校验 DMG 的镜像结构与安装布局：

```bash
hdiutil verify CogniTerm-<version>-macos-arm64.dmg
hdiutil attach -nobrowse -readonly CogniTerm-<version>-macos-arm64.dmg
ls -l "/Volumes/CogniTerm <version>/"
# 应有 CogniTerm.app 与 Applications 快捷方式
readlink "/Volumes/CogniTerm <version>/Applications"
# 应输出 /Applications（不是相对路径）
hdiutil detach "/Volumes/CogniTerm <version>"
```

- [ ] 解压 zip 到临时目录，确认 `Contents/Resources/Licenses/` 三个文件都在。
- [ ] 确认 `Contents/Resources/runtime/node-darwin-arm64/bin/node` 可执行，
      `node_modules/@deepseek-ai/dsh/lib/bin.js` 存在。
- [ ] 从**解压副本**或**从 DMG 拖进 `/Applications` 的副本**启动（不是 `.build` 里的开发产物），确认：
  - 首启引导页能进入 **演示模式**（无需 API Key）；
  - 填入真实 API Key 后 sidecar 能启动；
  - agent 请求命令时弹审批卡，允许后命令进入可见终端；
  - 终端 ⌘I / ⌘⇧I、会话重放等主路径无回归。
- [ ] 从 DMG 安装后确认 `/Applications/CogniTerm.app` 只有一份（不要同时留着解压副本，
      同 bundle id 的副本会抢 LaunchServices 解析）。

## 4. 打 tag 并上传

```bash
VERSION=0.2.2
git tag -a "v${VERSION}" -m "CogniTerm v${VERSION}"
git push origin main --tags

gh release create "v${VERSION}" \
  "dist/CogniTerm-${VERSION}-macos-arm64.zip" \
  "dist/CogniTerm-${VERSION}-macos-arm64.zip.sha256" \
  "dist/CogniTerm-${VERSION}-macos-arm64.dmg" \
  "dist/CogniTerm-${VERSION}-macos-arm64.dmg.sha256" \
  --title "v${VERSION}" \
  --generate-notes
```

两个 `.sha256` 必须与对应分发包一起上传；只传 zip 或只传 dmg 会让用户无法校验，
少传 `.sha256` 更糟——用户会以为「没有校验就是不用校验」。若使用手写发布说明，
把 `--generate-notes` 换成 `--notes-file <path>`，但**不要**去掉任何附件参数。

## 5. 发布后

- [ ] 打开 Release 页面，确认四个附件都在、下载链接可用。
- [ ] 从 Release 重新下载 zip 与 dmg，分别按 README 的 `.sha256` 步骤校验。
- [ ] 在干净用户环境（或新 macOS 用户）验证首次打开：
      ad-hoc 签名 + 未公证会触发 Gatekeeper，README 已给出右键打开与
      `xattr -dr com.apple.quarantine` 的说明。
- [ ] 用 DMG 走一遍真实安装：挂载 → 拖进 Applications 快捷方式 → 推出镜像 →
      从 `/Applications` 启动。确认镜像能正常挂载、快捷方式指向 `/Applications`、
      App 复制后签名仍然自洽（`codesign --verify --deep --strict`）。
- [ ] 若发现打包错误：先删除 Release 与 tag，修复后重新走本清单，**不要**用同名 tag 覆盖
      已发布产物（`git push --force` tag 会让缓存了旧包的镜像与用户困惑）。

## 6. 已知边界（不要写成已验证）

- 签名是 **ad-hoc**，没有 Developer ID，也没有公证；`codesign --verify` 通过不等于
  Gatekeeper 放行。
- **DMG 只是容器**：镜像本身没有签名/公证，里面的 App 仍是 ad-hoc 签名；
  `hdiutil verify` 只证明镜像结构完整，不代表系统会放行首次启动。
- Linux CI 只能验证 `bash -n`、执行位、文档链接、JSON/YAML 解析与 `git diff --check`；
  构建、`hdiutil`、`codesign`、Gatekeeper、真实终端交互必须在 macOS 上人工验证。
- 内置 node / dsh 是第三方代码，其漏洞按上游版本处理；升级后要重跑本清单。
