#!/usr/bin/env bash
# GitLab API 层：分组校验、建仓、分支 SHA 查询、token 透传
set -u
. "$(dirname "$0")/../helpers.sh"
. "$REPO_ROOT/lib/common.sh"
. "$REPO_ROOT/lib/gitlab.sh"

TMP="$(tmpdir)"
MOCK_PID=""
cleanup() {
  [ -n "$MOCK_PID" ] && kill "$MOCK_PID" 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT

TOKEN="glpat-test-token-123"
python3 "$REPO_ROOT/tests/mock-gitlab.py" 0 "$TOKEN" > "$TMP/mock.out" 2>&1 &
MOCK_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25; do
  PORT="$(sed -n 's/^PORT=//p' "$TMP/mock.out" 2>/dev/null)"
  [ -n "$PORT" ] && break
  sleep 0.1
done
[ -n "${PORT:-}" ] || fail "mock gitlab 启动失败"

GITLAB_BASE_URL="http://127.0.0.1:$PORT"
GITLAB_GROUP="android/migration"
GITLAB_TOKEN="$TOKEN"
GITLAB_VISIBILITY="private"
GITLAB_CREATE_PROJECT="true"
export GITLAB_BASE_URL GITLAB_GROUP GITLAB_TOKEN GITLAB_VISIBILITY GITLAB_CREATE_PROJECT

# 1) 分组查询
assert_eq "42" "$(gitlab_group_id "android/migration")" "分组 id 应为 42"
err="$(gitlab_group_id "android/nope" 2>&1)"; rc=$?
assert_ne "0" "$rc" "不存在的分组应失败"
assert_contains "$err" "分组不存在" "错误应提示分组不存在"

# 2) 建仓
gitlab_ensure_project projA || fail "建仓应成功"
assert_eq "1" "$GL_CREATED" "首次建仓 GL_CREATED 应为 1"
assert_contains "$GL_HTTP_URL" "projA.git" "http url 应指向 projA.git"
assert_contains "$GL_SSH_URL" "git@" "ssh url 应使用 git@"
assert_contains "$GL_WEB_URL" "projA" "web url 应可用"

# 3) 重复调用不重复建仓
gitlab_ensure_project projA || fail "已存在项目应成功"
assert_eq "0" "$GL_CREATED" "已存在时 GL_CREATED 应为 0"

# 4) token 透传：mock 把收到的头回显在 _debug_token
assert_eq "$TOKEN" "$(gitlab_api GET "/projects/android%2Fmigration%2FprojA" | sed -n 's/.*"_debug_token": *"\([^"]*\)".*/\1/p')" \
  "PRIVATE-TOKEN 应原样透传"

# 5) 没有 token → 不发请求直接失败
err="$(GITLAB_TOKEN="" gitlab_ensure_project projB 2>&1)"; rc=$?
assert_ne "0" "$rc" "缺 token 应失败"
assert_contains "$err" "缺少 GITLAB_TOKEN" "错误应提示缺少 token"

# 6) 分支 sha
SHA="0123456789abcdef0123456789abcdef01234567"
gitlab_api PUT "/projects/android%2Fmigration%2FprojA/branches/master" "{\"sha\":\"$SHA\"}" >/dev/null
assert_eq "$SHA" "$(gitlab_branch_sha projA master)" "应返回分支 sha"
assert_status 1 gitlab_branch_sha projA release

# 7) check 集成：分组不存在 → plan fail；无 token → 不访问 API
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
GITLAB_BASE_URL="$GITLAB_BASE_URL"
GITLAB_GROUP="android/missing"
GITLAB_TOKEN="$TOKEN"
GITLAB_CREATE_PROJECT="true"
EOF
STATE_DIR="$WORK/state"
export STATE_DIR
# 注意：load_env 的语义是「外部环境变量 > .env」，因此这里要清掉继承的 GITLAB_*
env -u GITLAB_GROUP -u GITLAB_TOKEN -u GITLAB_BASE_URL -u GITLAB_CREATE_PROJECT -u GITLAB_VISIBILITY \
  "$REPO_ROOT/svn2git" check -e "$ENV_FILE" --project projA >/dev/null 2>&1
assert_eq "fail" "$(state_get projA plan_status)" "分组不存在应 plan fail"
assert_contains "$(state_get projA plan_error)" "分组不存在" "plan_error 应提示分组不存在"

sed -i.bak 's|^GITLAB_GROUP=.*|GITLAB_GROUP="android/migration"|' "$ENV_FILE"
sed -i.bak 's|^GITLAB_TOKEN=.*|GITLAB_TOKEN=""|' "$ENV_FILE"
rm -f "$ENV_FILE.bak"
kill "$MOCK_PID" 2>/dev/null
wait "$MOCK_PID" 2>/dev/null
MOCK_PID=""
env -u GITLAB_GROUP -u GITLAB_TOKEN -u GITLAB_BASE_URL -u GITLAB_CREATE_PROJECT -u GITLAB_VISIBILITY \
  "$REPO_ROOT/svn2git" check -e "$ENV_FILE" --project projA --refresh-plan >/dev/null 2>&1
assert_eq "ok" "$(state_get projA plan_status)" "无 token 时不应访问 API，计划应成功"

printf 'OK %s\n' "$(basename "$0")"
