#!/usr/bin/env bash
# 代码审查回归：I1..I9 每条一个可复现断言。
set -u
. "$(dirname "$0")/../helpers.sh"
. "$REPO_ROOT/lib/common.sh"
. "$REPO_ROOT/lib/git.sh"

TMP="$(tmpdir)"
trap 'rm -rf "$TMP"' EXIT

REPO="$(bash "$REPO_ROOT/tests/fixture-svn.sh" "$TMP/svn")"
WORK="$TMP/work"
LIST="$TMP/list"
ENV_FILE="$TMP/env"
mk_env() {
  cat > "$ENV_FILE" <<EOF
WORK_DIR="$WORK"
PROJECTS_FILE="$LIST"
SVN_USERNAME="tester"
SVN_REVISION_LIMIT="10"
AUTHOR_CHECK="false"
GITLAB_BASE_URL="http://127.0.0.1:1"
GITLAB_GROUP="g"
GITLAB_TOKEN=""
GITLAB_CREATE_PROJECT="false"
GITLAB_PUSH_PROTOCOL="https"
GITLAB_HTTPS_URL_TEMPLATE="file://$TMP/remotes/g/{name}.git"
EOF
}
STATE_DIR="$WORK/state"
export STATE_DIR
run() { "$REPO_ROOT/svn2git" "$@" -e "$ENV_FILE"; }
sget() { state_get "$1" "$2"; }

# ---------- I1：清单校验与路径归属 ----------
mk_env
printf 'projA\t%s/projA/trunk\nprojA\t%s/projB/trunk\n' "$REPO" "$REPO" > "$LIST"
out="$(run check 2>&1)"; rc=$?
assert_ne "0" "$rc" "I1: 重复项目名时单步 check 必须失败"
assert_contains "$out" "重复项目名" "I1: 应提示重复项目名"
assert_file_missing "$WORK/state/projA.meta" "I1: 校验失败不应写 state"

printf 'projA\t%s/projA/trunk\n' "$REPO" > "$LIST"
out="$(lookup_url projA)"
assert_eq "1" "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "I1: lookup_url 只应返回一行"

mkdir -p "$TMP/outside/keep"
run clean --project "../outside/keep" --yes >/dev/null 2>&1
assert_ne "0" "$?" "I1: clean 必须拒绝越界项目名"
assert_file_exists "$TMP/outside/keep" "I1: 越界目录不能被删除"

# ---------- I2：选择失败不能伪装成功 ----------
out="$(run check --project doesnotexist 2>&1)"; rc=$?
assert_ne "0" "$rc" "I2: --project 不存在时退出码必须非 0"
assert_not_contains "$out" "No such file or directory" "I2: 不应泄漏重定向报错"

# ---------- I3：崩溃残留的锁可接管 ----------
run check --project projA >/dev/null 2>&1
mkdir -p "$WORK/.locks/projA.lock"
printf '999999\n' > "$WORK/.locks/projA.lock/pid"
run check --project projA --refresh-plan >/dev/null 2>&1
assert_eq "0" "$?" "I3: 持有者已死时应接管锁并继续"
assert_file_missing "$WORK/.locks/projA.lock" "I3: 完成后锁应释放"

# ---------- I4：report 不受陈旧 .last_run 影响 ----------
printf '2\n' > "$WORK/state/.last_run"
run report >/dev/null 2>&1
assert_eq "0" "$?" "I4: 单独的 report 不应因陈旧失败计数退出 1"

# ---------- I5：dry-run 不写盘 ----------
WORK2="$TMP/dry"
WORK="$WORK2"
STATE_DIR="$WORK/state"; export STATE_DIR
mk_env
printf 'projA\t%s/projA/trunk\n' "$REPO" > "$LIST"
run check --dry-run >/dev/null 2>&1
assert_file_missing "$WORK2/plan.tsv" "I5: dry-run 不应写 plan.tsv"
assert_file_missing "$WORK2/state" "I5: dry-run 不应创建 state 目录"

# ---------- I6：SVN_CONFIG_DIR 在 fetch 单步不丢 ----------
WORK="$TMP/work3"
STATE_DIR="$WORK/state"; export STATE_DIR
mkdir -p "$TMP/svncfg"
mk_env
printf 'projA\t%s/projA/trunk\n' "$REPO" > "$LIST"
run check --project projA >/dev/null 2>&1
SVN_CONFIG_DIR="$TMP/svncfg" run fetch --project projA >/dev/null 2>&1
assert_eq "0" "$?" "I6: 带 SVN_CONFIG_DIR 的 fetch 应成功"
assert_not_contains "$(cat "$WORK/logs/projA-fetch.log" 2>/dev/null)" "svn_config_dir_abs" \
  "I6: 不应出现函数未定义"

# ---------- I8：推送后校验不依赖联网 ls-remote ----------
WORK="$TMP/work4"
STATE_DIR="$WORK/state"; export STATE_DIR
mkdir -p "$TMP/remotes/g"
git init -q --bare "$TMP/remotes/g/projA.git"
mk_env
printf 'projA\t%s/projA/trunk\n' "$REPO" > "$LIST"
run check --project projA >/dev/null 2>&1
run fetch --project projA >/dev/null 2>&1
run verify --project projA >/dev/null 2>&1
run push --project projA >/dev/null 2>&1
assert_eq "0" "$?" "I8: 推送应成功"
assert_eq "$(sget projA head_sha)" "$(sget projA pushed_sha)" "I8: 推送后应记录正确 SHA"
# origin 指向不可达地址时，本地跟踪引用仍应可用（不发起网络请求）
git -C "$WORK/projects/projA" remote set-url origin "file://$TMP/nowhere.git"
assert_eq "$(sget projA head_sha)" "$(git_remote_sha "$WORK/projects/projA" master)" \
  "I8: git_remote_sha 应读本地跟踪引用，不依赖联网"

# ---------- I9：计划缓存命中也要做前置校验 ----------
WORK="$TMP/work5"
STATE_DIR="$WORK/state"; export STATE_DIR
mk_env
printf 'projA\t%s/projA/trunk\n' "$REPO" > "$LIST"
run check --project projA >/dev/null 2>&1
assert_eq "ok" "$(sget projA plan_status)" "I9: 首次计划应 ok"
out="$(GITLAB_GROUP="missing/group" GITLAB_TOKEN="glpat-x" GITLAB_CREATE_PROJECT="true" run check --project projA 2>&1)"; rc=$?
assert_ne "0" "$rc" "I9: 缓存命中时分组失效也必须失败"

printf 'OK %s\n' "$(basename "$0")"
