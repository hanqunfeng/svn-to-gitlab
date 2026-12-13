# shellcheck shell=bash
# fetch：目录缺失 → clone；存在 → git svn fetch + ff merge。
# 只通过 state 与磁盘仓库通信，可重复执行。

if [ -z "${SVN2GIT_ROOT:-}" ]; then
  SVN2GIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi
# shellcheck disable=SC1091
. "$SVN2GIT_ROOT/lib/git.sh"

resolve_authors_file() {
  local f
  f="$(cfg AUTHORS_FILE "")"
  [ -n "$f" ] || return 0
  case "$f" in
    /*) printf '%s' "$f" ;;
    *)  printf '%s/%s' "$SVN2GIT_ROOT" "${f#./}" ;;
  esac
}

# 主分支改名（幂等，仅在 MAIN_BRANCH != master 且 master 存在时）
maybe_rename_branch() { # DIR
  local dir="$1" branch
  branch="$(cfg MAIN_BRANCH "master")"
  [ "$branch" != "master" ] || return 0
  git -C "$dir" show-ref --verify --quiet refs/heads/master || return 0
  git -C "$dir" branch -m master "$branch"
}

step_one() {
  local name="$PROJECT" url="$SVN_URL" dir
  local start end rev_mode authors logwin start_opt have t0 t1

  dir="$(project_dir_or_die "$name")" || return 1

  start="$(state_get "$name" start_rev)"
  end="$(state_get "$name" end_rev)"
  if [ -z "$start" ] || [ -z "$end" ]; then
    log_error "$name: 缺少计划（start_rev/end_rev），请先跑 check"
    return 1
  fi
  rev_mode="$(state_get "$name" rev_mode)"
  authors="$(resolve_authors_file)"
  logwin="$(cfg SVN_LOG_WINDOW_SIZE "1000")"
  t0="$(date +%s)"

  if [ "${FORCE_RECLONE:-0}" = "1" ] && [ -e "$dir" ]; then
    if [ "${ASSUME_YES:-0}" != "1" ]; then
      log_error "$name: --force-reclone 会删除 ${dir}，需要同时加 --yes"
      return 1
    fi
    log_warn "$name: 删除旧仓库 $dir"
    rm -rf "$dir"
  fi

  if [ ! -e "$dir" ]; then
    if [ "$rev_mode" = "all" ]; then
      start_opt=""
    else
      start_opt="$start"
    fi
    log_info "$name: clone ${url}（起始 ${start_opt:-HEAD}，模式 ${rev_mode:-all}）"
    if ! git_clone "$url" "$dir" "$start_opt" "$authors" "$logwin"; then
      log_error "$name: git svn clone 失败"
      return 1
    fi
  else
    if ! git_is_repo "$dir"; then
      log_error "$name: $dir 已存在但不是 git 仓库；请加 --force-reclone --yes 重建，或先 clean"
      return 1
    fi
    have="$(git_svn_url "$dir")"
    if [ -z "$have" ]; then
      log_error "$name: $dir 是 git 仓库但不是 git-svn 仓库；请加 --force-reclone --yes 重建"
      return 1
    fi
    if [ "$have" != "$url" ]; then
      log_error "$name: 同名不同源 —— 本地 [$have]，清单 [$url]；确认后用 --force-reclone"
      return 1
    fi
    log_info "$name: 续拉 $url"
    if ! git_fetch "$dir" "$logwin"; then
      log_error "$name: git svn fetch 失败"
      return 1
    fi
    if ! git_ff_merge "$dir"; then
      log_error "$name: git merge --ff-only refs/remotes/git-svn 失败（工作区不干净或分支已分叉）"
      return 1
    fi
  fi

  maybe_rename_branch "$dir" || { log_error "$name: 主分支改名失败"; return 1; }

  if ! git_first_last_svn_rev "$dir"; then
    log_error "$name: 无法从提交历史解析 git-svn-id"
    return 1
  fi
  if [ -z "$GIT_LAST_REV" ]; then
    log_error "$name: 末提交缺少 git-svn-id（不是 git-svn 生成的历史？）"
    return 1
  fi

  t1="$(date +%s)"
  state_set "$name" fetched_start_rev "$GIT_FIRST_REV"
  state_set "$name" fetched_end_rev "$GIT_LAST_REV"
  state_set "$name" commits "$(git_count "$dir")"
  state_set "$name" head_sha "$(git_head_sha "$dir")"
  state_set "$name" fetch_seconds "$((t1 - t0))"

  if [ "$rev_mode" != "all" ] && [ "$GIT_FIRST_REV" != "$start" ]; then
    state_set "$name" warn "start_rev_mismatch"
    log_warn "$name: 实际首提交 r$GIT_FIRST_REV != 计划起始 r${start}（复用了旧仓库？）"
  else
    state_set "$name" warn ""
  fi

  log_info "$name: 完成，$(state_get "$name" commits) 个提交，r$GIT_FIRST_REV..r${GIT_LAST_REV}，耗时 $((t1 - t0))s"
  return 0
}

step_main() {
  run_step fetch
}
