#!/usr/bin/env bash
#
# fetch-runtime.sh —— 为 CogniTerm 拉取并安装 Sidecar runtime（同包同版本）：
#   1. 官方 node darwin-arm64 预编译包（SHA-256 校验，对照 nodejs.org SHASUMS256.txt）
#   2. npm pack @deepseek-ai/dsh → 本地安装（仅生产依赖）
#   3. 安装 ACP profile 补丁（cogniterm-core / 关闭遥测，带 .bak 回滚）
#
# 与 vendor-runtime.sh 的分工（两者版本号统一来自 scripts/runtime-versions.env）：
#   - 本脚本：**开发机/用户级**安装到 Application Support，并铺 profile 补丁；
#     不参与发布包。
#   - vendor-runtime.sh：**构建期**把 node + dsh 装进 App/Resources/runtime，
#     随 .app 一起分发，用户零安装。
#
# 安装后布局（SidecarService 按此查找）：
#   $DEST/node-darwin-arm64/bin/node
#   $DEST/node_modules/@deepseek-ai/dsh/lib/bin.js
#
# 可通过环境变量覆盖：DSH_RUNTIME_DIR、DSH_HOME；版本号只认 runtime-versions.env。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=runtime-versions.env
source "$SCRIPT_DIR/runtime-versions.env"

NODE_DIST="node-${NODE_VERSION}-darwin-arm64"

APP_SUPPORT="$HOME/Library/Application Support/CogniTerm"
DEST="${DSH_RUNTIME_DIR:-$APP_SUPPORT/runtime}"
DSH_HOME="${DSH_HOME:-$APP_SUPPORT/dsh-home}"
PATCHES_DIR="$REPO_ROOT/App/Resources/patches"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

log()  { printf '\033[1;34m[fetch-runtime]\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31m[fetch-runtime]\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = "Darwin" ] || fail "仅支持 macOS"
[ "$(uname -m)" = "arm64" ]  || fail "首版仅提供 darwin-arm64 runtime（$(uname -m)）"
command -v curl >/dev/null || fail "缺少 curl"

mkdir -p "$DEST" "$DSH_HOME/profiles/acp"

# ---------------------------------------------------------------------------
# 1. Node
# ---------------------------------------------------------------------------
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
    # 兼容旧脚本留下的软链：转成实体目录。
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
    log "node $NODE_VERSION 已存在，跳过下载"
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
    fail "已安装的 dsh 版本不匹配：期望 $DSH_VERSION，实际 ${got:-无法读取}
修复（二选一）：
  1) 删除旧 runtime 后重跑：rm -rf \"$DEST/node_modules\"
  2) 若确实要沿用旧版：把 scripts/runtime-versions.env 的 DSH_VERSION 改回 $got"
}

if [ -f "$CLI" ]; then
    [ -f "$DSH_PKG" ] || fail "已存在 $CLI，但读不到 $DSH_PKG，无法确认版本。
修复：rm -rf \"$DEST/node_modules\" 后重跑本脚本"
    GOT_DSH="$("$NODE_BIN" -p "require(process.argv[1]).version" "$DSH_PKG" 2>/dev/null || true)"
    [ "$GOT_DSH" = "$DSH_VERSION" ] || dsh_version_mismatch "$GOT_DSH"
    log "@deepseek-ai/dsh@$DSH_VERSION 已存在，跳过安装"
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
# 3. profile 补丁（已存在且内容不同时先备份）
# ---------------------------------------------------------------------------
log "安装 ACP profile 补丁 → $DSH_HOME/profiles/acp"
for p in cogniterm-core.patch.yml no-telemetry.yml; do
    src="$PATCHES_DIR/$p"
    dst="$DSH_HOME/profiles/acp/$p"
    [ -f "$src" ] || fail "缺少打包资源：$src"
    if [ -f "$dst" ] && ! cmp -s "$src" "$dst"; then
        cp "$dst" "$dst.bak"
        log "已备份旧版 $p → $p.bak"
    fi
    cp "$src" "$dst"
done

# ---------------------------------------------------------------------------
# 4. 冒烟
# ---------------------------------------------------------------------------
log "冒烟：node $(("$NODE_BIN" --version 2>/dev/null) || echo '?') + dsh"
"$NODE_BIN" "$CLI" --version 2>/dev/null || \
    log "警告：dsh --version 未成功返回（CLI 入口可能不同，不影响安装）"

cat <<EOF
$(log "完成")
  node : $NODE_BIN
  dsh  : $CLI
  home : $DSH_HOME
下一步：在 CogniTerm 设置中填入 DEEPSEEK_API_KEY，即可启动真实 Sidecar。
EOF
