#!/usr/bin/env bash
# 造一个本地 SVN 测试仓库（file:// 协议，不需要认证）。
# 用法: fixture-svn.sh DEST_DIR
# 输出: 仓库根 URL（file:///.../repo）
#
# 固定事实：
#   projA/trunk  变更 r1..r6   最后变更 r6
#   projB/trunk  变更 r7..r10  最后变更 r10
#   仓库 HEAD    r10
set -u

DEST="${1:?用法: fixture-svn.sh DEST_DIR}"
mkdir -p "$DEST"
DEST="$(cd "$DEST" && pwd)"

rm -rf "$DEST/repo" "$DEST/wc"
svnadmin create "$DEST/repo"
URL="file://$DEST/repo"

svn co -q "$URL" "$DEST/wc"
WC="$DEST/wc"

# projA: 初始化 r1，再 5 次修改 r2..r6
mkdir -p "$WC/projA/trunk"
printf 'a\n' > "$WC/projA/trunk/f.txt"
svn add -q "$WC/projA"
svn ci -q -m "init A" "$WC" --username tester
for i in 1 2 3 4 5; do
  printf 'a%s\n' "$i" >> "$WC/projA/trunk/f.txt"
  svn ci -q -m "A change $i" "$WC" --username tester
done

# projB: 初始化 r7，再 3 次修改 r8..r10
mkdir -p "$WC/projB/trunk"
printf 'b\n' > "$WC/projB/trunk/g.txt"
svn add -q "$WC/projB"
svn ci -q -m "init B" "$WC" --username tester
for i in 1 2 3; do
  printf 'b%s\n' "$i" >> "$WC/projB/trunk/g.txt"
  svn ci -q -m "B change $i" "$WC" --username tester
done

echo "$URL"
