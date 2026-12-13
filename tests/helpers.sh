#!/usr/bin/env bash
# 极简断言库：测试文件由 tests/run-tests.sh 以 `bash <file>` 执行。
# 任一条断言失败立即打印并 exit 1，run-tests.sh 据此判定该文件失败。

set -u

TEST_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_ROOT/.." && pwd)"
export REPO_ROOT
export SVN2GIT_ROOT="$REPO_ROOT"

fail() {
  printf '  FAIL: %s\n' "$*" >&2
  exit 1
}

assert_eq() { # expected actual message
  [ "$1" = "$2" ] || fail "$3 — expected [$1], got [$2]"
}

assert_ne() { # unexpected actual message
  [ "$1" != "$2" ] || fail "$3 — value should not be [$1]"
}

assert_contains() { # haystack needle message
  case "$1" in
    *"$2"*) ;;
    *) fail "$3 — [$1] does not contain [$2]" ;;
  esac
}

assert_not_contains() { # haystack needle message
  case "$1" in
    *"$2"*) fail "$3 — [$1] unexpectedly contains [$2]" ;;
  esac
}

assert_status() { # expected_status command...
  local expected="$1" got
  shift
  "$@" >/dev/null 2>&1
  got=$?
  [ "$got" = "$expected" ] || fail "expected exit $expected from [$*], got $got"
}

assert_file_exists() { # path message
  [ -e "$1" ] || fail "${2:-file should exist}: $1"
}

assert_file_missing() { # path message
  [ ! -e "$1" ] || fail "${2:-file should not exist}: $1"
}

tmpdir() {
  mktemp -d "${TMPDIR:-/tmp}/svn2git-test.XXXXXX"
}

make_project() { # name url → 往 $LIST_FILE 追加
  printf '%s\t%s\n' "$1" "$2" >> "$LIST_FILE"
}
