#!/usr/bin/env bash
# 推送当前分支 -> 触发 Build Windows MSI 工作流 -> 等待完成 -> 下载 MSI 到本地
#
# 用法:
#   ./build-msi.sh                 # 用当前分支
#   ./build-msi.sh sync1           # 指定分支
#   OUT_DIR=D:/msi ./build-msi.sh  # 指定下载目录 (默认 ./dist-msi)
#   RETRIES=8 ./build-msi.sh       # 网络差时加大重试次数 (默认 5)

set -euo pipefail

WORKFLOW="build-windows-msi.yml"
ARTIFACT="cc-switch-windows-msi"
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${OUT_DIR:-$REPO_DIR/dist-msi}"
POLL_INTERVAL="${POLL_INTERVAL:-20}"
TIMEOUT_MIN="${TIMEOUT_MIN:-45}"

cd "$REPO_DIR"

log() { printf '\033[36m==>\033[0m %s\n' "$*"; }
die() { printf '\033[31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# 网络抖动重试: 指数退避 (2s,4s,8s...)，stdout 透传给调用方。
# 用法: retry <次数> <命令...>
retry() {
  local max="$1"; shift
  local n=1 delay=2 rc err
  while :; do
    err=$(mktemp)
    rc=0
    "$@" 2>"$err" || rc=$?          # 必须这样取码: if/then 之后的 $? 是 if 自身的状态
    if [ "$rc" -eq 0 ]; then rm -f "$err"; return 0; fi
    if [ "$n" -ge "$max" ]; then
      printf '\033[31m重试 %d 次仍失败:\033[0m %s\n' "$max" "$*" >&2
      cat "$err" >&2; rm -f "$err"
      return "$rc"
    fi
    printf '\033[33m! 第 %d/%d 次失败 (%s), %ds 后重试\033[0m\n' \
      "$n" "$max" "$(head -1 "$err" | cut -c1-100)" "$delay" >&2
    rm -f "$err"
    sleep "$delay"
    n=$((n + 1)); delay=$((delay * 2))
  done
}

RETRIES="${RETRIES:-5}"
ghr() { retry "$RETRIES" gh "$@"; }        # 带重试的 gh
gitr() { retry "$RETRIES" git "$@"; }      # 带重试的 git

# ---------- 0. 前置检查 ----------
command -v gh >/dev/null || die "未安装 GitHub CLI (gh)"
ghr auth status >/dev/null 2>&1 || die "gh 未登录或 token 失效，请先运行: gh auth login"

BRANCH="${1:-$(git rev-parse --abbrev-ref HEAD)}"
[ "$BRANCH" = "HEAD" ] && die "当前处于 detached HEAD，请显式传入分支名"

# 本仓库有多个 remote (origin=fork, upstream)，gh 可能解析到 upstream 导致 404。
# 显式从 origin 的 URL 推导 owner/repo，所有 gh 调用都带 --repo。
REPO="${REPO:-$(git remote get-url origin \
  | sed -E 's#^(https://github\.com/|git@github\.com:)##; s#\.git$##')}"
[[ "$REPO" == */* ]] || die "无法从 origin 推导仓库名，请用 REPO=owner/repo 指定"

log "仓库: $REPO   分支: $BRANCH"

# ---------- 1. 推送 ----------
if [ -n "$(git status --porcelain)" ]; then
  die "工作区有未提交改动，请先 commit 或 stash:
$(git status --short)"
fi

git fetch origin "$BRANCH" --quiet 2>/dev/null || true
LOCAL=$(git rev-parse "$BRANCH")
REMOTE=$(git rev-parse "origin/$BRANCH" 2>/dev/null || echo "")

if [ -z "$REMOTE" ]; then
  log "origin/$BRANCH 不存在，首次推送 ..."
  gitr push -u origin "$BRANCH" || die "推送失败"
elif [ "$LOCAL" = "$REMOTE" ]; then
  log "无新改动 (origin/$BRANCH 已是 ${LOCAL:0:8})，跳过推送"
else
  log "推送 $BRANCH 到 origin (${REMOTE:0:8} -> ${LOCAL:0:8}) ..."
  gitr push -u origin "$BRANCH" || die "推送失败"
fi

# ---------- 2. 触发工作流 ----------
# 记录触发前的最新 run id，用于识别新 run
PREV_RUN=$(ghr run list --repo "$REPO" --workflow "$WORKFLOW" --limit 1 \
             --json databaseId --jq '.[0].databaseId // 0') \
  || die "无法读取 workflow run 列表"

log "触发工作流 $WORKFLOW (ref=$BRANCH) ..."
ghr workflow run "$WORKFLOW" --repo "$REPO" --ref "$BRANCH" || die "触发工作流失败"

# ---------- 3. 等待新 run 出现 ----------
log "等待 run 创建 ..."
RUN_ID=""
for _ in $(seq 1 30); do
  sleep 3
  RUN_ID=$(gh run list --repo "$REPO" --workflow "$WORKFLOW" --branch "$BRANCH" \
             --limit 1 --json databaseId --jq '.[0].databaseId // empty')
  [ -n "$RUN_ID" ] && [ "$RUN_ID" != "$PREV_RUN" ] && break
  RUN_ID=""
done
[ -n "$RUN_ID" ] || die "超时: 未检测到新的 workflow run"

RUN_URL=$(ghr run view "$RUN_ID" --repo "$REPO" --json url --jq .url) \
  || die "无法读取 run 信息"
log "Run #$RUN_ID -> $RUN_URL"

# ---------- 4. 轮询直到完成 ----------
# 轮询期间的网络抖动不致命: 读不到状态就跳过本轮，下次再试。
DEADLINE=$(( $(date +%s) + TIMEOUT_MIN * 60 ))
FAILS=0
while :; do
  if VIEW=$(gh run view "$RUN_ID" --repo "$REPO" --json status,conclusion \
              --jq '"\(.status) \(.conclusion // "-")"' 2>/dev/null); then
    FAILS=0
    read -r STATUS CONCLUSION <<<"$VIEW"
    log "状态: $STATUS / $CONCLUSION"
    [ "$STATUS" = "completed" ] && break
  else
    FAILS=$((FAILS + 1))
    log "查询状态失败 ($FAILS/10)，稍后重试 ..."
    [ "$FAILS" -ge 10 ] && die "连续 10 次无法查询 run 状态: $RUN_URL"
  fi
  [ "$(date +%s)" -gt "$DEADLINE" ] && die "超时 ${TIMEOUT_MIN} 分钟仍未完成: $RUN_URL"
  sleep "$POLL_INTERVAL"
done

if [ "$CONCLUSION" != "success" ]; then
  printf '\033[31m构建失败 (%s)\033[0m\n' "$CONCLUSION" >&2
  gh run view "$RUN_ID" --repo "$REPO" --log-failed 2>/dev/null | tail -60 >&2 || true
  die "详见: $RUN_URL"
fi

# ---------- 5. 下载 artifact ----------
mkdir -p "$OUT_DIR"
log "下载 artifact $ARTIFACT -> $OUT_DIR"
ghr run download "$RUN_ID" --repo "$REPO" --name "$ARTIFACT" --dir "$OUT_DIR" \
  || die "下载 artifact 失败，可手动下载: $RUN_URL"

log "完成，产物:"
find "$OUT_DIR" -name '*.msi' -newermt '-1 day' -print0 2>/dev/null \
  | xargs -0 -r ls -lh \
  || find "$OUT_DIR" -name '*.msi' -exec ls -lh {} +
