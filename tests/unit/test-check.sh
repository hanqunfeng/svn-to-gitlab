#!/usr/bin/env bash
# check 步骤：按路径的 revision 区间、计划缓存、退化、布局根与作者预校验
set -u
. "$(dirname "$0")/../helpers.sh"
. "$REPO_ROOT/lib/common.sh"

TMP="$(tmpdir)"
trap 'rm -rf "$TMP"' EXIT

REPO="$(bash "$REPO_ROOT/tests/fixture-svn.sh" "$TMP/svn")"
LIST="$TMP/list"
printf 'projA\t%s/projA/trunk\nprojB\t%s/projB/trunk\n' "$REPO" "$REPO" > "$LIST"

WORK="$TMP/work"
ENV_FILE="$TMP/env"
cat > "$ENV_FILE" <<EOF
WORK_DIR="$WORK"
PROJECTS_FILE="$LIST"
SVN_USERNAME="tester"
SVN_REVISION_MODE="limit"
SVN_REVISION_LIMIT="3"
GITLAB_BASE_URL="http://127.0.0.1:1"
GITLAB_GROUP="android/migration"
GITLAB_TOKEN=""
GITLAB_CREATE_PROJECT="true"
AUTHOR_CHECK="false"
EOF

STATE_DIR="$WORK/state"
export STATE_DIR
sget() { state_get "$1" "$2"; }
run() { "$REPO_ROOT/svn2git" check -e "$ENV_FILE" "$@"; }

# 1) limit=3：projA 的区间按路径计算，repo_head 只是快照
out="$(run --project projA 2>&1)"; rc=$?
assert_eq "0" "$rc" "check 应成功"
assert_eq "4" "$(sget projA start_rev)" "start_rev 应为 r4"
assert_eq "6" "$(sget projA end_rev)" "end_rev 应为按路径的 r6"
assert_eq "10" "$(sget projA repo_head_rev)" "repo_head_rev 应为仓库 HEAD r10"
assert_eq "3" "$(sget projA svn_changes)" "svn_changes 应为 3"
assert_eq "ok" "$(sget projA plan_status)" "plan_status 应为 ok"
assert_eq "tester" "$(sget projA authors)" "authors 应被记录"

# 2) plan.tsv 摘要
assert_contains "$(cat "$WORK/plan.tsv")" "projA" "plan.tsv 应包含 projA"

# 3) 计划缓存 + --refresh-plan
state_set projA plan_at "sentinel"
run --project projA >/dev/null 2>&1
assert_eq "sentinel" "$(sget projA plan_at)" "缓存命中时不应重探"
run --project projA --refresh-plan >/dev/null 2>&1
assert_ne "sentinel" "$(sget projA plan_at)" "--refresh-plan 应重探"

# 4) SVN_REVISION_MODE=all（同时验证环境变量优先于 .env）
SVN_REVISION_MODE=all run --project projA --refresh-plan >/dev/null 2>&1
assert_eq "1" "$(sget projA start_rev)" "all 模式 start_rev 应为 1"
assert_eq "all" "$(sget projA rev_mode)" "rev_mode 应为 all"

# 5) PLAN_SAVE_REV_LIST
PLAN_SAVE_REV_LIST=true run --project projA --refresh-plan >/dev/null 2>&1
assert_eq "3" "$(wc -l < "$WORK/plan/projA.revs" | tr -d ' ')" "revs 行数应等于 svn_changes"

# 6) limit 超过实际条数 → 退化为 all
SVN_REVISION_LIMIT=100 run --project projA --refresh-plan >/dev/null 2>&1
assert_eq "all" "$(sget projA rev_mode)" "触顶应退化为 all"
assert_eq "1" "$(sget projA start_rev)" "退化后 start_rev 应为 1"

# 7) 不可达 URL → plan fail，整批退出码 1
printf 'nope\thttps://svn.invalid/trunk/x\n' >> "$LIST"
out="$(run --project nope 2>&1)"; rc=$?
assert_eq "1" "$rc" "有项目失败时退出码应为 1"
assert_eq "fail" "$(sget nope plan_status)" "不可达 URL 应 plan fail"
assert_ne "" "$(sget nope plan_error)" "plan_error 应非空"

# 8) 认证组合互斥 → 立即失败
out="$(SVN_PASSWORD=x SVN_NO_AUTH_CACHE=true run --project projA --refresh-plan 2>&1)"; rc=$?
assert_eq "1" "$rc" "互斥组合应失败"
assert_eq "fail" "$(sget projA plan_status)" "互斥组合应 plan fail"
assert_contains "$(sget projA plan_error)" "互斥" "plan_error 应提示互斥"
assert_contains "$out" "互斥" "stderr 应提示互斥"

# 9) 布局根默认拒绝，放行后通过
printf 'root\t%s/projA\n' "$REPO" >> "$LIST"
run --project root >/dev/null 2>&1
assert_eq "fail" "$(sget root plan_status)" "布局根默认应失败"
assert_contains "$(sget root plan_error)" "布局根" "plan_error 应提到布局根"
CHECK_ALLOW_NON_TRUNK=true run --project root >/dev/null 2>&1
assert_eq "ok" "$(sget root plan_status)" "显式放行后应通过"

# 10) 作者预校验
AUTHFILE="$TMP/authors.txt"
printf 'other = Other <o@x>\n' > "$AUTHFILE"
AUTHOR_CHECK=true AUTHORS_FILE="$AUTHFILE" run --project projA --refresh-plan >/dev/null 2>&1
assert_eq "fail" "$(sget projA plan_status)" "缺作者应 plan fail"
assert_contains "$(sget projA plan_error)" "缺少作者" "应提示缺少作者"
assert_contains "$(sget projA plan_error)" "tester" "应列出缺失的作者"
printf 'tester = Tester <t@x>\n' >> "$AUTHFILE"
AUTHOR_CHECK=true AUTHORS_FILE="$AUTHFILE" run --project projA --refresh-plan >/dev/null 2>&1
assert_eq "ok" "$(sget projA plan_status)" "作者补齐后应通过"
AUTHOR_CHECK=false AUTHORS_FILE="$AUTHFILE" run --project projA --refresh-plan >/dev/null 2>&1
assert_eq "ok" "$(sget projA plan_status)" "关掉预校验应通过"

printf 'OK %s\n' "$(basename "$0")"
