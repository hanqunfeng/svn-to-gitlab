# shellcheck shell=bash
# ============================================================================
# authors —— 收集各项目 state 里的 SVN 作者并集，增量维护 authors 映射文件。
#
# 职责：
#   读 check 写入的 authors 字段，把缺失作者以占位行追加到 AUTHORS_FILE。
#   只追加、不覆盖、不改写已有人工内容。AUTHORS_FILE 为空时整步跳过。
#
# 输入产物 / 依赖：
#   - $STATE_DIR/<项目>.meta ……………需要 plan_status=ok，并读取 authors（逗号分隔）
#   - AUTHORS_FILE（.env）……………目标映射文件路径；为空则本步 no-op
#   - 已有 AUTHORS_FILE 内容………用于判断哪些作者已存在（左侧 name）
#
# 输出产物：
#   - AUTHORS_FILE ………………………追加缺失行：`svnname = svnname <svnname@example.com>`
#   - $WORK_DIR/.authors.raw ………运行中临时文件，结束即删
#   - $LOG_DIR/<项目>-authors.log …单项目日志（由 run_one 创建；本步 step_one 很轻）
#   - $STATE_DIR/.last_run ……………本步失败项目数
#
# 重跑说明：
#   - 幂等：已存在的作者不会再次追加；可反复跑。
#   - 不需要清理产物；切勿手工删 AUTHORS_FILE 除非打算重建映射。
#   - 新增作者后请人工改邮箱/姓名；否则 git-svn 仍可用占位邮箱继续。
#   - --dry-run：只走选项目逻辑，不写 AUTHORS_FILE、不写临时 raw。
#
# 依赖步骤：check（plan_status=ok）
# 网络：无
# ============================================================================

if [ -z "${SVN2GIT_ROOT:-}" ]; then
  SVN2GIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

# 解析 AUTHORS_FILE 为绝对路径；未配置时输出空并返回 0。
authors_target() {
  local f
  f="$(cfg AUTHORS_FILE "")"
  [ -n "$f" ] || return 0
  case "$f" in
    /*) printf '%s' "$f" ;;
    *)  printf '%s/%s' "$SVN2GIT_ROOT" "${f#./}" ;;
  esac
}

# 单项目：把 state.authors 拆成多行追加到临时 raw 文件。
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

# 步骤入口：汇总临时 raw → 增量写入 AUTHORS_FILE。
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
    return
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
  log_info "作者映射: 新增 $added 条 → ${target}（请人工核对邮箱/姓名）"
  return 0
}
