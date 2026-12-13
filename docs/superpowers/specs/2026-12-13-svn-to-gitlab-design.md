# SVN → GitLab 批量迁移脚本 设计说明

日期：2026-12-13
状态：待批准
范围：新建 `/Users/hanqf/shell_dir/svnToGit` 项目本体（bash 脚本套装）

## 1. 意图与背景

有一份固定的 SVN 项目清单（项目名 + trunk 地址），全部位于同一个 SVN 仓库下（`https://svn.androidsec.com/netqin/...`）。
需要把它们逐个项目搬到同一个 GitLab 分组下，保留提交历史，且**只迁 trunk**（不迁 branches/tags）。

手工对三十来个项目重复执行 `git svn clone` + `git remote add` + `git push` 不可维护：
一次 clone 可能跑几小时，断线要能续，失败要能单独重跑，最后要能说清每个项目到哪一步了。
因此要的是一套**分步骤、可重入、可单项目重跑**的脚本，而不是一段复制粘贴的命令。

技术路线沿用已写好的 `~/blog/source/_posts/git/git-svn.md`：`git svn clone` 直接指向 trunk 路径，
线性历史完整保留，不需要 `--stdlayout`，也不需要处理 refs 整理。

## 2. 目标

1. 一条命令读清单，按固定顺序跑完全部步骤；每一步也能单独执行。
2. 认证与关键参数全部来自 `.env`（仓库里只提交 `.env.example`）。
3. 所有产物落在 `WORK_DIR` 下：git 仓库、日志、状态、报告，脚本本体与产物分离。
4. 中途失败可续：已 clone 的项目重跑走 `git svn fetch`，不从头再来。
5. 单项目失败不打断其余项目，最后给一份汇总报告和非零退出码。

## 3. 非目标 / 反目标

- 不迁移 branches / tags（本次明确不做；将来需要时另立需求）。
- 不做 SVN → Git 历史重写（reposurgeon / subgit 不在范围内）。
- 不做 `svn:externals` 展开、不做二进制 LFS 迁移、不做 `.gitignore` 自动生成。
- 不做 SVN 与 Git 长期双向同步（`dcommit` 不考虑）。
- **反目标**：脚本静默丢历史。凡是会缩减历史的参数（`-r` 起点）都必须打印并落盘，用户能核对。
- **反目标**：把密码、token 写进仓库文件、日志或报告。

## 3.1 人工前置条件（只需做一次，脚本不代劳）

| 项 | 要求 | 不满足时 |
|---|---|---|
| GitLab 分组 | `GITLAB_GROUP` 指向的（子）分组**已存在**；多级分组要逐级建好 | 有 token 时 check 用 `GET /groups/<urlencode(group)>` 提前失败，并打印期望的完整路径与建组指引；无 token 时只能等 push 报 404 |
| token 权限 | 用户在目标分组内 **Developer** 以上（需有创建项目权限），推荐 Maintainer | 建仓返回 403，push 报权限错 |
| token scope | `api`；若走 HTTPS 推送再加 `write_repository`（`api` 已覆盖） | 建仓或推送 401/403 |
| SSH Key | 走 `GITLAB_PUSH_PROTOCOL=ssh` 时，本机公钥已加到 GitLab 账号 | push 报 `Permission denied (publickey)` |
| SVN 账号 | 能读清单里**全部** trunk 路径 | check 阶段 `svn info` 失败，单项目标记 fail |

脚本**不创建分组**：建组涉及父级 `parent_id`、成员与权限模型，属于运维决策；建错位置的代价（批量搬仓库）远大于手工建一次的代价。
建组只做一次：GitLab 里 `目标父组 → New subgroup → URL 填 GITLAB_GROUP 的最后一段`，或
`POST /groups` 带 `name`/`path`/`parent_id`。`check` 会把它当作硬前置校验。

## 4. 本机已核实的事实（本设计基于实测，不是推测）

| 事实 | 验证方式 |
|---|---|
| `git-svn 2.56.0`、`svn 1.15.0`、`git 2.56.0` 均可用 | `git svn --version` |
| `git svn clone -r N:HEAD <trunk地址> <目录>` 产出 N..HEAD 的线性历史，首提交即根提交（无需 graft） | 本地 fixture，5 次提交得 5 个 commit |
| clone 出来的分支是 `master`，远端引用是 `refs/remotes/git-svn` | `git branch -a` |
| 已 clone 的目录再执行 `git svn fetch` 能续拉，但**只更新 `refs/remotes/git-svn`，不移动 `master`**，需再 `git merge --ff-only refs/remotes/git-svn` | 实测：fetch 后 `rev-list --count HEAD` 仍为 5，merge 后变 6 |
| `svn log -l N -q --xml <trunk地址>` 返回该路径最近 N 次变更（含 author），可直接取最小 revision 作为起点 | 两个项目共享仓库，各自只返回自己的 revision |
| `svn info --show-item revision <url>` 可拿最新 revision | svn 1.15 支持 |
| `svn` 接受 `--password-from-stdin`（便于不把密码放进进程参数） | 实测可用 |
| `git svn clone -h` 只有 `--username` / `--config-dir`，**没有密码参数** | 实测；决定 §7.1 的凭证预热方案 |
| `git svn fetch` 不会回填 `-r` 起点之前的 revision | 实测；续拉不会破坏截断边界 |
| clone 中断（unborn HEAD）后 `git merge --ff-only refs/remotes/git-svn` 成功 | git 2.56 实测；中断目录可直接续 |
| `svn info --show-item last-changed-revision` 是「该路径」末次变更 revision，与仓库 HEAD 不同 | 实测：A 路径末次 r5、仓库 HEAD r6 → 返回 5 |
| 本机 `/bin/bash` 是 3.2.57（无 `mapfile`、无 `wait -n`、无关联数组），另装有 bash 5.3 | `bash --version` |
| `xargs -P` 在 BSD/macOS 可用 | 实测 |

**关键推论**：SVN revision 是全仓库全局编号，清单里各项目只是子目录。
所以「拉最新 10000」若写成 `-r (HEAD-9999):HEAD`，一个只动过几百次的 trunk 会被砍到几十条提交。
必须用 `svn log -l 10000` **按路径**算起点（已完成选择）。

## 5. 方案对比与选型

| 方案 | 形态 | 取舍 |
|---|---|---|
| **A. bash 总入口 + 分步脚本 + `.env`**（选定） | `svn2git <step>`，步骤各自成文件 | 零依赖，单步可重跑，出错点清楚；并发与 JSON 处理要手写 |
| B. 单文件大脚本 | 一个 `.sh` 跑到底 | 好分发；难单步重跑，改一处要重读全文 |
| C. Python/Node 编排 | 运行时装依赖，用 libgit2/API SDK | 并发和 API 最舒服；为纯命令胶水引入运行时，收益不匹配 |

选定 A。理由：这活 95% 是调 `svn`/`git`，shell 是原生语言；分步文件让「只重跑 push」变成一行命令。

## 6. 总体结构

```
svnToGit/
├── svn2git                     # 总入口（bash，可执行）
├── lib/
│   ├── common.sh               # 配置加载、清单解析、日志、锁、state 读写、工具函数
│   ├── gitlab.sh               # GitLab API（建仓、查仓、URL 推导）
│   └── svn.sh                  # svn 探测、凭证预热、revision 区间计算、作者收集
├── steps/
│   ├── 10-check.sh             # 计划：校验清单/工具/可达性，算出每个项目的 revision 区间
│   ├── 20-authors.sh           # 可选：生成 authors.txt 草稿
│   ├── 30-fetch.sh             # 执行：clone 或 fetch（续拉）
│   ├── 40-verify.sh            # 校验本地仓库健康与区间正确性
│   ├── 50-push.sh              # 建仓（可选）+ 推送 master
│   └── 90-report.sh            # 汇总 state → CSV / Markdown
├── projects.list               # 清单（模板提交仓库）
├── .env.example                # 配置模板（提交仓库）
├── .gitignore                  # .env / work/
├── tests/
│   ├── fixture-svn.sh          # 本地 svnadmin 造数（两个项目、十来个 revision）
│   └── e2e.sh                  # 端到端：check→fetch→verify→push 到本地裸库
└── docs/superpowers/specs/…    # 本文档
```

运行时产物全部在 `WORK_DIR`（默认 `<项目根>/work`，可配）：

```
$WORK_DIR/
├── projects/<项目名>/           # git 仓库（git-svn 工作副本）
├── state/<项目名>.meta          # 每个项目一行行 key=value 状态
├── logs/<项目名>-<步骤>.log     # 每次运行覆盖
├── reports/report-<时间戳>.csv|.md
├── plan.tsv                    # check 的输出，人可读的计划表
└── .locks/                     # 目录锁，防两个进程同时动同一项目
```

### 数据流

```
projects.list ──10-check──> state/*.meta (start_rev/end_rev/作者/可达性) + plan.tsv
                                     │
                       20-authors ───┤（可选，生成 authors.txt 草稿）
                                     ▼
                              30-fetch ──> projects/<name>/ (git)
                                     ▼
                             40-verify ──> state 补充 commits/head_sha
                                     ▼
                              50-push ──> GitLab + state 记 pushed_sha/gitlab_url
                                     ▼
                              90-report ──> reports/report-*
```

**步骤之间只通过 `state/*.meta` 和磁盘上的仓库通信**，不靠内存变量。
这样任何一步都能单独重跑，也能从任意步骤开始（缺前置条件时明确报错并提示先跑哪一步）。

## 7. 配置：`.env.example`（全量键）

```bash
# ---------- 工作目录 ----------
# 所有产物（git 仓库/日志/状态/报告）的根目录，默认 <脚本目录>/work
WORK_DIR="./work"

# ---------- 清单 ----------
PROJECTS_FILE="./projects.list"

# ---------- SVN 认证 ----------
SVN_USERNAME="hanqunfeng"
SVN_PASSWORD=""              # 留空则交互输入一次；建议本地填写，绝不提交
SVN_NO_AUTH_CACHE="false"    # true: 不落盘凭证。git-svn 无 --password 参数，此模式下不能配 SVN_PASSWORD
SVN_CONFIG_DIR=""            # 留空用 ~/.subversion；填 $WORK_DIR/.svn-auth 可隔离个人缓存（推荐服务器/多批次）

# ---------- SVN 拉取范围 ----------
SVN_REVISION_MODE="limit"    # limit=按 trunk 提交数取最近 N 次；all=全部历史
SVN_REVISION_LIMIT="10000"   # 仅 limit 模式生效
SVN_LOG_WINDOW_SIZE="1000"   # git svn --log-window-size
PLAN_SAVE_REV_LIST="false"   # true: 把探测到的完整 revision 列表存到 plan/<name>.revs（审计用）
AUTHORS_FILE=""              # 非空则传 --authors-file（必须覆盖区间内全部作者）
AUTHOR_CHECK="true"          # 有 AUTHORS_FILE 时先校验作者是否齐全
CHECK_ALLOW_NON_TRUNK="false" # true: 允许「布局根」URL（含 trunk/branches/tags 的地址）继续

# ---------- GitLab ----------
GITLAB_BASE_URL="https://gitlab.example.com"
GITLAB_GROUP="android/migration"        # 支持多级分组
GITLAB_TOKEN=""                         # 一个 PAT 两用：建仓走 api，HTTPS 推送走 write_repository；留空=不建仓、只推 ssh
GITLAB_CREATE_PROJECT="true"
GITLAB_VISIBILITY="private"
GITLAB_PUSH_PROTOCOL="ssh"              # ssh | https
GITLAB_HTTPS_URL_TEMPLATE="{base}/{group}/{name}.git"
GITLAB_SSH_URL_TEMPLATE="git@{host}:{group}/{name}.git"
PUSH_FORCE="false"
PUSH_413_FALLBACK_SSH="true"            # https 推送遇 413 自动改走 ssh

# ---------- 其它 ----------
MAIN_BRANCH="master"     # 非 master 时 clone 后自动改名，推送用该名字
JOBS="1"                 # 并发数，仅作用于 check/fetch/verify
SVN_QUERY_TIMEOUT="120"  # svn info / svn log 这类短命令超时（秒），0=不限
VERIFY_FSCK="false"      # 大仓库 fsck 很慢，默认关
```

约定：
- `.env` 用 `set -a; . ./.env; set +a` 加载，**值一律用双引号**，含 `$` 的字面量用单引号。模板里写清楚。
- 优先级：命令行参数 > 环境变量 > `.env` > 内置默认。
- `-e/--env` 可指定别的配置文件（便于并行跑不同批次）。
- **只用一个 GitLab token**（`GITLAB_TOKEN`）：REST 调用用它做 `PRIVATE-TOKEN`，HTTPS 推送用它做 Basic Auth（`oauth2:<token>`）。
  scope 要求 `api` + `write_repository`（`api` 本身已覆盖写仓库）；走 ssh 时它只用于建仓 API。
  若将来需要「API 机器人账号 + 推送个人账号」双身份，再追加一个可选 override 键，不预先引入。

### 7.1 认证组合规则（必须显式实现，否则会挂起）

`git svn` **没有** `--password` 参数（实测 `git svn clone -h` 只有 `--username`、`--config-dir`），
它只能靠 svn 凭证缓存或 tty 交互提示。因此合法组合只有三种：

| SVN_PASSWORD | SVN_NO_AUTH_CACHE | 行为 |
|---|---|---|
| 非空 | `false`（默认） | check 阶段**串行**做一次凭证预热：`echo "$SVN_PASSWORD" \| svn info --non-interactive --username "$SVN_USERNAME" --password-from-stdin [--config-dir "$SVN_CONFIG_DIR"] <url>`，写进 svn auth 缓存；之后 `git svn` 复用缓存，可并发 |
| 空 | `false` | 交互模式：必须有 tty，check 时提示输一次并缓存；无 tty（nohup / xargs 子进程）→ 直接 fail 并说明原因 |
| 任意 | `true` | 与 `SVN_PASSWORD` 非空**互斥**；check 直接 fail 并提示「请改回缓存模式」。纯交互 + 不缓存时 `JOBS` 强制为 1 |

另外两条硬性防护（防止整批任务静默挂死）：

- 所有 `svn` / `git svn` 调用在非 tty 场景统一加 `</dev/null`，让密码提示立刻失败而不是永久阻塞。
- 只对 `svn info` / `svn log` 这类短命令加 `SVN_QUERY_TIMEOUT`（默认 120 秒）；`git svn clone/fetch` 不设超时（大仓库可能跑几小时，靠可续拉兜底）。
- `SVN_CONFIG_DIR` 非空时，预热与 `git svn` 都带 `--config-dir`，凭证写进该私有目录，不污染 `~/.subversion`，也避免并发写个人缓存。

## 8. 清单格式

两列，项目名在前，trunk 地址在后，空白（空格/Tab）分隔；容忍空行、`#` 注释行、行尾 CR。
项目名必须匹配 `^[A-Za-z0-9._-]+$`（同时用作目录名与 GitLab path）。
重复项目名 → check 直接失败（否则会互相覆盖 state）。
URL 必须指向 trunk；若 `svn ls` 结果里出现 `trunk/` `branches/` `tags/` 顶层目录，判定为「布局根而非 trunk」→ 默认**报错**，
需要显式 `CHECK_ALLOW_NON_TRUNK=true` 才继续（防止整棵布局被当成扁平内容导入）。

## 9. 各步骤契约

每个步骤脚本形如：`source lib/common.sh` → 定义 `step_main` → 由 `svn2git` 调用。
共享的 `for_each_project` 负责：过滤 `--project/--from`、加锁、按 `JOBS` 并发、捕获失败、写 state、打印单项目日志尾。

### 9.0 单步可重复执行（硬性要求）

任何一步都必须能单独跑、重复跑，且「重复跑」不会产生累积副作用。缺前置条件时**报错并指出先跑哪一步**，绝不静默跳过。

| 步骤 | 前置 | 重复执行行为 | 破坏性 |
|---|---|---|---|
| `check` | 清单 + 网络 | 只读；已有 `plan_status=ok` 默认复用计划，`--refresh-plan` 重探并覆盖 plan 字段 | 无 |
| `authors` | check 产出过 `authors` | 只追加，不覆盖人工已填的行 | 无 |
| `fetch` | check 有计划 | 目录缺失→clone；存在→`git svn fetch` + ff merge；中断目录可续 | 仅 `--force-reclone` 删目录 |
| `verify` | 有仓库 | 只读，重写 `commits`/`head_sha`/`verify_status` | 无 |
| `push` | verify 通过 | remote 先删后加；已同步则 `Everything up-to-date` 视为成功 | 仅 `PUSH_FORCE=true` 强推 |
| `report` | 有 state | 每次生成新的时间戳文件，不覆盖旧报告 | 无 |
| `clean` | `--project` + `--yes` | 删 `projects/<name>`，state 标记 clean | ⚠️ 破坏性 |
| `all` | — | 上述按序执行，逐项目隔离失败 | 同上 |

重复执行的安全性依赖三条：state 是唯一的跨步骤记忆；`--project` 可把任一步限定到单项目；`$WORK_DIR/.locks/<name>.lock` 防止两个终端同时操作同一项目。

### 10-check（只读，产出计划）

对每个项目：

1. 取两个 revision，**不要混用**：
   - `repo_head_rev` = `svn info --show-item revision <url>` —— 检查当时整个 SVN 仓库的 HEAD，只作快照记录。
   - `end_rev` = `svn info --show-item last-changed-revision <url>` —— **该 trunk 路径**最后一次变更的 revision。这是本项目历史的上界。
     （实测：A/trunk 末次变更 r5、之后 B 提交到 r6 时，前者返回 5、后者返回 6。git-svn 只为 touch 该路径的 revision 建 commit，所以上界必须按路径取。）
2. 按模式算 `start_rev`：
   - `all`：`start_rev=1`，且 fetch 时**不加 `-r`**（路径在 r1 可能不存在，`-r 1:HEAD` 会报 path not found）。
   - `limit`：`svn log -l "$SVN_REVISION_LIMIT" -q --xml <url>`（输出新→旧）：
     - 返回条数 `< LIMIT` → 说明区间内已是全部历史，退化为 `all`（不加 `-r`），并提示。
     - 否则 `start_rev` = **最后一行**（最小）revision；`end_rev` 应等于**第一行** revision（不一致说明探测期间 SVN 有提交，以 `start_rev` 为准并记 warn）。
     - 同时取到 `svn_changes`（返回条数）与 `authors` 集合；`PLAN_SAVE_REV_LIST=true` 时把全部 revision 行写入 `plan/<name>.revs`。
3. 磁盘空间 < 2GB → 警告不阻断。
4. 写 state：`plan_status=ok|fail`、`repo_head_rev`、`end_rev`、`start_rev`、`svn_changes`、`authors`、`plan_error`、`plan_at`（探测时间）。
5. 结束时打印 `plan.tsv` 摘要（项目、区间、变更数）。

**计划缓存**：`plan_status=ok` 且 `svn_url` 未变的项目，重跑 check 默认**直接复用**已存计划（不再发 `svn log`），保证 `all` 重跑时不会重复付 30 次探测的代价；`--refresh-plan` 强制重探并覆盖。
探测出的首尾两个 revision **都被持久化**：`start_rev` 是喂给 `git svn clone -r` 的值，`end_rev`/`repo_head_rev` 是审计与校验的基准。

`20-authors` 与 `30-fetch` 都依赖这里的 `start_rev`；state 里没有就提示「请先跑 check」。

### 20-authors（可选）

扫描 state 里各项目 `authors` 并集，输出 `authors.txt`（默认放 `WORK_DIR/authors.txt`）：
```
zhangsan = Zhang San <zhangsan@example.com>
```
已存在的行不覆盖（`--append` 语义），方便人工补名字。`AUTHORS_FILE` 为空时该步骤只提示并跳过。
若 `AUTHOR_CHECK=true` 且 `AUTHORS_FILE` 非空：check 阶段就比对「区间内作者 ⊆ 文件内作者」，
缺谁直接列出来并让该项目 fail —— 避免跑了三小时才被 git-svn 的 “Author not defined” 打断。

### 30-fetch（核心，可续）

对每个项目，`$WORK_DIR/projects/<name>`：

| 现状 | 动作 |
|---|---|
| 目录不存在 | `git svn clone [-r START:HEAD] [--authors-file=F] [--log-window-size=W] <url> <dir>` |
| 存在且 `svn-remote.svn.url` == 清单 URL | `git svn fetch --log-window-size=W` → `git merge --ff-only refs/remotes/git-svn`；工作区不干净或 master 已分叉 → 失败并提示 |
| 存在但 `svn-remote.svn.url` != 清单 URL | 失败（同名不同源），提示 `--force-reclone` |
| 存在且不是 git-svn 仓库 | 失败，提示 `--force-reclone` 或 `clean` |

- `--force-reclone`：`rm -rf` 该目录后按「不存在」处理（先要求二次确认或 `--yes`）。
- `git svn` 调用按 §7.1 追加 `[--config-dir "$SVN_CONFIG_DIR"]`；非 tty 场景加 `</dev/null`，宁可失败不挂起。
- 结束后从实际导入的历史里解析首/末提交的 `git-svn-id` revision，写 `fetched_start_rev` / `fetched_end_rev` / `commits`，作为 verify 的比对依据（不依赖可能过期的计划快照）。
- 已存在仓库的 `start_rev` 与本次计划不一致时：不自动改历史，只记 `warn=start_rev_mismatch`，报告里标出来。
- 每个项目独立日志 `logs/<name>-fetch.log`，stdout 只打一行结论（成功/失败/耗时/commit 数）。
- 进度：长任务用 `--verbose` 时把 git-svn 输出实时转发；默认写日志、结束时打印末 20 行。

### 40-verify（只读）

逐项断言，任一失败则该项目 `verify_status=fail`：

1. 是 git 仓库，且有 `svn-remote.svn.*` 配置。
2. `git rev-list --count HEAD` > 0。
3. `git status --porcelain` 为空。
4. `HEAD`、`master`、`refs/remotes/git-svn` 指向同一 commit（或 master 是 git-svn 的后代，FF 可解）。
5. 末提交 body 含 `git-svn-id: <url>@<rev>`，且 URL 与 state 的 `svn_url` 一致；从首/末提交各解析出一个 revision，与计划对比：
   - `fetched_start_rev`（首提交）应 == `start_rev`；不等 → warn（可能是复用了旧仓库，`--force-reclone` 可重建）。
   - `fetched_end_rev`（末提交）< `end_rev` → warn「还有变更未拉取，建议重跑 fetch」；> `end_rev` → warn「计划落后于 SVN，属正常，可 `--refresh-plan` 重新规划」。
   - `fetched_end_rev` < `start_rev` → fail（区间错乱）。
   - **不使用 `repo_head_rev` 做上界**：计划可能被缓存或 SVN 已前进，拿快照当上界会产生假失败。
6. `VERIFY_FSCK=true` 时 `git fsck --no-progress` 通过。
7. 写 state：`commits`、`head_sha`、`last_commit_rev`、`verify_status`。

commit 数明显少于 `svn_changes`（比如 < 50%）→ 记 warn 并在报告里高亮（可能是 revision 区间算错或大量纯目录变更），不直接判 fail。

### 50-push

**人工前置条件（check 会提前验证，避免跑完几小时才发现）**

- `GITLAB_GROUP`（可多级）**已存在**，本脚本不创建分组：建组涉及权限模型和 `parent_id`，属于运维决策，不该由迁移脚本顺手做。
  有 token 时 check 用 `GET /groups/<urlencode(group)>` 验证，404 直接 fail 并给出建组指引；无 token 时跳过该检查。
- token 所属用户在目标分组内至少 **Developer**（需有「创建项目」权限），推荐 Maintainer。空仓库首次 push 新建 `master` 不受默认分支保护限制；保护规则只在分支已存在后生效。
- 若 `MAIN_BRANCH` 不是 `master`：clone 后执行一次 `git branch -m master "$MAIN_BRANCH"`（幂等：`master` 已不存在则跳过），后续 push 用该分支名。

步骤：

1. 若 `GITLAB_CREATE_PROJECT=true` 且有 `GITLAB_TOKEN`：
   - `GET /groups/<urlencode(GITLAB_GROUP)>` 取 `namespace_id`（一次运行缓存；404 → check 已拦下，此处报配置错）。
   - `GET /projects/<urlencode(group/name)>` → 已存在则复用；404 则 `POST /projects`
     `{name, path, namespace_id, visibility, initialize_with_readme:false}`。
   - 用返回的 `http_url_to_repo` / `ssh_url_to_repo` / `web_url` 作为权威 URL 写入 state（不自己拼，避免 GitLab 规范化 path 导致 URL 不一致）。
   - 无 token 时跳过建仓，URL 用模板推导；推送报 404/权限错时明确提示「仓库不存在或无权访问」。
   - 建仓串行执行（不在 `xargs -P` 里跑），避免 GitLab 限流与同名竞争。
2. `git remote remove origin 2>/dev/null || true` → `git remote add origin <url>`（幂等）。
3. 推送：`git push -u origin "$MAIN_BRANCH"`。
   - https + `GITLAB_TOKEN` 时通过一次性 credential helper 传密码：
     `git -c credential.helper='!f() { echo username=oauth2; echo password=$GITLAB_TOKEN; }; f' push …`
     —— token 不落 `.git/config`（仓库在 `WORK_DIR` 下，也不进版本库），日志与报告里统一脱敏成 `***`。
   - https 但 `GITLAB_TOKEN` 为空 → 提示「https 推送需要 token（write_repository），或改 `GITLAB_PUSH_PROTOCOL=ssh`」。
   - 失败输出含 `413`/`RPC failed` 且 `PUSH_413_FALLBACK_SSH=true`：改用 ssh URL 重推一次，并在 state 记 `push_transport=ssh-fallback`。
   - 非快进拒绝：`PUSH_FORCE=false` 时不强推，报错并提示 `PUSH_FORCE=true`。
4. 推送后校验：`git rev-parse origin/$MAIN_BRANCH` == `git rev-parse HEAD`；有 token 时再查 API 的分支 head 做交叉验证。
5. 写 state：`push_status`、`pushed_sha`、`gitlab_url`、`push_transport`、耗时。

### 90-report

汇总 `state/*.meta` → `reports/report-<ts>.csv` 与 `.md`：

```
project,svn_url,start_rev,end_rev,svn_changes,commits,fetch,verify,push,gitlab_url,duration_s,error
```

Markdown 版按状态分组（已推送 / 仅拉取 / 失败），失败项附日志路径。

### status / all / clean

- `status`：只读 state 打表格，不发网络请求。
- `all`：`check → authors(仅当配置了 AUTHORS_FILE) → fetch → verify → push → report`。
  任一项目在某步失败则不进入其后续步骤，其余项目继续；`--fail-fast` 可改为立即中止。
  最终退出码：全部成功 0，否则 1。
- `clean`：删除单个项目的 `projects/<name>`（必须带 `--project` 且 `--yes`），用于重来；state 保留为 `clean`。

### CLI

```
svn2git <command> [options]

commands: check | authors | fetch | verify | push | report | all | status | clean

  -p, --project NAME    只处理该清单里的某个项目（可重复）
  -f, --from NAME       从清单中该项目的下一个开始
      --refresh-plan    强制重新探测 revision 区间（默认复用已有计划）
      --force-reclone   删除本地仓库重新 clone（需 --yes）
      --yes             跳过危险操作确认
      --fail-fast       一个项目失败即中止
  -j, --jobs N          覆盖 JOBS
      --dry-run         只打印将要执行的命令
  -e, --env FILE        指定配置文件
  -v, --verbose         实时输出子命令日志
  -h, --help
```

## 10. 状态与断点续跑模型

`state/<name>.meta` 是唯一的进度真相，一行一个键：

```
name=pcs
svn_url=https://svn.androidsec.com/netqin/USD/pcs/trunk/pcs
plan_status=ok
plan_at=2026-12-13T16:55:02+08:00
start_rev=20123
end_rev=30122          # 该 trunk 路径末次变更的 revision（按路径，不是仓库 HEAD）
repo_head_rev=30500    # check 时仓库全局 HEAD，仅快照
svn_changes=4821
authors=zhangsan,lisi
fetch_status=ok
fetched_start_rev=20123
fetched_end_rev=30122
commits=4790
last_commit_rev=30122
head_sha=abc123…
verify_status=ok
push_status=ok
pushed_sha=abc123…
gitlab_url=https://gitlab.example.com/android/migration/pcs
updated_at=2026-12-13T17:02:11+08:00
log=logs/pcs-fetch.log
error=
```

写入方式：先写 `state/<name>.meta.tmp` 再 `mv`，避免并发读到半个文件。
键覆盖规则：只更新本次步骤负责的键，其它键原样保留（先读再写）。

## 11. 并发与可移植性

- 代码必须在 **bash 3.2** 下跑（macOS 默认）：不用关联数组、`mapfile`、`wait -n`、`${v,,}`；用 `tr`/`awk`/`cut` 代替。
- 并发只用于 `check` / `fetch` / `verify`，通过 `xargs -P "$JOBS"` 起子进程；子进程入口是 `svn2git __worker <step> <name>`（隐藏命令）。
- `push` 与 `report` 串行：避免 GitLab 限流与报告读半成品。
- 凭证预热在 `check` 里**串行**完成（一次运行只做一次，含 `svn info` 探测），预热成功后才允许 `JOBS>1`。
- 若 `SVN_NO_AUTH_CACHE=true` 或缺少 tty 且未预热，强制 `JOBS=1`（多进程同时弹密码会互相踩）。
- 项目级锁 `$WORK_DIR/.locks/<name>.lock`（`mkdir` 原子性），拿不到锁就跳过并提示，防两个终端同时跑。

## 12. 已知限制与风险

| 项 | 说明 / 应对 |
|---|---|
| `svn:externals` | git-svn 完全忽略，且不会报错。属于已知缺口，报告中统一提示「请人工检查 externals」。 |
| 大量 merge 历史 | git-svn 逐 revision 线性化，merge 结构会扁平化（用户已接受，只迁 trunk）。 |
| 大仓库耗时 | `--log-window-size` 可调；clone 中断靠 `git svn fetch` 续；建议先单项目 `--project` 试跑。 |
| 作者未映射 | 不配 `authors-file` 时 git-svn 用 SVN 用户名直接当作者名（无邮箱）。配了就必须齐全，故有 `AUTHOR_CHECK`。 |
| 截断历史 | `limit` 模式下首个 commit 是区间起点，不是项目起点。plan.tsv / state 里留 `start_rev` 可追溯。 |
| 仓库已存在 | `push` 非快进会失败；`PUSH_FORCE=true` 才强推。 |
| 空仓库/空 trunk | `svn log` 为空 → 判 fail 并给出原因，不生成空仓库。 |
| GitLab 分组不存在 | 不自动建组；check 有 token 时提前 fail 并给建组指引。无 token 时只能等 push 报错。 |
| GitLab API 路径 | e2e 不覆盖真 API（无 token 可用），只覆盖本地裸库推送；建仓逻辑靠 `tests/gitlab-smoke.sh` 人工跑一次真机验证。 |

## 13. 验收与自测

`tests/fixture-svn.sh` 用 `svnadmin create` + `file://` 造一个仓库：两个子项目，各 3–6 次提交，
其中项目 B 的 revision 与项目 A 交错，用来验证「按路径算区间」确实拿到本项目自己的 revision。

`tests/e2e.sh` 断言：
1. `limit=3` 时项目 A 的 `start_rev` 落在它自己最后 3 次变更里，`commit 数 == 3`。
2. 项目 A 的 `end_rev` 等于 A/trunk 的 `last-changed-revision`，且**不等于**当时的仓库 HEAD（造数时让 B 在 A 之后提交）——这条直接锁死 Builder Check 发现的语义 bug。
3. `mode=all` 时拿到全部提交。
4. 再追加一次 SVN 提交后重跑 `fetch`，commit 变成 4（续拉生效，不是重头 clone）。
5. 中断场景：删掉 `projects/<name>/.git/HEAD` 后重跑 `fetch` 不报错（unborn HEAD 上的 ff merge 成立）。
6. `verify` 全部通过；末提交含正确 `git-svn-id`。
7. `push` 到本地裸库（`GITLAB_HTTPS_URL_TEMPLATE="file://…/{group}/{name}.git"`），远端 commit 与本地一致。
8. `--project` 只处理一个项目；`--dry-run` 不产生任何写入。
9. 认证组合校验：`SVN_PASSWORD` 非空 + `SVN_NO_AUTH_CACHE=true` 时 check 立即失败并给出提示（fixture 用 `file://`，不会真的连服务器）。
10. 计划复用：连跑两次 `check`，第二次 `plan_at` 不变（走缓存、不发 `svn log`）；加 `--refresh-plan` 后 `plan_at` 更新。`start_rev` 在 `fetch` 前后保持不变。

`tests/gitlab-smoke.sh`（人工，需真 token）：建仓 → push → 校验 API 分支 head，并清理测试仓库。
不进入 `e2e.sh`，因为不能把 token 放进仓库或 CI。

## 14. 留给实现者决定的部分

- 日志格式、颜色、表格对齐等呈现细节。
- `lib/` 内部函数拆分粒度（是否把 `for_each_project` 再拆成 runner）。
- `state` 键的最终命名（只要覆盖 9x 步骤用到的字段）。
- 报告是否需要额外 JSON 输出（用于后续喂给别的系统）。
- `--from` 的确切语义细节（包含还是不包含指定项目）——建议不包含，并在 `--help` 里写明。

## 15. 实现顺序（供计划阶段参考）

1. `lib/common.sh` + `svn2git` 骨架 + `.env.example` + `.gitignore` + `projects.list` 模板。
2. `10-check.sh`（含 revision 区间计算）与 `tests/fixture-svn.sh` 一起做，先能跑通 fixture。
3. `30-fetch.sh`（clone/fetch 两条路径）+ 续拉用例。
4. `40-verify.sh`。
5. `50-push.sh`（先用本地裸库，再加 GitLab API 建仓）。
6. `90-report.sh`、`status`、`clean`。
7. `tests/e2e.sh` 串起来；用清单里最小的一个项目真实试跑一次。
