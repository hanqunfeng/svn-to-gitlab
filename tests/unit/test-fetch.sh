#!/usr/bin/env bash
# fetch 步骤：clone / 幂等续拉 / 同名不同源 / force-reclone / 作者文件
set -u
. "$(dirname "$0")/../helpers.sh"
. "$REPO_ROOT/lib/common.sh"
. "$REPO_ROOT/lib/git.sh"

TMP="$(tmpdir)"
trap 'rm -rf "$TMP"' EXIT

REPO="$(bash "$REPO_ROOT/tests/fixture-svn.sh" "$TMP/svn")"
SVN_WC="$TMP/svn/wc"
LIST="$TMP/list"
printf 'projA\t%s/projA/trunk\nprojB\t%s/projB/trunk\n' "$REPO" "$REPO" > "$LIST"

WORK="$TMP/work"
ENV_FILE="$TMP/env"
cat > "$ENV_FILE" <<EOF
WORK_DIR="$WORK"
PROJECTS_FILE="$LIST"
SVN_USERNAME="tester"
SVN_REVISION_LIMIT="10"
GITLAB_BASE_URL="http://127.0.0.1:1"
GITLAB_GROUP="android/migration"
GITLAB_TOKEN=""
GITLAB_CREATE_PROJECT="true"
AUTHOR_CHECK="false"
EOF

STATE_DIR="$WORK/state"
export STATE_DIR
sget() { state_get "$1" "$2"; }
svn2git() { "$REPO_ROOT/svn2git" "$@" -e "$ENV_FILE"; }

# 1) 首次 clone：全量（limit 10 > 6 次变更 → 退化）
svn2git check --project projA >/dev/null 2>&1
svn2git fetch --project projA >/dev/null 2>&1
assert_eq "0" "$?" "首次 fetch 应成功"
assert_status 0 git_is_repo "$WORK/projects/projA"
assert_eq "6" "$(sget projA commits)" "projA 应有 6 个提交（r1..r6 都 touch 该路径）"
assert_eq "1" "$(sget projA fetched_start_rev)" "首提交对应 r1"
assert_eq "6" "$(sget projA fetched_end_rev)" "末提交对应 r6"
assert_eq "ok" "$(sget projA fetch_status)" "fetch_status 应为 ok"

# 2) 重复执行幂等
svn2git fetch --project projA >/dev/null 2>&1
assert_eq "0" "$?" "重复 fetch 应成功"
assert_eq "6" "$(sget projA commits)" "重复 fetch 不应产生新提交"

# 3) SVN 新提交后续拉
printf 'more\n' >> "$SVN_WC/projA/trunk/f.txt"
svn ci -q -m "A after clone" "$SVN_WC" --username tester
svn2git fetch --project projA >/dev/null 2>&1
assert_eq "0" "$?" "续拉应成功"
assert_eq "7" "$(sget projA commits)" "续拉后应有 7 个提交"
assert_eq "11" "$(sget projA fetched_end_rev)" "末提交应前进到 r11"

# 4) 同名不同源
git -C "$WORK/projects/projA" config svn-remote.svn.url "file://$TMP/elsewhere/trunk"
svn2git fetch --project projA >/dev/null 2>&1
assert_ne "0" "$?" "同名不同源应失败"
assert_eq "fail" "$(sget projA fetch_status)" "fetch_status 应为 fail"
assert_contains "$(sget projA fetch_error)" "同名不同源" "错误应提示同名不同源"

# 5) 目录存在但不是 git 仓库
svn2git check --project projB >/dev/null 2>&1
mkdir -p "$WORK/projects/projB"
printf 'junk\n' > "$WORK/projects/projB/junk.txt"
svn2git fetch --project projB >/dev/null 2>&1
assert_ne "0" "$?" "非 git 目录应失败"
assert_contains "$(sget projB fetch_error)" "--force-reclone" "错误应提示 --force-reclone"

# 6) --force-reclone --yes 重建
svn2git fetch --project projB --force-reclone --yes >/dev/null 2>&1
assert_eq "0" "$?" "force-reclone 应成功"
assert_status 0 git_is_repo "$WORK/projects/projB"
assert_eq "ok" "$(sget projB fetch_status)" "force-reclone 后状态应为 ok"
assert_eq "4" "$(sget projB commits)" "projB 应有 4 个提交（r7..r10）"

# 7) 作者文件：缺作者必须失败，补齐后成功
WORK2="$TMP/work2"
LIST2="$TMP/list2"
printf 'projA\t%s/projA/trunk\n' "$REPO" > "$LIST2"
AUTHFILE="$TMP/authors.txt"
printf 'other = Other <o@x>\n' > "$AUTHFILE"
ENV2="$TMP/env2"
cat > "$ENV2" <<EOF
WORK_DIR="$WORK2"
PROJECTS_FILE="$LIST2"
SVN_USERNAME="tester"
SVN_REVISION_LIMIT="10"
AUTHORS_FILE="$AUTHFILE"
AUTHOR_CHECK="false"
EOF
"$REPO_ROOT/svn2git" check -e "$ENV2" --project projA >/dev/null 2>&1
"$REPO_ROOT/svn2git" fetch -e "$ENV2" --project projA >/dev/null 2>&1
assert_ne "0" "$?" "缺作者应失败"
STATE_DIR="$WORK2/state"
assert_contains "$(sget projA fetch_error)" "Author" "错误应来自 git-svn 的作者检查"
printf 'tester = Tester <t@x>\n' >> "$AUTHFILE"
"$REPO_ROOT/svn2git" fetch -e "$ENV2" --project projA >/dev/null 2>&1
assert_eq "0" "$?" "补齐作者后应成功"
assert_eq "ok" "$(sget projA fetch_status)" "补齐后状态应为 ok"

printf 'OK %s\n' "$(basename "$0")"
