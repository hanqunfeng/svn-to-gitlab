# shellcheck shell=bash
# ============================================================================
# git.sh —— git / git-svn 操作封装（clone、fetch、merge、push、历史解析）。
#
# 被 source 使用；依赖 lib/common.sh（cfg / svn_config_dir_abs）。
#
# 全局变量：
#   GIT_PUSH_OPTS     push 时附加的 git -c 选项（HTTPS credential.helper）
#   GIT_FIRST_REV / GIT_LAST_REV   git_first_last_svn_rev 写出
#
# 本库直接操作 $PROJECTS_DIR 下的仓库目录；状态回写由调用方（steps）负责。
# ============================================================================

GIT_PUSH_OPTS=()

# DIR 是否为 git 仓库。
git_is_repo() { # DIR
  git -C "$1" rev-parse --git-dir >/dev/null 2>&1
}

# 读 svn-remote.svn.url；非 git-svn 仓库时输出空。
git_svn_url() { # DIR
  git -C "$1" config --get svn-remote.svn.url 2>/dev/null
}

# 工作区是否干净（无未提交变更）。
git_worktree_clean() { # DIR
  [ -z "$(git -C "$1" status --porcelain 2>/dev/null)" ]
}

git_head_sha() { # DIR
  git -C "$1" rev-parse HEAD 2>/dev/null
}

# HEAD 可达提交数。
git_count() { # DIR
  git -C "$1" rev-list --count HEAD 2>/dev/null
}

# 从提交消息里解析 git-svn-id 的 revision 数字。
git_svn_id_rev() { # TEXT
  printf '%s' "$1" | sed -n 's/.*git-svn-id: .*@\([0-9][0-9]*\).*/\1/p' | head -n 1
}

# 从实际导入历史解析首/末 SVN revision，写入 GIT_FIRST_REV / GIT_LAST_REV。
# 取根提交用 --max-parents=0，避免大仓库 --reverse 全量遍历。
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

# git svn clone；STARTREV 非空时加 -r STARTREV:HEAD；AUTHORS/LOGWIN/config-dir 按需追加。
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

# 在已有仓库上续拉（git svn fetch）。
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

# 把 refs/remotes/git-svn 快进合并进当前分支。
git_ff_merge() { # DIR
  git -C "$1" merge --ff-only refs/remotes/git-svn </dev/null
}

# 强制把 origin 指到 URL（先 remove 再 add，避免旧地址残留）。
git_ensure_remote() { # DIR URL
  git -C "$1" remote remove origin >/dev/null 2>&1 || true
  git -C "$1" remote add origin "$2"
}

# 推送 BRANCH 到 origin；额外参数（如 --force）原样传给 git push。
# 若 GIT_PUSH_OPTS 非空，以 git -c ... 形式注入（HTTPS token helper）。
git_push_branch() { # DIR BRANCH [EXTRA...]
  local dir="$1" branch="$2"
  shift 2
  if [ "${#GIT_PUSH_OPTS[@]}" -gt 0 ]; then
    git -C "$dir" "${GIT_PUSH_OPTS[@]}" push -u origin "$branch" "$@" </dev/null
  else
    git -C "$dir" push -u origin "$branch" "$@" </dev/null
  fi
}

# 读本地 origin/<branch> 跟踪引用（push -u 已写入），不发起网络请求，也不依赖凭据。
git_remote_sha() { # DIR BRANCH
  git -C "$1" rev-parse --verify --quiet "refs/remotes/origin/$2" 2>/dev/null
}
