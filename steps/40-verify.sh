# shellcheck shell=bash
# ============================================================================
# verify —— 只读校验本地 git-svn 仓库健康度与 revision 区间一致性。
#
# 职责：
#   检查仓库存在、工作区干净、主分支与 git-svn 远端关系、末提交 git-svn-id、
#   计划区间 vs 实际导入区间。区间错乱 → fail；过期/落后/首提交偏差 → warn。
#   不改写提交历史；必要时补写缺失的 fetched_* 字段。
#
# 输入产物 / 依赖：
#   - $PROJECTS_DIR/<项目>/ ……………fetch 产出的本地仓库（必需）
#   - $STATE_DIR/<项目>.meta ……………读取 start_rev/end_rev/rev_mode/svn_changes，
#                                     以及 fetched_start_rev/fetched_end_rev（可缺）
#   - MAIN_BRANCH / VERIFY_FSCK ………配置项
#
# 输出产物：
#   - $STATE_DIR/<项目>.meta ……………更新：
#       commits, head_sha, last_commit_rev, verify_warn；
#       若原先缺少 fetched_*，会从仓库补写；
#       run_one 写入 verify_status / verify_error
#   - $LOG_DIR/<项目>-verify.log ……单项目日志
#   - $STATE_DIR/.last_run ……………本步失败项目数
#   - 不修改 $PROJECTS_DIR 下的 git 对象（只读）
#
# 重跑说明：
#   - 完全幂等，可随时重跑；无需清理任何产物。
#   - 失败后修完仓库/重跑 fetch 再 verify 即可，不必删 state。
#   - --dry-run：不访问仓库、不写 state。
#
# 依赖步骤：fetch（本地仓库存在）
# 网络：无（VERIFY_FSCK 也只读本地）
# ============================================================================

if [ -z "${SVN2GIT_ROOT:-}" ]; then
  SVN2GIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi
# shellcheck disable=SC1091
. "$SVN2GIT_ROOT/lib/git.sh"

# 打错误日志并返回 1（便于 step_one 链式写）。
vlog_fail() { # MESSAGE
  log_error "$1"
  return 1
}

# 单项目校验入口。
step_one() {
  local name="$PROJECT" url="$SVN_URL" dir="$PROJECTS_DIR/$PROJECT"
  local branch head_sha svn_sha last_msg last_url last_rev
  local start end fstart fend warn="" rmode changes commits
  local migrate_mode trunk_url svn_remote_ref

  migrate_mode="$(state_get "$name" migrate_mode)"
  [ -n "$migrate_mode" ] || migrate_mode="trunk"
  is_layout_mode && migrate_mode="layout"

  if ! git_is_repo "$dir"; then
    vlog_fail "$name: 本地没有 git 仓库，请先跑 fetch" || return 1
  fi
  if [ -z "$(git_svn_url "$dir")" ]; then
    vlog_fail "$name: $dir 不是 git-svn 仓库（缺少 svn-remote.svn.url）" || return 1
  fi
  if [ "$(git_count "$dir")" -eq 0 ]; then
    vlog_fail "$name: 仓库没有任何提交，请重跑 fetch" || return 1
  fi
  if ! git_worktree_clean "$dir"; then
    vlog_fail "$name: 工作区不干净，请先提交或清理后再校验" || return 1
  fi

  # 分支与 git-svn 远端的一致性
  branch="$(cfg MAIN_BRANCH "master")"
  if ! git -C "$dir" show-ref --verify --quiet "refs/heads/$branch"; then
    vlog_fail "$name: 主分支 $branch 不存在" || return 1
  fi
  head_sha="$(git_head_sha "$dir")"
  if [ "$migrate_mode" = "layout" ]; then
    svn_remote_ref="refs/remotes/origin/trunk"
    if ! git -C "$dir" show-ref --verify --quiet "$svn_remote_ref"; then
      vlog_fail "$name: 缺少 refs/remotes/origin/trunk，layout 仓库不完整" || return 1
    fi
  else
    svn_remote_ref="refs/remotes/git-svn"
    if ! git -C "$dir" show-ref --verify --quiet "$svn_remote_ref"; then
      vlog_fail "$name: 缺少 refs/remotes/git-svn，仓库不完整" || return 1
    fi
  fi
  svn_sha="$(git -C "$dir" rev-parse "$svn_remote_ref" 2>/dev/null)"
  if [ "$head_sha" != "$svn_sha" ] && ! git -C "$dir" merge-base --is-ancestor "$svn_sha" "$head_sha" 2>/dev/null; then
    vlog_fail "$name: 主分支与 svn 远端已分叉（HEAD ${head_sha:0:8} / remote ${svn_sha:0:8}）" || return 1
  fi

  # 末提交必须带 git-svn-id；URL 与清单一致（layout 允许 trunk 子路径）
  last_msg="$(git -C "$dir" log --format=%B -n 1 2>/dev/null)"
  last_url="$(printf '%s' "$last_msg" | sed -n 's/.*git-svn-id: \(.*\)@[0-9][0-9]* .*/\1/p' | head -n 1)"
  last_rev="$(git_svn_id_rev "$last_msg")"
  if [ -z "$last_rev" ]; then
    vlog_fail "$name: 末提交缺少 git-svn-id（可能被本地提交覆盖）" || return 1
  fi
  if [ -n "$last_url" ]; then
    if [ "$migrate_mode" = "layout" ]; then
      local lt
      lt="$(state_get "$name" layout_trunk)"
      [ -n "$lt" ] || lt="trunk"
      trunk_url="$(svn_join_url "$url" "$lt")"
      case "$last_url" in
        "$url"|"$url"/*|"$trunk_url"|"$trunk_url"/*) ;;
        *)
          vlog_fail "$name: 末提交的 git-svn-id URL [$last_url] 与清单根 [$url] 不一致" || return 1
          ;;
      esac
    elif [ "$last_url" != "$url" ]; then
      vlog_fail "$name: 末提交的 git-svn-id URL [$last_url] 与清单 [$url] 不一致" || return 1
    fi
  fi

  # 区间对比：以 fetch 实际导入的区间为准；缺失则从仓库补写
  start="$(state_get "$name" start_rev)"
  end="$(state_get "$name" end_rev)"
  fstart="$(state_get "$name" fetched_start_rev)"
  fend="$(state_get "$name" fetched_end_rev)"
  if [ -z "$fstart" ] || [ -z "$fend" ]; then
    if git_first_last_svn_rev "$dir"; then
      fstart="$GIT_FIRST_REV"
      fend="$GIT_LAST_REV"
      state_set "$name" fetched_start_rev "$fstart"
      state_set "$name" fetched_end_rev "$fend"
    fi
  fi

  if [ -n "$start" ] && [ -n "$fend" ] && [ "$fend" -lt "$start" ] 2>/dev/null; then
    vlog_fail "$name: 区间错乱 —— 末提交 r$fend 早于计划起始 r$start" || return 1
  fi
  # 全量模式下 start_rev 固定为 1，与实际首提交不同属正常，不要误导用户重建
  rmode="$(state_get "$name" rev_mode)"
  if [ -n "$start" ] && [ "$rmode" != "all" ] && [ "$fstart" != "$start" ]; then
    warn="${warn}；实际起始 r$fstart != 计划 r${start}（可 --force-reclone 重建）"
  fi
  if [ -n "$end" ] && [ -n "$fend" ]; then
    if [ "$fend" -lt "$end" ]; then
      warn="${warn}；还有变更未拉取（本地到 r${fend}，计划到 r${end}），建议重跑 fetch"
    elif [ "$fend" -gt "$end" ]; then
      warn="${warn}；计划落后于 SVN（本地到 r${fend}，计划到 r${end}，属正常），可 --refresh-plan"
    fi
  fi

  if [ "$(cfg VERIFY_FSCK "false")" = "true" ]; then
    if ! git -C "$dir" fsck --no-progress </dev/null >/dev/null 2>&1; then
      vlog_fail "$name: git fsck 发现问题" || return 1
    fi
  fi

  # 历史明显缺失（提交数不到 SVN 变更数一半）时单独告警
  commits="$(git_count "$dir")"
  changes="$(state_get "$name" svn_changes)"
  case "$changes" in
    ""|*[!0-9]*) ;;
    *)
      if [ "$changes" -gt 1 ] && [ "$commits" -lt $((changes / 2)) ]; then
        warn="${warn}；提交数 $commits 明显少于 SVN 变更数 ${changes}（可能丢了历史）"
      fi
      ;;
  esac

  state_set "$name" commits "$commits"
  state_set "$name" head_sha "$head_sha"
  state_set "$name" last_commit_rev "$last_rev"
  state_set "$name" verify_warn "${warn#；}"
  log_info "$name: 校验通过，$(state_get "$name" commits) 个提交，末提交 r$last_rev${warn:+（${warn}）}"
  return 0
}

step_main() {
  run_step verify
}
