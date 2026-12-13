# shellcheck shell=bash
# ============================================================================
# svn.sh —— SVN 探测封装：revision 区间、作者、布局识别、认证校验与凭证预热。
#
# 被 source 使用；不要在本文件里 set -e。依赖 lib/common.sh（cfg / log_* / redact）。
#
# 主要副作用：
#   svn_probe 设置全局：PROBE_START_REV PROBE_END_REV PROBE_COUNT
#                       PROBE_AUTHORS PROBE_REVS PROBE_DEGRADED
#   svn_auth_validate 失败时设置 AUTH_ERROR
#   svn_prime_credentials 可能写入 SVN_CONFIG_DIR / ~/.subversion 凭证缓存
#
# 本库本身不写 $WORK_DIR 下的迁移产物；产物由 steps/10-check.sh 落盘。
# ============================================================================

# 构建公共选项到索引数组 SVN_OPTS（bash 3.2 兼容）。
# 始终含 --non-interactive；按需追加 --username / --config-dir。
svn_opts_init() {
  local user config_dir
  SVN_OPTS=("--non-interactive")
  user="$(cfg SVN_USERNAME "")"
  [ -n "$user" ] && SVN_OPTS=("${SVN_OPTS[@]}" "--username" "$user")
  config_dir="$(cfg SVN_CONFIG_DIR "")"
  case "$config_dir" in
    "") ;;
    /*) SVN_OPTS=("${SVN_OPTS[@]}" "--config-dir" "$config_dir") ;;
    *)  SVN_OPTS=("${SVN_OPTS[@]}" "--config-dir" "$SVN2GIT_ROOT/${config_dir#./}") ;;
  esac
}

# 供调试/日志用：把选项数组拼成一行。
svn_opts_echo() {
  printf '%s' "${SVN_OPTS[*]}"
}

# SVN 查询超时包装：有 timeout/gtimeout 时限时，并统一 </dev/null 防止无 tty 挂死。
svn_run() { # ARGS...
  local t
  t="$(cfg SVN_QUERY_TIMEOUT "")"
  if [ -n "$t" ] && command -v timeout >/dev/null 2>&1; then
    timeout "$t" svn "$@" </dev/null
  elif [ -n "$t" ] && command -v gtimeout >/dev/null 2>&1; then
    gtimeout "$t" svn "$@" </dev/null
  else
    svn "$@" </dev/null
  fi
}

# 仓库全局 HEAD revision（svn info --show-item revision）。
svn_repo_head() { # URL
  svn_opts_init
  svn_run info --show-item revision "${SVN_OPTS[@]}" "$1" 2>/dev/null
}

# 该路径最近一次变更的 revision（路径上界，用作 end_rev）。
svn_last_changed() { # URL
  svn_opts_init
  svn_run info --show-item last-changed-revision "${SVN_OPTS[@]}" "$1" 2>/dev/null
}

# 探测某路径最近 LIMIT 次变更；LIMIT=0 表示取全部历史。
# 成功时设置：
#   PROBE_START_REV / PROBE_END_REV  区间两端
#   PROBE_COUNT                      变更条数
#   PROBE_AUTHORS                    逗号分隔作者并集
#   PROBE_REVS                       换行分隔的 revision 列表
#   PROBE_DEGRADED=1                 limit 模式下实际条数 < LIMIT（可退化为全量）
svn_probe() { # URL LIMIT
  local url="$1" limit="$2" xml revs authors ok=0
  svn_opts_init
  PROBE_START_REV=""
  PROBE_END_REV=""
  PROBE_COUNT=0
  PROBE_AUTHORS=""
  PROBE_REVS=""
  PROBE_DEGRADED=0

  if [ "$limit" -gt 0 ]; then
    xml="$(svn_run log -l "$limit" -q --xml "${SVN_OPTS[@]}" "$url" 2>&1)" || ok=1
  else
    xml="$(svn_run log -q --xml "${SVN_OPTS[@]}" "$url" 2>&1)" || ok=1
  fi
  if [ "$ok" -ne 0 ]; then
    log_error "svn log 失败: $url"
    printf '%s\n' "$xml" | redact >&2
    return 1
  fi

  revs="$(printf '%s\n' "$xml" \
    | grep -o 'revision="[0-9]*"' \
    | sed 's/[^0-9]//g' \
    | sort -n -u)"
  PROBE_COUNT="$(printf '%s\n' "$revs" | grep -c . || true)"
  [ -n "$PROBE_COUNT" ] || PROBE_COUNT=0

  if [ "$PROBE_COUNT" -eq 0 ]; then
    log_error "该路径没有任何变更记录（空 trunk？）: $url"
    return 1
  fi

  PROBE_REVS="$revs"
  PROBE_START_REV="$(printf '%s\n' "$revs" | head -n 1)"
  PROBE_END_REV="$(printf '%s\n' "$revs" | tail -n 1)"

  authors="$(printf '%s\n' "$xml" \
    | sed -n 's/.*<author>\(.*\)<\/author>.*/\1/p' \
    | sort -u \
    | paste -sd, -)"
  PROBE_AUTHORS="$authors"

  if [ "$limit" -gt 0 ] && [ "$PROBE_COUNT" -lt "$limit" ]; then
    PROBE_DEGRADED=1
  fi
  return 0
}

# 顶层是否看起来像「布局根」（列出项含 trunk/ 或 branches/ 或 tags/）。
# 命中 return 0（是布局根）；列目录失败 return 1。
svn_looks_like_layout_root() { # URL
  local listing
  svn_opts_init
  listing="$(svn_run ls "${SVN_OPTS[@]}" "$1" 2>/dev/null)" || return 1
  printf '%s\n' "$listing" | grep -qxE 'trunk/|branches/|tags/'
}

# 认证组合校验：返回非 0 表示配置非法；AUTH_ERROR 携带可写入 state 的消息。
# 可选 URL：file:// 本地仓库不需要认证，跳过 tty 要求。
svn_auth_validate() { # [URL]
  local url="${1:-}" no_cache password
  AUTH_ERROR=""
  no_cache="$(cfg SVN_NO_AUTH_CACHE "false")"
  password="$(cfg SVN_PASSWORD "")"

  if [ "$no_cache" = "true" ] && [ -n "$password" ]; then
    AUTH_ERROR="SVN_NO_AUTH_CACHE=true 与 SVN_PASSWORD 互斥：git-svn 无 --password 参数，请改用缓存模式"
    log_error "$AUTH_ERROR"
    return 1
  fi

  if [ -z "$password" ] && [ ! -t 0 ]; then
    case "$url" in
      file://*) ;; # 本地仓库不需要认证
      *)
        AUTH_ERROR="无 tty 且未提供 SVN_PASSWORD，凭证预热无法交互"
        log_error "$AUTH_ERROR"
        return 1
        ;;
    esac
  fi

  return 0
}

# 用 SVN_PASSWORD 预热凭证缓存；没有密码时什么都不做（交给交互缓存）。
# 成功与否不严格检查：后续 svn/git-svn 失败时再暴露认证问题。
svn_prime_credentials() { # URL
  local url="$1" password user
  password="$(cfg SVN_PASSWORD "")"
  [ -n "$password" ] || return 0
  user="$(cfg SVN_USERNAME "")"
  svn_opts_init
  if [ -n "$user" ]; then
    printf '%s\n' "$password" | svn info --non-interactive --username "$user" --password-from-stdin "${SVN_OPTS[@]}" "$url" >/dev/null 2>&1
  else
    printf '%s\n' "$password" | svn info --non-interactive --password-from-stdin "${SVN_OPTS[@]}" "$url" >/dev/null 2>&1
  fi
}
