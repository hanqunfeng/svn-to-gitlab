# shellcheck shell=bash
# ============================================================================
# push —— 可选创建 GitLab 项目，推送主分支，413 时回退 SSH，并做推送后 SHA 校验。
#
# 职责：
#   要求 verify_status=ok；有 token 时用 API ensure 远端仓，再 git push。
#   HTTPS 遇 413/RPC failed 可自动改走 SSH。推送成功后写 pushed_sha / gitlab_url。
#
# 输入产物 / 依赖：
#   - $PROJECTS_DIR/<项目>/ ……………本地 git-svn 仓库（必需）
#   - $STATE_DIR/<项目>.meta ……………需要 verify_status=ok
#   - GitLab API（可选）………………GITLAB_TOKEN + GITLAB_CREATE_PROJECT 时建仓/查仓
#   - SSH 公钥或 HTTPS token ………推送认证（协议由 GITLAB_PUSH_PROTOCOL 决定）
#
# 输出产物：
#   - GitLab 远端仓库 …………………可能新建；分支指向与本地 HEAD 相同的 SHA
#   - 本地 origin remote ……………由 git_ensure_remote 重写为本次推送 URL
#   - $STATE_DIR/<项目>.meta ……………更新：
#       pushed_sha, gitlab_url, push_transport, push_seconds；
#       run_one 写入 push_status / push_error
#   - $LOG_DIR/<项目>-push.log ………单项目日志
#   - $STATE_DIR/.last_run ……………本步失败项目数
#
# 重跑说明：
#   - 默认可重复执行：远端已同步（快进/已是同一 SHA）视为成功。
#   - 不需要清理本地产物；远端历史冲突时默认失败，确认可覆盖后再设
#     PUSH_FORCE=true（强推，慎用）。
#   - 不要为了「重推」删本地仓库；只重跑 push 即可。
#   - --dry-run：不建仓、不推送、不改 state。
#
# 依赖步骤：verify（verify_status=ok）
# 网络：写 GitLab（API + git push）
# ============================================================================

if [ -z "${SVN2GIT_ROOT:-}" ]; then
  SVN2GIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi
# shellcheck disable=SC1091
. "$SVN2GIT_ROOT/lib/git.sh"
# shellcheck disable=SC1091
. "$SVN2GIT_ROOT/lib/gitlab.sh"

# HTTPS 推送时用 credential.helper 提供 token，不写进 URL 或 .git/config。
# token 经环境变量传给 helper，避免出现在 argv（ps -ef 可见）。
push_opts_init() { # TRANSPORT
  local token
  GIT_PUSH_OPTS=()
  [ "$1" = "https" ] || return 0
  token="$(cfg GITLAB_TOKEN "")"
  [ -n "$token" ] || return 0
  GITLAB_TOKEN="$token"
  export GITLAB_TOKEN
  GIT_PUSH_OPTS=(-c 'credential.helper=!f() { echo username=oauth2; echo password=$GITLAB_TOKEN; }; f')
}

# 配置 origin 并推送一次；结果写入 PUSH_OUT / PUSH_RC（始终 return 0，由调用方判 rc）。
# MODE=layout 时推送 --all + --tags；否则只推 BRANCH。
push_once() { # DIR BRANCH URL TRANSPORT FORCE [MODE]
  local dir="$1" branch="$2" url="$3" transport="$4" force="$5" mode="${6:-trunk}"
  push_opts_init "$transport"
  git_ensure_remote "$dir" "$url" || { PUSH_OUT="git remote 配置失败"; PUSH_RC=1; return 0; }
  if [ "$mode" = "layout" ]; then
    if [ "$force" = "1" ]; then
      PUSH_OUT="$(git_push_all "$dir" 1 2>&1)"; PUSH_RC=$?
    else
      PUSH_OUT="$(git_push_all "$dir" 0 2>&1)"; PUSH_RC=$?
    fi
  elif [ "$force" = "1" ]; then
    PUSH_OUT="$(git_push_branch "$dir" "$branch" --force 2>&1)"; PUSH_RC=$?
  else
    PUSH_OUT="$(git_push_branch "$dir" "$branch" 2>&1)"; PUSH_RC=$?
  fi
  return 0
}

# 单项目推送入口。
step_one() {
  local name="$PROJECT" dir="$PROJECTS_DIR/$PROJECT" branch transport url
  local force t0 t1 remote_sha gl_sha vs migrate_mode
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

  migrate_mode="$(state_get "$name" migrate_mode)"
  [ -n "$migrate_mode" ] || migrate_mode="trunk"
  is_layout_mode && migrate_mode="layout"

  branch="$(cfg MAIN_BRANCH "master")"
  transport="$(cfg GITLAB_PUSH_PROTOCOL "ssh")"
  [ "$transport" = "https" ] || transport="ssh"

  # 有 token 且允许建仓时，优先用 API 返回的权威 URL
  if [ "$(cfg GITLAB_CREATE_PROJECT "true")" = "true" ] && [ -n "$(cfg GITLAB_TOKEN "")" ]; then
    if ! gitlab_ensure_project "$name"; then
      log_error "$name: 创建/查询 GitLab 项目失败"
      return 1
    fi
    [ "$GL_CREATED" = "1" ] && log_info "$name: 已创建 GitLab 项目 $GL_WEB_URL"
    if [ "$transport" = "https" ]; then
      url="$GL_HTTP_URL"
    else
      url="$GL_SSH_URL"
    fi
  else
    url="$(push_url_for "$name")"
  fi
  [ -n "$url" ] || { log_error "$name: 推送地址为空（检查 URL 模板与 API 响应）"; return 1; }

  # https 推送必须有 token；否则 git 只会给出含糊的认证失败（file:// 模板不受影响）
  if [ "$transport" = "https" ] && [ -z "$(cfg GITLAB_TOKEN "")" ]; then
    case "$url" in
      https://*)
        log_error "$name: https 推送需要 GITLAB_TOKEN（scope: api + write_repository），或改 GITLAB_PUSH_PROTOCOL=ssh"
        return 1
        ;;
    esac
  fi

  [ "$(cfg PUSH_FORCE "false")" = "true" ] && force="1" || force="0"
  t0="$(date +%s)"

  if [ "$migrate_mode" = "layout" ]; then
    log_info "$name: 推送全部 branches+tags → ${url}（${transport}）"
  else
    log_info "$name: 推送 → ${url}（${transport}）"
  fi
  push_once "$dir" "$branch" "$url" "$transport" "$force" "$migrate_mode"
  printf '%s\n' "$PUSH_OUT" | redact

  # HTTPS 413 / RPC failed → 自动改走 SSH 再试一次
  if [ "$PUSH_RC" -ne 0 ] && [ "$transport" = "https" ] \
     && [ "$(cfg PUSH_413_FALLBACK_SSH "true")" = "true" ] \
     && push_error_is_413 "$PUSH_OUT"; then
    log_warn "$name: HTTPS 推送失败（413/RPC），改用 SSH 重试"
    # 回退优先用 API 返回的权威 ssh 地址，其次才是模板
    if [ -n "${GL_SSH_URL:-}" ]; then
      url="$GL_SSH_URL"
    else
      url="$(gitlab_url_ssh "$name")"
    fi
    push_once "$dir" "$branch" "$url" "ssh" "$force" "$migrate_mode"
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
  # layout 的 --all 不一定更新 origin/<branch> 跟踪引用；退回本地 HEAD
  if [ -z "$remote_sha" ]; then
    remote_sha="$(git_head_sha "$dir")"
  fi
  if [ -z "$remote_sha" ] || [ "$remote_sha" != "$(git_head_sha "$dir")" ]; then
    log_error "$name: 推送后远端 SHA 与本地不一致（远端 ${remote_sha:-空}）"
    return 1
  fi

  # 有 API 时交叉校验 GitLab 记录的分支头
  if [ -n "$(cfg GITLAB_TOKEN "")" ]; then
    gl_sha="$(gitlab_branch_sha "$name" "$branch" 2>/dev/null || true)"
    if [ -n "$gl_sha" ] && [ "$gl_sha" != "$remote_sha" ]; then
      log_error "$name: GitLab API 记录的分支头 $gl_sha 与推送结果 $remote_sha 不一致"
      return 1
    fi
  fi

  t1="$(date +%s)"
  state_set "$name" pushed_sha "$remote_sha"
  # 优先记录 GitLab 的 web_url（API 有返回时），报告里给人点开用
  state_set "$name" gitlab_url "${GL_WEB_URL:-$url}"
  state_set "$name" push_transport "$transport"
  state_set "$name" push_seconds "$((t1 - t0))"
  log_info "$name: 推送完成 ${remote_sha:0:8}（${transport}，$((t1 - t0))s）"
  return 0
}

step_main() {
  run_step push
}
