# shellcheck shell=bash
# GitLab 相关：URL 模板展开、推送错误分类、REST API（Task 9 追加）。

gitlab_host() {
  local base
  base="$(cfg GITLAB_BASE_URL "")"
  printf '%s' "$base" | sed -e 's|^[A-Za-z][A-Za-z0-9+.-]*://||' -e 's|/.*$||'
}

# 展开 {base} {group} {name} {host}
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

gitlab_url_ssh() { # NAME
  local tpl
  tpl="$(cfg GITLAB_SSH_URL_TEMPLATE "git@{host}:{group}/{name}.git")"
  render_template "$tpl" "$1"
}

push_url_for() { # NAME
  case "$(cfg GITLAB_PUSH_PROTOCOL "ssh")" in
    https) gitlab_url_https "$1" ;;
    *)     gitlab_url_ssh "$1" ;;
  esac
}

# HTTPS 推送遇到 413 / RPC failed → 建议改走 SSH
push_error_is_413() { # TEXT
  case "$1" in
    *413*|*"RPC failed"*) return 0 ;;
  esac
  return 1
}
