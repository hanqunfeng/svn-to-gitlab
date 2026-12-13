# shellcheck shell=bash
# report：把 state 汇总成 CSV + Markdown。只读，不访问网络。
# 每次运行生成新的时间戳文件，不覆盖旧报告。

if [ -z "${SVN2GIT_ROOT:-}" ]; then
  SVN2GIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

CSV_HEADER='project,svn_url,start_rev,end_rev,svn_changes,commits,fetch,verify,push,gitlab_url,duration_s,error'

csv_quote() { # VALUE
  case "$1" in
    *[\",]*)
      printf '"%s"' "$(printf '%s' "$1" | sed 's/"/""/g')"
      ;;
    *) printf '%s' "$1" ;;
  esac
}

num_or_zero() { # VALUE
  case "$1" in
    ""|*[!0-9]*) printf '0' ;;
    *) printf '%s' "$1" ;;
  esac
}

# 同一秒内多次运行也能区分
next_stamp() {
  local base stamp n=1
  base="$(date +%Y%m%d-%H%M%S)"
  stamp="$base"
  while [ -e "$REPORT_DIR/report-$stamp.csv" ]; do
    stamp="$base-$n"
    n=$((n + 1))
  done
  printf '%s' "$stamp"
}

report_error_of() { # NAME
  local name="$1" e val
  for e in push_error verify_error fetch_error plan_error check_error; do
    val="$(state_get "$name" "$e")"
    if [ -n "$val" ]; then
      printf '%s' "$val"
      return 0
    fi
  done
  printf ''
}

# 一行 CSV（追加到 $REPORT_DIR/.rows.$$）
report_csv_row() { # NAME
  local name="$1" url start end changes commits fetch verify push gl dur err
  url="$(state_get "$name" svn_url)"
  start="$(state_get "$name" start_rev)"
  end="$(state_get "$name" end_rev)"
  changes="$(state_get "$name" svn_changes)"
  commits="$(state_get "$name" commits)"
  fetch="$(state_get "$name" fetch_status)"
  verify="$(state_get "$name" verify_status)"
  push="$(state_get "$name" push_status)"
  gl="$(state_get "$name" gitlab_url)"
  dur=$(( $(num_or_zero "$(state_get "$name" fetch_seconds)") + $(num_or_zero "$(state_get "$name" push_seconds)") ))
  err="$(report_error_of "$name" | redact)"

  {
    printf '%s,' "$(csv_quote "$name")"
    printf '%s,' "$(csv_quote "$url")"
    printf '%s,%s,%s,%s,' "$start" "$end" "$changes" "$commits"
    printf '%s,%s,%s,' "$fetch" "$verify" "$push"
    printf '%s,%s,' "$(csv_quote "$gl")" "$dur"
    printf '%s\n' "$(csv_quote "$err")"
  } >> "$REPORT_DIR/.rows.$$"
}

report_group_of() { # NAME
  if [ "$(state_get "$1" push_status)" = "ok" ]; then
    printf '已推送'
  elif [ "$(state_get "$1" fetch_status)" = "ok" ]; then
    printf '仅拉取'
  else
    printf '失败'
  fi
}

# Markdown 表格单元格：转义竖线，避免表格错列
md_cell() {
  printf '%s' "$1" | sed 's/|/\\|/g'
}

# 失败项目对应的日志文件（找不到时退回日志目录）
report_log_of() { # NAME
  local name="$1" s f
  for s in push verify fetch authors check; do
    f="$LOG_DIR/$name-$s.log"
    if [ -f "$f" ]; then
      printf '%s' "$f"
      return 0
    fi
  done
  printf '%s' "$LOG_DIR"
}

step_one() {
  report_csv_row "$PROJECT"
  printf '%s\n' "$PROJECT" >> "$REPORT_DIR/.names.$$"
  return 0
}

step_main() {
  local stamp csv md f name group out
  if [ "${DRY_RUN:-0}" = "1" ]; then
    run_step report
    return
  fi

  mkdir -p "$REPORT_DIR"
  stamp="$(next_stamp)"
  csv="$REPORT_DIR/report-$stamp.csv"
  md="$REPORT_DIR/report-$stamp.md"
  : > "$REPORT_DIR/.rows.$$"
  : > "$REPORT_DIR/.names.$$"

  for f in "$STATE_DIR"/*.meta; do
    [ -f "$f" ] || continue
    name="$(basename "$f" .meta)"
    PROJECT="$name"
    SVN_URL="$(state_get "$name" svn_url)"
    step_one
  done

  {
    printf '%s\n' "$CSV_HEADER"
    cat "$REPORT_DIR/.rows.$$"
  } > "$csv"

  REPORT_PROJECTS_LIST="$(cat "$REPORT_DIR/.names.$$")"

  {
    printf '# SVN → GitLab 迁移报告\n\n'
    printf '> git-svn 不迁移 `svn:externals`，请人工检查各项目外部依赖。\n\n'
    printf -- '- 生成时间: %s  \n- 项目数: %s  \n- 工作目录: `%s`\n\n' \
      "$(now_iso)" "$(grep -c . "$REPORT_DIR/.names.$$")" "$WORK_DIR"
    for group in 已推送 仅拉取 失败; do
      printf '## %s\n\n' "$group"
      printf '| 项目 | 区间 | 提交 | 地址 |\n|---|---|---|---|\n'
      for name in $REPORT_PROJECTS_LIST; do
        [ "$(report_group_of "$name")" = "$group" ] || continue
        printf '| %s | r%s..r%s | %s | %s |\n' \
          "$name" "$(state_get "$name" start_rev)" "$(state_get "$name" end_rev)" \
          "$(state_get "$name" commits)" "$(md_cell "$(state_get "$name" gitlab_url)")"
      done
      printf '\n'
    done
    printf '## 失败详情\n\n'
    out=""
    for name in $REPORT_PROJECTS_LIST; do
      [ "$(report_group_of "$name")" = "失败" ] || continue
      out="$out
- **$name**: $(md_cell "$(report_error_of "$name" | redact)")（日志: $(report_log_of "$name")）"
    done
    if [ -n "$out" ]; then printf '%s\n' "${out# }"; else printf '无\n'; fi
  } > "$md"

  rm -f "$REPORT_DIR/.rows.$$" "$REPORT_DIR/.names.$$"
  # report 是只读汇总：本次运行没有项目步骤失败，不能让上一步的残留计数影响退出码
  printf '0\n' > "$STATE_DIR/.last_run"
  log_info "报告已生成: $csv"
  log_info "           $md"
  return 0
}
