#!/usr/bin/env bash
# state 读写：原子、保留其它键、值可含空格与等号
set -u
. "$(dirname "$0")/../helpers.sh"
. "$REPO_ROOT/lib/common.sh"

TMP="$(tmpdir)"
trap 'rm -rf "$TMP"' EXIT
WORK_DIR="$TMP/work"
paths_init

# 1) 基本读写
state_set pcs start_rev 20123
assert_eq "20123" "$(state_get pcs start_rev)" "应读回刚写入的值"

# 2) 写第二个键保留第一个
state_set pcs end_rev 30122
assert_eq "30122" "$(state_get pcs end_rev)" "第二个键应写入"
assert_eq "20123" "$(state_get pcs start_rev)" "第一个键应保留"

# 3) 同键更新不产生重复行
state_set pcs start_rev 1
assert_eq "1" "$(state_get pcs start_rev)" "同键应更新"
cnt=$(grep -c '^start_rev=' "$(state_file pcs)")
assert_eq "1" "$cnt" "同键只应有一行"

# 4) 值含空格与等号
state_set pcs error "a b=c"
assert_eq "a b=c" "$(state_get pcs error)" "含空格与等号的值应原样读回"

# 5) 无临时文件残留
residue=$(find "$WORK_DIR" -name '*.tmp*' | wc -l | tr -d ' ')
assert_eq "0" "$residue" "不应残留临时文件"

# 6) 脱敏
SVN_PASSWORD="secret123"
GITLAB_TOKEN="glpat-abc"
export SVN_PASSWORD GITLAB_TOKEN
out=$(printf -- '--password secret123\ntoken=glpat-abc\ntext glpat-zzz9 end\n' | redact)
assert_not_contains "$out" "secret123" "密码应被脱敏"
assert_not_contains "$out" "glpat-abc" "token 应被脱敏"
assert_not_contains "$out" "glpat-zzz9" "任意 glpat 形式应被脱敏"
assert_contains "$out" "***" "应出现脱敏占位符"

printf 'OK %s\n' "$(basename "$0")"
