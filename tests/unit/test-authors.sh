#!/usr/bin/env bash
# authors：从 state 收集作者，只追加缺失条目，不覆盖人工内容
set -u
. "$(dirname "$0")/../helpers.sh"
. "$REPO_ROOT/lib/common.sh"

TMP="$(tmpdir)"
trap 'rm -rf "$TMP"' EXIT

LIST="$TMP/list"
printf 'A\thttps://h/a/trunk/A\nB\thttps://h/b/trunk/B\n' > "$LIST"
WORK="$TMP/work"
ENV_FILE="$TMP/env"
cat > "$ENV_FILE" <<EOF
WORK_DIR="$WORK"
PROJECTS_FILE="$LIST"
AUTHORS_FILE=""
AUTHOR_CHECK="false"
EOF

STATE_DIR="$WORK/state"
export STATE_DIR
mkdir -p "$STATE_DIR"
export PROJECTS_FILE="$LIST"
sget() { state_get "$1" "$2"; }
run() { "$REPO_ROOT/svn2git" "$@" -e "$ENV_FILE"; }

seed_state() {
  state_set A plan_status ok
  state_set A authors "tester,other"
  state_set B plan_status ok
  state_set B authors "other"
}

# 1) 两个项目的作者并集，不重复
seed_state
mkdir -p "$TMP/out"
TARGET="$TMP/out/authors.txt"
AUTHORS_FILE="$TARGET" run authors >/dev/null 2>&1
assert_eq "0" "$?" "authors 应成功"
assert_eq "2" "$(wc -l < "$TARGET" | tr -d ' ')" "应恰好两行"
assert_contains "$(cat "$TARGET")" "tester = tester <tester@example.com>" "格式应为 name = name <name@example.com>"
assert_contains "$(cat "$TARGET")" "other = other <other@example.com>" "other 也应写入"

# 2) 已有行原样保留，只追加缺失
printf 'tester = Tester <t@corp>\n' > "$TARGET"
AUTHORS_FILE="$TARGET" run authors >/dev/null 2>&1
assert_eq "2" "$(wc -l < "$TARGET" | tr -d ' ')" "不应重复追加 tester"
assert_contains "$(cat "$TARGET")" "tester = Tester <t@corp>" "人工填写应保留"
assert_contains "$(cat "$TARGET")" "other = other <other@example.com>" "应追加 other"

# 3) AUTHORS_FILE 为空 → 跳过，不创建默认文件
rm -f "$WORK/authors.txt"
out="$(AUTHORS_FILE="" run authors 2>&1)"; rc=$?
assert_eq "0" "$rc" "空 AUTHORS_FILE 应正常退出"
assert_contains "$out" "跳过" "应提示跳过"
assert_file_missing "$WORK/authors.txt" "不应创建默认 authors.txt"

# 4) AUTHORS_FILE 指向已存在文件 → 写该文件
ALT="$TMP/alt-authors.txt"
printf 'keep = Keep <k@x>\n' > "$ALT"
AUTHORS_FILE="$ALT" run authors >/dev/null 2>&1
assert_contains "$(cat "$ALT")" "keep = Keep <k@x>" "原有内容应保留"
assert_contains "$(cat "$ALT")" "tester = tester <tester@example.com>" "应写入指定文件"
assert_file_missing "$WORK/authors.txt" "不应写默认路径"

printf 'OK %s\n' "$(basename "$0")"
