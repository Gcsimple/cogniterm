#!/usr/bin/env bash
#
# check-docs.sh —— 文档与仓库卫生静态检查（Linux / macOS 都能跑）。
#
# 覆盖：
#   1. scripts/*.sh 的 bash 语法（bash -n）
#   2. scripts/*.sh 的执行位（工作树 + Git index 100755）与 runtime 版本钉点
#   3. Markdown 相对链接（README / CONTRIBUTING / SECURITY / docs/*.md）
#   4. JSON / YAML 解析（YAML 需要 PyYAML；CI 会预装）
#   5. git diff --check（空白错误）
#
# 用法：scripts/check-docs.sh
# 说明：macOS 构建、签名、Gatekeeper 与真实终端交互不在本脚本范围。
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

FAIL=0
pass() { printf '\033[1;32m[check-docs] PASS\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31m[check-docs] FAIL\033[0m %s\n' "$*" >&2; FAIL=1; }
warn() { printf '\033[1;33m[check-docs] WARN\033[0m %s\n' "$*" >&2; }

# ---------------------------------------------------------------------------
# 1. bash -n
# ---------------------------------------------------------------------------
echo "==> [1/5] bash 语法"
shopt -s nullglob
SHELL_SCRIPTS=(scripts/*.sh)
if [ "${#SHELL_SCRIPTS[@]}" -eq 0 ]; then
  fail "scripts/ 下没有找到 .sh"
else
  for f in "${SHELL_SCRIPTS[@]}"; do
    if bash -n "$f"; then
      pass "bash -n $f"
    else
      fail "bash -n $f"
    fi
  done
fi

# ---------------------------------------------------------------------------
# 2. 执行位（工作树 + Git index）
# ---------------------------------------------------------------------------
echo "==> [2/5] 脚本执行位"
for f in "${SHELL_SCRIPTS[@]}"; do
  [ -x "$f" ] || fail "$f 缺少工作树执行位（chmod +x $f）"
done
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  for f in "${SHELL_SCRIPTS[@]}"; do
    MODE="$(git ls-files -s -- "$f" | awk '{print $1}')"
    if [ -z "$MODE" ]; then
      warn "$f 尚未被 Git 跟踪，跳过 index 模式检查"
    elif [ "$MODE" != "100755" ]; then
      fail "$f 的 Git index 模式是 $MODE，应为 100755（git update-index --chmod=+x $f）"
    fi
  done
  pass "Git index 执行位检查完成"
else
  warn "不在 Git 仓库内，跳过 index 模式检查"
fi

# runtime 版本必须收敛到单一事实来源，避免两个脚本各自硬编码后漂移。
VERSIONS_FILE="scripts/runtime-versions.env"
if [ ! -f "$VERSIONS_FILE" ]; then
  fail "缺少 $VERSIONS_FILE（node / dsh 版本的唯一事实来源）"
else
  grep -qE '^DSH_VERSION=' "$VERSIONS_FILE" || fail "$VERSIONS_FILE 缺少 DSH_VERSION"
  grep -qE '^NODE_VERSION=' "$VERSIONS_FILE" || fail "$VERSIONS_FILE 缺少 NODE_VERSION"
  for f in scripts/vendor-runtime.sh scripts/fetch-runtime.sh; do
    grep -q 'runtime-versions.env' "$f" \
      || fail "$f 没有 source $VERSIONS_FILE"
  done
  pass "runtime 版本钉点检查完成"
fi

# ---------------------------------------------------------------------------
# 3. Markdown 相对链接
# ---------------------------------------------------------------------------
echo "==> [3/5] Markdown 相对链接"
LINK_DOCS=(README.md README.en.md CONTRIBUTING.md SECURITY.md CODE_OF_CONDUCT.md)
for f in docs/*.md; do LINK_DOCS+=("$f"); done

check_links() {
  local file="$1" dir link target
  dir="$(dirname "$file")"
  # 只取内联链接/图片：](...)；外部链接与纯锚点跳过。
  while IFS= read -r link; do
    [ -n "$link" ] || continue
    link="${link#<}"; link="${link%>}"
    link="${link%%#*}"
    link="${link%%\?*}"
    case "$link" in
      ''|'#'*|http://*|https://*|mailto:*|tel:*|computer://*) continue ;;
    esac
    link="${link//%20/ }"
    if [[ "$link" == /* ]]; then
      target="$REPO_ROOT$link"
    else
      target="$dir/$link"
    fi
    if [ ! -e "$target" ]; then
      fail "$file: 相对链接目标不存在：$link"
    fi
  done < <(grep -oE '\]\([^)]+\)' "$file" 2>/dev/null | sed -E 's/^\]\((.*)\)$/\1/')
}

for f in "${LINK_DOCS[@]}"; do
  [ -f "$f" ] || { fail "文档不存在：$f"; continue; }
  check_links "$f"
done
pass "Markdown 相对链接检查完成（${#LINK_DOCS[@]} 个文件）"

# ---------------------------------------------------------------------------
# 4. JSON / YAML 解析
# ---------------------------------------------------------------------------
echo "==> [4/5] JSON / YAML 解析"
if ! command -v python3 >/dev/null 2>&1; then
  fail "缺少 python3，无法解析 JSON/YAML"
else
  JSON_FILES=()
  while IFS= read -r -d '' f; do JSON_FILES+=("$f"); done < <(
    find . -type f -name '*.json' \
      -not -path './.git/*' -not -path './.build/*' \
      -not -path './App/Resources/runtime/*' -print0 2>/dev/null
  )
  if [ "${#JSON_FILES[@]}" -eq 0 ]; then
    warn "没有找到 JSON 文件"
  elif python3 - "${JSON_FILES[@]}" <<'PY'
import json, sys
failed = False
for path in sys.argv[1:]:
    try:
        with open(path, "rb") as fh:
            json.load(fh)
    except Exception as exc:
        print(f"{path}: {exc}", file=sys.stderr)
        failed = True
sys.exit(1 if failed else 0)
PY
  then
    pass "JSON 解析通过（${#JSON_FILES[@]} 个文件）"
  else
    fail "JSON 解析失败"
  fi

  if python3 -c 'import yaml' >/dev/null 2>&1; then
    YAML_FILES=()
    while IFS= read -r -d '' f; do YAML_FILES+=("$f"); done < <(
      find . -type f \( -name '*.yml' -o -name '*.yaml' \) \
        -not -path './.git/*' -not -path './.build/*' \
        -not -path './App/Resources/runtime/*' -print0 2>/dev/null
    )
    if [ "${#YAML_FILES[@]}" -eq 0 ]; then
      warn "没有找到 YAML 文件"
    elif python3 - "${YAML_FILES[@]}" <<'PY'
import sys
import yaml

class CogniTermLoader(yaml.SafeLoader):
    """容忍 dsh patch 里的 !!js 等自定义标签（只做结构解析，不求值）。"""

def unknown_tag(loader, tag_suffix, node):
    if isinstance(node, yaml.ScalarNode):
        return loader.construct_scalar(node)
    if isinstance(node, yaml.SequenceNode):
        return loader.construct_sequence(node)
    if isinstance(node, yaml.MappingNode):
        return loader.construct_mapping(node)
    return None

CogniTermLoader.add_multi_constructor("tag:yaml.org,2002:", unknown_tag)

failed = False
for path in sys.argv[1:]:
    try:
        with open(path, "r", encoding="utf-8") as fh:
            list(yaml.load_all(fh, Loader=CogniTermLoader))
    except Exception as exc:
        print(f"{path}: {exc}", file=sys.stderr)
        failed = True
sys.exit(1 if failed else 0)
PY
    then
      pass "YAML 解析通过（${#YAML_FILES[@]} 个文件）"
    else
      fail "YAML 解析失败"
    fi
  else
    if [ "${CHECK_DOCS_SKIP_YAML:-0}" = "1" ]; then
      warn "缺少 PyYAML，按 CHECK_DOCS_SKIP_YAML=1 跳过 YAML 解析"
    else
      fail "缺少 PyYAML：python3 -m pip install pyyaml（CI 已预装）"
    fi
  fi
fi

# ---------------------------------------------------------------------------
# 5. git diff --check
# ---------------------------------------------------------------------------
echo "==> [5/5] git diff --check"
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  if git diff --check && git diff --cached --check; then
    pass "git diff --check 通过"
  else
    fail "git diff --check 发现空白错误"
  fi
else
  warn "不在 Git 仓库内，跳过 git diff --check"
fi

echo
if [ "$FAIL" -ne 0 ]; then
  echo "!! 静态检查未通过（见上方 FAIL）" >&2
  exit 1
fi
echo "==> 静态检查全部通过"
