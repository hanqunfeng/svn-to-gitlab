# shellcheck shell=bash
# authors：收集各项目 state 里的 SVN 作者并集，增量维护 authors 文件。
# 只追加缺失条目，绝不覆盖/改写人工已填的行。

if [ -z "${SVN2GIT_ROOT:-}" ]; then
  SVN2GIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

authors_target() {
  local f
  f="$(cfg AUTHORS_FILE "")"
  [ -n "$f" ] || return 0
  case "$f" in
    /*) printf '%s' "$f" ;;
    *)  printf '%s/%s' "$SVN2GIT_ROOT" "${f#./}" ;;
  esac
}

step_one() {
  local name="$PROJECT" authors
  if [ "$(state_get "$name" plan_status)" != "ok" ]; then
    log_error "$name: 还没有有效计划，请先跑 check"
    return 1
  fi
  authors="$(state_get "$name" authors)"
  [ -n "$authors" ] || return 0
  printf '%s\n' "$authors" | tr ',' '\n' >> "$WORK_DIR/.authors.raw"
  return 0
}

step_main() {
  local target raw existing a added=0
  if [ -z "$(cfg AUTHORS_FILE "")" ]; then
    log_info "AUTHORS_FILE 为空，跳过作者映射生成（需要时在 .env 里指定路径）"
    return 0
  fi

  target="$(authors_target)"
  raw="$WORK_DIR/.authors.raw"
  if [ "${DRY_RUN:-0}" = "1" ]; then
    run_step authors
    return 0
  fi

  : > "$raw"
  run_step authors || return 1

  if [ ! -s "$raw" ]; then
    log_info "没有收集到任何作者，跳过"
    rm -f "$raw"
    return 0
  fi

  mkdir -p "$(dirname "$target")"
  [ -f "$target" ] || : > "$target"
  existing="$(author_names_in_file "$target")"

  for a in $(sort -u "$raw"); do
    [ -n "$a" ] || continue
    if printf '%s\n' "$existing" | grep -qxF "$a"; then
      continue
    fi
    printf '%s = %s <%s@example.com>\n' "$a" "$a" "$a" >> "$target"
    added=$((added + 1))
  done
  rm -f "$raw"
  log_info "作者映射: 新增 $added 条 → $target（请人工核对邮箱/姓名）"
  return 0
}
