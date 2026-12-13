# shellcheck shell=bash
# ============================================================================
# check —— 校验清单 / SVN 可达性，按 trunk 路径计算 revision 区间，产出迁移计划。
#
# 职责：
#   对每个选中项目探测 SVN trunk 的 revision 区间与作者列表，写入 state；
#   整批结束后汇总生成 plan.tsv。不拉取代码、不改 Git 仓库。
#
# 输入产物 / 依赖：
#   - projects.list 或 --layout 时的 projects-layout.list
#   - .env ………………………………………SVN_* / AUTHORS_FILE / GITLAB_* 等
#   - $STATE_DIR/<项目>.meta ……………已有计划（plan_status=ok 且 URL/布局未变时默认复用）
#   - AUTHORS_FILE（可选）……………AUTHOR_CHECK=true 时校验作者是否齐全
#   - GitLab API（可选）………………有 token 且 GITLAB_CREATE_PROJECT=true 时校验分组存在
#
# 输出产物：
#   - $STATE_DIR/<项目>.meta ……………写入/更新：
#       svn_url, start_rev, end_rev, rev_mode, svn_changes, authors,
#       repo_head_rev, plan_status, plan_error, plan_at,
#       migrate_mode, layout_trunk, layout_branches, layout_tags
#       （失败时 plan_status=fail，plan_error 有摘要）
#   - $WORK_DIR/plan.tsv ………………整批汇总表（name/start/end/changes/status）
#   - $PLAN_DIR/<项目>.revs ……………仅当 PLAN_SAVE_REV_LIST=true 时写出完整 revision 列表
#   - $LOG_DIR/<项目>-check.log ………单项目日志（由 run_one 统一创建）
#   - $STATE_DIR/.last_run ……………本步失败项目数（由 run_step 写入）
#
# 重跑说明：
#   - 默认可重复执行：plan_status=ok 且 svn_url 未变 → 复用计划，不再探测 SVN。
#   - 强制重探：加 --refresh-plan（或删掉该项目 meta 里的计划字段 / 整个 .meta）。
#   - 一般不需要手工清理产物；plan.tsv 每次成功跑完会整表重写。
#   - --dry-run：不写 state、不写 plan.tsv、不碰 SVN（只打印 WOULD RUN）。
#
# 依赖步骤：无（流水线第一步）
# 网络：读 SVN；可选读 GitLab API（分组校验）
# ============================================================================

if [ -z "${SVN2GIT_ROOT:-}" ]; then
  SVN2GIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi
# shellcheck disable=SC1091
. "$SVN2GIT_ROOT/lib/svn.sh"
# shellcheck disable=SC1091
. "$SVN2GIT_ROOT/lib/gitlab.sh"

# 整批只做一次的开关（避免每个项目重复校验认证/分组）
AUTH_CHECKED=0
GROUP_CHECKED=0
AUTHOR_MISSING_ERROR=""

# 缺作者校验：CSV 中的每个作者都必须在 AUTHORS_FILE 里有映射行。
# AUTHOR_CHECK!=true 或未配置 AUTHORS_FILE 时直接跳过。
# 失败时把原因写入 AUTHOR_MISSING_ERROR，供 mark_plan_fail 使用。
check_authors() { # AUTHORS_CSV
  local csv="$1" f missing="" a
  [ "$(cfg AUTHOR_CHECK "true")" = "true" ] || return 0
  f="$(cfg AUTHORS_FILE "")"
  [ -n "$f" ] || return 0
  case "$f" in
    /*) ;;
    *) f="$SVN2GIT_ROOT/${f#./}" ;;
  esac
  if [ ! -f "$f" ]; then
    AUTHOR_MISSING_ERROR="AUTHORS_FILE 不存在: $f"
    return 1
  fi
  for a in $(printf '%s' "$csv" | tr ',' ' '); do
    if ! author_names_in_file "$f" | grep -qxF "$a"; then
      missing="$missing,$a"
    fi
  done
  if [ -n "$missing" ]; then
    AUTHOR_MISSING_ERROR="缺少作者: ${missing#,}（请补进 ${f}）"
    return 1
  fi
  return 0
}

# WORK_DIR 剩余空间粗检：不足 2GB 只告警，不失败（探测阶段无法预估最终体积）。
check_disk_space() {
  local avail
  avail="$(df -Pk "$WORK_DIR" 2>/dev/null | awk 'NR==2 {print $4}')"
  case "$avail" in
    ""|*[!0-9]*) return 0 ;;
  esac
  if [ "$avail" -lt 2097152 ]; then
    log_warn "WORK_DIR 可用空间不足 2GB（剩余 ${avail}KB）"
  fi
}

# 把项目标为计划失败，并记录 svn_url / plan_error / plan_at。
mark_plan_fail() { # NAME MESSAGE
  local name="$1" msg="$2"
  state_set "$name" svn_url "$SVN_URL"
  state_set "$name" plan_status "fail"
  state_set "$name" plan_error "$msg"
  state_set "$name" plan_at "$(now_iso)"
  log_error "$name: $msg"
}

# 单项目探测入口（由 run_one 调用；PROJECT / SVN_URL 已注入）。
step_one() {
  local name="$PROJECT" url="$SVN_URL"
  local cached_status cached_url mode limit start_rev head last probe_limit
  local migrate_mode="trunk" layout_trunk="trunk" layout_branches="branches" layout_tags="tags"
  local probe_url layout_line want_mode

  if is_layout_mode; then
    migrate_mode="layout"
    layout_line="$(lookup_layout "$name")" || {
      mark_plan_fail "$name" "清单中找不到 layout 配置"
      return 1
    }
    layout_trunk="$(printf '%s' "$layout_line" | cut -f1)"
    layout_branches="$(printf '%s' "$layout_line" | cut -f2)"
    layout_tags="$(printf '%s' "$layout_line" | cut -f3)"
    probe_url="$(svn_join_url "$url" "$layout_trunk")"
  else
    probe_url="$url"
  fi

  cached_status="$(state_get "$name" plan_status)"
  cached_url="$(state_get "$name" svn_url)"

  # 1) 认证组合校验（整批一次），随后预热凭证缓存
  #    必须放在计划缓存判断之前：否则复用旧计划时会跳过校验，问题拖到 fetch 才暴露
  if [ "$AUTH_CHECKED" != "1" ]; then
    if ! svn_auth_validate "$url"; then
      mark_plan_fail "$name" "$AUTH_ERROR"
      return 1
    fi
    svn_prime_credentials "$url"
    AUTH_CHECKED=1
  fi

  # 2) GitLab 分组前置校验（有 token 且要建仓时，整批一次）
  if [ "$GROUP_CHECKED" != "1" ] \
     && [ "$(cfg GITLAB_CREATE_PROJECT "true")" = "true" ] \
     && [ -n "$(cfg GITLAB_TOKEN "")" ]; then
    GROUP_CHECKED=1
    if ! gitlab_group_id "$(cfg GITLAB_GROUP "")" >/dev/null; then
      mark_plan_fail "$name" "GitLab 分组不存在或不可访问: $(cfg GITLAB_GROUP "")（请先手工创建分组）"
      return 1
    fi
  fi

  # 3) 计划缓存：状态 ok 且 URL/模式/布局未变且未要求刷新
  #    旧 trunk 计划可能没有 migrate_mode 字段，视为 trunk
  want_mode="$(state_get "$name" migrate_mode)"
  [ -n "$want_mode" ] || want_mode="trunk"
  if [ "$cached_status" = "ok" ] && [ "$cached_url" = "$url" ] \
     && [ "$want_mode" = "$migrate_mode" ] \
     && [ "${REFRESH_PLAN:-0}" != "1" ]; then
    if [ "$migrate_mode" = "layout" ]; then
      if [ "$(state_get "$name" layout_trunk)" != "$layout_trunk" ] \
         || [ "$(state_get "$name" layout_branches)" != "$layout_branches" ] \
         || [ "$(state_get "$name" layout_tags)" != "$layout_tags" ]; then
        : # 布局变了，继续重探
      else
        if ! check_authors "$(state_get "$name" authors)"; then
          mark_plan_fail "$name" "$AUTHOR_MISSING_ERROR"
          return 1
        fi
        log_info "$name: 复用已存计划 r$(state_get "$name" start_rev)..r$(state_get "$name" end_rev)"
        return 0
      fi
    else
      if ! check_authors "$(state_get "$name" authors)"; then
        mark_plan_fail "$name" "$AUTHOR_MISSING_ERROR"
        return 1
      fi
      log_info "$name: 复用已存计划 r$(state_get "$name" start_rev)..r$(state_get "$name" end_rev)"
      return 0
    fi
  fi

  # 4) trunk-only：拒绝「含 trunk/branches/tags 的仓库根」误当 trunk
  #    layout 模式清单本来就是根 URL，跳过此检查
  if [ "$migrate_mode" != "layout" ] \
     && svn_looks_like_layout_root "$url" \
     && [ "$(cfg CHECK_ALLOW_NON_TRUNK "false")" != "true" ]; then
    mark_plan_fail "$name" "拒绝布局根 URL（顶层含 trunk/branches/tags）: ${url}；确需迁移请设 CHECK_ALLOW_NON_TRUNK=true，或改用 --layout"
    return 1
  fi

  # 5) 仓库快照与 trunk 路径上界（layout 探测 root/trunk 子路径）
  head="$(svn_repo_head "$url")"
  if [ -z "$head" ]; then
    mark_plan_fail "$name" "svn info 失败（仓库不可达或认证失败）: $url"
    return 1
  fi
  last="$(svn_last_changed "$probe_url")"
  if [ -z "$last" ]; then
    mark_plan_fail "$name" "svn info last-changed-revision 失败: $probe_url"
    return 1
  fi

  # 6) 按模式探测（all=全历史；limit=最近 N 次变更，不足则退化）
  mode="$(cfg SVN_REVISION_MODE "limit")"
  limit="$(cfg SVN_REVISION_LIMIT "10000")"

  if [ "$mode" = "all" ]; then
    probe_limit=0
  else
    case "$limit" in
      ""|*[!0-9]*) mark_plan_fail "$name" "SVN_REVISION_LIMIT 非法: [$limit]"; return 1 ;;
    esac
    probe_limit="$limit"
  fi

  if ! svn_probe "$probe_url" "$probe_limit"; then
    mark_plan_fail "$name" "探测 revision 失败: $probe_url"
    return 1
  fi

  if [ "$mode" != "all" ] && [ "$PROBE_DEGRADED" = "1" ]; then
    log_info "$name: 路径变更数 $PROBE_COUNT < limit ${limit}，退化为全量拉取"
    mode="all"
  fi

  if [ "$mode" = "all" ]; then
    start_rev=1
  else
    start_rev="$PROBE_START_REV"
    if [ "$PROBE_END_REV" != "$last" ]; then
      log_warn "$name: 探测期间 SVN 有新提交（探测末条 r${PROBE_END_REV}，路径上界 r${last}），end_rev 取 r${last}"
    fi
  fi

  # 7) 作者预校验（有 AUTHORS_FILE 时）
  if ! check_authors "$PROBE_AUTHORS"; then
    mark_plan_fail "$name" "$AUTHOR_MISSING_ERROR"
    return 1
  fi

  # 8) 可选：保存完整 revision 列表（审计用）
  if [ "$(cfg PLAN_SAVE_REV_LIST "false")" = "true" ]; then
    printf '%s\n' "$PROBE_REVS" > "$PLAN_DIR/$name.revs"
  fi

  # 9) 写计划到 state
  state_set "$name" svn_url "$url"
  state_set "$name" migrate_mode "$migrate_mode"
  state_set "$name" layout_trunk "$layout_trunk"
  state_set "$name" layout_branches "$layout_branches"
  state_set "$name" layout_tags "$layout_tags"
  state_set "$name" repo_head_rev "$head"
  state_set "$name" end_rev "$last"
  state_set "$name" start_rev "$start_rev"
  state_set "$name" rev_mode "$mode"
  state_set "$name" svn_changes "$PROBE_COUNT"
  state_set "$name" authors "$PROBE_AUTHORS"
  state_set "$name" plan_status "ok"
  state_set "$name" plan_error ""
  state_set "$name" plan_at "$(now_iso)"

  check_disk_space
  if [ "$migrate_mode" = "layout" ]; then
    log_info "$name: 计划 r$start_rev..r${last}（$PROBE_COUNT 次变更，模式 ${mode}，layout ${layout_trunk}/${layout_branches}/${layout_tags}）"
  else
    log_info "$name: 计划 r$start_rev..r${last}（$PROBE_COUNT 次变更，模式 ${mode}）"
  fi
  return 0
}

# 从全部 state/*.meta 汇总生成 $WORK_DIR/plan.tsv（整表覆盖写）。
build_plan_tsv() {
  local out="$WORK_DIR/plan.tsv" f name
  printf 'name\tstart_rev\tend_rev\tsvn_changes\tplan_status\n' > "$out"
  for f in "$STATE_DIR"/*.meta; do
    [ -f "$f" ] || continue
    name="$(basename "$f" .meta)"
    printf '%s\t%s\t%s\t%s\t%s\n' \
      "$name" \
      "$(state_get "$name" start_rev)" \
      "$(state_get "$name" end_rev)" \
      "$(state_get "$name" svn_changes)" \
      "$(state_get "$name" plan_status)" >> "$out"
  done
}

# 步骤入口：跑完所有选中项目后写 plan.tsv。
step_main() {
  run_step check || return 1
  # --dry-run 不产生任何写入（包括 plan.tsv）
  [ "${DRY_RUN:-0}" = "1" ] || build_plan_tsv
  return 0
}
