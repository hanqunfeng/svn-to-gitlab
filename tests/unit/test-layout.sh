#!/usr/bin/env bash
# layout 清单解析、校验与 clone 参数拼装
set -u
. "$(dirname "$0")/../helpers.sh"
. "$REPO_ROOT/lib/common.sh"
. "$REPO_ROOT/lib/git.sh"

TMP="$(tmpdir)"
trap 'rm -rf "$TMP"' EXIT
LIST="$TMP/layout.list"

MIGRATE_LAYOUT=1
export MIGRATE_LAYOUT
PROJECTS_FILE="$LIST"
export PROJECTS_FILE

# 1) 默认补全 trunk/branches/tags
printf 'pcs https://h/android/pcs\n' > "$LIST"
out="$(parse_projects "$LIST")"
assert_eq "pcs	https://h/android/pcs	trunk	branches	tags" "$out" "缺省应补全三目录"

# 2) 自定义布局
printf 'foo https://h/tools/foo trunk=source branches=release tags=version\n' > "$LIST"
out="$(parse_projects "$LIST")"
assert_eq "foo	https://h/tools/foo	source	release	version" "$out" "应解析自定义布局"

# 3) lookup_layout / lookup_url
assert_eq "https://h/tools/foo" "$(lookup_url foo)" "lookup_url 应返回根 URL"
assert_eq "source	release	version" "$(lookup_layout foo)" "lookup_layout 应返回三目录"
assert_eq "https://h/tools/foo/source" "$(svn_join_url "$(lookup_url foo)" source)" "svn_join_url"

# 4) 合法校验通过
assert_status 0 validate_projects "$LIST"

# 5) 未知 key
printf 'foo https://h/tools/foo trunk=source weird=x\n' > "$LIST"
err="$(validate_projects "$LIST" 2>&1)" || true
assert_contains "$err" "未知布局字段" "应拒绝未知 key"

# 6) 空值
printf 'foo https://h/tools/foo trunk=\n' > "$LIST"
err="$(validate_projects "$LIST" 2>&1)" || true
assert_contains "$err" "非法布局值" "应拒绝空布局值"

# 7) clone 参数拼装
assert_eq "--trunk=source --branches=release --tags=version" \
  "$(git_layout_clone_args source release version)" \
  "layout clone 参数拼装"
assert_eq "--trunk=source" \
  "$(git_layout_clone_args source - -)" \
  "branches/tags 为 - 时应省略参数"

# 7b) branches=- tags=- 合法；trunk=- 非法
printf 'bar https://h/tools/bar trunk=source branches=- tags=-\n' > "$LIST"
assert_status 0 validate_projects "$LIST"
out="$(parse_projects "$LIST")"
assert_eq "bar	https://h/tools/bar	source	-	-" "$out" "短杠应保留在解析结果里"
printf 'bad https://h/tools/bad trunk=- branches=-\n' > "$LIST"
err="$(validate_projects "$LIST" 2>&1)" || true
assert_contains "$err" "trunk 不能为" "trunk=- 应被拒绝"

# 8) trunk 模式不受 layout 解析影响
MIGRATE_LAYOUT=0
export MIGRATE_LAYOUT
printf 'pcs https://h/a/trunk/pcs\n' > "$LIST"
out="$(parse_projects "$LIST")"
assert_eq "pcs	https://h/a/trunk/pcs" "$out" "trunk 模式仍是两列"

# 9) projects_file 默认随 --layout 切换
MIGRATE_LAYOUT=1
export MIGRATE_LAYOUT
unset PROJECTS_FILE || true
paths_init
case "$(projects_file)" in
  */projects-layout.list) ;;
  *) fail "layout 默认清单应为 projects-layout.list，got [$(projects_file)]" ;;
esac

printf 'OK %s\n' "$(basename "$0")"
