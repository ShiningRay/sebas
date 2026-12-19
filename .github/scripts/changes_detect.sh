#!/usr/bin/env bash
# CI changes 任务的 build-relevant 判定（#310）。
# 环境输入（ci.yml 注入）：EVENT_NAME、EVENT_BEFORE、EVENT_AFTER、PR_BASE_SHA。
# 输出（写入 $GITHUB_OUTPUT；本地调试未设该变量时落临时文件并打印）：
#   code             —— PR 级整体 diff 是否含 build-relevant 路径：
#                       pull_request 用 base...head 三点；push 用 before..after 两点
#                       （三点会让强推回退的 merge-base 落在旧提交上误报「无改动」）。
#   code_incremental —— 本次 push 粒度（before..after 两点）是否含 build-relevant
#                       路径。基线不可用一律 fail-open 置 true 跑全量：
#                       PR opened 首推无 before、强推回退、对象不可达；
#                       workflow_dispatch 直接 true。changelog/docs-only 的增量
#                       push 据此跳过 spec×3+ameba（#310），必检由 job 内
#                       Skip 步占位置绿，分支保护不阻塞也不伪造。
#   e2e              —— 顶层 e2e/ 是否被改动（M6.9-WP2 #534）：只驱动 e2e
#                       static job，不影响 code，所以纯 e2e 改动不跑 spec 矩阵。
set -euo pipefail

if [ -z "${GITHUB_OUTPUT:-}" ]; then
  GITHUB_OUTPUT="$(mktemp)"
  trap 'rm -f "$GITHUB_OUTPUT"' EXIT
fi

# 影响编译、测试或 CI 行为的路径。docs/、*.md、LICENSE 与 examples/ 下的
# 插件示例都不参与构建，纯文档改动会跳过门禁。
build_relevant='^(src/|spec/|\.github/|shard\.yml|shard\.lock|Makefile|\.ameba\.yml|\.editorconfig|\.gitattributes|\.gitignore)'

# 手动触发一律跑完整门禁。
if [ "$EVENT_NAME" = "workflow_dispatch" ]; then
  printf 'code=true\ncode_incremental=true\ne2e=true\n' >> "$GITHUB_OUTPUT"
  exit 0
fi

# PR 级整体 diff 的基线。
pr_base=""
pr_level_args=()
if [ "$EVENT_NAME" = "pull_request" ]; then
  pr_base="$PR_BASE_SHA"
  pr_level_args=("${pr_base}...${EVENT_AFTER}")
elif [ "$EVENT_NAME" = "push" ]; then
  # 新建分支/强推时 before 为全 0，没有可比较的基线。
  case "$EVENT_BEFORE" in
    0000000000000000000000000000000000000000) pr_base="" ;;
    *) pr_base="$EVENT_BEFORE" ;;
  esac
  if [ -z "$pr_base" ] || ! git cat-file -e "${pr_base}^{commit}" 2>/dev/null; then
    printf 'code=true\ncode_incremental=true\ne2e=true\n' >> "$GITHUB_OUTPUT"
    echo "No usable diff base ($pr_base); running the full gate."
    exit 0
  fi
  pr_level_args=("$pr_base" "$EVENT_AFTER")
fi

if [ -z "$pr_base" ] || ! git cat-file -e "${pr_base}^{commit}" 2>/dev/null; then
  printf 'code=true\ncode_incremental=true\ne2e=true\n' >> "$GITHUB_OUTPUT"
  echo "No usable diff base ($pr_base); running the full gate."
  exit 0
fi

# -z 关闭路径引号转义：中文/空格文件名默认会被 quotePath 转义成带引号的
# 转义串，锚定正则就匹配不上。--no-renames 让改名同时报告旧、新两个路径，
# src/ 被搬走或移出时也不会漏判。
changed=$(git diff --name-only -z --no-renames "${pr_level_args[@]}" | tr '\0' '\n')

# 用 here-string 而非管道：`printf | grep -q` 在 pipefail 下，grep 提前
# 退出会让 printf 收到 SIGPIPE，整条管道返回 141，反而把「命中」判成未命中。
if grep -qE "$build_relevant" <<< "$changed"; then
  code=true
else
  code=false
fi

# 增量判定（#310）：只看本次 push 带来的两点 diff。
incremental=true
if [ "$EVENT_NAME" = "pull_request" ]; then
  incremental_base=""
  case "$EVENT_BEFORE" in
    ""|0000000000000000000000000000000000000000) incremental_base="" ;;
    *) incremental_base="$EVENT_BEFORE" ;;
  esac
  if [ -z "$incremental_base" ]; then
    echo "No incremental base (first push); fail-open full gate."
  elif ! git cat-file -e "${incremental_base}^{commit}" 2>/dev/null; then
    echo "Incremental base unreachable ($incremental_base); fail-open full gate."
  else
    incremental_changed=$(git diff --name-only -z --no-renames "$incremental_base" "$EVENT_AFTER" | tr '\0' '\n')
    if grep -qE "$build_relevant" <<< "$incremental_changed"; then
      incremental=true
    else
      incremental=false
    fi
  fi
else
  # push 事件的 code 本就是两点 push 粒度，增量与整体同源。
  incremental="$code"
fi

# 顶层 e2e 执行面的静态检查（M6.9-WP2 #534）：只驱动 e2e static job，
# 不参与 spec/ameba 的 code 判定——e2e/ 改动不触发三平台 spec 矩阵。
# 覆盖面必须包含「检查器自己」与「它依赖的接线」：只认 ^e2e/ 时，改
# tools/tests/e2e/、Makefile 的 e2e 目标或本脚本都不会跑那套检查（核验方实测指出）。
# spec/ 也在内（#855）：hermetic 四组断言的检查对象是 spec/**/*.cr，此前
# 只在 e2e/ 变更时跑，spec 里新增违规 URL 会静默进 main（e2e 域仅 Makefile
# 入口，CI 不跑）。
e2e_relevant='^(spec/|e2e/|tools/tests/e2e/|Makefile$|\.github/scripts/changes_detect\.sh$|\.github/workflows/ci\.yml$)'
if grep -qE "$e2e_relevant" <<< "$changed"; then
  e2e=true
else
  e2e=false
fi

printf 'code=%s\ncode_incremental=%s\ne2e=%s\n' "$code" "$incremental" "$e2e" >> "$GITHUB_OUTPUT"
echo "Changed files (PR-level):" && printf '%s\n' "$changed"
