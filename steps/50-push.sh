# shellcheck shell=bash
# push：建远端（后续 Task 9 接入 GitLab API）、推送、413 回退、推送后校验。
# 前置：verify_status=ok。

if [ -z "${SVN2GIT_ROOT:-}" ]; then
  SVN2GIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi
# shellcheck disable=SC1091
. "$SVN2GIT_ROOT/lib/git.sh"
# shellcheck disable=SC1091
. "$SVN2GIT_ROOT/lib/gitlab.sh"

# HTTPS 推送时用 credential.helper 提供 token，不写进 URL 或 .git/config
push_opts_init() { # TRANSPORT
  local token
  GIT_PUSH_OPTS=()
  [ "$1" = "https" ] || return 0
  token="$(cfg GITLAB_TOKEN "")"
  [ -n "$token" ] || return 0
  GIT_PUSH_OPTS=(-c "credential.helper=!f() { echo username=oauth2; echo password=$token; }; f")
}

push_once() { # DIR BRANCH URL TRANSPORT FORCE
  local dir="$1" branch="$2" url="$3" transport="$4" force="$5"
  push_opts_init "$transport"
  git_ensure_remote "$dir" "$url" || { PUSH_OUT="git remote 配置失败"; PUSH_RC=1; return 0; }
  if [ "$force" = "1" ]; then
    PUSH_OUT="$(git_push_branch "$dir" "$branch" --force 2>&1)"; PUSH_RC=$?
  else
    PUSH_OUT="$(git_push_branch "$dir" "$branch" 2>&1)"; PUSH_RC=$?
  fi
  return 0
}

step_one() {
  local name="$PROJECT" dir="$PROJECTS_DIR/$PROJECT" branch transport url
  local force t0 t1 remote_sha vs
  PUSH_OUT=""
  PUSH_RC=0

  vs="$(state_get "$name" verify_status)"
  if [ "$vs" != "ok" ]; then
    log_error "$name: verify 未通过（verify_status=${vs:-空}），请先跑 verify"
    return 1
  fi
  if ! git_is_repo "$dir"; then
    log_error "$name: 本地没有 git 仓库，请先跑 fetch"
    return 1
  fi

  branch="$(cfg MAIN_BRANCH "master")"
  transport="$(cfg GITLAB_PUSH_PROTOCOL "ssh")"
  [ "$transport" = "https" ] || transport="ssh"
  url="$(push_url_for "$name")"
  [ "$(cfg PUSH_FORCE "false")" = "true" ] && force="1" || force="0"
  t0="$(date +%s)"

  log_info "$name: 推送 → $url（$transport）"
  push_once "$dir" "$branch" "$url" "$transport" "$force"
  printf '%s\n' "$PUSH_OUT" | redact

  if [ "$PUSH_RC" -ne 0 ] && [ "$transport" = "https" ] \
     && [ "$(cfg PUSH_413_FALLBACK_SSH "true")" = "true" ] \
     && push_error_is_413 "$PUSH_OUT"; then
    log_warn "$name: HTTPS 推送失败（413/RPC），改用 SSH 重试"
    url="$(gitlab_url_ssh "$name")"
    push_once "$dir" "$branch" "$url" "ssh" "$force"
    printf '%s\n' "$PUSH_OUT" | redact
    [ "$PUSH_RC" -eq 0 ] && transport="ssh-fallback"
  fi

  if [ "$PUSH_RC" -ne 0 ]; then
    if printf '%s' "$PUSH_OUT" | grep -qiE 'non-fast-forward|fetch first|Updates were rejected'; then
      log_error "$name: 远端已有不同历史（非快进）；确认后可设 PUSH_FORCE=true 强制推送"
    else
      log_error "$name: git push 失败"
    fi
    return 1
  fi

  remote_sha="$(git_remote_sha "$dir" "$branch")"
  if [ -z "$remote_sha" ] || [ "$remote_sha" != "$(git_head_sha "$dir")" ]; then
    log_error "$name: 推送后远端 SHA 与本地不一致（远端 ${remote_sha:-空}）"
    return 1
  fi

  t1="$(date +%s)"
  state_set "$name" pushed_sha "$remote_sha"
  state_set "$name" gitlab_url "$url"
  state_set "$name" push_transport "$transport"
  state_set "$name" push_seconds "$((t1 - t0))"
  log_info "$name: 推送完成 ${remote_sha:0:8}（$transport，$((t1 - t0))s）"
  return 0
}

step_main() {
  run_step push
  return 0
}
