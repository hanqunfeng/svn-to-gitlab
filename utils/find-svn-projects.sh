#!/usr/bin/env bash
# 在本地目录下查找 SVN 工作副本，只输出项目名与 URL（不做域名/地址替换）。
# 基于 find-svn-projects 的查找逻辑，去掉 --relocate。
#
# 用法:
#   ./utils/find-svn-projects.sh <目标目录> [搜索深度]
#
# 搜索深度：向下查找几层项目目录，默认 1（只查直接子目录）。
set -u

usage() {
  cat <<EOF
用法: $(basename "$0") <目标目录> [搜索深度]

在目标目录下查找 SVN 工作副本（含 .svn），输出项目名称与 SVN URL。
只查找、不修改；不做域名迁移或去掉 URL 中用户名。

参数:
  目标目录    必填，要扫描的目录
  搜索深度    可选，向下查找几层，默认 1（只查直接子目录）
              项目嵌套较深时可传 2、3 等

选项:
  -h, --help  显示帮助

示例:
  $(basename "$0") ~/workspace
  $(basename "$0") ~/workspace 3
EOF
}

args=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      while [ "$#" -gt 0 ]; do
        args+=("$1")
        shift
      done
      ;;
    -*)
      echo "错误: 未知选项 -> $1" >&2
      usage >&2
      exit 1
      ;;
    *)
      args+=("$1")
      shift
      ;;
  esac
done

if [ "${#args[@]}" -eq 0 ]; then
  usage >&2
  exit 1
fi

ROOT="${args[0]}"
MAXDEPTH="${args[1]:-1}"

case "$MAXDEPTH" in
  ''|*[!0-9]*)
    echo "错误: 搜索深度必须是非负整数 -> $MAXDEPTH" >&2
    exit 1
    ;;
esac

if ! command -v svn >/dev/null 2>&1; then
  echo "错误: 未找到 svn 命令。macOS 可通过 Xcode 命令行工具或 Homebrew 安装:" >&2
  echo "  xcode-select --install    # 或" >&2
  echo "  brew install subversion" >&2
  exit 1
fi

if [ ! -d "$ROOT" ]; then
  echo "错误: 目录不存在 -> $ROOT" >&2
  exit 1
fi

# 相对路径转绝对，便于失败列表里展示
ROOT="$(cd "$ROOT" && pwd)"

found=0
declare -a failed_dirs=()
declare -a failed_msgs=()

printf '%-40s %s\n' "项目名称" "SVN 地址"
printf '%-40s %s\n' "----------------------------------------" "----------------------------------------"

while IFS= read -r svndir; do
  wc_dir="$(dirname "$svndir")"

  if ! info_out="$(svn info "$wc_dir" 2>&1)"; then
    failed_dirs+=("$wc_dir")
    failed_msgs+=("$info_out")
    continue
  fi

  url="$(printf '%s\n' "$info_out" | awk -F': ' '/^URL:/{print $2; exit}')"

  if [ -n "$url" ]; then
    printf '%-40s %s\n' "$(basename "$wc_dir")" "$url"
    found=$((found + 1))
  else
    failed_dirs+=("$wc_dir")
    failed_msgs+=("无法从 svn info 输出中解析 URL")
  fi
done < <(find "$ROOT" -maxdepth "$((MAXDEPTH + 1))" -type d -name '.svn' 2>/dev/null)

if [ "$found" -eq 0 ]; then
  echo "未在 $ROOT 下找到可用的 SVN 项目 (搜索深度: $MAXDEPTH)" >&2
else
  echo "共找到 $found 个 SVN 项目 (搜索深度: $MAXDEPTH)" >&2
fi

if [ "${#failed_dirs[@]}" -gt 0 ]; then
  echo "" >&2
  echo "以下 ${#failed_dirs[@]} 个项目无法获取 SVN 信息:" >&2
  for i in "${!failed_dirs[@]}"; do
    echo "  - $(basename "${failed_dirs[$i]}")  [${failed_dirs[$i]}]" >&2
    summary="$(printf '%s\n' "${failed_msgs[$i]}" | grep -m1 '^svn:' || true)"
    if [ -n "$summary" ]; then
      echo "      $summary" >&2
    fi
  done
fi

exit 0
