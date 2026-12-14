#!/usr/bin/env bash
#
# vendor-runtime.sh —— 把 Sidecar runtime 直接 vendor 进 App 包源树，
# 构建后随 CogniTerm.app/Contents/Resources/runtime 一起发布，用户无需任何安装动作。
#
# 与 fetch-runtime.sh 的分工（两者版本号统一来自 scripts/runtime-versions.env）：
#   - 本脚本：**构建期**把 node + dsh 装进 App/Resources/runtime，随 .app 发布；
#     不在用户机器上运行，也不改 $DSH_HOME。
#   - fetch-runtime.sh：**开发机/用户级**安装到
#     ~/Library/Application Support/CogniTerm/runtime，并铺 ACP profile 补丁；
#     不参与发布包。
#
# 产物布局（SidecarService 运行时按 Bundle 解析；node-darwin-arm64 是固定目录，
# 官方带版本号的解包目录在安装时改名，升级时只改 runtime-versions.env）：
#   App/Resources/runtime/node-darwin-arm64/bin/node
#   App/Resources/runtime/node_modules/@deepseek-ai/dsh/lib/bin.js
#
# profile 无需播种：dsh 首次启动会自行初始化 $DSH_HOME/profiles/acp；
# 隐私补丁 no-telemetry.yml 随包在 Resources/，由启动命令 --patch 覆盖。
#
# 可用环境变量覆盖：DSH_VENDOR_DIR（输出目录）；版本号只认 runtime-versions.env。
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=runtime-versions.env
source "$REPO_ROOT/scripts/runtime-versions.env"

NODE_DIST="node-${NODE_VERSION}-darwin-arm64"
DEST="${DSH_VENDOR_DIR:-$REPO_ROOT/App/Resources/runtime}"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

log()  { printf '\033[1;34m[vendor-runtime]\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31m[vendor-runtime]\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = "Darwin" ] || fail "仅支持 macOS"
[ "$(uname -m)" = "arm64" ]  || fail "首版仅提供 darwin-arm64 runtime（$(uname -m)）"
command -v curl >/dev/null || fail "缺少 curl"

mkdir -p "$DEST"

# ---------------------------------------------------------------------------
# 1. Node（官方预编译包，SHA-256 对照 SHASUMS256.txt）
# ---------------------------------------------------------------------------
# 官方 tarball 解包目录带版本号；App 侧查找的是稳定路径 node-darwin-arm64。
# 解包后把带版本号的目录**改名**成稳定路径（不留软链：bundle 里少一层符号链接，
# 避免 codesign --deep 对链接目标的处理差异）。
NODE_SRC="$DEST/$NODE_DIST"
NODE_DIR="$DEST/node-darwin-arm64"
NODE_BIN="$NODE_DIR/bin/node"
NPM_BIN="$NODE_DIR/bin/npm"

node_version_mismatch() {
    local got="$1"
    fail "已存在的 node 版本不匹配：期望 $NODE_VERSION，实际 ${got:-无法执行}
修复（二选一）：
  1) 删除旧 runtime 后重跑：rm -rf \"$NODE_DIR\" \"$DEST/$NODE_DIST\"
  2) 若确实要沿用旧版：把 scripts/runtime-versions.env 的 NODE_VERSION 改回 $got"
}

install_node() {
    local url="https://nodejs.org/dist/$NODE_VERSION/$NODE_DIST.tar.gz"
    local got
    log "下载 $url"
    curl -fL --retry 3 --connect-timeout 20 -o "$TMP/node.tar.gz" "$url"

    log "校验 SHA-256（对照官方 SHASUMS256.txt）"
    curl -fsSL --retry 3 -o "$TMP/SHASUMS256.txt" \
        "https://nodejs.org/dist/$NODE_VERSION/SHASUMS256.txt"
    (
        cd "$TMP"
        grep " $NODE_DIST.tar.gz$" SHASUMS256.txt > expected.sha
        shasum -a 256 -c expected.sha
    )

    log "解包 node → $DEST"
    tar -xzf "$TMP/node.tar.gz" -C "$DEST"
    got="$("$NODE_SRC/bin/node" --version)"
    [ "$got" = "$NODE_VERSION" ] || node_version_mismatch "$got"

    rm -rf "$NODE_DIR"
    mv "$NODE_SRC" "$NODE_DIR"
    log "node 目录固定为 node-darwin-arm64（实际版本 $got）"
}

if [ -L "$NODE_DIR" ]; then
    # 兼容旧脚本留下的软链：转成实体目录，避免随 .app 分发符号链接。
    GOT_NODE="$("$NODE_BIN" --version 2>/dev/null || true)"
    [ "$GOT_NODE" = "$NODE_VERSION" ] || node_version_mismatch "$GOT_NODE"
    NODE_LINK_TARGET="$(readlink "$NODE_DIR")"
    case "$NODE_LINK_TARGET" in
        /*) NODE_LINK_SRC="$NODE_LINK_TARGET" ;;
        *)  NODE_LINK_SRC="$DEST/$NODE_LINK_TARGET" ;;
    esac
    rm -f "$NODE_DIR"
    mv "$NODE_LINK_SRC" "$NODE_DIR"
    log "把旧软链 node-darwin-arm64 升级为实体目录"
elif [ -d "$NODE_DIR" ]; then
    GOT_NODE="$("$NODE_BIN" --version 2>/dev/null || true)"
    [ "$GOT_NODE" = "$NODE_VERSION" ] || node_version_mismatch "$GOT_NODE"
    log "node $NODE_VERSION 已 vendor，跳过下载"
else
    install_node
fi
"$NODE_BIN" --version >/dev/null

# ---------------------------------------------------------------------------
# 2. dsh（npm pack 固化确切版本，再从本地 tarball 安装生产依赖）
# ---------------------------------------------------------------------------
CLI="$DEST/node_modules/@deepseek-ai/dsh/lib/bin.js"
DSH_PKG="$DEST/node_modules/@deepseek-ai/dsh/package.json"

dsh_version_mismatch() {
    local got="$1"
    fail "已 vendored 的 dsh 版本不匹配：期望 $DSH_VERSION，实际 ${got:-无法读取}
修复（二选一）：
  1) 删除旧 runtime 后重跑：rm -rf \"$DEST/node_modules\"
  2) 若确实要沿用旧版：把 scripts/runtime-versions.env 的 DSH_VERSION 改回 $got"
}

if [ -f "$CLI" ]; then
    [ -f "$DSH_PKG" ] || fail "已存在 $CLI，但读不到 $DSH_PKG，无法确认版本。
修复：rm -rf \"$DEST/node_modules\" 后重跑本脚本"
    GOT_DSH="$("$NODE_BIN" -p "require(process.argv[1]).version" "$DSH_PKG" 2>/dev/null || true)"
    [ "$GOT_DSH" = "$DSH_VERSION" ] || dsh_version_mismatch "$GOT_DSH"
    log "@deepseek-ai/dsh@$DSH_VERSION 已 vendor，跳过安装"
else
    log "npm pack @deepseek-ai/dsh@$DSH_VERSION"
    TARBALL_NAME="$("$NPM_BIN" pack "@deepseek-ai/dsh@$DSH_VERSION" \
        --pack-destination "$TMP" 2>/dev/null | tail -n 1)"
    [ -n "$TARBALL_NAME" ] || fail "npm pack 失败：版本 $DSH_VERSION 不存在？"

    log "安装生产依赖 → $DEST/node_modules"
    (cd "$DEST" && "$NPM_BIN" install "$TMP/$TARBALL_NAME" \
        --omit=dev --no-audit --no-fund --no-save)

    [ -f "$CLI" ] || fail "安装后未找到 $CLI"
    GOT_DSH="$("$NODE_BIN" -p "require(process.argv[1]).version" "$DSH_PKG" 2>/dev/null || true)"
    [ "$GOT_DSH" = "$DSH_VERSION" ] || dsh_version_mismatch "$GOT_DSH"
fi

# ---------------------------------------------------------------------------
# 3. 清理可写产物与示例文档，保证随包内容只读、可复现
# ---------------------------------------------------------------------------
# LICENSE / NOTICE / COPYING / UNLICENSE 是分发合规的必需文件，无论扩展名
# 一律保留；其余 .md 才视为文档清理掉。不要恢复成无条件 `find -name "*.md" -delete`。
find "$DEST/node_modules" -type f -name "*.md" \
    ! -iname "LICENSE*" ! -iname "NOTICE*" \
    ! -iname "COPYING*" ! -iname "UNLICENSE*" \
    -delete 2>/dev/null || true
find "$DEST/node_modules" -name "*.ts" -path "*/test/*" -delete 2>/dev/null || true
find "$DEST/node_modules" -type d \( -name "test" -o -name "tests" -o -name "__tests__" -o -name ".bin" \) -prune -exec rm -rf {} + 2>/dev/null || true

# ---------------------------------------------------------------------------
# 4. 冒烟
# ---------------------------------------------------------------------------
log "冒烟：$( "$NODE_BIN" --version ) + dsh cli"
"$NODE_BIN" "$CLI" --version 2>/dev/null \
    || log "警告：dsh --version 未成功返回（CLI 入口可能不同，不影响 vendor）"

DU="$(du -sh "$DEST" | awk '{print $1}')"
log "完成：${DEST}（${DU}），构建时将随 .app 一并签名、拷贝。"
