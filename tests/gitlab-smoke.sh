#!/usr/bin/env bash
# 人工验证：对真实 GitLab 建仓 + 推送 + 查分支。
# 需要可用的 .env（GITLAB_BASE_URL / GITLAB_GROUP / GITLAB_TOKEN），以及能推的 SSH 或 HTTPS。
# 会新建一个临时项目，脚本结束前提示你手工删除。
set -u
. "$(dirname "$0")/helpers.sh"
. "$REPO_ROOT/lib/common.sh"
. "$REPO_ROOT/lib/git.sh"
. "$REPO_ROOT/lib/gitlab.sh"

ENV_FILE="${1:-$REPO_ROOT/.env}"
[ -f "$ENV_FILE" ] || { printf '缺少配置文件: %s\n' "$ENV_FILE" >&2; exit 1; }
load_env "$ENV_FILE"
paths_init

NAME="svn2git-smoke-$(date +%H%M%S)"
TMP="$(tmpdir)"
trap 'rm -rf "$TMP"' EXIT

printf '将创建测试项目: %s/%s\n' "$(cfg GITLAB_GROUP "")" "$NAME"
printf '按 Enter 继续，Ctrl-C 取消: '
read -r _

# 1) 建仓
if ! gitlab_ensure_project "$NAME"; then
  printf '建仓失败，检查 token/分组权限\n' >&2
  exit 1
fi
if [ "$GL_CREATED" = "1" ]; then
  printf '已创建: %s\n' "$GL_WEB_URL"
else
  printf '已存在: %s（继续复用）\n' "$GL_WEB_URL"
fi

# 2) 造一个最小仓库并推送
git init -q "$TMP/repo"
git -C "$TMP/repo" -c user.name=smoke -c user.email=smoke@example.com \
  commit -q --allow-empty -m "smoke test $(date +%Y-%m-%dT%H:%M:%S)"
URL="$(gitlab_url_ssh "$NAME")"
[ "$(cfg GITLAB_PUSH_PROTOCOL "ssh")" = "https" ] && URL="$GL_HTTP_URL"

git_ensure_remote "$TMP/repo" "$URL"
if ! git_push_branch "$TMP/repo" "$(cfg MAIN_BRANCH "master")"; then
  printf '推送失败：检查 SSH Key / token write_repository 权限\n' >&2
  exit 1
fi

# 3) 用 API 查分支
if [ -n "$(cfg GITLAB_TOKEN "")" ]; then
  sha="$(gitlab_branch_sha "$NAME" "$(cfg MAIN_BRANCH "master")")" || {
    printf 'API 查分支失败\n' >&2
    exit 1
  }
  printf 'GitLab 记录的分支头: %s\n' "$sha"
fi

printf '\n冒烟通过。请手工删除测试项目: %s\n' "$GL_WEB_URL"
printf '（或 curl -X DELETE -H "PRIVATE-TOKEN: <token>" %s/api/v4/projects/%s）\n' \
  "$(cfg GITLAB_BASE_URL "")" "$NAME"
