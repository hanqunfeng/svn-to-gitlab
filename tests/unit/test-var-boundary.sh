#!/usr/bin/env bash
# 变量边界检查：`$var` 后紧跟中文等非 ASCII 字节时，部分 bash/编码组合会把该字节并入变量名，
# `set -u` 下直接 fatal。统一要求写成 ${var}，消除歧义（也与目标 bash 5.2+ 无冲突）。
set -u
. "$(dirname "$0")/../helpers.sh"

TARGETS="svn2git lib tests steps"

hits="$(cd "$REPO_ROOT" && find $TARGETS -name '*.sh' -o -type f -name 'svn2git' \
  | LC_ALL=C xargs awk '
      {
        line = $0
        n = length(line)
        i = 1
        while (i <= n) {
          if (substr(line, i, 1) == "$" && substr(line, i + 1, 1) != "{") {
            j = i + 1
            # 跳过特殊参数 $1 $@ $? $$ $#
            if (substr(line, j, 1) ~ /^[A-Za-z_]$/) {
              while (j <= n && substr(line, j, 1) ~ /^[A-Za-z0-9_]$/) j++
              if (j <= n && substr(line, j, 1) >= "\200") {
                printf "%s:%d: %s\n", FILENAME, FNR, line
                break
              }
            }
          }
          i++
        }
      }' 2>/dev/null)"

if [ -n "$hits" ]; then
  printf '以下行的 $var 紧跟非 ASCII 字节，可能被误解析为更长变量名：\n%s\n' "$hits" >&2
  fail "$(printf '%s\n' "$hits" | grep -c .) 处 \$var 紧跟非 ASCII，请改成 \${var}"
fi

printf 'OK %s\n' "$(basename "$0")"
