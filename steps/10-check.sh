# shellcheck shell=bash
# check：校验清单/SVN 可达性，按 trunk 路径计算 revision 区间，产出计划。
# 只读 SVN；写 state 与 plan.tsv。计划默认缓存，--refresh-plan 强制重探。

if [ -z "${SVN2GIT_ROOT:-}" ]; then
  SVN2GIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi
# shellcheck disable=SC1091
. "$SVN2GIT_ROOT/lib/svn.sh"
# shellcheck disable=SC1091
. "$SVN2GIT_ROOT/lib/gitlab.sh"

AUTH_CHECKED=0
GROUP_CHECKED=0
AUTHOR_MISSING_ERROR=""

# 缺作者校验：CSV 中的每个作者都必须在 AUTHORS_FILE 里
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

mark_plan_fail() { # NAME MESSAGE
  local name="$1" msg="$2"
  state_set "$name" svn_url "$SVN_URL"
  state_set "$name" plan_status "fail"
  state_set "$name" plan_error "$msg"
  state_set "$name" plan_at "$(now_iso)"
  log_error "$name: $msg"
}

step_one() {
  local name="$PROJECT" url="$SVN_URL"
  local cached_status cached_url mode limit start_rev head last probe_limit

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

  # 3) 计划缓存：状态 ok 且 URL 未变且未要求刷新
  if [ "$cached_status" = "ok" ] && [ "$cached_url" = "$url" ] && [ "${REFRESH_PLAN:-0}" != "1" ]; then
    if ! check_authors "$(state_get "$name" authors)"; then
      mark_plan_fail "$name" "$AUTHOR_MISSING_ERROR"
      return 1
    fi
    log_info "$name: 复用已存计划 r$(state_get "$name" start_rev)..r$(state_get "$name" end_rev)"
    return 0
  fi

  # 4) 布局根防护
  if svn_looks_like_layout_root "$url" && [ "$(cfg CHECK_ALLOW_NON_TRUNK "false")" != "true" ]; then
    mark_plan_fail "$name" "拒绝布局根 URL（顶层含 trunk/branches/tags）: ${url}；确需迁移请设 CHECK_ALLOW_NON_TRUNK=true"
    return 1
  fi

  # 4) 仓库快照与路径上界
  head="$(svn_repo_head "$url")"
  if [ -z "$head" ]; then
    mark_plan_fail "$name" "svn info 失败（仓库不可达或认证失败）: $url"
    return 1
  fi
  last="$(svn_last_changed "$url")"
  if [ -z "$last" ]; then
    mark_plan_fail "$name" "svn info last-changed-revision 失败: $url"
    return 1
  fi

  # 5) 按模式探测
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

  if ! svn_probe "$url" "$probe_limit"; then
    mark_plan_fail "$name" "探测 revision 失败: $url"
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
      log_warn "$name: 探测期间 SVN 有新提交（探测末条 r${PROBE_END_REV}，路径上界 r${last}），end_rev 取 r$last"
    fi
  fi

  # 6) 作者预校验
  if ! check_authors "$PROBE_AUTHORS"; then
    mark_plan_fail "$name" "$AUTHOR_MISSING_ERROR"
    return 1
  fi

  # 7) 可选：保存完整 revision 列表
  if [ "$(cfg PLAN_SAVE_REV_LIST "false")" = "true" ]; then
    printf '%s\n' "$PROBE_REVS" > "$PLAN_DIR/$name.revs"
  fi

  # 8) 写计划
  state_set "$name" svn_url "$url"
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
  log_info "$name: 计划 r$start_rev..r${last}（$PROBE_COUNT 次变更，模式 ${mode}）"
  return 0
}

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

step_main() {
  run_step check || return 1
  # --dry-run 不产生任何写入（包括 plan.tsv）
  [ "${DRY_RUN:-0}" = "1" ] || build_plan_tsv
  return 0
}
