# shellcheck shell=bash
# ============================================================================
# gitlab.sh —— GitLab URL 模板、推送错误分类、REST API（查组/建仓/读分支头）。
#
# 被 source 使用；依赖 lib/common.sh（cfg / log_* / redact）。
#
# 主要全局输出：
#   API_CODE / API_BODY          gitlab_request 之后
#   GL_HTTP_URL / GL_SSH_URL / GL_WEB_URL / GL_CREATED
#                                gitlab_ensure_project 之后
#
# 本库不写 $WORK_DIR 迁移产物；远端项目创建是副作用，本地 state 由 steps/50-push.sh 回写。
# ============================================================================

# 从 GITLAB_BASE_URL 抽出 host[:port]。
gitlab_host() {
  local base
  base="$(cfg GITLAB_BASE_URL "")"
  printf '%s' "$base" | sed -e 's|^[A-Za-z][A-Za-z0-9+.-]*://||' -e 's|/.*$||'
}

# 展开模板占位符 {base} {group} {name} {host}。
render_template() { # TEMPLATE NAME
  local t="$1" name="$2" base group host
  base="$(cfg GITLAB_BASE_URL "")"
  group="$(cfg GITLAB_GROUP "")"
  host="$(gitlab_host)"
  t="${t//\{base\}/$base}"
  t="${t//\{group\}/$group}"
  t="${t//\{name\}/$name}"
  t="${t//\{host\}/$host}"
  printf '%s' "$t"
}

gitlab_url_https() { # NAME
  local tpl
  tpl="$(cfg GITLAB_HTTPS_URL_TEMPLATE "{base}/{group}/{name}.git")"
  render_template "$tpl" "$1"
}

# SSH 推送 URL；host 含端口时默认改用 ssh:// 形式（scp 语法非法）。
gitlab_url_ssh() { # NAME
  local tpl host
  tpl="$(cfg GITLAB_SSH_URL_TEMPLATE "")"
  host="$(gitlab_host)"
  case "$host" in
    *:*)
      # 带端口时 scp 语法 git@host:port:group/x.git 非法，改用 ssh:// URL
      if [ -z "$tpl" ] || [ "$tpl" = "git@{host}:{group}/{name}.git" ]; then
        printf 'ssh://git@%s/%s/%s.git' "$host" "$(cfg GITLAB_GROUP "")" "$1"
        return 0
      fi
      ;;
  esac
  [ -n "$tpl" ] || tpl="git@{host}:{group}/{name}.git"
  render_template "$tpl" "$1"
}

# 按 GITLAB_PUSH_PROTOCOL 选出默认推送 URL（模板展开，未必与 API 权威地址一致）。
push_url_for() { # NAME
  case "$(cfg GITLAB_PUSH_PROTOCOL "ssh")" in
    https) gitlab_url_https "$1" ;;
    *)     gitlab_url_ssh "$1" ;;
  esac
}

# HTTPS 推送遇到 413 / RPC failed → 建议改走 SSH。
push_error_is_413() { # TEXT
  case "$1" in
    *413*|*"RPC failed"*) return 0 ;;
  esac
  return 1
}

# ---------- REST API ----------

gitlab_api_base() {
  printf '%s/api/v4' "$(cfg GITLAB_BASE_URL "" | sed 's|/$||')"
}

# 分组/项目路径 → URL 编码（只编码 /，GitLab 接受 %2F）。
urlencode_path() { # PATH
  printf '%s' "$1" | sed 's|/|%2F|g'
}

# 内部：执行 curl，响应体写入 FILE，状态码打印到 stdout。
# token 走 0600 临时头部文件，不放进 argv。
_gitlab_curl() { # METHOD PATH BODY OUTFILE
  local method="$1" path="$2" body="$3" out="$4" token url args hdr
  token="$(cfg GITLAB_TOKEN "")"
  if [ -z "$token" ]; then
    log_error "缺少 GITLAB_TOKEN"
    return 1
  fi
  url="$(gitlab_api_base)$path"
  # token 走 0600 临时头部文件，不放进 argv
  hdr="$(mktemp "${TMPDIR:-/tmp}/svn2git-hdr.XXXXXX")"
  printf 'PRIVATE-TOKEN: %s\n' "$token" > "$hdr"
  args=(-sS -X "$method" -H "@$hdr" -H "Content-Type: application/json")
  if [ -n "$body" ]; then
    args=("${args[@]}" --data "$body")
  fi
  args=("${args[@]}" -w '\n%{http_code}' "$url")

  if ! curl "${args[@]}" > "$out.raw" 2>"$out.err"; then
    log_error "curl 失败: $method $url"
    redact < "$out.err" >&2
    rm -f "$hdr"
    return 1
  fi
  rm -f "$hdr"
  tail -n 1 "$out.raw" | tr -dc '0-9'
  sed '$d' "$out.raw" > "$out"
}

# 调 API：设置 API_CODE / API_BODY，返回 0 表示 2xx。
gitlab_request() { # METHOD PATH [BODY]
  local method="$1" path="$2" body="${3:-}" tmp code rc=1
  API_CODE=0
  API_BODY=""
  tmp="$(mktemp "${TMPDIR:-/tmp}/svn2git-api.XXXXXX")"
  code="$(_gitlab_curl "$method" "$path" "$body" "$tmp")"
  if [ -z "$code" ]; then
    rm -f "$tmp" "$tmp.raw" "$tmp.err"
    log_error "GitLab API 请求失败: $method $path"
    return 1
  fi
  API_CODE="$code"
  API_BODY="$(cat "$tmp")"
  rm -f "$tmp" "$tmp.raw" "$tmp.err"
  if [ "$API_CODE" -ge 200 ] && [ "$API_CODE" -lt 300 ]; then
    rc=0
  fi
  return "$rc"
}

# 公开便捷入口：stdout 为响应体（注意：API_CODE 在 $() 子壳里不会传回）。
gitlab_api() { # METHOD PATH [BODY]
  local rc
  gitlab_request "$@" && rc=0 || rc=1
  printf '%s\n' "$API_BODY"
  return "$rc"
}

# 从 JSON 抽一个简单字符串/数字字段（够用即可，不引入 jq 依赖）。
json_field() { # FIELD  （从 stdin 取一个简单字符串/数字字段）
  sed -n "s/.*\"$1\": *\"\{0,1\}\([^\",}]*\)\"\{0,1\}.*/\1/p" | head -n 1
}

# 查分组 id；404/其它错误打日志并 return 1。
gitlab_group_id() { # GROUP
  local body
  if ! gitlab_request GET "/groups/$(urlencode_path "$1")"; then
    if [ "$API_CODE" = "404" ]; then
      log_error "分组不存在: $1"
    else
      log_error "查询分组失败（HTTP ${API_CODE}）: $1"
    fi
    return 1
  fi
  printf '%s\n' "$API_BODY" | json_field id
}

# 建仓（若不存在）。设置 GL_HTTP_URL / GL_SSH_URL / GL_WEB_URL / GL_CREATED。
# 已存在：只填充 URL，GL_CREATED=0；新建成功 GL_CREATED=1。
gitlab_ensure_project() { # NAME
  local name="$1" group encoded ns_id payload
  GL_HTTP_URL=""
  GL_SSH_URL=""
  GL_WEB_URL=""
  GL_CREATED=0

  group="$(cfg GITLAB_GROUP "")"
  [ -n "$group" ] || { log_error "缺少 GITLAB_GROUP"; return 1; }
  [ -n "$(cfg GITLAB_TOKEN "")" ] || { log_error "缺少 GITLAB_TOKEN"; return 1; }

  encoded="$(urlencode_path "$group/$name")"

  if gitlab_request GET "/projects/$encoded"; then
    GL_HTTP_URL="$(printf '%s\n' "$API_BODY" | json_field http_url_to_repo)"
    GL_SSH_URL="$(printf '%s\n' "$API_BODY" | json_field ssh_url_to_repo)"
    GL_WEB_URL="$(printf '%s\n' "$API_BODY" | json_field web_url)"
    return 0
  fi
  if [ "$API_CODE" != "404" ]; then
    log_error "查询项目失败（HTTP ${API_CODE}）: $group/$name"
    return 1
  fi

  if [ "$(cfg GITLAB_CREATE_PROJECT "true")" != "true" ]; then
    log_error "项目不存在且 GITLAB_CREATE_PROJECT 未开启: $group/$name"
    return 1
  fi

  ns_id="$(gitlab_group_id "$group")" || return 1
  payload="$(printf '{"name":"%s","path":"%s","namespace_id":%s,"visibility":"%s","initialize_with_readme":false}' \
    "$name" "$name" "$ns_id" "$(cfg GITLAB_VISIBILITY "private")")"

  if ! gitlab_request POST "/projects" "$payload"; then
    log_error "创建项目失败（HTTP ${API_CODE}）: $group/$name"
    printf '%s\n' "$API_BODY" | redact >&2
    return 1
  fi
  GL_HTTP_URL="$(printf '%s\n' "$API_BODY" | json_field http_url_to_repo)"
  GL_SSH_URL="$(printf '%s\n' "$API_BODY" | json_field ssh_url_to_repo)"
  GL_WEB_URL="$(printf '%s\n' "$API_BODY" | json_field web_url)"
  GL_CREATED=1
  return 0
}

# 读远端分支当前 commit SHA（用于推送后交叉校验）。
gitlab_branch_sha() { # NAME BRANCH
  local name="$1" branch="$2" group
  group="$(cfg GITLAB_GROUP "")"
  gitlab_request GET "/projects/$(urlencode_path "$group/$name")/repository/branches/$branch" || return 1
  printf '%s\n' "$API_BODY" | sed -n 's/.*"commit": *{ *"id": *"\([0-9a-f]*\)".*/\1/p' | head -n 1 \
    | grep . || return 1
}
