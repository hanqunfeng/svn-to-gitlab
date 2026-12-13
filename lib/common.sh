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

load_env() { # FILE
  local file="$1"
  [ -f "$file" ] || { log_error "配置文件不存在: $file"; return 1; }
  set -a
  # shellcheck disable=SC1090
  . "$file"
  set +a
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
  parse_projects "$file" | awk -F'\t' -v n="$name" '$1 == n { print $2; found = 1 } END { exit(found ? 0 : 1) }'
}
