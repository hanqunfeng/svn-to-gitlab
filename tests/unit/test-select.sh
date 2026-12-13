#!/usr/bin/env bash
# 项目选择、锁、单项目执行与 dry-run/verbose
set -u
. "$(dirname "$0")/../helpers.sh"
. "$REPO_ROOT/lib/common.sh"

TMP="$(tmpdir)"
trap 'rm -rf "$TMP"' EXIT

WORK_DIR="$TMP/work"
paths_init
LIST_FILE="$TMP/list"
printf 'A https://h/a/trunk/A\nB https://h/b/trunk/B\nC https://h/c/trunk/C\n' > "$LIST_FILE"
PROJECTS_FILE="$LIST_FILE"
export PROJECTS_FILE

STEPS_DIR="$TMP/steps"
mkdir -p "$STEPS_DIR"
cat > "$STEPS_DIR/demo.sh" <<'EOF'
step_one() {
  printf 'hello-verbose %s %s\n' "$PROJECT" "${SVN_URL:-}"
  return 3
}
EOF
export STEPS_DIR
# run_step/run_one 只调用 step_one，步骤文件由入口负责 source（测试自行 source）
. "$STEPS_DIR/demo.sh"

# 1) 单个过滤
PROJECTS_FILTER="B"
export PROJECTS_FILTER
assert_eq "B" "$(select_projects)" "filter 应只保留 B"

# 2) 多个过滤保持清单顺序
PROJECTS_FILTER="C A"
export PROJECTS_FILTER
assert_eq "A
C" "$(select_projects)" "filter 应保持清单顺序"

# 3) --from 不含该项目的下一个开始
PROJECTS_FILTER=""
export PROJECTS_FILTER
FROM_PROJECT="B"
export FROM_PROJECT
assert_eq "C" "$(select_projects)" "from 应排除自身并返回后续项目"

# 4) filter 与 from 同时生效
PROJECTS_FILTER="A C"
FROM_PROJECT="A"
export PROJECTS_FILTER FROM_PROJECT
assert_eq "C" "$(select_projects)" "应先 filter 再 from"
FROM_PROJECT=""
export FROM_PROJECT

# 5) 锁
lock_project A || fail "首次加锁应成功"
assert_status 1 lock_project A
unlock_project A

# 6) 单项目失败记录状态，且不中断遍历
PROJECTS_FILTER="A"
export PROJECTS_FILTER
STEP_FAILED=0
run_step demo >/dev/null 2>&1
assert_eq "1" "$STEP_FAILED" "应统计到一个失败"
assert_eq "fail" "$(state_get A demo_status)" "run_one 应写 demo_status=fail"
assert_ne "" "$(state_get A demo_error)" "run_one 应写 demo_error"

# 7) dry-run 不写盘
DRY_RUN=1
export DRY_RUN
WORK_DIR="$TMP/dry"
paths_init
STEP_FAILED=0
run_step demo >/dev/null 2>&1
assert_file_missing "$WORK_DIR/state" "dry-run 不应创建 state 目录"
assert_file_missing "$WORK_DIR/logs" "dry-run 不应创建 logs 目录"
DRY_RUN=0
export DRY_RUN

# 8) verbose 同时输出到 stderr，且 run_one 注入 PROJECT/SVN_URL
WORK_DIR="$TMP/verbose"
paths_init
VERBOSE=1
export VERBOSE
out=$(run_one demo A 2>&1)
assert_contains "$out" "hello-verbose A https://h/a/trunk/A" "verbose 应把子命令输出转到 stderr 并注入上下文"
VERBOSE=0
export VERBOSE

printf 'OK %s\n' "$(basename "$0")"
