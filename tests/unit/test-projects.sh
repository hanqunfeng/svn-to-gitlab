#!/usr/bin/env bash
# 清单解析与校验
set -u
. "$(dirname "$0")/../helpers.sh"
. "$REPO_ROOT/lib/common.sh"

TMP="$(tmpdir)"
trap 'rm -rf "$TMP"' EXIT
LIST="$TMP/list"

# 1) CR、注释、空行、首尾空格
printf 'pcs\thttps://h/trunk/pcs\r\n# c\n\n  Billing  https://h/b/trunk/B  \n' > "$LIST"
out="$(parse_projects "$LIST")"
lines=$(printf '%s\n' "$out" | wc -l | tr -d ' ')
assert_eq "2" "$lines" "应解析出两行"
second="$(printf '%s\n' "$out" | sed -n '2p')"
assert_eq "Billing	https://h/b/trunk/B" "$second" "CR 与首尾空格应被清掉"

# 2) 只有注释与空行 → 无输出
printf '# only\n\n   \n' > "$LIST"
out="$(parse_projects "$LIST")"
assert_eq "" "$out" "注释与空行不应产生输出"

# 3) 名字含空格
printf 'my project  https://h/p/trunk/p\n' > "$LIST"
err="$(validate_projects "$LIST" 2>&1)"
assert_ne "0" "$?" "名字含空格应校验失败"
assert_contains "$err" "非法项目名" "应提示非法项目名"

# 4) 列数不足
printf 'pcs\n' > "$LIST"
err="$(validate_projects "$LIST" 2>&1)"
assert_contains "$err" "列数不足" "应提示列数不足"

# 5) 重复名字
printf 'pcs https://h/a/trunk/pcs\npcs https://h/b/trunk/pcs\n' > "$LIST"
err="$(validate_projects "$LIST" 2>&1)"
assert_contains "$err" "重复项目名" "应提示重复项目名"

# 6) 不支持的协议
printf 'pcs ftp://h/a/trunk/pcs\n' > "$LIST"
err="$(validate_projects "$LIST" 2>&1)"
assert_contains "$err" "不支持的协议" "应提示不支持的协议"

# 7) lookup_url
printf 'pcs https://h/a/trunk/pcs\nother https://h/b/trunk/o\n' > "$LIST"
PROJECTS_FILE="$LIST"
export PROJECTS_FILE
assert_eq "https://h/a/trunk/pcs" "$(lookup_url pcs)" "lookup_url 应返回 URL"
assert_status 1 lookup_url nope

printf 'OK %s\n' "$(basename "$0")"
