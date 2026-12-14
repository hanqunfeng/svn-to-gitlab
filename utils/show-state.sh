#!/usr/bin/env bash
# 查看 $WORK_DIR/state 下各项目 .meta 的区间/变更摘要。
# 用法:
#   ./utils/show-state.sh
#   ./utils/show-state.sh -e /path/to/.env
#   ./utils/show-state.sh /path/to/work/state
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$ROOT/lib/common.sh"

ENV_FILE="${ENV_FILE:-$ROOT/.env}"
STATE_ARG=""

while [ $# -gt 0 ]; do
  case "$1" in
    -e|--env)
      [ $# -ge 2 ] || { log_error "--env 需要一个文件参数"; exit 2; }
      ENV_FILE="$2"
      shift 2
      ;;
    -h|--help)
      cat <<'EOF'
用法: show-state.sh [-e .env] [state目录]

默认读取 .env 里的 WORK_DIR/state；也可直接传入 state 目录路径。
EOF
      exit 0
      ;;
    -*)
      log_error "未知选项: $1"
      exit 2
      ;;
    *)
      STATE_ARG="$1"
      shift
      ;;
  esac
done

if [ -f "$ENV_FILE" ]; then
  load_env "$ENV_FILE" || exit 1
fi
paths_init

if [ -n "$STATE_ARG" ]; then
  case "$STATE_ARG" in
    /*) STATE_DIR="$STATE_ARG" ;;
    *)  STATE_DIR="$ROOT/${STATE_ARG#./}" ;;
  esac
  export STATE_DIR
fi

if [ ! -d "$STATE_DIR" ]; then
  log_error "state 目录不存在: $STATE_DIR"
  exit 1
fi

shopt -s nullglob
metas=("$STATE_DIR"/*.meta)
if [ ${#metas[@]} -eq 0 ]; then
  log_warn "没有找到任何 .meta: $STATE_DIR"
  exit 0
fi

# 一行一个项目，字段与手工 grep 一致，便于扫一眼
for f in "${metas[@]}"; do
  printf '%s: ' "$(basename "$f")"
  grep -E '^(rev_mode|svn_changes|start_rev|end_rev)=' "$f" | tr '\n' ' '
  echo
done
