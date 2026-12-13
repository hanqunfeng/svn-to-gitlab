#!/usr/bin/env bash
# 配置加载与路径派生：默认值 < .env < 环境变量
set -u
. "$(dirname "$0")/../helpers.sh"
. "$REPO_ROOT/lib/common.sh"

TMP="$(tmpdir)"
trap 'rm -rf "$TMP"' EXIT

# 1) 未加载 .env 时用内置默认
assert_eq "10000" "$(cfg SVN_REVISION_LIMIT 10000)" "默认值应生效"

# 2) .env 覆盖默认
cat > "$TMP/env" <<'EOF'
SVN_REVISION_LIMIT="20"
WORK_DIR="$TMP/work-dir"
EOF
load_env "$TMP/env"
assert_eq "20" "$(cfg SVN_REVISION_LIMIT 10000)" ".env 应覆盖默认值"
assert_eq "$TMP/work-dir" "$(cfg WORK_DIR ./work)" ".env 中的 WORK_DIR 应生效"

# 3) 环境变量优先于 .env：真实流程是先 export 再 load_env
SVN_REVISION_LIMIT=5
export SVN_REVISION_LIMIT
load_env "$TMP/env"
assert_eq "5" "$(cfg SVN_REVISION_LIMIT 10000)" "环境变量应优先于 .env"

# 4) paths_init 派生绝对路径
WORK_DIR="./work"
paths_init
case "$WORK_DIR" in
  /*) ;;
  *) fail "WORK_DIR 应为绝对路径，实际 [$WORK_DIR]" ;;
esac
case "$STATE_DIR" in
  */state) ;;
  *) fail "STATE_DIR 应以 state 结尾，实际 [$STATE_DIR]" ;;
esac
assert_text="$STATE_DIR"
case "$assert_text" in
  /*) ;;
  *) fail "STATE_DIR 应为绝对路径，实际 [$STATE_DIR]" ;;
esac

printf 'OK %s\n' "$(basename "$0")"
