#!/usr/bin/env bash
# 端到端：本地 SVN fixture → 全流程 → 本地裸库，不依赖网络与 GitLab。
set -u
. "$(dirname "$0")/helpers.sh"
. "$REPO_ROOT/lib/common.sh"

TMP="$(tmpdir)"
trap 'rm -rf "$TMP"' EXIT

REPO="$(bash "$REPO_ROOT/tests/fixture-svn.sh" "$TMP/svn")"
SVN_WC="$TMP/svn/wc"
LIST="$TMP/list"
printf 'projA\t%s/projA/trunk\nprojB\t%s/projB/trunk\n' "$REPO" "$REPO" > "$LIST"

WORK="$TMP/work"
REMOTES="$TMP/remotes/migration"
mkdir -p "$REMOTES"
git init -q --bare "$REMOTES/projA.git"
git init -q --bare "$REMOTES/projB.git"

ENV_FILE="$TMP/env"
cat > "$ENV_FILE" <<EOF
WORK_DIR="$WORK"
PROJECTS_FILE="$LIST"
SVN_USERNAME="tester"
SVN_REVISION_MODE="limit"
SVN_REVISION_LIMIT="3"
AUTHOR_CHECK="false"
GITLAB_BASE_URL="https://gitlab.example.com"
GITLAB_GROUP="migration"
GITLAB_TOKEN=""
GITLAB_CREATE_PROJECT="false"
GITLAB_PUSH_PROTOCOL="https"
GITLAB_HTTPS_URL_TEMPLATE="file://$REMOTES/{name}.git"
EOF

STATE_DIR="$WORK/state"
export STATE_DIR
sget() { state_get "$1" "$2"; }
run() { "$REPO_ROOT/svn2git" "$@" -e "$ENV_FILE"; }

# 1) 全流程
run all > "$TMP/all.log" 2>&1
assert_eq "0" "$?" "all 应成功"
assert_contains "$(cat "$TMP/all.log")" "全部完成" "all 应打印完成"

assert_eq "4" "$(sget projA start_rev)" "projA start_rev 应为 4"
assert_eq "6" "$(sget projA end_rev)" "projA end_rev 应为 6"
assert_eq "3" "$(sget projA commits)" "projA 应拉取 3 个提交"
assert_eq "ok" "$(sget projA push_status)" "projA 应推送成功"
assert_eq "3" "$(git --git-dir="$REMOTES/projA.git" rev-list --count master)" "裸库 projA 应有 3 个提交（r4..r6）"
assert_eq "$(sget projA commits)" "$(git --git-dir="$REMOTES/projA.git" rev-list --count master)" "裸库提交数应与本地一致"

assert_eq "ok" "$(sget projB push_status)" "projB 应推送成功"

# 1.5) 并发 worker 必须继承 -e 指定的配置文件
run check --refresh-plan -j 2 >/dev/null 2>&1
assert_eq "0" "$?" "并发 check 应成功"
assert_eq "ok" "$(sget projA plan_status)" "并发后 projA 计划应为 ok"
assert_eq "ok" "$(sget projB plan_status)" "并发后 projB 计划应为 ok"

# 2) SVN 前进后续拉
printf 'more\n' >> "$SVN_WC/projA/trunk/f.txt"
svn ci -q -m "A e2e new" "$SVN_WC" --username tester
run fetch --project projA >/dev/null 2>&1
assert_eq "4" "$(sget projA commits)" "续拉后应变成 4 个提交"

# 3) --project 只影响目标项目
before="$(sget projA updated_at)"
sleep 1
run check --project projB >/dev/null 2>&1
assert_eq "$before" "$(sget projA updated_at)" "只跑 projB 不应改动 projA"
assert_ne "$before" "$(sget projB updated_at)" "projB 自身应被更新"

# 4) --dry-run 不写盘
list_before="$(ls "$STATE_DIR"; ls "$WORK/logs" 2>/dev/null)"
run all --dry-run >/dev/null 2>&1
assert_eq "0" "$?" "dry-run 应成功"
list_after="$(ls "$STATE_DIR"; ls "$WORK/logs" 2>/dev/null)"
assert_eq "$list_before" "$list_after" "dry-run 不应产生新文件"

# 5) 有项目失败时退出码 1，且其它项目继续
printf 'broken\thttps://svn.invalid/trunk/broken\n' >> "$LIST"
run check > "$TMP/check.log" 2>&1
assert_eq "1" "$?" "有项目失败时退出码应为 1"
assert_eq "fail" "$(sget broken plan_status)" "broken 应 plan fail"
assert_eq "ok" "$(sget projA plan_status)" "其余项目应仍成功"

# 6) clean 需要 --yes
run clean --project projB >/dev/null 2>&1
assert_eq "2" "$?" "clean 缺 --yes 应以用法错误退出"
run clean --project projB --yes >/dev/null 2>&1
assert_eq "0" "$?" "clean --yes 应成功"
assert_file_missing "$WORK/projects/projB" "clean 应删除本地仓库"
assert_eq "clean" "$(sget projB plan_status)" "state 应标记 clean"

# 7) 最终：完整跑一次，确认报告生成
reports_before="$(ls "$WORK"/reports/*.md 2>/dev/null | wc -l | tr -d ' ')"
run all --project projA --project projB --refresh-plan >/dev/null 2>&1
assert_eq "0" "$?" "完整重跑应成功（projB 会被重新 clone）"
assert_eq "$((reports_before + 1))" "$(ls "$WORK"/reports/*.md | wc -l | tr -d ' ')" "每次 report 都应生成新文件"

printf 'OK %s\n' "$(basename "$0")"
