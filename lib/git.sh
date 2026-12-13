# shellcheck shell=bash
# git / git-svn 操作封装。被 source 使用。

GIT_PUSH_OPTS=()

git_is_repo() { # DIR
  git -C "$1" rev-parse --git-dir >/dev/null 2>&1
}

git_svn_url() { # DIR
  git -C "$1" config --get svn-remote.svn.url 2>/dev/null
}

git_worktree_clean() { # DIR
  [ -z "$(git -C "$1" status --porcelain 2>/dev/null)" ]
}

git_head_sha() { # DIR
  git -C "$1" rev-parse HEAD 2>/dev/null
}

git_count() { # DIR
  git -C "$1" rev-list --count HEAD 2>/dev/null
}

# 从提交消息里解析 git-svn-id 的 revision
git_svn_id_rev() { # TEXT
  printf '%s' "$1" | sed -n 's/.*git-svn-id: .*@\([0-9][0-9]*\).*/\1/p' | head -n 1
}

# 设置 GIT_FIRST_REV / GIT_LAST_REV（从实际导入历史解析，不信计划快照）
git_first_last_svn_rev() { # DIR
  local dir="$1" first last first_msg last_msg
  # 取根提交不需要遍历整条历史（大仓库下 --reverse 很慢）
  first="$(git -C "$dir" rev-list --max-parents=0 HEAD 2>/dev/null | head -n 1)"
  last="$(git -C "$dir" log --format=%H -n 1 2>/dev/null)"
  GIT_FIRST_REV=""
  GIT_LAST_REV=""
  [ -n "$first" ] || return 1
  first_msg="$(git -C "$dir" log --format=%B -n 1 "$first" 2>/dev/null)"
  last_msg="$(git -C "$dir" log --format=%B -n 1 "$last" 2>/dev/null)"
  GIT_FIRST_REV="$(git_svn_id_rev "$first_msg")"
  GIT_LAST_REV="$(git_svn_id_rev "$last_msg")"
}

git_clone() { # URL DIR STARTREV AUTHORS LOGWIN
  local url="$1" dir="$2" startrev="$3" authors="$4" logwin="$5"
  local args cfgdir
  args=(svn clone)
  if [ -n "$startrev" ]; then
    args=("${args[@]}" -r "${startrev}:HEAD")
  fi
  if [ -n "$authors" ]; then
    args=("${args[@]}" --authors-file "$authors")
  fi
  if [ -n "$logwin" ]; then
    args=("${args[@]}" --log-window-size "$logwin")
  fi
  cfgdir="$(svn_config_dir_abs)"
  if [ -n "$cfgdir" ]; then
    args=("${args[@]}" --config-dir "$cfgdir")
  fi
  git "${args[@]}" "$url" "$dir" </dev/null
}

git_fetch() { # DIR LOGWIN
  local dir="$1" logwin="$2" args cfgdir
  args=(svn fetch)
  if [ -n "$logwin" ]; then
    args=("${args[@]}" --log-window-size "$logwin")
  fi
  cfgdir="$(svn_config_dir_abs)"
  if [ -n "$cfgdir" ]; then
    args=("${args[@]}" --config-dir "$cfgdir")
  fi
  git -C "$dir" "${args[@]}" </dev/null
}

git_ff_merge() { # DIR
  git -C "$1" merge --ff-only refs/remotes/git-svn </dev/null
}

git_ensure_remote() { # DIR URL
  git -C "$1" remote remove origin >/dev/null 2>&1 || true
  git -C "$1" remote add origin "$2"
}

git_push_branch() { # DIR BRANCH [EXTRA...]
  local dir="$1" branch="$2"
  shift 2
  if [ "${#GIT_PUSH_OPTS[@]}" -gt 0 ]; then
    git -C "$dir" "${GIT_PUSH_OPTS[@]}" push -u origin "$branch" "$@" </dev/null
  else
    git -C "$dir" push -u origin "$branch" "$@" </dev/null
  fi
}

# 读本地 origin/<branch> 跟踪引用（push -u 已写入），不发起网络请求，也不依赖凭据
git_remote_sha() { # DIR BRANCH
  git -C "$1" rev-parse --verify --quiet "refs/remotes/origin/$2" 2>/dev/null
}
