# shellcheck shell=bash
# ============================================================================
# common.sh —— 公共库：配置、日志、清单、路径、state、锁、脱敏、步骤分派。
#
# 被 source 使用；禁止在本文件里 set -e（会吞掉预期的非零返回）。
#
# 主要导出的路径变量（paths_init 之后）：
#   WORK_DIR PROJECTS_DIR STATE_DIR LOG_DIR REPORT_DIR PLAN_DIR LOCK_DIR
#
# 产物约定（跨步骤共享）：
#   $STATE_DIR/<项目>.meta     键值对，原子写入（state_set）；删它等于忘记进度
#   $LOG_DIR/<项目>-<步骤>.log run_one 每次覆盖写
#   $LOCK_DIR/<项目>.lock/     mkdir 互斥；崩溃后可被陈旧 PID 清理接管
#   $STATE_DIR/.last_run       最近一次 run_step 的失败项目数
# ============================================================================

SVN2GIT_ROOT="${SVN2GIT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

# ---------- 日志 ----------

log_info()  { printf '[info] %s\n' "$*" >&2; }
log_warn()  { printf '[warn] %s\n' "$*" >&2; }
log_error() { printf '[error] %s\n' "$*" >&2; }

die() {
  log_error "$*"
  exit 1
}

# ---------- 配置 ----------

# 加载 FILE：默认值 < .env < 已存在的外部环境变量（环境优先）。
# 通过临时文件记录调用前已设置的键，source 后再写回。
load_env() { # FILE —— 默认值 < .env < 外部环境变量
  local file="$1" keys k had saved line
  [ -f "$file" ] || { log_error "配置文件不存在: $file"; return 1; }

  # 记录调用前已由外部环境设置的键，source 之后再恢复，保证环境变量优先
  keys="$(sed -n 's/^[[:space:]]*\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' "$file" | sort -u)"
  saved="$(mktemp "${TMPDIR:-/tmp}/svn2git-env.XXXXXX")"
  for k in $keys; do
    eval "had=\${$k+yes}"
    if [ "$had" = "yes" ]; then
      printf '%s=%s\n' "$k" "${!k}" >> "$saved"
    fi
  done

  set -a
  # shellcheck disable=SC1090
  . "$file"
  set +a

  while IFS= read -r line; do
    [ -n "$line" ] || continue
    export "${line%%=*}=${line#*=}"
  done < "$saved"
  rm -f "$saved"
}

# 读配置键；未设置时返回 DEFAULT。stdout 输出生效值。
cfg() { # KEY DEFAULT → 输出生效值（环境变量优先于默认值）
  local key="$1" default="${2:-}" val=""
  eval "val=\"\${$key:-\$default}\""
  printf '%s' "$val"
}

# 根据 WORK_DIR 派生所有产物子目录并 export；非 dry-run 时 mkdir -p。
paths_init() {
  local base="$SVN2GIT_ROOT"
  local work
  work="$(cfg WORK_DIR "./work")"
  case "$work" in
    /*) ;;
    *)  work="$base/${work#./}" ;;
  esac
  WORK_DIR="$work"
  PROJECTS_DIR="$WORK_DIR/projects"
  STATE_DIR="$WORK_DIR/state"
  LOG_DIR="$WORK_DIR/logs"
  REPORT_DIR="$WORK_DIR/reports"
  PLAN_DIR="$WORK_DIR/plan"
  LOCK_DIR="$WORK_DIR/.locks"
  export WORK_DIR PROJECTS_DIR STATE_DIR LOG_DIR REPORT_DIR PLAN_DIR LOCK_DIR
  if [ "${DRY_RUN:-0}" != "1" ]; then
    mkdir -p "$PROJECTS_DIR" "$STATE_DIR" "$LOG_DIR" "$REPORT_DIR" "$PLAN_DIR" "$LOCK_DIR" 2>/dev/null || true
  fi
}

# ---------- 清单 ----------

# 是否 layout 全量迁移（CLI --layout）。
is_layout_mode() {
  [ "${MIGRATE_LAYOUT:-0}" = "1" ]
}

# 解析 PROJECTS_FILE 为绝对路径。
# --layout 时默认 projects-layout.list，否则 projects.list；PROJECTS_FILE 可覆盖。
projects_file() {
  local f default="./projects.list"
  if is_layout_mode; then
    default="./projects-layout.list"
  fi
  f="$(cfg PROJECTS_FILE "$default")"
  case "$f" in
    /*) printf '%s' "$f" ;;
    *)  printf '%s/%s' "$SVN2GIT_ROOT" "${f#./}" ;;
  esac
}

# 拼接 SVN URL 路径（去掉重复斜杠）。
svn_join_url() { # ROOT SUB
  local root="${1%/}" sub="${2#/}"
  printf '%s/%s' "$root" "$sub"
}

# 输出 "name<TAB>url"；layout 模式额外输出 "name<TAB>url<TAB>trunk<TAB>branches<TAB>tags"。
# 自动处理 CR、首尾空白、注释与空行。
parse_projects() { # FILE
  local file="${1:-$(projects_file)}"
  [ -f "$file" ] || { log_error "清单文件不存在: $file"; return 1; }
  if is_layout_mode; then
    awk '
      function trim(s) { gsub(/^[ \t]+/, "", s); gsub(/[ \t]+$/, "", s); return s }
      {
        sub(/\r$/, "")
        $0 = trim($0)
        if ($0 == "" || $0 ~ /^#/) next
        name = $1
        url = $2
        trunk = "trunk"; branches = "branches"; tags = "tags"
        for (i = 3; i <= NF; i++) {
          if ($i ~ /^trunk=/) trunk = substr($i, 7)
          else if ($i ~ /^branches=/) branches = substr($i, 10)
          else if ($i ~ /^tags=/) tags = substr($i, 6)
        }
        print name "\t" url "\t" trunk "\t" branches "\t" tags
      }
    ' "$file"
  else
    awk '
      { sub(/\r$/, "") }
      { gsub(/^[ \t]+/, ""); gsub(/[ \t]+$/, "") }
      $0 == "" { next }
      /^#/ { next }
      { print $1 "\t" $2 }
    ' "$file"
  fi
}

# 只校验，不输出正常数据；有问题逐条报错并 return 1。
validate_projects() { # FILE
  local file="${1:-$(projects_file)}"
  if is_layout_mode; then
    validate_layout_projects "$file"
  else
    validate_trunk_projects "$file"
  fi
}

# trunk-only：严格两列。
validate_trunk_projects() { # FILE
  local file="$1"
  local nf name url rc=0 parsed names dups
  [ -f "$file" ] || { log_error "清单文件不存在: $file"; return 1; }

  parsed="$(mktemp "${TMPDIR:-/tmp}/svn2git-list.XXXXXX")"
  names="$(mktemp "${TMPDIR:-/tmp}/svn2git-names.XXXXXX")"

  awk '
    { sub(/\r$/, "") }
    { gsub(/^[ \t]+/, ""); gsub(/[ \t]+$/, "") }
    $0 == "" { next }
    /^#/ { next }
    { print NF "\t" $1 "\t" $2 }
  ' "$file" > "$parsed"

  while IFS='	' read -r nf name url; do
    [ -n "${nf:-}" ] || continue
    if [ "$nf" -lt 2 ]; then
      log_error "列数不足: [$name]（应为「项目名 SVN地址」两列）"
      rc=1
      continue
    fi
    if [ "$nf" -gt 2 ]; then
      log_error "非法项目名: [$name]（项目名不能包含空白，整行只允许两列）"
      rc=1
      continue
    fi
    case "$name" in
      ""|*[!A-Za-z0-9._-]*)
        log_error "非法项目名: [$name]（只允许 A-Za-z0-9._-）"
        rc=1
        continue
        ;;
    esac
    case "$url" in
      http://*|https://*|svn://*|file://*) ;;
      *)
        log_error "不支持的协议: [$url]（只支持 http/https/svn/file）"
        rc=1
        continue
        ;;
    esac
    printf '%s\n' "$name" >> "$names"
  done < "$parsed"

  if [ -s "$names" ]; then
    dups="$(sort "$names" | uniq -d | tr '\n' ' ')"
    if [ -n "$dups" ]; then
      log_error "重复项目名: $dups"
      rc=1
    fi
  fi

  rm -f "$parsed" "$names"
  return "$rc"
}

# layout：项目名 + 根 URL + 可选 trunk=/branches=/tags=
validate_layout_projects() { # FILE
  local file="$1"
  local line name url rest tok key val rc=0 names dups i
  [ -f "$file" ] || { log_error "清单文件不存在: $file"; return 1; }

  names="$(mktemp "${TMPDIR:-/tmp}/svn2git-names.XXXXXX")"

  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    line="$(printf '%s' "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    [ -n "$line" ] || continue
    case "$line" in
      \#*) continue ;;
    esac

    name="$(printf '%s' "$line" | awk '{print $1}')"
    url="$(printf '%s' "$line" | awk '{print $2}')"
    if [ -z "$name" ] || [ -z "$url" ]; then
      log_error "列数不足: [$name]（应为「项目名 根URL [trunk=..] [branches=..] [tags=..]」）"
      rc=1
      continue
    fi
    case "$name" in
      ""|*[!A-Za-z0-9._-]*)
        log_error "非法项目名: [$name]（只允许 A-Za-z0-9._-）"
        rc=1
        continue
        ;;
    esac
    case "$url" in
      http://*|https://*|svn://*|file://*) ;;
      *)
        log_error "不支持的协议: [$url]（只支持 http/https/svn/file）"
        rc=1
        continue
        ;;
    esac

    rest="$(printf '%s' "$line" | awk '{for (i=3;i<=NF;i++) printf "%s%s", (i>3?" ":""), $i}')"
    for tok in $rest; do
      case "$tok" in
        trunk=*|branches=*|tags=*)
          key="${tok%%=*}"
          val="${tok#*=}"
          if [ -z "$val" ] || printf '%s' "$val" | grep -q '[[:space:]]'; then
            log_error "$name: 非法布局值 [$tok]（值不能为空或含空白）"
            rc=1
            continue
          fi
          # branches=- / tags=- 表示该侧不存在、不传对应 --branches/--tags
          # trunk 必须存在，不能写 trunk=-
          if [ "$val" = "-" ]; then
            if [ "$key" = "trunk" ]; then
              log_error "$name: trunk 不能为 -（layout 至少要有开发目录）"
              rc=1
            fi
            continue
          fi
          ;;
        *=*)
          log_error "$name: 未知布局字段 [${tok%%=*}]（只允许 trunk/branches/tags）"
          rc=1
          ;;
        *)
          log_error "$name: 非法字段 [$tok]（应为 key=value）"
          rc=1
          ;;
      esac
    done
    printf '%s\n' "$name" >> "$names"
  done < "$file"

  if [ -s "$names" ]; then
    dups="$(sort "$names" | uniq -d | tr '\n' ' ')"
    if [ -n "$dups" ]; then
      log_error "重复项目名: $dups"
      rc=1
    fi
  fi

  rm -f "$names"
  return "$rc"
}

# 按项目名查 SVN URL（trunk 路径或 layout 根）；找不到则 return 非 0。
lookup_url() { # NAME
  local name="$1" file
  file="$(projects_file)"
  [ -f "$file" ] || { log_error "清单文件不存在: $file"; return 1; }
  parse_projects "$file" | awk -F'\t' -v n="$name" '$1 == n { print $2; exit }' | grep .
}

# 查 layout 目录名；输出 "trunk<TAB>branches<TAB>tags"。非 layout 模式返回默认三目录。
lookup_layout() { # NAME
  local name="$1" file line
  if ! is_layout_mode; then
    printf 'trunk\tbranches\ttags'
    return 0
  fi
  file="$(projects_file)"
  line="$(parse_projects "$file" | awk -F'\t' -v n="$name" '$1 == n { print; exit }')"
  [ -n "$line" ] || return 1
  printf '%s' "$line" | awk -F'\t' '{ print $3 "\t" $4 "\t" $5 }'
}

# 校验清单并把错误直接抛出（所有步骤入口统一调用）。
require_valid_projects() {
  validate_projects "$(projects_file)"
}

# 项目名对应的目录，并确保它落在 PROJECTS_DIR 之内（防 ../ 越界删除）。
project_dir_or_die() { # NAME
  local name="$1" dir="$PROJECTS_DIR/$1"
  case "$name" in
    ""|*[!A-Za-z0-9._-]*)
      log_error "非法项目名: [$name]"
      return 1
      ;;
  esac
  case "$dir" in
    "$PROJECTS_DIR"/*) ;;
    *)
      log_error "拒绝操作越界路径: $dir"
      return 1
      ;;
  esac
  printf '%s' "$dir"
}

# SVN_CONFIG_DIR 的绝对路径（为空则输出空串）。
svn_config_dir_abs() {
  local d
  d="$(cfg SVN_CONFIG_DIR "")"
  [ -n "$d" ] || return 0
  case "$d" in
    /*) printf '%s' "$d" ;;
    *)  printf '%s/%s' "$SVN2GIT_ROOT" "${d#./}" ;;
  esac
}

# 从 authors 文件里取出 "name = ..." 左侧的 name（每行一个）。
author_names_in_file() { # FILE
  local file="$1"
  [ -f "$file" ] || return 0
  sed -n 's/^[[:space:]]*\([^[:space:]=]*\)[[:space:]]*=.*/\1/p' "$file"
}

# ---------- 时间与日志文件 ----------

now_iso() {
  date +%Y-%m-%dT%H:%M:%S%z
}

# 单项目步骤日志路径：$LOG_DIR/<NAME>-<STEP>.log
project_log() { # NAME STEP
  printf '%s/%s-%s.log' "$LOG_DIR" "$1" "$2"
}

# ---------- state ----------
# 格式：每行 KEY=VALUE；state_set 先过滤旧键再追加，最后 mv 原子替换。

state_file() { # NAME
  printf '%s/%s.meta' "$STATE_DIR" "$1"
}

# 读键；文件不存在或键缺失时输出空串并 return 0。
state_get() { # NAME KEY
  local file
  file="$(state_file "$1")"
  [ -f "$file" ] || return 0
  awk -v k="$2" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { printf "%s", v }' "$file"
}

# 写键；VALUE 内换行会被压成空格，避免破坏一行一键格式。
state_set() { # NAME KEY VALUE
  local name="$1" key="$2" val="${3:-}" file tmp
  val="$(printf '%s' "$val" | tr '\n\r' '  ')"
  file="$(state_file "$name")"
  tmp="$file.tmp.$$"
  if [ -f "$file" ]; then
    awk -v k="$key" 'index($0, k "=") != 1 { print }' "$file" > "$tmp"
  else
    : > "$tmp"
  fi
  printf '%s=%s\n' "$key" "$val" >> "$tmp"
  mv "$tmp" "$file"
}

# ---------- 锁 ----------

# 锁目录里写 PID；持有者已不存在则接管，避免崩溃后永久跳过。
# 成功 return 0；仍被活进程占用 return 1。
lock_project() { # NAME
  local lock="$LOCK_DIR/$1.lock" owner
  if mkdir "$lock" 2>/dev/null; then
    printf '%s\n' "$$" > "$lock/pid"
    return 0
  fi
  owner="$(cat "$lock/pid" 2>/dev/null || true)"
  case "$owner" in
    ""|*[!0-9]*) ;;   # 没有 PID 的旧锁：按陈旧处理
    *)
      if kill -0 "$owner" 2>/dev/null; then
        return 1      # 持有者还活着
      fi
      ;;
  esac
  log_warn "$1: 清理陈旧锁（持有者 ${owner:-未知} 已不存在）"
  rm -rf "$lock"
  if mkdir "$lock" 2>/dev/null; then
    printf '%s\n' "$$" > "$lock/pid"
    return 0
  fi
  return 1
}

unlock_project() { # NAME
  rm -rf "$LOCK_DIR/$1.lock" 2>/dev/null || true
}

# ---------- 脱敏 ----------

# 把密码、token 字面量与任意 glpat-* 形式的凭据替换为 ***（stdin → stdout）。
redact() {
  awk -v p="${SVN_PASSWORD:-}" -v t="${GITLAB_TOKEN:-}" '
    function repl(s, needle,   out, i) {
      if (needle == "") return s
      out = ""
      while ((i = index(s, needle)) > 0) {
        out = out substr(s, 1, i - 1) "***"
        s = substr(s, i + length(needle))
      }
      return out s
    }
    {
      line = $0
      line = repl(line, p)
      line = repl(line, t)
      gsub(/glpat-[A-Za-z0-9_-]+/, "***", line)
      print line
    }
  '
}

# ---------- 项目选择 ----------

# 按清单顺序选出本次要处理的项目名（空格分隔一行）。
# 过滤顺序：PROJECTS_FILTER → FROM_PROJECT（跳过该名及之前）→ PROJECTS_EXCLUDE。
select_projects() {
  local names out n wanted
  names="$(parse_projects "$(projects_file)" | cut -f1)"
  [ -n "$names" ] || return 0

  if [ -n "${PROJECTS_FILTER:-}" ]; then
    for wanted in $PROJECTS_FILTER; do
      if ! printf '%s\n' "$names" | grep -qx "$wanted"; then
        log_error "清单中不存在项目: $wanted"
        return 1
      fi
    done
    out=""
    for n in $names; do
      case " $PROJECTS_FILTER " in
        *" $n "*) out="$out $n" ;;
      esac
    done
    names="${out# }"
  fi

  if [ -n "${FROM_PROJECT:-}" ]; then
    out=""
    local skip=1
    for n in $names; do
      if [ "$skip" = "1" ]; then
        [ "$n" = "$FROM_PROJECT" ] && skip=0
        continue
      fi
      out="$out $n"
    done
    names="${out# }"
  fi

  if [ -n "${PROJECTS_EXCLUDE:-}" ]; then
    out=""
    for n in $names; do
      case " $PROJECTS_EXCLUDE " in
        *" $n "*) continue ;;
      esac
      out="$out $n"
    done
    names="${out# }"
  fi

  [ -n "$names" ] || return 0
  printf '%s\n' $names
}

# 列出某步骤处于指定状态的项目（用于 all 里排除失败项目）。
projects_with_status() { # CMD STATUS
  local cmd="$1" want="$2" f name
  for f in "$STATE_DIR"/*.meta; do
    [ -f "$f" ] || continue
    name="$(basename "$f" .meta)"
    [ "$(state_get "$name" "${cmd}_status")" = "$want" ] && printf '%s\n' "$name"
  done
  return 0
}

# ---------- 步骤分派 ----------

# 命令名 → steps/ 下脚本路径。
step_file_for() { # CMD
  local f
  case "$1" in
    check)   f="10-check.sh" ;;
    authors) f="20-authors.sh" ;;
    fetch)   f="30-fetch.sh" ;;
    verify)  f="40-verify.sh" ;;
    push)    f="50-push.sh" ;;
    report)  f="90-report.sh" ;;
    *)       f="$1.sh" ;;
  esac
  printf '%s/%s' "${STEPS_DIR:-$SVN2GIT_ROOT/steps}" "$f"
}

# source 对应步骤脚本（定义 step_one / step_main）。
load_step() { # CMD
  local f
  f="$(step_file_for "$1")"
  [ -f "$f" ] || return 1
  # shellcheck disable=SC1090
  . "$f"
}

# ---------- 单项目执行 ----------

# 跑单个项目的一步：加锁 → 调 step_one → 写状态/日志 → 解锁。
# dry-run 时只打印 WOULD RUN，不调 step_one。
run_one() { # CMD NAME
  local cmd="$1" name="$2" log rc
  PROJECT="$name"
  SVN_URL="$(lookup_url "$name" 2>/dev/null || true)"
  if [ -z "$SVN_URL" ]; then
    log_error "$name: 清单中找不到该项目"
    return 1
  fi

  if [ "${DRY_RUN:-0}" = "1" ]; then
    printf 'WOULD RUN %s %s\n' "$cmd" "$name" >&2
    return 0
  fi

  if ! lock_project "$name"; then
    log_warn "$name: 已被其它进程锁定，跳过"
    state_set "$name" "${cmd}_status" "locked"
    return 1
  fi
  # 任何异常退出（含 Ctrl-C）都要释放锁，避免项目被永久跳过
  trap 'unlock_project "$name"' EXIT INT TERM

  if ! declare -F step_one >/dev/null 2>&1; then
    log_error "内部错误: 步骤 $cmd 未定义 step_one"
    unlock_project "$name"
    trap - EXIT INT TERM
    return 1
  fi

  log="$(project_log "$name" "$cmd")"
  : > "$log"
  printf '== %s %s @ %s\n' "$cmd" "$name" "$(now_iso)" >> "$log"

  if [ "${VERBOSE:-0}" = "1" ]; then
    step_one 2>&1 | tee -a "$log"
    rc=${PIPESTATUS[0]}
  else
    step_one >> "$log" 2>&1
    rc=$?
  fi

  if [ "$rc" -eq 0 ]; then
    state_set "$name" "${cmd}_status" "ok"
    state_set "$name" "${cmd}_error" ""
  else
    state_set "$name" "${cmd}_status" "fail"
    state_set "$name" "${cmd}_error" "$(tail -n 5 "$log" | redact)"
    log_error "$name: $cmd 失败 — $(grep -v '^$' "$log" | tail -n 1 | redact)（日志: ${log}）"
  fi
  state_set "$name" "updated_at" "$(now_iso)"

  unlock_project "$name"
  trap - EXIT INT TERM
  return "$rc"
}

# 对选中项目批量执行某步骤；写 $STATE_DIR/.last_run 为失败数。
# JOBS>1 时仅 check/fetch/verify 走 xargs 并发；其余强制串行。
# 单项目失败不中断整批（除非外层 --fail-fast）；本函数始终 return 0
#（清单选择失败除外 return 1）。
run_step() { # CMD
  local cmd="$1" names jobs
  names="$(select_projects)" || return 1
  if [ -z "$names" ]; then
    log_warn "没有选中任何项目"
    [ "${DRY_RUN:-0}" = "1" ] || printf '0\n' > "$STATE_DIR/.last_run"
    return 0
  fi

  jobs="${JOBS:-1}"
  case "$cmd" in
    check|fetch|verify) ;;
    *) jobs=1 ;;
  esac

  if [ "$jobs" -gt 1 ]; then
    printf '%s\n' $names | xargs -P "$jobs" -n 1 "$SVN2GIT_ROOT/svn2git" __worker "$cmd" || true
  else
    local name
    for name in $names; do
      ( run_one "$cmd" "$name" ) || true
    done
  fi

  STEP_FAILED=0
  local name f
  for name in $names; do
    f="$(state_file "$name")"
    if [ -f "$f" ] && grep -qE "^${cmd}_status=(fail|locked)" "$f"; then
      STEP_FAILED=$((STEP_FAILED + 1))
    fi
  done
  if [ "${DRY_RUN:-0}" != "1" ]; then
    printf '%s\n' "$STEP_FAILED" > "$STATE_DIR/.last_run"
  fi
  return 0
}
