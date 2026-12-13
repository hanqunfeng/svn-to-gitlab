#!/usr/bin/env bash
# verify：仓库健康、区间一致性与 warn；status：只读汇总
set -u
. "$(dirname "$0")/../helpers.sh"
. "$REPO_ROOT/lib/common.sh"
. "$REPO_ROOT/lib/git.sh"

TMP="$(tmpdir)"
trap 'rm -rf "$TMP"' EXIT

REPO="$(bash "$REPO_ROOT/tests/fixture-svn.sh" "$TMP/svn")"
LIST="$TMP/list"
printf 'projA\t%s/projA/trunk\n' "$REPO" > "$LIST"
WORK="$TMP/work"
ENV_FILE="$TMP/env"
cat > "$ENV_FILE" <<EOF
WORK_DIR="$WORK"
PROJECTS_FILE="$LIST"
SVN_USERNAME="tester"
SVN_REVISION_LIMIT="10"
AUTHOR_CHECK="false"
EOF

STATE_DIR="$WORK/state"
export STATE_DIR
sget() { state_get "$1" "$2"; }
DIR="$WORK/projects/projA"
run() { "$REPO_ROOT/svn2git" "$@" -e "$ENV_FILE"; }

run check --project projA >/dev/null 2>&1
run fetch --project projA >/dev/null 2>&1

# 1) 正常仓库
run verify --project projA >/dev/null 2>&1
assert_eq "0" "$?" "verify 应成功"
assert_eq "ok" "$(sget projA verify_status)" "verify_status 应为 ok"
assert_ne "" "$(sget projA head_sha)" "head_sha 应被记录"
assert_eq "$(sget projA fetched_end_rev)" "$(sget projA last_commit_rev)" "last_commit_rev 应等于 fetched_end_rev"

# 2) 工作区不干净
rm -f "$DIR/f.txt"
run verify --project projA >/dev/null 2>&1
assert_ne "0" "$?" "工作区脏应失败"
assert_contains "$(sget projA verify_error)" "工作区不干净" "错误应提示工作区不干净"
git -C "$DIR" checkout -- .

# 3) 末提交缺 git-svn-id
git -C "$DIR" -c user.name=t -c user.email=t@x commit -q --allow-empty -m "local only"
run verify --project projA >/dev/null 2>&1
assert_ne "0" "$?" "缺 git-svn-id 应失败"
assert_contains "$(sget projA verify_error)" "git-svn-id" "错误应提到 git-svn-id"
git -C "$DIR" reset -q --hard refs/remotes/git-svn

# 4) 计划落后 / 还有变更未拉取 —— 只 warn，不 fail
state_set projA end_rev "2"
run verify --project projA >/dev/null 2>&1
assert_eq "0" "$?" "计划落后不应失败"
assert_eq "ok" "$(sget projA verify_status)" "计划落后仍应 ok"
assert_contains "$(sget projA verify_warn)" "计划落后" "应提示计划落后"
state_set projA end_rev "999"
run verify --project projA >/dev/null 2>&1
assert_eq "ok" "$(sget projA verify_status)" "仍有变更未拉取时仍应 ok"
assert_contains "$(sget projA verify_warn)" "还有变更未拉取" "应提示还有变更未拉取"
state_set projA end_rev "6"

# 5) 没有仓库
printf 'ghost\t%s/projB/trunk\n' "$REPO" >> "$LIST"
run verify --project ghost >/dev/null 2>&1
assert_ne "0" "$?" "无仓库应失败"
assert_contains "$(sget ghost verify_error)" "先跑 fetch" "错误应提示先跑 fetch"

# 6) status：只读、不联网，包含项目与四列
printf 'dead\thttps://svn.invalid/trunk/x\n' >> "$LIST"
out="$(run status 2>&1)"; rc=$?
assert_eq "0" "$rc" "status 应成功且不访问网络"
assert_contains "$out" "projA" "status 应列出 projA"
assert_contains "$out" "计划" "status 应有计划列"
assert_contains "$out" "拉取" "status 应有拉取列"
assert_contains "$out" "校验" "status 应有校验列"
assert_contains "$out" "推送" "status 应有推送列"

printf 'OK %s\n' "$(basename "$0")"
