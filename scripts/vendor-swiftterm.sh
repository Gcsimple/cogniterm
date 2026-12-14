#!/usr/bin/env bash
#
# vendor-swiftterm.sh —— 重新 vendor `Packages/SwiftTerm`，
# 把 [`Packages/SwiftTerm/VENDOR.md`](../Packages/SwiftTerm/VENDOR.md) 里的手工步骤自动化。
#
# 做什么：
#   1. 按 VENDOR.md 钉住的 commit 下载上游 tarball，并用 sha256 校验（不匹配就停）；
#   2. 只取 `Sources/SwiftTerm` 与 `LICENSE`，不取 Tests / TerminalApp / Benchmarks /
#      SwiftTermFuzz / Termcast / Plugins / SwiftTermBuildInfoGenerator / web/WASM 等；
#   3. 重新施加本仓库唯一一处本地改动（`MacTerminalView` 的两个方法 public → open）；
#   4. 生成精简版 `Package.swift`（无构建插件、无远程依赖、`swiftLanguageModes: [.v6]`）；
#   5. 处理 `Sources/SwiftTerm/Generated/` 两个生成文件，并做落地前的静态自检。
#
# 不做什么：
#   - **不跑上游 SwiftPM 插件**，因此不会重新生成 terminfo 表。升级到新 commit 时脚本会把
#     现有 `SwiftTermTerminfo.swift` 原样保留并给出提示；若上游 terminfo 数据有变化，
#     需要用上游 `SwiftTermBuildInfoGenerator` 重新生成后一起提交。
#     `SwiftTermBuildInfo.swift` 由本脚本按下面的常量重新写出，保证版本信息不漂移。
#   - **不构建、不跑测试**（需要 macOS + Xcode）：落地后请接着跑
#     `scripts/run-tests.sh && scripts/build-app.sh`。Linux 只能验证下载、校验、文件布局与
#     静态锚点，不能证明能编译。
#
# 版本常量只改本文件顶部；`Packages/SwiftTerm/VENDOR.md` 的上表需要同步（脚本会检查并提示）。
# 注意：`Packages/SwiftTerm/Package.swift` 由本脚本生成，**不要手改**。
#
# 用法：
#   scripts/vendor-swiftterm.sh
#   SWIFTTERM_VENDOR_DIR=/tmp/SwiftTerm scripts/vendor-swiftterm.sh   # 输出到别处（离线自查用）
set -euo pipefail

# ---------------------------------------------------------------------------
# 版本钉点（唯一事实来源；升级时改这里）
# ---------------------------------------------------------------------------
SWIFTTERM_TAG="v1.99.0"
SWIFTTERM_COMMIT="2dad6a1e516f755bed77cf9bbd09455062f54758"
SWIFTTERM_SHA256="942a89ea11b5807190bf405c90848afc45f19f815e19aa9a4f3fbb8ca2de66e5"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="${SWIFTTERM_VENDOR_DIR:-$REPO_ROOT/Packages/SwiftTerm}"
# 用 **tag** 归档而不是 commit 归档：VENDOR.md 上表的 sha256 是对 tag 归档算的，
# 两种 URL 的字节不同（GitHub 归档的打包细节会变），只有 tag 归档与常量对得上。
URL="https://github.com/migueldeicaza/SwiftTerm/archive/refs/tags/${SWIFTTERM_TAG}.tar.gz"

TMP="$(mktemp -d)"
STAGE=""
BACKUP=""
cleanup() {
    rm -rf "$TMP"
    if [ -n "$STAGE" ]; then rm -rf "$STAGE"; fi
    if [ -n "$BACKUP" ]; then rm -rf "$BACKUP"; fi
    return 0
}
trap cleanup EXIT

log()  { printf '\033[1;34m[vendor-swiftterm]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[vendor-swiftterm]\033[0m %s\n' "$*" >&2; }
fail() { printf '\033[1;31m[vendor-swiftterm]\033[0m %s\n' "$*" >&2; exit 1; }

command -v curl >/dev/null 2>&1 || fail "缺少 curl"
command -v tar  >/dev/null 2>&1 || fail "缺少 tar"

if command -v shasum >/dev/null 2>&1; then
    SHA_CMD=(shasum -a 256)
elif command -v sha256sum >/dev/null 2>&1; then
    SHA_CMD=(sha256sum)
else
    fail "缺少 shasum / sha256sum，无法校验 tarball"
fi

# ---------------------------------------------------------------------------
# 1. 下载并校验
# ---------------------------------------------------------------------------
log "下载 ${SWIFTTERM_TAG}（${SWIFTTERM_COMMIT:0:12}）"
curl -fL --retry 3 --connect-timeout 20 -o "$TMP/swiftterm.tar.gz" "$URL"

GOT_SHA="$("${SHA_CMD[@]}" "$TMP/swiftterm.tar.gz" | awk '{print $1}')"
if [ "$GOT_SHA" != "$SWIFTTERM_SHA256" ]; then
    fail "sha256 不匹配：
  期望 $SWIFTTERM_SHA256
  实际 $GOT_SHA
上游该 commit 的 tarball 是内容寻址的，正常不会变；先怀疑下载被截断/代理改写，
重试仍不一致再核对 VENDOR.md 与脚本顶部的常量。"
fi
log "sha256 校验通过"

# ---------------------------------------------------------------------------
# 2. 解包，只取 Sources/SwiftTerm 与 LICENSE
# ---------------------------------------------------------------------------
mkdir -p "$TMP/src"
tar -xzf "$TMP/swiftterm.tar.gz" -C "$TMP/src" --strip-components=1

SRC_SOURCES="$TMP/src/Sources/SwiftTerm"
[ -d "$SRC_SOURCES" ] || fail "上游包结构变化：未找到 Sources/SwiftTerm"
[ -f "$TMP/src/LICENSE" ] || fail "上游包结构变化：未找到 LICENSE"

# ---------------------------------------------------------------------------
# 3. 组装新树（先在临时目录拼好，最后整体换入，避免留下半棵树）
# ---------------------------------------------------------------------------
STAGE="$DEST.stage.$$"
rm -rf "$STAGE"
mkdir -p "$STAGE/Sources"
cp -R "$SRC_SOURCES" "$STAGE/Sources/SwiftTerm"
cp "$TMP/src/LICENSE" "$STAGE/LICENSE-SwiftTerm.txt"

# 只保留编译所需源码：上游的文档目录、Markdown 与 Metal shader 源不进 vendored 树。
# `Shaders.metal` 的内容已经由上游 `Apple/Metal/MetalShaderSource.swift` 内嵌，
# 留着也不会参与 SwiftPM 编译，只会让 vendored 副本多一份容易漂移的副本。
rm -rf "$STAGE/Sources/SwiftTerm/Documentation.docc"
find "$STAGE/Sources/SwiftTerm" -type f -name '*.md' -delete
rm -f "$STAGE/Sources/SwiftTerm/Apple/Metal/Shaders.metal"

# 保留仓库自己的 VENDOR.md（它不是上游文件）
if [ -f "$DEST/VENDOR.md" ]; then
    cp "$DEST/VENDOR.md" "$STAGE/VENDOR.md"
else
    warn "现有的 $DEST/VENDOR.md 不存在，新树里将没有 vendor 说明"
fi

# ---------------------------------------------------------------------------
# 4. 本地改动：MacTerminalView 的两个方法 public override → open override
# ---------------------------------------------------------------------------
# 上游 iOS 侧同名方法就是 open；macOS 侧漏写，模块外覆盖会编译失败
# （"overriding non-open instance method"）。改动处保留行内注释，升级时重新施加。
MAC_VIEW="$STAGE/Sources/SwiftTerm/Mac/MacTerminalView.swift"
[ -f "$MAC_VIEW" ] || fail "未找到 $MAC_VIEW"

cat >"$TMP/vendor-comment.txt" <<'COMMENT'
    // vendored 定制（CogniTerm）：上游这两处漏写 open —— iOS 侧同名的两个方法
    // （iOSTerminalView.swift:2961/2973）就是 open。App 要在 CogniTerminalView
    // 里覆盖它们来发布键盘焦点（供 Scene 级菜单项做 disabled 判据），
    // public 会让模块外覆盖直接编译失败："overriding non-open instance method"。
COMMENT

BECOME_ANCHOR='    public override func becomeFirstResponder() -> Bool {'
RESIGN_ANCHOR='    public override func resignFirstResponder() -> Bool {'

[ "$(grep -cF "$BECOME_ANCHOR" "$MAC_VIEW" || true)" = "1" ] \
    || fail "锚点不唯一：becomeFirstResponder 的 public override 期望 1 处。
上游可能已改成 open；先看上游源码再决定是否还删掉这段补丁逻辑。"
[ "$(grep -cF "$RESIGN_ANCHOR" "$MAC_VIEW" || true)" = "1" ] \
    || fail "锚点不唯一：resignFirstResponder 的 public override 期望 1 处。
上游可能已改成 open；先看上游源码再决定是否还删掉这段补丁逻辑。"

awk -v cfile="$TMP/vendor-comment.txt" \
    -v become="$BECOME_ANCHOR" -v resign="$RESIGN_ANCHOR" '
    $0 == become {
        while ((getline line < cfile) > 0) print line
        close(cfile)
        sub(/public override/, "open override")
    }
    $0 == resign {
        sub(/public override/, "open override")
    }
    { print }
' "$MAC_VIEW" >"$TMP/MacTerminalView.swift"
mv "$TMP/MacTerminalView.swift" "$MAC_VIEW"

# 上游这份文件在 resignFirstResponder 前有一行只含空格；vendored 副本把它规整成空行。
# 不规整的话，重新 vendor 会多出一条「空行 → 4 个空格」的纯空白改动，
# `git diff --check` 会把它当空白错误拦下来。
awk -v resign='    open override func resignFirstResponder() -> Bool {' '
    { line[NR] = $0 }
    END {
        for (i = 1; i <= NR; i++) {
            if (i < NR && line[i] ~ /^[[:space:]]+$/ && line[i + 1] == resign) line[i] = ""
            print line[i]
        }
    }
' "$MAC_VIEW" >"$TMP/MacTerminalView.swift"
mv "$TMP/MacTerminalView.swift" "$MAC_VIEW"

grep -qxF '    open override func becomeFirstResponder() -> Bool {' "$MAC_VIEW" \
    || fail "补丁未生效：becomeFirstResponder 未变成 open override"
grep -qxF '    open override func resignFirstResponder() -> Bool {' "$MAC_VIEW" \
    || fail "补丁未生效：resignFirstResponder 未变成 open override"
if grep -qE '^    public override func (become|resign)FirstResponder' "$MAC_VIEW"; then
    fail "补丁后仍有 public override 的 FirstResponder 方法"
fi
log "已重新施加 open override 定制"

# ---------------------------------------------------------------------------
# 5. Generated/：BuildInfo 按常量重写，Terminfo 保留（本脚本不跑上游生成器）
# ---------------------------------------------------------------------------
GEN="$STAGE/Sources/SwiftTerm/Generated"
mkdir -p "$GEN"

cat >"$GEN/SwiftTermBuildInfo.swift" <<SWIFT_BUILDINFO
#if !SWIFTTERM_EMBEDDED
// This file is generated. Do not edit it.

/// Source-control information for this SwiftTerm build.
public enum SwiftTermBuildInfo {
    /// The Git branch, if the build uses a branch checkout.
    public static let branch: String? = "vendored"

    /// The exact Git tag for the current commit, if one is available.
    public static let tag: String? = "${SWIFTTERM_TAG}"

    /// The full Git commit identifier, if one is available.
    public static let commit: String? = "${SWIFTTERM_COMMIT}"

    /// Whether the repository had uncommitted changes during the build.
    ///
    /// This value is \`nil\` when neither Git nor an environment fallback
    /// can determine the worktree state.
    public static let hasUncommittedChanges: Bool? = false

    /// A value suitable for display in logs and diagnostic output.
    ///
    /// This value uses the exact tag when available. Otherwise, it uses the
    /// first 12 characters of the commit identifier. It is \`"unknown"\` when
    /// the package has no Git information. Modified builds have a \`-modified\`
    /// suffix.
    public static let version: String = {
        let base = tag ?? commit.map { String(\$0.prefix(12)) } ?? "unknown"
        return hasUncommittedChanges == true ? "\\(base)-modified" : base
    }()
}

#endif
SWIFT_BUILDINFO

TERMINFO="$GEN/SwiftTermTerminfo.swift"
if [ -f "$TERMINFO" ]; then
    log "保留上游包内自带的 Generated/SwiftTermTerminfo.swift"
elif [ -f "$DEST/Sources/SwiftTerm/Generated/SwiftTermTerminfo.swift" ]; then
    cp "$DEST/Sources/SwiftTerm/Generated/SwiftTermTerminfo.swift" "$TERMINFO"
    warn "上表已命中：沿用现有 Generated/SwiftTermTerminfo.swift。
升级 commit 时若上游 terminfo 数据有变化，请用上游 SwiftTermBuildInfoGenerator 重新生成，
否则终端能力查询（XTGETTCAP）表会停在旧版本。"
else
    fail "缺少 Sources/SwiftTerm/Generated/SwiftTermTerminfo.swift。
Package.swift 特意不带构建插件，没有这张表就编不过；请先用上游生成器生成后再跑本脚本。"
fi

# ---------------------------------------------------------------------------
# 6. 生成 Package.swift（与仓库现有版本保持逐字一致）
# ---------------------------------------------------------------------------
cat >"$STAGE/Package.swift" <<'SWIFT_PACKAGE'
// swift-tools-version:6.0
//
// 本文件由 scripts/vendor-swiftterm.sh 生成，**不要手改**。
//
// 与上游 Package.swift 的差异（每一项都是刻意的）：
//   - 没有构建插件：本机 SwiftPM 插件服务跑在它自己的 sandbox 里，会挂。
//     插件产出的两个文件已由 vendor 脚本用**上游生成器**预生成在 Sources/SwiftTerm/Generated/。
//   - 没有远程依赖：只保留 macOS 目标真正需要的那部分源码，
//     上游的 swift-argument-parser / swift-docc-plugin / swift-png 都是 Linux/WASM/文档向的。
//   - 没有 traits：那是 SwiftPM 6.2 的嵌入式/WASM 分支才需要的东西。
//   - swiftLanguageModes 给 .v6：上游源码就按 Swift 6 写；
//     消费方（CogniTerm App）自己仍是 Swift 5 模式，两者互不影响。
import PackageDescription

let package = Package(
    name: "SwiftTerm",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SwiftTerm", targets: ["SwiftTerm"]),
    ],
    targets: [
        .target(
            name: "SwiftTerm",
            path: "Sources/SwiftTerm"
        ),
    ],
    swiftLanguageModes: [.v6]
)
SWIFT_PACKAGE

# ---------------------------------------------------------------------------
# 7. 落地前自检
# ---------------------------------------------------------------------------
[ -f "$STAGE/Sources/SwiftTerm/Generated/SwiftTermBuildInfo.swift" ] \
    || fail "缺少 Generated/SwiftTermBuildInfo.swift"
[ -f "$STAGE/LICENSE-SwiftTerm.txt" ] || fail "缺少 LICENSE-SwiftTerm.txt"

if grep -qE '\.package\(url:|\.plugin\(|swiftSettings: \[\.enableExperimentalFeature' "$STAGE/Package.swift"; then
    fail "生成的 Package.swift 含远程依赖 / 插件 / 实验特性，与无插件口径冲突"
fi

# 不该被带进来的上游目录（取用范围见 VENDOR.md）
for unwanted in Tests TerminalApp Benchmarks SwiftTermFuzz Termcast Plugins \
                SwiftTermBuildInfoGenerator Documentation.docc Apple/Metal/Shaders.metal; do
    if [ -e "$STAGE/Sources/SwiftTerm/$unwanted" ] || [ -e "$STAGE/$unwanted" ]; then
        fail "新树里出现了不该 vendor 的内容：$unwanted"
    fi
done
if find "$STAGE/Sources/SwiftTerm" -type f -name '*.md' | grep -q .; then
    fail "新树里仍带上了 Markdown 文档，vendored 副本只保留源码与 LICENSE"
fi

# VENDOR.md 与脚本常量必须同步，否则文档会撒谎。
if [ -f "$STAGE/VENDOR.md" ]; then
    grep -q "$SWIFTTERM_COMMIT" "$STAGE/VENDOR.md" \
        || warn "VENDOR.md 里的 upstream commit 与脚本常量不一致，记得同步上表"
    grep -q "$SWIFTTERM_SHA256" "$STAGE/VENDOR.md" \
        || warn "VENDOR.md 里的 tarball sha256 与脚本常量不一致，记得同步上表"
fi

# ---------------------------------------------------------------------------
# 8. 换入（旧的先挪开，成功后删除；失败由 trap 清理）
# ---------------------------------------------------------------------------
if [ -d "$DEST" ]; then
    BACKUP="$DEST.old.$$"
    mv "$DEST" "$BACKUP"
fi
if ! mv "$STAGE" "$DEST"; then
    if [ -n "$BACKUP" ]; then
        mv "$BACKUP" "$DEST"
        BACKUP=""
    fi
    fail "换入新树失败，已恢复原目录"
fi
STAGE=""
if [ -n "$BACKUP" ]; then
    rm -rf "$BACKUP"
    BACKUP=""
fi

log "完成：$DEST（SwiftTerm ${SWIFTTERM_TAG}）"
log "文件数：$(find "$DEST/Sources/SwiftTerm" -type f | wc -l | tr -d ' ')"
log "下一步（需要 macOS + Xcode 16+，Linux 无法验证）："
log "  scripts/run-tests.sh && scripts/build-app.sh"
