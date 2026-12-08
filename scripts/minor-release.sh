#!/usr/bin/env bash
# auto-release.yml 的 minor 轨「提交 → 建发版 PR → 自动合并 → 打 tag」阶段（#569）。
#
# 用法：
#   scripts/minor-release.sh 0.5.0
#
# 前置：工作区已完成版本 bump（shard.yml、src/version.cr）与 CHANGELOG 转正，
# 由调用方（workflow 步骤）保证；本脚本只负责把这三处落到发版 PR 并打 tag。
#
# 设计要点（对应 #569 的三条建议）：
#   ① 建 PR 前显式检查仓库的 Workflow 权限，「Allow GitHub Actions to create and
#      approve pull requests」未开启时立刻给出可操作提示，而不是让 `gh pr create`
#      静默失败、再由 `gh pr view` 报「no pull requests found for branch」误导定位。
#   ② 重跑幂等：发版 PR 已存在（OPEN/MERGED）时不再 commit/push，直接从合并与打
#      tag 续做；远端分支已含同样内容时复用，避免 non-fast-forward。tag 已存在时
#      整段跳过（不再重复 dispatch release.yml）。
#   ③ `gh pr create` 的 stderr 原样打出，不再 2>/dev/null 吞掉。
#
# 环境变量：
#   GH_TOKEN                          gh 鉴权（workflow 注入 GITHUB_TOKEN）
#   MINOR_RELEASE_POLL_ATTEMPTS       合并轮询次数，默认 60
#   MINOR_RELEASE_POLL_INTERVAL       轮询间隔秒，默认 30
#   GITHUB_OUTPUT                     GitHub Actions 输出文件（本地运行时可不设）

set -euo pipefail

NEXT="${1:-}"
if [ -z "$NEXT" ] || ! [[ "$NEXT" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "用法: $0 <X.Y.Z>" >&2
  exit 2
fi

BRANCH="chore/release-v$NEXT"
TAG="v$NEXT"
POLL_ATTEMPTS="${MINOR_RELEASE_POLL_ATTEMPTS:-60}"
POLL_INTERVAL="${MINOR_RELEASE_POLL_INTERVAL:-30}"

log() { printf '==> %s\n' "$*"; }
note() { printf '::notice::%s\n' "$*"; }
warn() { printf '::warning::%s\n' "$*"; }
fail() {
  printf '::error::%s\n' "$*" >&2
  exit 1
}

# GitHub Actions 输出可在本地运行时缺省。
emit_output() {
  [ -n "${GITHUB_OUTPUT:-}" ] || return 0
  printf '%s=%s\n' "$1" "$2" >>"$GITHUB_OUTPUT"
}

repo_slug() {
  gh repo view --json nameWithOwner --jq '.nameWithOwner' 2>/dev/null || echo "<owner>/<repo>"
}

# ── ① 权限前置检查 ─────────────────────────────────────────
# GET /repos/{owner}/{repo}/actions/permissions/workflow 的
# can_approve_pull_request_reviews 就是仓库设置里「Allow GitHub Actions to
# create and approve pull requests」的取值。读不到即 fail-closed：无权限时不
# 猜、不放行，直接给出可操作提示。
preflight_permissions() {
  local perms
  if ! perms=$(gh api "repos/{owner}/{repo}/actions/permissions/workflow" \
    --jq '.can_approve_pull_request_reviews' 2>&1); then
    fail "无法读取仓库的 Actions workflow 权限（gh api 返回：${perms//$'\n'/ }）；发版前置校验失败，未做任何改动。"
  fi
  if [ "$perms" != "true" ]; then
    local slug
    slug=$(repo_slug)
    fail "仓库未开启「Allow GitHub Actions to create and approve pull requests」，
GITHUB_TOKEN 因此建不出发版 PR（#569 第一次失败的根因）。
可操作：打开 https://github.com/${slug}/settings/actions →
Workflow permissions → 勾选「Allow GitHub Actions to create and approve pull requests」，
然后重跑本 workflow。"
  fi
}

# ── ② 发版 PR 现状 ─────────────────────────────────────────
# 输出 "number<TAB>state<TAB>url"；无 PR 时输出空串。
lookup_pr() {
  gh pr list --head "$BRANCH" --state all --limit 20 \
    --json number,state,url,createdAt \
    --jq 'sort_by(.createdAt) | (last // empty) | "\(.number)\t\(.state)\t\(.url)"' 2>/dev/null || true
}

pr_field() {
  printf '%s' "$1" | cut -f"$2"
}

# ── ③ 提交并推送分支（幂等） ────────────────────────────────
commit_and_push() {
  git add shard.yml src/version.cr CHANGELOG.md
  local desired_tree
  desired_tree=$(git write-tree)

  if git fetch --quiet origin "+refs/heads/${BRANCH}:refs/remotes/origin/${BRANCH}" 2>/dev/null; then
    local remote_tree
    remote_tree=$(git rev-parse "refs/remotes/origin/${BRANCH}^{tree}")
    if [ "$remote_tree" = "$desired_tree" ]; then
      log "远端分支 ${BRANCH} 已含本次 bump 内容，复用该分支（重跑续做，不重复提交）"
      git checkout -B "$BRANCH" "refs/remotes/origin/${BRANCH}"
      return 0
    fi
    fail "远端分支 ${BRANCH} 已存在，但内容与本次 bump 不同（上次可能用了别的版本号或日期）。
可操作：git push origin --delete ${BRANCH} 后重跑，或手工完成该次发版。为遵守「不 force-push」，本脚本不覆盖它。"
  fi

  git commit -m "chore(release): ${TAG}"
  git checkout -b "$BRANCH"
  git push origin "$BRANCH"
}

# ── ④ 建 PR（stderr 可见） ─────────────────────────────────
create_pr() {
  local out
  if out=$(gh pr create \
    --head "$BRANCH" \
    --base main \
    --title "chore(release): ${TAG}" \
    --body "chore(release): ${TAG}" 2>&1); then
    printf '%s\n' "$out"
    return 0
  fi
  printf '::error::gh pr create 失败（未再吞掉 stderr）：\n%s\n' "$out" >&2
  case "$out" in
    *"create and approve pull requests"* | *"not permitted"* | *"Resource not accessible"*)
      fail "GITHUB_TOKEN 没有建 PR 的权限。可操作：仓库 Settings → Actions → Workflow permissions
勾选「Allow GitHub Actions to create and approve pull requests」后重跑。" ;;
  esac
  fail "发版 PR 创建失败，见上方 gh 输出；分支 ${BRANCH} 已推送，修复后可重跑本 job 续做。"
}

# ── ⑤ 等待合并 ─────────────────────────────────────────────
wait_for_merge() {
  local number="$1" i state merge_commit
  merge_commit=""
  for i in $(seq 1 "$POLL_ATTEMPTS"); do
    state=$(gh pr view "$number" --json state --jq '.state' 2>/dev/null || echo "UNKNOWN")
    case "$state" in
      MERGED)
        merge_commit=$(gh pr view "$number" --json mergeCommit --jq '.mergeCommit.oid')
        break
        ;;
      CLOSED)
        fail "发版 PR #${number} 未合并即被关闭；请人工确认后重跑。"
        ;;
    esac
    log "等待发版 PR #${number} 合并（第 ${i}/${POLL_ATTEMPTS} 次，state=${state}）"
    sleep "$POLL_INTERVAL"
  done
  if [ -z "$merge_commit" ]; then
    fail "等待发版 PR #${number} 合并超时（${POLL_ATTEMPTS} 次 × ${POLL_INTERVAL}s）。PR 仍在，重跑本 job 会从轮询续做。"
  fi
  printf '%s\n' "$merge_commit"
}

# ── 主流程 ─────────────────────────────────────────────────
if git rev-parse -q --verify "refs/tags/${TAG}" >/dev/null; then
  note "tag ${TAG} 已存在，本次发版已完成（重跑幂等），跳过提交/建 PR/打 tag 与 release.yml dispatch。"
  emit_output skip_dispatch true
  exit 0
fi

preflight_permissions

pr_line=$(lookup_pr)
merge_commit=""

if [ -n "$pr_line" ]; then
  pr_number=$(pr_field "$pr_line" 1)
  pr_state=$(pr_field "$pr_line" 2)
  pr_url=$(pr_field "$pr_line" 3)
  case "$pr_state" in
    MERGED)
      log "发版 PR #${pr_number} 已合并（${pr_url}），跳过提交，直接打 tag"
      merge_commit=$(gh pr view "$pr_number" --json mergeCommit --jq '.mergeCommit.oid')
      ;;
    OPEN)
      log "发版 PR #${pr_number} 已存在（${pr_url}），跳过提交，确保 auto-merge 后轮询"
      gh pr merge --auto --squash "$pr_number"
      merge_commit=$(wait_for_merge "$pr_number")
      ;;
    *)
      fail "发版 PR #${pr_number} 处于 ${pr_state} 状态，无法续做。
可操作：确认后 git push origin --delete ${BRANCH} 并删除该 PR，再重跑本 job。"
      ;;
  esac
else
  commit_and_push
  create_pr
  pr_url=$(gh pr view "$BRANCH" --json url --jq '.url')
  log "发版 PR: ${pr_url}"
  if ! gh pr edit "$pr_url" --add-label "release" 2>/dev/null; then
    warn "未能给 PR 加 release 标签（标签可能不存在），PR 已正常创建"
  fi
  pr_number=$(gh pr view "$pr_url" --json number --jq '.number')
  gh pr merge --auto --squash "$pr_number"
  log "已开启 auto-merge，开始轮询"
  merge_commit=$(wait_for_merge "$pr_number")
fi

[ -n "$merge_commit" ] || fail "未能取得发版 PR 的 merge commit"

log "PR merged: ${merge_commit}"

# ── ⑥ 打 tag（幂等） ───────────────────────────────────────
if git rev-parse -q --verify "refs/tags/${TAG}" >/dev/null; then
  note "tag ${TAG} 已存在，跳过打 tag"
  emit_output skip_dispatch true
  exit 0
fi

git fetch origin main
git tag -a "$TAG" -m "$TAG" "$merge_commit"
git push origin "$TAG"
log "已推送 tag ${TAG}（指向 ${merge_commit}），release.yml 将构建三平台资产"
emit_output skip_dispatch false
