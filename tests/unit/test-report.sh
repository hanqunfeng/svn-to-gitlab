#!/usr/bin/env bash
# report：CSV/Markdown 汇总、分组、时间戳文件、脱敏
set -u
. "$(dirname "$0")/../helpers.sh"
. "$REPO_ROOT/lib/common.sh"

TMP="$(tmpdir)"
trap 'rm -rf "$TMP"' EXIT

WORK="$TMP/work"
ENV_FILE="$TMP/env"
cat > "$ENV_FILE" <<EOF
WORK_DIR="$WORK"
PROJECTS_FILE="$TMP/list"
SVN_PASSWORD="sup3r-secret"
GITLAB_TOKEN="glpat-abcdefghij"
EOF
: > "$TMP/list"

STATE_DIR="$WORK/state"
export STATE_DIR
mkdir -p "$STATE_DIR"

# done：已推送
cat > "$STATE_DIR/done.meta" <<'EOF'
svn_url=https://svn.example.com/done/trunk
start_rev=100
end_rev=200
svn_changes=50
commits=50
fetch_status=ok
verify_status=ok
push_status=ok
gitlab_url=https://gitlab.example.com/android/migration/done.git
fetch_seconds=12
push_seconds=3
EOF

# pulled：只拉了没推
cat > "$STATE_DIR/pulled.meta" <<'EOF'
svn_url=https://svn.example.com/pulled/trunk
start_rev=7
end_rev=9
svn_changes=3
commits=3
fetch_status=ok
verify_status=ok
push_status=
EOF

# broken：失败，缺一些字段
cat > "$STATE_DIR/broken.meta" <<'EOF'
svn_url=https://svn.example.com/broken/trunk
fetch_status=fail
fetch_error=svn log 失败: timeout
EOF

run_report() { "$REPO_ROOT/svn2git" report -e "$ENV_FILE" "$@"; }

run_report >/dev/null 2>&1
assert_eq "0" "$?" "report 应成功"

CSV="$(ls "$WORK"/reports/*.csv 2>/dev/null | head -n 1)"
MD="$(ls "$WORK"/reports/*.md 2>/dev/null | head -n 1)"
[ -n "$CSV" ] || fail "应生成 CSV"
[ -n "$MD" ] || fail "应生成 Markdown"

# 1) 表头与行数
assert_eq "project,svn_url,start_rev,end_rev,svn_changes,commits,fetch,verify,push,gitlab_url,duration_s,error" \
  "$(head -n 1 "$CSV")" "CSV 表头必须精确匹配"
assert_eq "3" "$(($(wc -l < "$CSV" | tr -d ' ') - 1))" "应有三行数据"

# 2) 缺字段输出空
broken_line="$(grep '^broken,' "$CSV")"
assert_contains "$broken_line" "broken,https://svn.example.com/broken/trunk,,,,," "缺失的数值列应为空"
assert_eq "12" "$(printf '%s' "$broken_line" | awk -F, '{print NF}')" "broken 行应为 12 列（缺失列留空）"

# duration_s 求和
done_line="$(grep '^done,' "$CSV")"
assert_contains "$done_line" ",15," "duration_s 应为 fetch+push 秒数"
pulled_line="$(grep '^pulled,' "$CSV")"
assert_contains "$pulled_line" ",0," "缺秒数时 duration_s 应为 0"

# 3) Markdown 分组
assert_contains "$(cat "$MD")" "已推送" "应有「已推送」分组"
assert_contains "$(cat "$MD")" "仅拉取" "应有「仅拉取」分组"
assert_contains "$(cat "$MD")" "失败" "应有「失败」分组"

# done 在已推送组、pulled 在仅拉取组、broken 在失败组
awk -v RS='## ' '/已推送/ && /done/' "$MD" | grep -q . || fail "done 应出现在已推送分组"
awk -v RS='## ' '/仅拉取/ && /pulled/' "$MD" | grep -q . || fail "pulled 应出现在仅拉取分组"
awk -v RS='## ' '/失败/ && /broken/' "$MD" | grep -q . || fail "broken 应出现在失败分组"

# 4) 两次运行产生两个文件且不覆盖
sleep 1
run_report >/dev/null 2>&1
count="$(ls "$WORK"/reports/*.csv | wc -l | tr -d ' ')"
assert_eq "2" "$count" "两次运行应生成两个 CSV"
assert_eq "3" "$(($(wc -l < "$CSV" | tr -d ' ') - 1))" "旧报告不应被覆盖"

# 5) 不泄露凭据
for f in "$WORK"/reports/*; do
  assert_not_contains "$(cat "$f")" "sup3r-secret" "$f 不应含 SVN 密码"
  assert_not_contains "$(cat "$f")" "glpat-abcdefghij" "$f 不应含 token"
done

# 6) svn:externals 提示
assert_contains "$(cat "$MD")" "svn:externals" "Markdown 应提示人工检查 svn:externals"

printf 'OK %s\n' "$(basename "$0")"
