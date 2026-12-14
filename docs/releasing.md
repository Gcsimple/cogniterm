# 发布清单

本文只覆盖**维护者发布**流程。开发构建与测试见 [CONTRIBUTING.md](../CONTRIBUTING.md)。

## 0. 支持矩阵

| 项 | 要求 |
|---|---|
| 系统 | macOS 14 (Sonoma)+ |
| 架构 | Apple Silicon (arm64) |
| 工具链 | Xcode 16+ |
| 产物 | ad-hoc 签名、未公证；必须同时上传 `.zip.sha256` |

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
5. 用 `ditto` 打包，并生成 `.sha256`。

产物：

```
dist/CogniTerm-<version>-macos-arm64.zip
dist/CogniTerm-<version>-macos-arm64.zip.sha256
```

只打现有 Release 产物（不重新编译）：

```bash
scripts/make-release.sh --no-build
```

## 3. 本机验收

- [ ] `codesign --verify --deep --strict .build/xcode-release/Build/Products/Release/CogniTerm.app`
      （make-release 已自检；此处为复核）。
- [ ] 解压到临时目录，确认 `Contents/Resources/Licenses/` 三个文件都在。
- [ ] 确认 `Contents/Resources/runtime/node-darwin-arm64/bin/node` 可执行，
      `node_modules/@deepseek-ai/dsh/lib/bin.js` 存在。
- [ ] 从解压副本启动（不是 `.build` 里的开发产物），确认：
  - 首启引导页能进入 **演示模式**（无需 API Key）；
  - 填入真实 API Key 后 sidecar 能启动；
  - agent 请求命令时弹审批卡，允许后命令进入可见终端；
  - 终端 ⌘I / ⌘⇧I、会话重放等主路径无回归。
- [ ] 用 `shasum -a 256 -c` 校验 zip：

```bash
cd dist
shasum -a 256 -c CogniTerm-<version>-macos-arm64.zip.sha256
```

## 4. 打 tag 并上传

```bash
VERSION=0.2.2
git tag -a "v${VERSION}" -m "CogniTerm v${VERSION}"
git push origin main --tags

gh release create "v${VERSION}" \
  "dist/CogniTerm-${VERSION}-macos-arm64.zip" \
  "dist/CogniTerm-${VERSION}-macos-arm64.zip.sha256" \
  --title "v${VERSION}" \
  --generate-notes
```

`.sha256` 必须与 zip 一起上传；只传 zip 会让用户无法校验。若使用手写发布说明，
把 `--generate-notes` 换成 `--notes-file <path>`，但**不要**去掉 `.sha256` 参数。

## 5. 发布后

- [ ] 打开 Release 页面，确认两个附件都在、下载链接可用。
- [ ] 从 Release 重新下载一次 zip，按 README 的 `.sha256` 步骤校验。
- [ ] 在干净用户环境（或新 macOS 用户）验证首次打开：
      ad-hoc 签名 + 未公证会触发 Gatekeeper，README 已给出右键打开与
      `xattr -dr com.apple.quarantine` 的说明。
- [ ] 若发现打包错误：先删除 Release 与 tag，修复后重新走本清单，**不要**用同名 tag 覆盖
      已发布产物（`git push --force` tag 会让缓存了旧包的镜像与用户困惑）。

## 6. 已知边界（不要写成已验证）

- 签名是 **ad-hoc**，没有 Developer ID，也没有公证；`codesign --verify` 通过不等于
  Gatekeeper 放行。
- Linux CI 只能验证 `bash -n`、执行位、文档链接、JSON/YAML 解析与 `git diff --check`；
  macOS 构建、签名、Gatekeeper、真实终端交互必须在 macOS 上人工验证。
- 内置 node / dsh 是第三方代码，其漏洞按上游版本处理；升级后要重跑本清单。
