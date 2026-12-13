# shellcheck shell=bash
# ============================================================================
# fetch —— 目录缺失则 git svn clone；已存在则 git svn fetch + ff-only merge。
#
# 职责：
#   按 check 产出的 start_rev/end_rev/rev_mode 把 SVN trunk 拉成本地 git-svn 仓库，
#   并回写实际导入区间、提交数、HEAD SHA。可中断后续拉。
#
# 输入产物 / 依赖：
#   - $STATE_DIR/<项目>.meta ……………需要 start_rev、end_rev；读取 rev_mode
#   - AUTHORS_FILE（可选）……………传给 git svn --authors-file
#   - $PROJECTS_DIR/<项目>/ ……………已有仓库时走续拉；URL 必须与清单一致
#   - SVN 凭证缓存 / SVN_CONFIG_DIR …git-svn 认证（check 阶段通常已预热）
#
# 输出产物：
#   - $PROJECTS_DIR/<项目>/ ……………完整 git-svn 工作树（主产物，体积最大）
#   - $STATE_DIR/<项目>.meta ……………更新：
#       fetched_start_rev, fetched_end_rev, commits, head_sha,
#       fetch_seconds, warn；以及 run_one 写入的 fetch_status / fetch_error
#   - $LOG_DIR/<项目>-fetch.log ………单项目日志
#   - $STATE_DIR/.last_run ……………本步失败项目数
#
# 重跑说明：
#   - 默认可重复执行：仓库已在则 fetch + ff merge，不会删目录。
#   - 强制重建：--force-reclone --yes（会 rm -rf 本地仓库后重新 clone）。
#   - 一般不必手工清理；若仓库损坏/同名不同源，用 clean --project X --yes
#     或 --force-reclone --yes，不要只删 .meta（会丢进度记忆但目录仍在）。
#   - 续拉不会自动缩短区间；计划变了（--refresh-plan）后若首提交对不上，
#     state.warn=start_rev_mismatch，需要重建才与新计划对齐。
#   - --dry-run：不 clone、不 fetch、不改 state。
#
# 依赖步骤：check（有 start_rev/end_rev）；建议先跑 authors（若启用 AUTHORS_FILE）
# 网络：读 SVN（git-svn）
# ============================================================================

if [ -z "${SVN2GIT_ROOT:-}" ]; then
  SVN2GIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi
# shellcheck disable=SC1091
. "$SVN2GIT_ROOT/lib/git.sh"

# 解析 AUTHORS_FILE 绝对路径；未配置则输出空。
resolve_authors_file() {
  local f
  f="$(cfg AUTHORS_FILE "")"
  [ -n "$f" ] || return 0
  case "$f" in
    /*) printf '%s' "$f" ;;
    *)  printf '%s/%s' "$SVN2GIT_ROOT" "${f#./}" ;;
  esac
}

# 主分支改名（幂等）：仅当 MAIN_BRANCH != master 且本地仍有 master 时执行。
maybe_rename_branch() { # DIR
  local dir="$1" branch
  branch="$(cfg MAIN_BRANCH "master")"
  [ "$branch" != "master" ] || return 0
  git -C "$dir" show-ref --verify --quiet refs/heads/master || return 0
  git -C "$dir" branch -m master "$branch"
}

# 单项目拉取入口。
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

  # 强制重建：删掉本地仓库后走 clone 路径
  if [ "${FORCE_RECLONE:-0}" = "1" ] && [ -e "$dir" ]; then
    if [ "${ASSUME_YES:-0}" != "1" ]; then
      log_error "$name: --force-reclone 会删除 ${dir}，需要同时加 --yes"
      return 1
    fi
    log_warn "$name: 删除旧仓库 $dir"
    rm -rf "$dir"
  fi

  if [ ! -e "$dir" ]; then
    # 全量模式不加 -r；limit 模式从 start_rev:HEAD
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
