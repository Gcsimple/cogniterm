# SwiftTerm（vendored）

这是 [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) 的**精简本地副本**，
不是完整仓库，也没有保留上游的 git 历史。

| 项 | 值 |
|---|---|
| upstream tag | `v1.99.0` |
| upstream commit | `2dad6a1e516f755bed77cf9bbd09455062f54758` |
| tarball sha256 | `942a89ea11b5807190bf405c90848afc45f19f815e19aa9a4f3fbb8ca2de66e5` |
| 取用范围 | 仅 `Sources/SwiftTerm`（＋ `LICENSE`） |
| 生成文件 | `Sources/SwiftTerm/Generated/{SwiftTermBuildInfo,SwiftTermTerminfo}.swift`（上游 `SwiftTermBuildInfoGenerator` 的产物） |
| 许可 | MIT，见 `LICENSE-SwiftTerm.txt` |

未取用的上游内容：`Tests/`、`TerminalApp/`、`Benchmarks/`、`Sources/SwiftTermFuzz`、
`Sources/Termcast`、`Plugins/`、`Sources/SwiftTermBuildInfoGenerator`（vendor 期用一次）、
`swifterm-terminfo`（已烘进生成文件）、`SwiftTermWebWasm` 等。
另有三项纯文档/派生内容也不进 vendored 树：`Sources/SwiftTerm/Documentation.docc/`、
`Sources/SwiftTerm/**/*.md`、`Sources/SwiftTerm/Apple/Metal/Shaders.metal`
（后者的内容已由上游 `MetalShaderSource.swift` 内嵌，留着不参与编译）。

## 自动化（推荐）

上面的表与下面的升级步骤都已由脚本实现，**版本常量（tag / commit / sha256）只在脚本顶部维护**：

```bash
scripts/vendor-swiftterm.sh
```

脚本会：下载 tag 归档 → 校验 sha256 → 只取 `Sources/SwiftTerm` 与 `LICENSE` →
重新施加下面那处 `open` 改动 → 生成 `Package.swift` → 处理 `Generated/` → 整体换树并自检。
它在 Linux 上也能跑（下载、校验、文件布局与静态锚点），但**编译验证仍然只能在 macOS 上做**。

两个刻意的边界：

- **不跑上游生成器**：`Sources/SwiftTerm/Generated/SwiftTermBuildInfo.swift` 由脚本按常量重写；
  `SwiftTermTerminfo.swift` 原样保留。升级 commit 时若上游 terminfo 数据有变化，
  需要用上游 `SwiftTermBuildInfoGenerator` 重新生成，否则终端能力查询表停在旧版本。
- **sha256 对着 tag 归档**（`/archive/refs/tags/<tag>.tar.gz`），不是 commit 归档：
  两种 URL 的字节不同，只有 tag 归档与本表的哈希对得上。

改版本时记得同步本文件的上表（脚本跑完会检查并在不一致时告警）。

## 本地改动（只有一处）

`Sources/SwiftTerm/Mac/MacTerminalView.swift`：`becomeFirstResponder()` /
`resignFirstResponder()` 由 `public override` 改为 `open override`。

上游 iOS 侧同名的这两个方法就是 `open`（`iOSTerminalView.swift:2961/2973`），macOS 侧漏写。
CogniTerm 需要在 `CogniTerminalView` 里覆盖它们来发布键盘焦点（供 Scene 级菜单项做
`disabled` 判据），`public` 会让模块外覆盖直接编译失败：
`overriding non-open instance method`。改动处有行内注释，升级时按下面的步骤重新施加即可。

## 升级步骤

**首选脚本**（改脚本顶部的 tag / commit / sha256 后执行，再同步本文件上表）：

```bash
scripts/vendor-swiftterm.sh
scripts/run-tests.sh && scripts/build-app.sh   # 需要 macOS + Xcode 16+
```

**手工兜底**（脚本因上游目录结构变化中断时按这个走，步骤与脚本一致）：

```bash
# 1) 取回固定版本（tag 归档），校验 sha256 必须等于上表
curl -fL -o /tmp/swiftterm.tar.gz \
  https://github.com/migueldeicaza/SwiftTerm/archive/refs/tags/v1.99.0.tar.gz
shasum -a 256 /tmp/swiftterm.tar.gz

# 2) 只覆盖 Sources/SwiftTerm 与 LICENSE（不取 Documentation.docc / *.md /
#    Apple/Metal/Shaders.metal），其余不动
# 3) 重新施加上面那处 open 改动，并按脚本里的模板重写 Generated/SwiftTermBuildInfo.swift
#    （改 TAG/COMMIT 时记得同步本文件的上表）
# 4) 验证
scripts/run-tests.sh && scripts/build-app.sh
```
