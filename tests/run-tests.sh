#!/usr/bin/env bash
# 顺序执行 tests/unit/test-*.sh，汇总结果。任一失败则退出码非 0。
set -u

cd "$(dirname "$0")/.." || exit 1

pass=0
fail=0
failed=""
total=0

shopt -s nullglob
for f in tests/unit/test-*.sh; do
  total=$((total + 1))
  printf '== %s\n' "$f"
  if bash "$f"; then
    printf '   PASS\n'
    pass=$((pass + 1))
  else
    printf '   FAIL\n'
    fail=$((fail + 1))
    failed="$failed $f"
  fi
done

printf '%s\n' '----------------------------------------'
printf 'passed=%s failed=%s total=%s\n' "$pass" "$fail" "$total"

if [ "$fail" -ne 0 ]; then
  printf 'failed:%s\n' "$failed"
  exit 1
fi
