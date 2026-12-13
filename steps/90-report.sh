# shellcheck shell=bash
# ============================================================================
# report —— 把各项目 state 汇总成带时间戳的 CSV + Markdown 报告。
#
# 职责：
#   扫描 $STATE_DIR/*.meta，生成人类可读与机器可读汇总；不访问网络、不改仓库。
#   每次运行新建文件，不覆盖历史报告。跑完后把 .last_run 清零，避免误伤退出码。
#
# 输入产物 / 依赖：
#   - $STATE_DIR/*.meta ………………全部（或筛选后仍建议全量扫描）项目状态
#   - $LOG_DIR/<项目>-<步骤>.log …失败详情里引用最近一步日志路径（只读）
#   - 不依赖清单中的项目是否仍存在；以 state 文件为准
#
# 输出产物：
#   - $REPORT_DIR/report-<时间戳>.csv ……机器可读汇总
#   - $REPORT_DIR/report-<时间戳>.md ………Markdown（已推送/仅拉取/失败分组）
#   - $REPORT_DIR/.rows.$$ / .names.$$ …运行中临时文件，结束即删
#   - $STATE_DIR/.last_run ………………强制写成 0（report 本身不算项目步骤失败）
#
# 重跑说明：
#   - 完全可重复执行；每次新时间戳文件，旧报告保留作审计。
#   - 不需要清理任何产物；磁盘紧张时可手工删 $REPORT_DIR 下旧文件。
#   - --dry-run：只走选项目逻辑，不写报告文件。
#
# 依赖步骤：无硬依赖（有多少 state 汇总多少）；通常放在流水线末尾
# 网络：无
# ============================================================================

if [ -z "${SVN2GIT_ROOT:-}" ]; then
  SVN2GIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

CSV_HEADER='project,svn_url,start_rev,end_rev,svn_changes,commits,fetch,verify,push,gitlab_url,duration_s,error'

# CSV 字段转义：含逗号/引号时用双引号包裹，内部 " → ""。
csv_quote() { # VALUE
  case "$1" in
    *[\",]*)
      printf '"%s"' "$(printf '%s' "$1" | sed 's/"/""/g')"
      ;;
    *) printf '%s' "$1" ;;
  esac
}

# 非纯数字视为 0（用于秒数累加）。
num_or_zero() { # VALUE
  case "$1" in
    ""|*[!0-9]*) printf '0' ;;
    *) printf '%s' "$1" ;;
  esac
}

# 生成不冲突的报告时间戳；同一秒内多次运行追加 -N 后缀。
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

# 按优先级取第一条非空错误字段（push → verify → fetch → plan → check）。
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

# 一行 CSV（追加到 $REPORT_DIR/.rows.$$）。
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

# 按推送/拉取状态把项目分到 Markdown 三大组之一。
report_group_of() { # NAME
  if [ "$(state_get "$1" push_status)" = "ok" ]; then
    printf '已推送'
  elif [ "$(state_get "$1" fetch_status)" = "ok" ]; then
    printf '仅拉取'
  else
    printf '失败'
  fi
}

# Markdown 表格单元格：转义竖线，避免表格错列。
md_cell() {
  printf '%s' "$1" | sed 's/|/\\|/g'
}

# 失败项目对应的最近一步日志文件；找不到时退回日志目录。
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

# 单项目：写一行 CSV 缓冲，并记入 names 列表。
step_one() {
  report_csv_row "$PROJECT"
  printf '%s\n' "$PROJECT" >> "$REPORT_DIR/.names.$$"
  return 0
}

# 步骤入口：扫全部 state → 写 csv/md → 清临时文件与 .last_run。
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
