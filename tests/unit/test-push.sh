#!/usr/bin/env bash
# push：模板 URL、幂等推送、非快进保护、强制推送、413 判定
set -u
. "$(dirname "$0")/../helpers.sh"
. "$REPO_ROOT/lib/common.sh"
. "$REPO_ROOT/lib/git.sh"
. "$REPO_ROOT/lib/gitlab.sh"

TMP="$(tmpdir)"
trap 'rm -rf "$TMP"' EXIT

REPO="$(bash "$REPO_ROOT/tests/fixture-svn.sh" "$TMP/svn")"
LIST="$TMP/list"
printf 'projA\t%s/projA/trunk\nprojB\t%s/projB/trunk\n' "$REPO" "$REPO" > "$LIST"
WORK="$TMP/work"
REMOTES="$TMP/remotes/android/migration"
mkdir -p "$REMOTES"
ENV_FILE="$TMP/env"
cat > "$ENV_FILE" <<EOF
WORK_DIR="$WORK"
PROJECTS_FILE="$LIST"
SVN_USERNAME="tester"
SVN_REVISION_LIMIT="10"
AUTHOR_CHECK="false"
GITLAB_BASE_URL="https://gitlab.example.com"
GITLAB_GROUP="android/migration"
GITLAB_TOKEN=""
GITLAB_CREATE_PROJECT="false"
GITLAB_PUSH_PROTOCOL="https"
GITLAB_HTTPS_URL_TEMPLATE="file://$REMOTES/{name}.git"
GITLAB_SSH_URL_TEMPLATE="git@example.com:android/migration/{name}.git"
PUSH_FORCE="false"
EOF

STATE_DIR="$WORK/state"
export STATE_DIR
set -a
# shellcheck disable=SC1090
. "$ENV_FILE"
set +a
sget() { state_get "$1" "$2"; }
run() { "$REPO_ROOT/svn2git" "$@" -e "$ENV_FILE"; }

prepare() { # PROJECT
  run check --project "$1" >/dev/null 2>&1
  run fetch --project "$1" >/dev/null 2>&1
  run verify --project "$1" >/dev/null 2>&1
}

# 5) 纯函数先测（不依赖仓库）
assert_eq "https://gitlab.example.com/android/migration/BillingService_A_CNS.git" \
  "$(GITLAB_HTTPS_URL_TEMPLATE='{base}/{group}/{name}.git' gitlab_url_https BillingService_A_CNS)" \
  "https 模板展开应保留大小写与下划线"
assert_eq "git@gitlab.example.com:android/migration/BillingService_A_CNS.git" \
  "$(GITLAB_SSH_URL_TEMPLATE='git@{host}:{group}/{name}.git' gitlab_url_ssh BillingService_A_CNS)" \
  "ssh 模板展开应使用主机名"
assert_contains "$(GITLAB_PUSH_PROTOCOL=ssh GITLAB_SSH_URL_TEMPLATE='git@{host}:{group}/{name}.git' push_url_for projA)" "git@gitlab.example.com" "ssh 协议应选 ssh URL"
assert_contains "$(GITLAB_PUSH_PROTOCOL=https GITLAB_HTTPS_URL_TEMPLATE='{base}/{group}/{name}.git' push_url_for projA)" "https://" "https 协议应选 https URL"
assert_status 0 push_error_is_413 "error: RPC failed; HTTP 413"
assert_status 1 push_error_is_413 "fatal: Permission denied"

# 1) 首次推送
prepare projA
git init -q --bare "$REMOTES/projA.git"
run push --project projA >/dev/null 2>&1
assert_eq "0" "$?" "首次 push 应成功"
assert_eq "ok" "$(sget projA push_status)" "push_status 应为 ok"
assert_eq "$(sget projA head_sha)" "$(sget projA pushed_sha)" "pushed_sha 应等于 head_sha"
assert_eq "https" "$(sget projA push_transport)" "transport 应为 https"
assert_eq "$(sget projA commits)" "$(git --git-dir="$REMOTES/projA.git" rev-list --count master)" "远端提交数应与本地一致"

# 2) 重复推送幂等
sha_before="$(sget projA pushed_sha)"
run push --project projA >/dev/null 2>&1
assert_eq "0" "$?" "重复 push 应成功"
assert_eq "$sha_before" "$(sget projA pushed_sha)" "重复 push 不应改变 pushed_sha"

# 7) verify 未通过 → 拒绝推送
state_set projA verify_status ""
run push --project projA >/dev/null 2>&1
assert_ne "0" "$?" "verify 未通过应拒绝推送"
assert_contains "$(sget projA push_error)" "先跑 verify" "错误应提示先跑 verify"
state_set projA verify_status ok

# 3) 远端已有不同历史 → 非快进失败
prepare projB
git init -q --bare "$REMOTES/projB.git"
git init -q "$TMP/seed"
git -C "$TMP/seed" -c user.name=t -c user.email=t@x commit -q --allow-empty -m unrelated
git -C "$TMP/seed" push -q "file://$REMOTES/projB.git" HEAD:master
run push --project projB >/dev/null 2>&1
assert_ne "0" "$?" "非快进应失败"
assert_eq "fail" "$(sget projB push_status)" "push_status 应为 fail"
assert_contains "$(sget projB push_error)" "非快进" "错误应提示非快进"

# 4) PUSH_FORCE=true 强制推送
PUSH_FORCE=true run push --project projB >/dev/null 2>&1
assert_eq "0" "$?" "强制推送应成功"
assert_eq "$(sget projB head_sha)" "$(git --git-dir="$REMOTES/projB.git" rev-parse master)" "强推后远端 SHA 应等于本地"

printf 'OK %s\n' "$(basename "$0")"
