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
# 可选第 6–8 参数：TRUNK BRANCHES TAGS（非空则按 layout 克隆；branches/tags 为 - 则省略对应参数）。
git_clone() { # URL DIR STARTREV AUTHORS LOGWIN [TRUNK BRANCHES TAGS]
  local url="$1" dir="$2" startrev="$3" authors="$4" logwin="$5"
  local trunk="${6:-}" branches="${7:-}" tags="${8:-}"
  local args cfgdir
  args=(svn clone)
  if [ -n "$startrev" ]; then
    args=("${args[@]}" -r "${startrev}:HEAD")
  fi
  if [ -n "$trunk" ] && [ "$trunk" != "-" ]; then
    args=("${args[@]}" --trunk="$trunk")
    if [ -n "$branches" ] && [ "$branches" != "-" ]; then
      args=("${args[@]}" --branches="$branches")
    fi
    if [ -n "$tags" ] && [ "$tags" != "-" ]; then
      args=("${args[@]}" --tags="$tags")
    fi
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

# 把 refs/remotes/git-svn 快进合并进当前分支（trunk-only）。
git_ff_merge() { # DIR
  git -C "$1" merge --ff-only refs/remotes/git-svn </dev/null
}

# layout：把 origin/trunk 快进合并进当前分支。
git_ff_merge_layout() { # DIR
  local dir="$1" ref=""
  if git -C "$dir" show-ref --verify --quiet refs/remotes/origin/trunk; then
    ref="refs/remotes/origin/trunk"
  elif git -C "$dir" show-ref --verify --quiet refs/remotes/git-svn; then
    ref="refs/remotes/git-svn"
  else
    return 1
  fi
  git -C "$dir" merge --ff-only "$ref" </dev/null
}

# layout：把 origin/tags/* 建成真正 Git tag；其余 origin/* 建成本地分支（已存在则跳过）。
git_convert_svn_refs() { # DIR
  local dir="$1" rem local_branch tag
  # tags → git tag
  while IFS= read -r rem; do
    [ -n "$rem" ] || continue
    tag="${rem#origin/tags/}"
    [ -n "$tag" ] || continue
    if git -C "$dir" show-ref --verify --quiet "refs/tags/$tag"; then
      continue
    fi
    git -C "$dir" tag "$tag" "$rem" </dev/null || return 1
  done <<EOF
$(git -C "$dir" branch -r 2>/dev/null | sed 's/^[* ]*//' | grep '^origin/tags/' || true)
EOF

  # branches（非 tags、非 HEAD、非 trunk 已由 master 跟踪）→ 本地分支
  while IFS= read -r rem; do
    [ -n "$rem" ] || continue
    case "$rem" in
      origin/tags/*|origin/HEAD|origin/trunk) continue ;;
    esac
    local_branch="${rem#origin/}"
    [ -n "$local_branch" ] || continue
    if git -C "$dir" show-ref --verify --quiet "refs/heads/$local_branch"; then
      continue
    fi
    git -C "$dir" branch "$local_branch" "$rem" </dev/null || return 1
  done <<EOF
$(git -C "$dir" branch -r 2>/dev/null | sed 's/^[* ]*//' | grep '^origin/' || true)
EOF
  return 0
}

# 拼装 layout clone 参数（供单测）；branches/tags 为 - 时省略对应项。
git_layout_clone_args() { # TRUNK BRANCHES TAGS
  local out trunk="$1" branches="$2" tags="$3"
  out="--trunk=${trunk}"
  if [ -n "$branches" ] && [ "$branches" != "-" ]; then
    out="${out} --branches=${branches}"
  fi
  if [ -n "$tags" ] && [ "$tags" != "-" ]; then
    out="${out} --tags=${tags}"
  fi
  printf '%s' "$out"
}

# 推送全部分支与 tags（layout）；FORCE=1 时分支带 --force。
git_push_all() { # DIR FORCE
  local dir="$1" force="$2"
  if [ "${#GIT_PUSH_OPTS[@]}" -gt 0 ]; then
    if [ "$force" = "1" ]; then
      git -C "$dir" "${GIT_PUSH_OPTS[@]}" push --all --force origin </dev/null || return 1
    else
      git -C "$dir" "${GIT_PUSH_OPTS[@]}" push --all origin </dev/null || return 1
    fi
    git -C "$dir" "${GIT_PUSH_OPTS[@]}" push --tags origin </dev/null || return 1
  else
    if [ "$force" = "1" ]; then
      git -C "$dir" push --all --force origin </dev/null || return 1
    else
      git -C "$dir" push --all origin </dev/null || return 1
    fi
    git -C "$dir" push --tags origin </dev/null || return 1
  fi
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
