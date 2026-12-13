#!/usr/bin/env bash
# svn 探测：按路径的 revision 区间、作者集合、布局根识别、认证组合校验
set -u
. "$(dirname "$0")/../helpers.sh"
. "$REPO_ROOT/lib/common.sh"
. "$REPO_ROOT/lib/svn.sh"

TMP="$(tmpdir)"
trap 'rm -rf "$TMP"' EXIT
REPO="$(bash "$REPO_ROOT/tests/fixture-svn.sh" "$TMP")"
A="$REPO/projA/trunk"
B="$REPO/projB/trunk"

SVN_USERNAME="tester"
export SVN_USERNAME

# 1) 仓库 HEAD
assert_eq "10" "$(svn_repo_head "$REPO")" "仓库 HEAD 应为 r10"

# 2) 按路径的最后变更：A 是 r6，不等于仓库 HEAD
assert_eq "6" "$(svn_last_changed "$A")" "projA 最后变更应为 r6（不是仓库 HEAD 10）"

# 3) limit=3 → 最后 3 次变更
svn_probe "$A" 3 || fail "svn_probe 应成功"
assert_eq "4" "$PROBE_START_REV" "limit=3 起点应为 r4"
assert_eq "6" "$PROBE_END_REV" "limit=3 终点应为 r6"
assert_eq "3" "$PROBE_COUNT" "limit=3 应为 3 条"
assert_eq "0" "$PROBE_DEGRADED" "limit 未触顶时不应退化"
assert_eq "tester" "$PROBE_AUTHORS" "应解析出作者"

# 4) limit 大于实际变更数 → 退化为全量
svn_probe "$A" 100 || fail "svn_probe 应成功"
assert_eq "1" "$PROBE_START_REV" "全量起点应为 r1"
assert_eq "6" "$PROBE_COUNT" "projA 共 6 次变更"
assert_eq "1" "$PROBE_DEGRADED" "条数少于 limit 应标记退化"

# 5) projB 自己的区间
svn_probe "$B" 3 || fail "svn_probe 应成功"
assert_eq "8" "$PROBE_START_REV" "projB limit=3 起点应为 r8"
assert_eq "3" "$PROBE_COUNT" "projB limit=3 应为 3 条"

# 6) 布局根识别：projA 顶层含 trunk/ 才是布局根；trunk 本身与共享仓库根都不是
assert_status 0 svn_looks_like_layout_root "$REPO/projA"
assert_status 1 svn_looks_like_layout_root "$A"
assert_status 1 svn_looks_like_layout_root "$REPO"

# 7) 不存在路径 → 失败
err="$(svn_probe "$REPO/nope/trunk" 3 2>&1)"
assert_ne "0" "$?" "不存在的路径应探测失败"
assert_contains "$err" "svn" "错误信息应来自 svn"

# 8) 无 tty 且无密码 → 快速失败，不挂起
err="$( ( unset SVN_PASSWORD; svn_auth_validate ) </dev/null 2>&1 )"
assert_ne "0" "$?" "无 tty 且无密码应失败"
assert_contains "$err" "无 tty" "应提示无 tty"

# 9) 不缓存 + 有密码 → 互斥
err="$(SVN_NO_AUTH_CACHE=true SVN_PASSWORD=x svn_auth_validate 2>&1)"
assert_ne "0" "$?" "互斥组合应失败"
assert_contains "$err" "互斥" "应提示互斥"

printf 'OK %s\n' "$(basename "$0")"
