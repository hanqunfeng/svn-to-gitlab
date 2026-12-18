# svn2gitlab —— SVN → GitLab 批量迁移

把清单里的 SVN 项目用 `git-svn` 拉成 Git 历史，再推送到同一个 GitLab 分组下。
默认**只迁 trunk**；加 `--layout` 可按布局根同时迁移 trunk + branches + tags。
每一步都能单独跑、重复跑；中断后重跑会续拉而不是从头再来。

## 前置条件（只需做一次，脚本不代劳）

| 项 | 要求 | 不满足时 |
|---|---|---|
| GitLab 分组 | `GITLAB_GROUP` 指向的（子）分组**已存在**，多级分组逐级建好 | 有 token 时 `check` 提前失败并提示；无 token 时等 `push` 报 404 |
| token 权限 | 目标分组内 Developer 以上（推荐 Maintainer） | 建仓 403 / 推送权限错 |
| token scope | `api`；HTTPS 推送再加 `write_repository`（`api` 已覆盖） | 401 / 403 |
| SSH Key | `GITLAB_PUSH_PROTOCOL=ssh` 时，公钥已加到 GitLab 账号 | `Permission denied (publickey)` |
| SVN 账号 | 能读清单里**全部** trunk 路径 | `check` 时该项目 plan fail |

**脚本不会创建分组**。建组是运维决策，只做一次：GitLab → 目标父组 → New subgroup。

本机依赖：`git`（含 `git-svn`）、`svn`、`curl`、`awk`/`sed`/`grep`。
目标环境：bash 5.2+（Amazon Linux 2023 自带 5.2.15，本地 5.3.x）。
脚本避开了 bash 4 专有语法，更老的 bash 通常也能跑，但不作为验收条件。

## 快速开始

```bash
cp .env.example .env      # 填 WORK_DIR / SVN_USERNAME / GITLAB_* 等
vi projects.list          # trunk-only：项目名 + trunk 完整地址
./svn2git check           # 只探测，不拉取；先确认区间对不对
./svn2git all --project pcs        # 先拿一个项目试跑全流程
./svn2git status                   # 看每个项目到哪一步
./svn2git all                      # trunk-only 全部跑完
./svn2git report                   # 生成 CSV / Markdown 汇总

# 同时迁移 branches + tags（另用 projects-layout.list）
vi projects-layout.list
./svn2git all --layout -v
```

`all` 依次执行 `check → authors（配了 AUTHORS_FILE 时）→ fetch → verify → push → report`。
任一项目失败不会打断其余项目，最后退出码为 1 并给报告。

## 后台长时间跑（nohup）

项目多、全量 `all` 可能跑很久，适合挂后台。**必须**先在 `.env` 里填好 `SVN_USERNAME` 与 `SVN_PASSWORD`：nohup 没有 tty，脚本无法交互输密码，否则 check 会报 `无 tty 且未提供 SVN_PASSWORD`。

```bash
cd /path/to/svnToGit

# -v：进度同时进汇总日志与各项目 work/logs/
nohup ./svn2git all -v > work/nohup-all.log 2>&1 &
echo $! > work/svn2git-all.pid
```

查看进度与结果：

```bash
tail -f work/nohup-all.log   # 总进度
./svn2git status            # 各项目到哪一步
# 结束后看 work/reports/ 下最新 CSV / Markdown
```

中断后在同一目录再执行同一条 `nohup ... all` 即可续跑（check 默认复用计划，fetch 对已有仓库续拉）。

## 六个步骤

| 命令 | 做什么 | 重复执行 |
|---|---|---|
| `check` | 按 trunk 路径探测 revision 区间，写计划 | 已成功的计划默认复用，`--refresh-plan` 强制重探 |
| `authors` | 从探测结果生成/追加 `authors.txt` | 只追加缺失作者，不覆盖人工内容 |
| `fetch` | `git svn clone`，已存在则 `git svn fetch` + ff merge；`--layout` 时转换 branch/tag | 幂等；`--force-reclone --yes` 才会删目录重建 |
| `verify` | 校验仓库健康度与区间一致性 | 只读 |
| `push` | 建仓（有 token 时）+ 推送；`--layout` 时 `push --all --tags` | 已同步视为成功；`PUSH_FORCE=true` 才强推 |
| `report` | 汇总 state → CSV + Markdown | 每次新文件，不覆盖旧报告 |

其它命令：`all`、`status`（只读，不联网）、`clean --project X --yes`（删本地仓库）。

## 常用选项

```
-p, --project NAME    只处理指定项目（可重复）
-f, --from NAME       从清单中该项目的下一个开始
    --layout          全量迁移 trunk+branches+tags（默认读 projects-layout.list）
    --refresh-plan    强制重新探测区间
    --force-reclone   删本地仓库重新 clone（需 --yes）
    --yes             跳过危险操作确认
    --fail-fast       单项目失败即中止
-j, --jobs N          并发数（仅 check/fetch/verify）
    --dry-run         只打印将执行的动作
-e, --env FILE        指定配置文件
-v, --verbose         实时输出子进程日志
```

## 全量迁移（--layout）

与 trunk-only **分开两份清单**，不要混在同一文件里：

| | trunk-only（默认） | `--layout` |
|---|---|---|
| 清单 | `projects.list` | `projects-layout.list` |
| URL | trunk **完整路径** | 布局**根** URL（trunk/branches/tags 的上一级） |
| clone | `git svn clone <trunkUrl>` | `git svn clone <root> --trunk=… --branches=… --tags=…` |
| 推送 | 只推主分支 | `git push --all` + `git push --tags` |

`projects-layout.list` 格式：

```text
# 项目名  根URL  [trunk=..] [branches=..] [tags=..]
# 省略的目录名默认 trunk / branches / tags
# 没有 branches 或 tags 时写短杠 -（不传对应参数）；trunk 不能为 -
pcs   https://svn.example.com/android/pcs
foo   https://svn.example.com/tools/foo  trunk=source branches=release tags=version
bar   https://svn.example.com/tools/bar  trunk=source branches=- tags=-
```

fetch 后会把 `origin/tags/*` 建成真正的 Git tag，并把其它 `origin/*`（除 trunk/HEAD）建成本地分支。  
已用 trunk-only 迁过的目录不能就地升级，需 `clean` 或 `--force-reclone --yes`。

**分步执行时，每一步命令都要带 `--layout`**（不只 `all`）。漏掉会退回默认的 `projects.list`（trunk-only），和 layout 清单/仓库对不上：

```bash
./svn2git check --layout
./svn2git authors --layout    # 若启用了 AUTHORS_FILE
./svn2git fetch --layout
./svn2git verify --layout
./svn2git push --layout
./svn2git status              # 只读 state，不必加 --layout
./svn2git report              # 只读汇总 state，不必加；加上也无妨
```

## 关键概念

- **区间按路径算**：`start_rev` 用 `svn log -l N` 取该 trunk 第 N 次变更的 revision，`end_rev` 用
  `svn info --show-item last-changed-revision`。同一个 SVN 仓库里别的项目提交不会把区间撑大。
- **limit 退化**：某个 trunk 的变更数少于 `SVN_REVISION_LIMIT` 时，自动改为全量拉取（不加 `-r`）。
- **state 是唯一记忆**：`$WORK_DIR/state/<项目名>.meta`，键值对，原子写入。删它等于忘记进度。
- **单项目日志**：`$WORK_DIR/logs/<项目名>-<步骤>.log`，失败时 `state` 里有 `error` 摘要。

## 作者映射（AUTHORS_FILE）

`.env` 里的 `AUTHORS_FILE` **全清单共用一份**，不是按项目各建一个。`authors` 步骤会把各项目探测到的 SVN 作者做并集，把缺失的追加进该文件；之后每个项目的 `fetch`（`git svn --authors-file`）都读同一份。

格式（git-svn 标准，一行一人）：

```text
svn登录名 = 显示名 <邮箱>
zhangsan = Zhang San <zhangsan@company.com>
lisi = Li Si <lisi@company.com>
```

推荐用法：

```bash
# .env
AUTHORS_FILE="$WORK_DIR/authors.txt"   # 或任意路径；相对路径按脚本目录解析
AUTHOR_CHECK="true"                    # check 时校验区间内作者是否都已映射

./svn2git check
./svn2git authors                      # 只追加缺失行，占位邮箱为 name@example.com
# 人工改真实姓名/邮箱后再 fetch；多出来的行不影响只用到其中部分人的项目
```

`AUTHORS_FILE` 留空则跳过作者步骤与预校验，git-svn 用默认作者信息。

## 常见错误

| 现象 | 原因与处理 |
|---|---|
| `Author ... not defined` | 缺作者映射。设 `AUTHORS_FILE=$WORK_DIR/authors.txt`，跑 `authors` 后补全邮箱；或先用 `AUTHOR_CHECK=false` 跳过预校验 |
| `RPC failed; HTTP 413` | 单次推送过大。默认会自动改走 SSH（`PUSH_413_FALLBACK_SSH=true`）；确认公钥已配 |
| `REMOTE HOST IDENTIFICATION HAS CHANGED` | 执行机 `known_hosts` 里的 GitLab 主机密钥过期（与已加到 GitLab 的用户公钥无关）。同一主机多行是因为每种算法一行，或重装后旧密钥还在、新密钥又被追加。在跑脚本的同一用户下：`ssh-keygen -R <主机>` 删掉该主机全部旧行；`ssh-keyscan -t ed25519 <主机> 2>/dev/null \| ssh-keygen -lf -` 核对指纹；确认后 `ssh-keyscan -t ed25519 <主机> >> ~/.ssh/known_hosts` |
| `无 tty 且未提供 SVN_PASSWORD` | 在 nohup/cron 里跑且没给密码。`.env` 同时填 `SVN_USERNAME` + `SVN_PASSWORD`（会预热凭证缓存）；或改在有 tty 的前台跑 |
| 分组 404 / `分组不存在` | 分组没建，或 token 无权访问。先在 GitLab 建好分组 |
| `同名不同源` | 本地目录已存在但 `svn-remote.svn.url` 与清单不一致。确认后用 `--force-reclone --yes` |
| `非快进` | 远端已有不同历史。确认目标仓库可覆盖后设 `PUSH_FORCE=true` |

## 已知不迁移的内容

- 默认（无 `--layout`）不迁 `branches` / `tags`；需要时用 `--layout` + `projects-layout.list`
- `svn:externals`（报告顶部会提醒人工检查）
- 二进制 LFS、`.gitignore` 生成
- 多值 `--branches` / `--tags`（每项目前只支持一个目录名）

## 测试

```bash
bash tests/run-tests.sh    # 单测，不需要网络
bash tests/e2e.sh          # 端到端，本地 svnadmin + 本地裸库
bash tests/gitlab-smoke.sh # 人工跑：验证真实 GitLab 建仓/推送（需要 .env 里的 token）
```

测试只用本地 `file://` SVN 仓库和本地裸库，不会碰真实环境。
