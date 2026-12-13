# shellcheck shell=bash
# 公共库：配置、日志、清单解析、路径派生。
# 被 source 使用；禁止在本文件里 set -e（会吞掉预期的非零返回）。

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

cfg() { # KEY DEFAULT → 输出生效值（环境变量优先于默认值）
  local key="$1" default="${2:-}" val=""
  eval "val=\"\${$key:-\$default}\""
  printf '%s' "$val"
}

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

projects_file() {
  local f
  f="$(cfg PROJECTS_FILE "./projects.list")"
  case "$f" in
    /*) printf '%s' "$f" ;;
    *)  printf '%s/%s' "$SVN2GIT_ROOT" "${f#./}" ;;
  esac
}

# 输出 "name<TAB>url"；自动处理 CR、首尾空白、注释与空行。
parse_projects() { # FILE
  local file="${1:-$(projects_file)}"
  [ -f "$file" ] || { log_error "清单文件不存在: $file"; return 1; }
  awk '
    { sub(/\r$/, "") }
    { gsub(/^[ \t]+/, ""); gsub(/[ \t]+$/, "") }
    $0 == "" { next }
    /^#/ { next }
    { print $1 "\t" $NF }
  ' "$file"
}

# 只校验，不输出正常数据；有问题逐条报错并 exit 1。
validate_projects() { # FILE
  local file="${1:-$(projects_file)}"
  local nf name url rc=0 parsed names dups
  [ -f "$file" ] || { log_error "清单文件不存在: $file"; return 1; }

  parsed="$(mktemp "${TMPDIR:-/tmp}/svn2git-list.XXXXXX")"
  names="$(mktemp "${TMPDIR:-/tmp}/svn2git-names.XXXXXX")"

  awk '
    { sub(/\r$/, "") }
    { gsub(/^[ \t]+/, ""); gsub(/[ \t]+$/, "") }
    $0 == "" { next }
    /^#/ { next }
    { print NF "\t" $1 "\t" $NF }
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

lookup_url() { # NAME
  local name="$1" file
  file="$(projects_file)"
  [ -f "$file" ] || { log_error "清单文件不存在: $file"; return 1; }
  parse_projects "$file" | awk -F'\t' -v n="$name" '$1 == n { print $2; exit }' | grep .
}

# 校验清单并把错误直接抛出（所有步骤入口统一调用）
require_valid_projects() {
  validate_projects "$(projects_file)"
}

# 项目名对应的目录，并确保它落在 PROJECTS_DIR 之内（防 ../ 越界删除）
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

# SVN_CONFIG_DIR 的绝对路径（为空则输出空串）
svn_config_dir_abs() {
  local d
  d="$(cfg SVN_CONFIG_DIR "")"
  [ -n "$d" ] || return 0
  case "$d" in
    /*) printf '%s' "$d" ;;
    *)  printf '%s/%s' "$SVN2GIT_ROOT" "${d#./}" ;;
  esac
}

# 从 authors 文件里取出 "name = ..." 左侧的 name
author_names_in_file() { # FILE
  local file="$1"
  [ -f "$file" ] || return 0
  sed -n 's/^[[:space:]]*\([^[:space:]=]*\)[[:space:]]*=.*/\1/p' "$file"
}

# ---------- 时间与日志文件 ----------

now_iso() {
  date +%Y-%m-%dT%H:%M:%S%z
}

project_log() { # NAME STEP
  printf '%s/%s-%s.log' "$LOG_DIR" "$1" "$2"
}

# ---------- state ----------

state_file() { # NAME
  printf '%s/%s.meta' "$STATE_DIR" "$1"
}

state_get() { # NAME KEY
  local file
  file="$(state_file "$1")"
  [ -f "$file" ] || return 0
  awk -v k="$2" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { printf "%s", v }' "$file"
}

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

# 把密码、token 字面量与任意 glpat-* 形式的凭据替换为 ***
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

# 列出某步骤处于指定状态的项目（用于排除失败项目）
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

load_step() { # CMD
  local f
  f="$(step_file_for "$1")"
  [ -f "$f" ] || return 1
  # shellcheck disable=SC1090
  . "$f"
}

# ---------- 单项目执行 ----------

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
