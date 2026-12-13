# SVN → GitLab 批量迁移脚本 实现计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 用一套可单步重跑、可续拉的 bash 脚本，把清单里的 SVN trunk 历史批量迁到固定 GitLab 分组下。

**Architecture:** `svn2git <step>` 是唯一入口，把工作切成 check（规划）→ authors（可选映射）→ fetch（clone/续拉）→ verify → push → report 六步。步骤之间不共享内存，只通过 `$WORK_DIR/state/<name>.meta` 与磁盘上的 git 仓库通信，因此任一步都能单独、重复执行。

**Tech Stack:** bash（兼容 macOS 自带 3.2）、git 2.56 / git-svn、svn 1.15、curl；测试只用 bash + 本地 `svnadmin` fixture，GitLab API 用 python3 写的 mock server（仅测试）。

**Spec:** `docs/superpowers/specs/2026-12-13-svn-to-gitlab-design.md`

## Global Constraints

- **bash 3.2 兼容**：禁用 `mapfile`/`readarray`、`wait -n`、关联数组（`declare -A`）、`${var^^}`/`${var,,}`、`&>`、`coproc`。索引数组、`[[ ]]`、`local` 可用。
- 入口脚本用 `set -u`；`lib/*.sh` 被 source，**禁止**在其中写 `set -e`（会让预期的非零返回直接退出）。错误路径一律显式 `|| die "..."`。
- 外部依赖只允许：`git`、`git-svn`、`svn`、`curl`、`awk`、`sed`、`grep`、`tr`、`mktemp`、`date`、`python3`（仅测试）、`svnadmin`（仅 fixture）。
- 敏感值（`SVN_PASSWORD`、`GITLAB_TOKEN`）**不得**出现在日志、报告、git remote URL、`.git/config` 中；所有输出经 `redact`。
- 状态写入必须原子：先写 `<file>.tmp` 再 `mv`。
- 所有产物路径由 `WORK_DIR` 派生，脚本目录本身只放代码与模板。
- 仓库根只提交 `.env.example`，永不提交 `.env`、`work/`。
- 每个任务结束必须 `git commit`，commit message 用 `feat:` / `test:` / `chore:` 前缀。

## Review Focus

实现者注意：以下输入/场景最可能在真实清单上咬人，每个都在对应任务里有断言。

1. **SVN 是共享仓库、项目是子目录**：`start_rev`/`end_rev` 必须按路径算（`svn log`、`last-changed-revision`），不能用仓库 HEAD。错用会让每个项目都少拉历史或 verify 假失败。
2. **路径变更数少于 limit**：`svn log -l N` 返回条数 < N 时必须退化为「不加 `-r` 的全量 clone」，否则 `-r r1:HEAD` 在路径尚不存在的 revision 上直接报错。
3. **重跑 fetch 时 SVN 又前进了**：只能 `git svn fetch` + `merge --ff-only`，绝不能重新 clone 或 rebase 掉已有历史。
4. **无 tty 环境（nohup/cron/xargs）**：任何会弹密码提示的命令都要 `</dev/null`，必须快速失败而不是永久挂住整批任务。
5. **项目名与 GitLab path 的大小写/分隔符**：`BillingService_A_CNS` 这类名字要同时安全用作目录名、`{name}` 模板变量与 API 里的 URL 编码路径。

## File Structure

| 文件 | 职责 |
|---|---|
| `svn2git` | 唯一入口：参数解析、命令分派、`__worker` 隐藏入口 |
| `lib/common.sh` | 配置加载、日志、清单解析、state 读写、项目遍历/锁、脱敏 |
| `lib/svn.sh` | svn 探测（区间/作者/布局）、凭证预热与认证组合校验 |
| `lib/git.sh` | clone/fetch/ff-merge/计数/`git-svn-id` 解析/remote/推送 |
| `lib/gitlab.sh` | REST API、分组校验、建仓、URL 模板展开 |
| `steps/10-check.sh` | 规划：写 plan 字段、`plan.tsv`、计划缓存 |
| `steps/20-authors.sh` | 生成/增量维护 `authors.txt` |
| `steps/30-fetch.sh` | clone 或续拉，回写实际导入的首末 revision |
| `steps/40-verify.sh` | 仓库健康与区间断言 |
| `steps/50-push.sh` | 建仓（可选）+ 推送 + 413 回退 + 推送后校验 |
| `steps/90-report.sh` | 汇总 state → CSV/Markdown |
| `tests/helpers.sh` | 极简断言库 |
| `tests/run-tests.sh` | 顺序跑 `tests/unit/test-*.sh`，汇总 |
| `tests/fixture-svn.sh` | 本地造 SVN 仓库（projA/projB，revision 交错） |
| `tests/mock-gitlab.py` | 仅测试用的 GitLab API mock |
| `tests/e2e.sh` | 端到端串跑 |
| `projects.list` / `.env.example` / `.gitignore` / `README.md` | 模板与说明 |

实现顺序即任务顺序，每个任务结束时测试全绿且已提交。

---

### Task 1: 仓库骨架、配置与清单解析

**Files:**
- Create: `.gitignore`, `.env.example`, `projects.list`, `svn2git`, `lib/common.sh`, `tests/helpers.sh`, `tests/run-tests.sh`, `tests/unit/test-config.sh`, `tests/unit/test-projects.sh`

**Interfaces:**
- Produces: `log_info/log_warn/log_error MSG`、`die MSG`、`load_env FILE`、`cfg KEY DEFAULT`、`paths_init`、`parse_projects FILE`、`validate_projects FILE`、`lookup_url NAME`
- Produces: `tests/helpers.sh` 的 `assert_eq EXPECTED ACTUAL MSG`、`assert_contains HAYSTACK NEEDLE MSG`、`fail MSG`、`t_run FILE`

- [ ] **Step 1: 初始化 git 仓库并写忽略规则**

`git init -b main`；`.gitignore` 内容必须包含 `.env`、`work/`、`*.tmp`、`.DS_Store`；先提交现有 `docs/`。

- [ ] **Step 2: 写 `.env.example`**

按 spec §7 与 §7.1 的全部键逐字落地（`WORK_DIR`、`SVN_USERNAME`、`SVN_PASSWORD`、`SVN_NO_AUTH_CACHE`、`SVN_CONFIG_DIR`、`SVN_REVISION_MODE`、`SVN_REVISION_LIMIT`、`SVN_LOG_WINDOW_SIZE`、`PLAN_SAVE_REV_LIST`、`AUTHORS_FILE`、`AUTHOR_CHECK`、`CHECK_ALLOW_NON_TRUNK`、`GITLAB_BASE_URL`、`GITLAB_GROUP`、`GITLAB_TOKEN`、`GITLAB_CREATE_PROJECT`、`GITLAB_VISIBILITY`、`GITLAB_PUSH_PROTOCOL`、`GITLAB_HTTPS_URL_TEMPLATE`、`GITLAB_SSH_URL_TEMPLATE`、`PUSH_FORCE`、`PUSH_413_FALLBACK_SSH`、`MAIN_BRANCH`、`JOBS`、`SVN_QUERY_TIMEOUT`、`VERIFY_FSCK`、`PROJECTS_FILE`）。注释里写明「值为空表示 xxx」与「只提交本文件」。

- [ ] **Step 3: 写 `projects.list` 模板**

用户给的三个样例原样写入，行尾不留空格：
```
pcs                                      https://svn.androidsec.com/netqin/USD/pcs/trunk/pcs
BillingService_A_CNS                     https://svn.androidsec.com/netqin/BillingService/BillingService/trunk/BillingService_A_CNS
vault-help-cms                           https://svn.androidsec.com/netqin/AppServer2/ContentServer/CS_VT/trunk/BOSS_CS_VAULT_SUPPORT/vault-help-cms
```

- [ ] **Step 4: 写失败测试 `tests/unit/test-config.sh`**

1. 不加载 `.env` 时 `cfg SVN_REVISION_LIMIT 10000` == `10000`（内置默认）。
2. 写 `.env` 含 `SVN_REVISION_LIMIT="20"` 后 `load_env` → `cfg` 返回 `20`。
3. 同键再以环境变量 `SVN_REVISION_LIMIT=5` 传入（`load_env` 之后 export）→ `cfg` 返回 `5`（环境变量优先）。
4. `paths_init` 后 `$WORK_DIR`、`$STATE_DIR` 都是绝对路径，且 `$STATE_DIR` 以 `state` 结尾。

- [ ] **Step 5: 写失败测试 `tests/unit/test-projects.sh`**

断言以下行为（用 `mktemp -d` 造文件）：
1. `printf 'pcs\thttps://h/trunk/pcs\r\n# c\n\n  Billing  https://h/b/trunk/B  \n' > list` → `parse_projects list` 输出恰好两行，第二行以 `Billing<TAB>https://h/b/trunk/B` 结尾（CR 与首尾空格被清掉）。
2. 注释行与空行不产生输出。
3. 名字含空格（`my project  https://…`）→ `validate_projects` 退出码非 0 且 stderr 含 `非法项目名`。
4. 只给一列（`pcs`）→ 退出码非 0 且含 `列数不足`。
5. 重复名字 → 退出码非 0 且含 `重复项目名`。
6. `ftp://…` → 退出码非 0 且含 `不支持的协议`。
7. `lookup_url pcs` 输出该 URL；`lookup_url nope` 退出码非 0。

- [ ] **Step 6: 跑测试确认失败**

Run: `bash tests/run-tests.sh`
Expected: FAIL，`parse_projects: command not found`。

- [ ] **Step 7: 实现 `lib/common.sh` 的解析与配置部分**

签名固定：
```bash
log_info MSG;  log_warn MSG;  log_error MSG     # 都写 stderr，格式 "[level] msg"
die MSG                                          # log_error 后 exit 1
load_env FILE                                    # set -a; . FILE; set +a
cfg KEY DEFAULT                                  # printf '%s' "${KEY:-DEFAULT}"（间接展开用 eval）
paths_init                                       # 设 WORK_DIR(绝对化)、PROJECTS_DIR、STATE_DIR、LOG_DIR、REPORT_DIR、PLAN_DIR、LOCK_DIR
parse_projects FILE                              # stdout: "name<TAB>url"
validate_projects FILE                           # 只做校验，失败 exit 1
lookup_url NAME                                  # stdout url；找不到 exit 1
```
实现要点：逐行 `tr -d '\r'` → 去掉行首尾空白 → 跳过空行/`^#` → `awk` 取第一列与最后一列；名字校验 `^[A-Za-z0-9._-]+$`，URL 校验 `^(https?|svn|file)://`；`validate_projects` 内部用临时文件做重复检测（避免关联数组）。`cfg` 用 `eval "printf '%s' \"\${$1:-\$2}\""`。

- [ ] **Step 8: 写 `svn2git` 入口（仅 `--help` 与命令白名单）**

用法文本列出 spec §9 的全部命令与参数；未知命令打印用法并 exit 2；`-e/--env` 指定 env 文件（默认脚本目录下 `.env`），加载后调用 `paths_init`。此时命令分派只到 `usage` 占位即可，后续任务逐个接上。

- [ ] **Step 9: 跑测试确认通过**

Run: `bash tests/run-tests.sh`
Expected: `test-projects.sh PASS`，`test-config.sh PASS`（默认值、`.env` 覆盖、环境变量优先三级）。

- [ ] **Step 10: 提交**

```bash
git add .gitignore .env.example projects.list svn2git lib/common.sh tests
git commit -m "feat: scaffold entry, config and project list parsing"
```

---

### Task 2: state 存储、项目选择与并发骨架

**Files:**
- Modify: `lib/common.sh`（追加 state/遍历/脱敏）
- Modify: `svn2git`（命令 → 步骤文件分派 + `__worker`）
- Create: `tests/unit/test-state.sh`, `tests/unit/test-select.sh`

**Interfaces:**
- Consumes: Task 1 的 `parse_projects`、`paths_init`、`log_*`
- Produces: `state_get NAME KEY`、`state_set NAME KEY VALUE`、`state_file NAME`、`now_iso`、`project_log NAME STEP`、`lock_project NAME`、`unlock_project NAME`、`select_projects`、`run_one CMD NAME`、`run_step CMD`、`redact`
- 约定：`run_one` 设置全局 `PROJECT`、`SVN_URL`，调用当前步骤文件的 `step_one`；`run_step` 读全局 `PROJECTS_FILTER`（空格分隔）、`FROM_PROJECT`、`JOBS`、`PARALLEL_STEPS="check fetch verify"`

- [ ] **Step 1: 写失败测试 `tests/unit/test-state.sh`**

1. `state_set pcs start_rev 20123` 后 `state_get pcs start_rev` == `20123`。
2. 再 `state_set pcs end_rev 30122` 后两个键都在，且 `start_rev` 仍是 `20123`。
3. 同键更新（`state_set pcs start_rev 1`）不产生重复行（`grep -c '^start_rev=' file` == 1）。
4. 值含空格与 `=`（`state_set pcs error "a b=c"`）能原样读回。
5. 写入后目录里没有 `*.tmp` 残留。
6. `redact` 从 stdin 读取 `--password secret123` 与 `token=glpat-abc`（测试中把 `SVN_PASSWORD=secret123 GITLAB_TOKEN=glpat-abc` 导出），输出中不含这两个字面量且含 `***`。

- [ ] **Step 2: 写失败测试 `tests/unit/test-select.sh`**

用 `A B C` 三项目清单：
1. `PROJECTS_FILTER="B"` → `select_projects` 只输出 `B`。
2. `PROJECTS_FILTER="A C"` → 输出顺序保持清单顺序 `A`、`C`。
3. `FROM_PROJECT="B"` → 输出 `C`（不含 B）。
4. 两者同时设置 → 先按 filter 再按 from。
5. `lock_project A` 第二次调用退出码非 0；`unlock_project A` 后可再次加锁。
6. 测试内新建 `steps/99-demo.sh`（`step_one { return 3; }`），跑 `run_one demo A` → `state_get A demo_status` == `fail`，`demo_error` 非空；`run_step demo` 仍返回 0 但 `STEP_FAILED == 1`。
7. `--dry-run` 下 `run_step` 只打印 `WOULD RUN` 行，不创建 `state/`、`logs/` 下任何文件。
8. `--verbose` 下 `run_one` 把子命令输出同时写日志与 stderr（用 demo step 打印一行验证）。

- [ ] **Step 3: 跑测试确认失败**

Run: `bash tests/run-tests.sh`
Expected: 两个文件 FAIL。

- [ ] **Step 4: 实现 state 与遍历**

```bash
state_file NAME          # echo "$STATE_DIR/$NAME.meta"
state_get NAME KEY       # sed -n "s/^KEY=//p"，多行取最后一行
state_set NAME KEY VALUE # 读入 → 过滤掉 ^KEY= → 追加 KEY=VALUE → 写 .tmp → mv
now_iso                  # date +%Y-%m-%dT%H:%M:%S%z
project_log NAME STEP    # echo "$LOG_DIR/$NAME-$STEP.log"
lock_project NAME        # mkdir "$LOCK_DIR/$NAME.lock" || return 1
unlock_project NAME      # rmdir
select_projects          # 见下
run_one CMD NAME         # 加锁 → 设 PROJECT/SVN_URL → step_one → 写 ${CMD}_status/error → 解锁
run_step CMD             # 生成名字列表；若 CMD 在 PARALLEL_STEPS 且 JOBS>1 → xargs -P；否则顺序调用 run_one
```
`run_step` 用 `set +e` 包住单个项目调用；每个项目在子 shell 里跑，失败只记 `STEP_FAILED=$((STEP_FAILED+1))`，最后把计数写到 `<WORK_DIR>/state/.last_run` 供入口决定退出码。`DRY_RUN=1` 时 `run_one` 只打印 `WOULD RUN <cmd> <name>` 并返回 0，不碰磁盘；`VERBOSE=1` 时子命令输出用 `tee` 同时进日志和 stderr。

`redact` 实现：读取 stdin，把非空的 `$SVN_PASSWORD`、`$GITLAB_TOKEN` 字面量替换为 `***`，并把 `glpat-[A-Za-z0-9_-]+` 一律替换为 `***`。

- [ ] **Step 5: 在 `svn2git` 接入分派、`__worker`、`--dry-run` 与 `--verbose`**

`__worker CMD NAME` = `source steps/<file>; run_one "$CMD" "$NAME"`。命令到文件映射写在 `case` 里：`check→10-check.sh`、`authors→20-authors.sh`、`fetch→30-fetch.sh`、`verify→40-verify.sh`、`push→50-push.sh`、`report→90-report.sh`。`--dry-run` / `--verbose` 解析成全局 `DRY_RUN` / `VERBOSE` 后 export 给 `xargs` 子进程。

- [ ] **Step 6: 跑测试确认通过**

Run: `bash tests/run-tests.sh`
Expected: 全 PASS。

- [ ] **Step 7: 提交**

```bash
git add lib/common.sh svn2git tests
git commit -m "feat: state store, project selection and parallel runner"
```

---

### Task 3: SVN 探测与本地 fixture

**Files:**
- Create: `lib/svn.sh`, `tests/fixture-svn.sh`, `tests/unit/test-svn-probe.sh`

**Interfaces:**
- Produces: `svn_opts_init`（设置索引数组 `SVN_OPTS`）、`svn_repo_head URL`、`svn_last_changed URL`、`svn_probe URL LIMIT`（设置 `PROBE_START_REV`/`PROBE_END_REV`/`PROBE_COUNT`/`PROBE_AUTHORS`/`PROBE_DEGRADED`）、`svn_looks_like_layout_root URL`、`svn_prime_credentials URL`、`svn_auth_validate`
- Produces: `tests/fixture-svn.sh DEST` → 打印仓库根 URL；固定事实：`projA/trunk` 最后变更 `r6`、`projB/trunk` 最后变更 `r10`、仓库 HEAD `r10`

- [ ] **Step 1: 写 `tests/fixture-svn.sh`**

`svnadmin create "$DEST/repo"`，`svn co -q file://...`，提交序列固定为：A 建目录(r1)→A 5 次修改(r2..r6)→B 建目录+2 次修改(r7..r10)。所有提交用 `--username tester`。脚本末尾 `echo "file://$DEST/repo"`。

- [ ] **Step 2: 写失败测试 `tests/unit/test-svn-probe.sh`**

基于 fixture：
1. `svn_repo_head <repo>` == `10`。
2. `svn_last_changed <repo>/projA/trunk` == `6`（**不等于** 10）。
3. `svn_probe <repo>/projA/trunk 3` → `PROBE_START_REV=4`、`PROBE_COUNT=3`、`PROBE_DEGRADED=0`、`PROBE_AUTHORS=tester`。
4. `svn_probe <repo>/projA/trunk 100` → `PROBE_START_REV=1`、`PROBE_COUNT=6`、`PROBE_DEGRADED=1`。
5. `svn_probe <repo>/projB/trunk 3` → `PROBE_START_REV=8`、`PROBE_COUNT=3`。
6. `svn_looks_like_layout_root <repo>` 退出 0；`svn_looks_like_layout_root <repo>/projA/trunk` 退出 1。
7. `svn_probe` 对不存在的 URL 退出码非 0，且 stderr 含 `svn`。
8. `( unset SVN_PASSWORD; svn_auth_validate </dev/null )` 退出码非 0，stderr 含 `无 tty`（用 `setsid` 或直接重定向模拟，绝不真的阻塞）。
9. `SVN_NO_AUTH_CACHE=true SVN_PASSWORD=x svn_auth_validate` 退出码非 0，stderr 含 `互斥`。

- [ ] **Step 3: 跑测试确认失败**

Run: `bash tests/run-tests.sh`
Expected: `test-svn-probe.sh FAIL`。

- [ ] **Step 4: 实现 `lib/svn.sh`**

```bash
svn_opts_init            # SVN_OPTS=(--non-interactive --username "$SVN_USERNAME")；SVN_CONFIG_DIR 非空时追加 --config-dir
svn_repo_head URL        # svn info --show-item revision
svn_last_changed URL     # svn info --show-item last-changed-revision
svn_probe URL LIMIT      # svn log -l LIMIT -q --xml；用 awk 取无重复 revision 列表与 author 集合
svn_looks_like_layout_root URL  # svn ls URL | grep -qxE 'trunk/|branches/|tags/'
```
短查询统一 `</dev/null`，避免密码提示永久阻塞；`SVN_QUERY_TIMEOUT` 只在系统存在 `timeout` 或 `gtimeout` 时生效（macOS 默认没装，此时跳过超时，只靠 `</dev/null` 快速失败）。`svn_probe` 解析 XML 时不要依赖固定行序：所有 revision 取最小值作 `PROBE_START_REV`，取最大值作 `PROBE_END_REV`，`PROBE_COUNT` 为 revision 去重后条数。

- [ ] **Step 5: 实现认证组合校验（在 `lib/svn.sh`，由 Task 4 的 check 调用）**

`svn_auth_validate` 规则：`SVN_NO_AUTH_CACHE=true` 且 `SVN_PASSWORD` 非空 → `die "SVN_NO_AUTH_CACHE=true 与 SVN_PASSWORD 互斥：git-svn 无 --password 参数，请改用缓存模式"`；密码非空且非交互可写缓存 → 允许，并在 `svn_prime_credentials` 里 `echo "$SVN_PASSWORD" | svn info --non-interactive --username "$SVN_USERNAME" --password-from-stdin "${SVN_OPTS[@]}" "$URL"`；无密码且 `[ ! -t 0 ]` → `die "无 tty 且未提供 SVN_PASSWORD，凭证预热无法交互"`。

- [ ] **Step 6: 跑测试确认通过**

Run: `bash tests/run-tests.sh`
Expected: 全 PASS。

- [ ] **Step 7: 提交**

```bash
git add lib/svn.sh tests
git commit -m "feat: svn probing with per-path revision ranges and fixture"
```

---

### Task 4: `check` —— 规划与计划缓存

**Files:**
- Create: `steps/10-check.sh`, `tests/unit/test-check.sh`
- Modify: `svn2git`（接上 `check`）, `lib/common.sh`（追加 `author_names_in_file FILE`，输出 `^<name> =` 的 name 列表）

**Interfaces:**
- Consumes: `svn_probe`、`svn_repo_head`、`svn_last_changed`、`svn_looks_like_layout_root`、`svn_auth_validate`、`state_set`、`paths_init`、`author_names_in_file`
- Produces state 键：`plan_status`、`plan_at`、`start_rev`、`end_rev`、`repo_head_rev`、`svn_changes`、`authors`、`rev_mode`、`plan_error`
- Produces 文件：`$WORK_DIR/plan.tsv`（列：`name  start_rev  end_rev  svn_changes`）、可选 `$PLAN_DIR/<name>.revs`

- [ ] **Step 1: 写失败测试 `tests/unit/test-check.sh`**

基于 fixture，用临时 `WORK_DIR` 与 `.env`：
1. `limit=3` 跑 `check --project projA` → `state_get projA start_rev` == `4`、`end_rev` == `6`、`repo_head_rev` == `10`、`svn_changes` == `3`、`plan_status` == `ok`。
2. 同一次运行后 `plan.tsv` 含一行 `projA`。
3. 立刻再跑一次 `check --project projA`，`plan_at` 不变（计划缓存命中）；加 `--refresh-plan` 后 `plan_at` 变化。
4. `SVN_REVISION_MODE=all` → `start_rev` == `1`、`rev_mode` == `all`。
5. `PLAN_SAVE_REV_LIST=true` → 生成 `plan/projA.revs`，行数 == `svn_changes`。
6. `SVN_REVISION_LIMIT=100` → `PROBE_DEGRADED` 生效：state 里 `rev_mode` == `all` 且 `start_rev` == `1`。
7. 用 `https://` 假 URL → `plan_status` == `fail`，`plan_error` 非空，且整批退出码为 1。
8. `SVN_PASSWORD=x SVN_NO_AUTH_CACHE=true` → 立即失败且输出含 `互斥`。
9. 清单里给 `file://<repo>`（布局根）且 `CHECK_ALLOW_NON_TRUNK=false` → `plan_status=fail`，`plan_error` 含 `布局根`；置 true 后 `plan_status=ok`。
10. `AUTHORS_FILE=<只含 other 的文件>` 且 `AUTHOR_CHECK=true` → `plan_status=fail`，`plan_error` 含 `缺少作者` 与 `tester`；文件补上 `tester` 后 `plan_status=ok`；`AUTHOR_CHECK=false` 时即使缺作者也 `ok`。

- [ ] **Step 2: 跑测试确认失败**

Run: `bash tests/run-tests.sh`
Expected: `test-check.sh FAIL`。

- [ ] **Step 3: 实现 `steps/10-check.sh`**

```bash
step_one() {
  # 1) 计划缓存：plan_status=ok 且 svn_url 一致且未 --refresh-plan → 直接 return 0
  # 2) svn_auth_validate（整批只需一次，用全局 AUTH_CHECKED 标记）
  # 3) svn_looks_like_layout_root → 按 CHECK_ALLOW_NON_TRUNK 决定 fail
  # 4) svn_repo_head → repo_head_rev；svn_last_changed → end_rev
  # 5) 按 SVN_REVISION_MODE 调 svn_probe → start_rev/svn_changes/authors/rev_mode
  # 6) 写 state（含 plan_at）；失败写 plan_status=fail 与 plan_error
}
step_main() { run_step check; build_plan_tsv; }
```
磁盘空间检查：`df -Pk "$WORK_DIR" | awk 'NR==2{print $4}'` < 2097152 时 `log_warn`，不阻断。所有 state 写入经 `redact`。
`AUTHOR_CHECK=true` 且 `AUTHORS_FILE` 非空时，用 `author_names_in_file` 取文件里 `^name =` 的名字集合，与本次探测到的作者集合比对（缓存命中时用 state 的 `authors` 字段），缺的写进 `plan_error`（`缺少作者: a,b`）并置 `plan_status=fail`。

- [ ] **Step 4: 跑测试确认通过**

Run: `bash tests/run-tests.sh`
Expected: 全 PASS。

- [ ] **Step 5: 提交**

```bash
git add steps/10-check.sh tests/unit/test-check.sh svn2git
git commit -m "feat: check step computes per-path revision plan with caching"
```

---

### Task 5: `fetch` —— clone / 续拉

**Files:**
- Create: `steps/30-fetch.sh`, `lib/git.sh`, `tests/unit/test-fetch.sh`
- Modify: `svn2git`

**Interfaces:**
- Consumes: `state_get start_rev`、`state_get end_rev`、`SVN_OPTS`
- Produces: `git_is_repo DIR`、`git_svn_url DIR`、`git_clone URL DIR STARTREV AUTHORS LOGWIN`、`git_fetch DIR LOGWIN`、`git_ff_merge DIR`、`git_count DIR`、`git_head_sha DIR`、`git_svn_id_rev TEXT`、`git_first_last_svn_rev DIR`（设置 `GIT_FIRST_REV`/`GIT_LAST_REV`）、`git_worktree_clean DIR`、`git_ensure_remote DIR URL`、`git_push_branch DIR BRANCH`、`git_remote_sha DIR BRANCH`
- Produces state 键：`fetch_status`、`fetch_error`、`fetched_start_rev`、`fetched_end_rev`、`commits`、`fetch_seconds`、`warn`

- [ ] **Step 1: 写失败测试 `tests/unit/test-fetch.sh`**

基于 fixture，`limit=10`（全量）：
1. 首次 `fetch --project projA` → `projects/projA` 是 git 仓库，`commits` == `6`（r1 建目录与文件也算一个提交），`fetched_start_rev` == `1`，`fetched_end_rev` == `6`。
2. 不加任何新提交直接再跑 → 退出码 0，`commits` 仍是 `6`（幂等，不重复建历史）。
3. 向 fixture 的 A 再提交一次后跑 `fetch` → `commits` == `7`，`fetched_end_rev` == `11`（续拉）。
4. 把 `projects/projA` 的 `svn-remote.svn.url` 改成别的值 → `fetch` 失败，`fetch_error` 含 `同名不同源`。
5. 在 `projects/projB` 处放一个普通目录（`mkdir`，非 git）→ `fetch` 失败，`fetch_error` 含 `--force-reclone`。
6. 加 `--force-reclone --yes` → projB 被重建为 git 仓库且 `fetch_status=ok`。
7. `AUTHORS_FILE` 指向一个只含 `tester = Tester <t@x>` 的文件 → clone 成功；文件只含 `other = ...` → `fetch_status=fail` 且 `fetch_error` 含 `Author`。

- [ ] **Step 2: 跑测试确认失败**

Run: `bash tests/run-tests.sh`
Expected: `test-fetch.sh FAIL`。

- [ ] **Step 3: 实现 `lib/git.sh`**

关键实现点（签名已给，行为如下）：
- `git_clone`：`STARTREV` 为空则不加 `-r`；否则 `-r "${STARTREV}:HEAD"`；`AUTHORS` 非空加 `--authors-file`；`LOGWIN` 非空加 `--log-window-size`。命令整体 `>LOG 2>&1 </dev/null`，超时不用（长任务）。
- `git_fetch`：`git svn fetch [--log-window-size]`，随后 `git_ff_merge`；`git_ff_merge` 用 `git merge --ff-only refs/remotes/git-svn`，失败时把 git 输出写进 `FETCH_ERROR`。
- `git_first_last_svn_rev`：`git log --format=%H` 取首/末 SHA → `git_svn_id_rev`（正则 `@\([0-9]\+\)`）。
- `git_push_branch`：`git push -u origin "$BRANCH"`，支持可选的额外 `-c` 参数通过全局 `GIT_PUSH_OPTS` 数组传入。

- [ ] **Step 4: 实现 `steps/30-fetch.sh`**

决策顺序（与 spec §9 表格一致）：目录不存在 → clone；存在且 `git_svn_url` 相等 → fetch；URL 不同 → fail（`同名不同源`）；存在但非 git-svn 仓库 → fail（提示 `--force-reclone`）。`--force-reclone` 时先 `rm -rf` 并记 warn。`MAIN_BRANCH != master` 且 `master` 存在时执行一次 `git branch -m master "$MAIN_BRANCH"`（幂等）。结束记录耗时（用 `date +%s` 前后差）。

- [ ] **Step 5: 跑测试确认通过**

Run: `bash tests/run-tests.sh`
Expected: 全 PASS。

- [ ] **Step 6: 提交**

```bash
git add lib/git.sh steps/30-fetch.sh tests/unit/test-fetch.sh svn2git
git commit -m "feat: fetch step with clone, resume and force-reclone"
```

---

### Task 6: `verify` 与 `status`

**Files:**
- Create: `steps/40-verify.sh`, `tests/unit/test-verify.sh`
- Modify: `svn2git`

**Interfaces:**
- Consumes: `git_*`、`state_get`、`state_set`
- Produces state 键：`verify_status`、`verify_error`、`verify_warn`、`commits`、`head_sha`、`last_commit_rev`
- Produces `status` 命令：只读 state，输出 `项目 / 计划 / 拉取 / 校验 / 推送` 五列表格，不发网络请求

- [ ] **Step 1: 写失败测试 `tests/unit/test-verify.sh`**

1. 正常 clone 后 `verify --project projA` → `verify_status=ok`，`head_sha` 非空，`last_commit_rev` == `fetched_end_rev`。
2. 手工 `git commit --allow-empty -m x` 制造 dirty 之外的偏差：删一个文件不提交 → `git status --porcelain` 非空 → `verify_status=fail`，`verify_error` 含 `工作区不干净`。
3. 手工伪造末提交 body 不含 `git-svn-id`（`git commit --allow-empty -m x`）→ `verify_status=fail`，`verify_error` 含 `git-svn-id`。
4. `state_set projA end_rev 999`（模拟计划过期）→ `verify_status` 仍为 `ok`，`verify_warn` 含 `计划落后`。
5. 对不存在的项目跑 `verify` → 失败且提示先跑 `fetch`。
6. `status` 输出包含项目名与四个步骤状态列，且不访问网络（用不存在的 SVN URL 也不报错）。

- [ ] **Step 2: 跑测试确认失败**

Run: `bash tests/run-tests.sh`
Expected: `test-verify.sh FAIL`。

- [ ] **Step 3: 实现 `steps/40-verify.sh`**

断言顺序：非 git 仓库/无 `svn-remote.svn.*` → fail；`commits` == 0 → fail；工作区不干净 → fail；`HEAD`/`MAIN_BRANCH`/`refs/remotes/git-svn` 一致（或 `git merge-base --is-ancestor` 成立）→ 否则 fail；末提交 `git-svn-id` 的 URL 与 state 的 `svn_url` 不等 → fail；`fetched_start_rev` != `start_rev` → warn；`fetched_end_rev` < `end_rev` → warn「还有变更未拉取」；> `end_rev` → warn「计划落后」；`fetched_end_rev` < `start_rev` → fail。`VERIFY_FSCK=true` 时才跑 `git fsck --no-progress`。

- [ ] **Step 4: 实现 `status`**

直接遍历 `state/*.meta` 用 `state_get` 打印，按 `plan/fetch/verify/push` 四列上色（非 tty 时不上色）。不 source 步骤文件、不调 `svn`。

- [ ] **Step 5: 跑测试确认通过**

Run: `bash tests/run-tests.sh`
Expected: 全 PASS。

- [ ] **Step 6: 提交**

```bash
git add steps/40-verify.sh tests/unit/test-verify.sh svn2git
git commit -m "feat: verify step and status command"
```

---

### Task 7: `authors` —— 可选的作者映射

**Files:**
- Create: `steps/20-authors.sh`, `tests/unit/test-authors.sh`
- Modify: `svn2git`

**Interfaces:**
- Consumes: `state_get authors`（Task 4 写入的逗号分隔集合）
- Produces: `$WORK_DIR/authors.txt`（默认路径），行为契约：只追加缺失作者，不覆盖已有行；`AUTHORS_FILE` 为空时打印提示并跳过

- [ ] **Step 1: 写失败测试 `tests/unit/test-authors.sh`**

1. 两个项目 state 里 `authors=tester,other` 与 `authors=other` → 生成的 `authors.txt` 恰好两行（`tester`、`other`，顺序不限），格式 `name = name <name@example.com>`。
2. 先手写一行 `tester = Tester <t@corp>` 再跑 → 该行原样保留，只追加 `other`。
3. `AUTHORS_FILE` 为空 → 退出码 0，输出含 `跳过`，不创建文件。
4. `AUTHORS_FILE` 指向已存在文件 → 写入该文件而非默认路径。

- [ ] **Step 2: 跑测试确认失败**

Run: `bash tests/run-tests.sh`
Expected: `test-authors.sh FAIL`。

- [ ] **Step 3: 实现 `steps/20-authors.sh`**

`step_one` 只做收集（把本项目 authors 追加到 `$WORK_DIR/.authors.raw`）；`step_main` 在遍历后统一去重（`sort -u`）、过滤已存在于目标文件的名字（`sed -n 's/^\([^ ]\+\) =.*/\1/p'`）、追加 `name = name <name@example.com>`。不加 `_` 前缀之类的命名变换，保持 SVN 用户名原样，由人工改。

- [ ] **Step 4: 跑测试确认通过**

Run: `bash tests/run-tests.sh`
Expected: 全 PASS。

- [ ] **Step 5: 提交**

```bash
git add steps/20-authors.sh tests/unit/test-authors.sh svn2git
git commit -m "feat: authors step generates incremental svn author mapping"
```

---

### Task 8: `push` —— 本地/任意远端（不含 GitLab API）

**Files:**
- Create: `steps/50-push.sh`, `lib/gitlab.sh`（本任务只放 URL 模板与 413 判定）, `tests/unit/test-push.sh`
- Modify: `svn2git`

**Interfaces:**
- Consumes: `git_ensure_remote`、`git_push_branch`、`git_remote_sha`、`git_head_sha`、`state_get`
- Produces: `gitlab_url_https NAME`、`gitlab_url_ssh NAME`（模板展开：`{base} {group} {name} {host}`）、`push_url_for NAME`（按 `GITLAB_PUSH_PROTOCOL` 返回其一）、`push_error_is_413 OUTPUT`（命中 `413|RPC failed` 返回 0）
- Produces state 键：`push_status`、`push_error`、`pushed_sha`、`gitlab_url`、`push_transport`、`push_seconds`

- [ ] **Step 1: 写失败测试 `tests/unit/test-push.sh`**

1. 用 `GITLAB_HTTPS_URL_TEMPLATE="file://$TMP/remotes/{group}/{name}.git"`，预先 `git init --bare` 两个裸库 → `push --project projA` 成功，`git --git-dir=<bare> rev-list --count master` == 本地 `commits`，`pushed_sha` == `head_sha`，`push_transport=https`。
2. 直接再跑一次 `push` → 退出码 0（up-to-date），`pushed_sha` 不变。
3. 裸库里已有不同的历史（提交一个无关 commit）且 `PUSH_FORCE=false` → `push_status=fail`，`push_error` 含 `非快进`。
4. 上一条加 `PUSH_FORCE=true` → 成功，远端 SHA 等于本地。
5. `gitlab_url_https projA` 与 `gitlab_url_ssh projA` 按模板返回期望字符串；项目名含大写与下划线时原样保留。`GITLAB_PUSH_PROTOCOL=ssh` 时 `push_url_for projA` 以 `git@` 开头，`=https` 时以 `https://` 开头。
6. `push_error_is_413` 对 `error: RPC failed; HTTP 413` 返回 0，对普通 `Permission denied` 返回非 0。
7. `push` 前 `verify_status != ok` → 失败且提示先跑 `verify`。

- [ ] **Step 2: 跑测试确认失败**

Run: `bash tests/run-tests.sh`
Expected: `test-push.sh FAIL`。

- [ ] **Step 3: 实现模板与远端**

`gitlab_url_https`：读 `GITLAB_HTTPS_URL_TEMPLATE`，用 `sed` 替换 `{base}`=`GITLAB_BASE_URL`、`{group}`=`GITLAB_GROUP`、`{name}`=项目名、`{host}`=`GITLAB_BASE_URL` 去协议后的主机。ssh 版本同理。`git_ensure_remote` 先 `git remote remove origin`（忽略错误）再 `add`。

- [ ] **Step 4: 实现 `steps/50-push.sh`**

流程：`verify_status` 必须为 `ok` → 取 URL（本任务先用 `push_url_for`，Task 9 改为优先用 API 返回）→ `git_ensure_remote` → `git_push_branch`（https + `GITLAB_TOKEN` 时通过 `GIT_PUSH_OPTS=(-c credential.helper='!f() { echo username=oauth2; echo password='"$GITLAB_TOKEN"'; }; f')`）→ 失败且 `push_error_is_413` 且 `PUSH_413_FALLBACK_SSH=true` → 换 ssh URL 重推并记 `push_transport=ssh-fallback` → `git_remote_sha` 校验等于 `head_sha`。日志只写 `redact` 后的输出。

- [ ] **Step 5: 跑测试确认通过**

Run: `bash tests/run-tests.sh`
Expected: 全 PASS。

- [ ] **Step 6: 提交**

```bash
git add steps/50-push.sh tests/unit/test-push.sh svn2git
git commit -m "feat: push step with templates, idempotent remote and 413 fallback"
```

---

### Task 9: GitLab API（分组校验 + 自动建仓）

**Files:**
- Create: `tests/mock-gitlab.py`, `tests/unit/test-gitlab.sh`
- Modify: `lib/gitlab.sh`（追加 API 层）、`steps/50-push.sh`（URL 优先取 API 返回）、`steps/10-check.sh`（有 token 时校验分组）

**Interfaces:**
- Consumes: `GITLAB_BASE_URL`、`GITLAB_GROUP`、`GITLAB_TOKEN`、`GITLAB_VISIBILITY`、`GITLAB_CREATE_PROJECT`
- Produces: `gitlab_api METHOD PATH [BODY]`（设置 `API_CODE`，stdout 为响应体）、`gitlab_group_id GROUP`（stdout id，404 时 exit 1）、`gitlab_ensure_project NAME`（设置 `GL_HTTP_URL`/`GL_SSH_URL`/`GL_WEB_URL`/`GL_CREATED`）、`gitlab_branch_sha NAME BRANCH`
- 约定：`GITLAB_API_BASE` 派生为 `${GITLAB_BASE_URL%/}/api/v4`；分组路径用 `sed 's|/|%2F|g'` 编码

- [ ] **Step 1: 写 `tests/mock-gitlab.py`**

单文件 `http.server`，用法 `python3 tests/mock-gitlab.py <PORT>`，监听 `127.0.0.1:<PORT>`（端口由测试用 python 取空闲端口后传入）：
- `GET /api/v4/groups/<encoded>`：`android%2Fmigration` → `{"id":42}`；其他 → 404。
- `GET /api/v4/projects/<encoded>`：已记录的 → 200 返回其 JSON；否则 404。
- `POST /api/v4/projects`：读 body，校验含 `namespace_id`、`name`、`path`，记录并返回 201（含 `http_url_to_repo`/`ssh_url_to_repo`/`web_url`）。要求请求头 `PRIVATE-TOKEN` 等于传入的期望值，否则 401。
- `GET /api/v4/projects/<encoded>/repository/branches/<branch>`：返回 `{"commit":{"id":"<sha>"}}` 或 404。
把收到的 `PRIVATE-TOKEN` 回显在创建响应的 `_debug_token` 字段，供测试断言。

- [ ] **Step 2: 写失败测试 `tests/unit/test-gitlab.sh`**

启动 mock（后台，测试结束 kill）后：
1. `gitlab_group_id "android/migration"` == `42`；`gitlab_group_id "android/nope"` 退出码非 0 且 stderr 含 `分组不存在`。
2. `gitlab_ensure_project projA` → `GL_CREATED=1`，`GL_HTTP_URL` 以 `projA.git` 结尾，`GL_SSH_URL` 含 `git@`。
3. 同项目再调一次 → `GL_CREATED=0`（不重复 POST）。
4. mock 收到的 `PRIVATE-TOKEN` 恰好是 `.env` 里的值（断言 `_debug_token`）。
5. `GITLAB_TOKEN` 为空时 `gitlab_ensure_project` 不发起请求，返回 1 且 stderr 含 `缺少 GITLAB_TOKEN`。
6. `gitlab_branch_sha projA master` 返回 mock 里的 sha；404 时退出码非 0。
7. `check` 有 token 且分组不存在 → `plan_status=fail`，`plan_error` 含 `分组不存在`；无 token → `plan_status=ok` 且不调用 mock。

- [ ] **Step 3: 跑测试确认失败**

Run: `bash tests/run-tests.sh`
Expected: `test-gitlab.sh FAIL`。

- [ ] **Step 4: 实现 `lib/gitlab.sh`**

`gitlab_api` 用 `curl -sS -X METHOD -H "PRIVATE-TOKEN: $GITLAB_TOKEN" -H 'Content-Type: application/json' [--data BODY] -w '\n%{http_code}'`，把最后一行拆成 `API_CODE`，其余为 body。所有 stderr/日志经 `redact`。`gitlab_ensure_project`：先 `GET` 项目再 `POST`（`{name, path, namespace_id, visibility, initialize_with_readme:false}`），成功与已存在都把三个 URL 写进全局变量。

- [ ] **Step 5: 接入 50-push 与 10-check**

`50-push` 在 `GITLAB_CREATE_PROJECT=true` 且有 token 时先 `gitlab_ensure_project`，用返回的 `GL_HTTP_URL`/`GL_SSH_URL` 替换模板推导值（按 `GITLAB_PUSH_PROTOCOL` 选）；推送成功后若有 token，再用 `gitlab_branch_sha` 与本地 `head_sha` 交叉校验，不一致记 `push_status=fail`。建仓串行（`push` 本就不并发）。`10-check` 在 `GITLAB_CREATE_PROJECT=true` 且有 token 时校验一次分组（用全局 `GROUP_CHECKED` 避免重复请求）；失败把 `plan_error` 写成含 `分组不存在` 的提示。

- [ ] **Step 6: 跑测试确认通过**

Run: `bash tests/run-tests.sh`
Expected: 全 PASS。

- [ ] **Step 7: 提交**

```bash
git add lib/gitlab.sh tests/mock-gitlab.py tests/unit/test-gitlab.sh steps/10-check.sh steps/50-push.sh
git commit -m "feat: gitlab api layer with group validation and project creation"
```

---

### Task 10: `report`、`all`、`clean`、e2e 与文档

**Files:**
- Create: `steps/90-report.sh`, `tests/e2e.sh`, `README.md`, `tests/gitlab-smoke.sh`
- Modify: `svn2git`（`all` / `clean` / 退出码汇总）

**Interfaces:**
- Consumes: 全部 state 键
- Produces: `$REPORT_DIR/report-<ts>.csv` 与 `.md`；CSV 表头固定为 `project,svn_url,start_rev,end_rev,svn_changes,commits,fetch,verify,push,gitlab_url,duration_s,error`

- [ ] **Step 1: 写失败测试 `tests/unit/test-report.sh`**

用两份手写 state 文件：
1. `report` 生成一个 CSV，表头精确匹配上面的列，行数 == 2。
2. 缺字段的项目该列输出空而不是 `-` 或报错。
3. Markdown 含三个分组标题（`已推送`/`仅拉取`/`失败`）且项目出现在正确分组。
4. 连跑两次生成两个不同时间戳文件，旧文件不被覆盖。
5. 报告内容不含 `SVN_PASSWORD`/`GITLAB_TOKEN` 的字面值。
6. Markdown 顶部含 `svn:externals` 的人工检查提示。

- [ ] **Step 2: 写 `tests/e2e.sh`**

在一个 `mktemp -d` 里：造 fixture → 写 `.env`（`limit=3`、`GITLAB_HTTPS_URL_TEMPLATE=file://…/{group}/{name}.git`、无 token）→ 预建两个裸库 → 依次 `check → fetch → verify → push → report`，断言：
- `projA` 的 `start_rev`/`end_rev` 与 fixture 事实一致（4 / 6）；
- 向 fixture 追加一次 A 提交后重跑 `fetch`，`commits` 由 3 变 4；
- 裸库 `master` 的 commit 数 == 本地；
- `--project projB` 只动 projB（projA 的 state `updated_at` 不变）；
- `--dry-run` 前后 `state/` 目录文件列表不变；
- 全流程退出码 0，任一项目失败时退出码 1。

- [ ] **Step 3: 跑测试确认失败**

Run: `bash tests/run-tests.sh && bash tests/e2e.sh`
Expected: `test-report.sh FAIL`（e2e 会因缺 `report` 失败）。

- [ ] **Step 4: 实现 `steps/90-report.sh`**

遍历 `state/*.meta`，`state_get` 取字段拼 CSV（字段含逗号时用双引号包裹）；`duration_s` 由 `fetch_seconds`+`push_seconds` 求和，缺省 0。Markdown 分组规则：`push_status=ok` → 已推送；`fetch_status=ok` 且未推送 → 仅拉取；其余 → 失败（附 `error`/日志路径）。Markdown 顶部固定输出一行提示：「git-svn 不迁移 svn:externals，请人工检查各项目外部依赖」。

- [ ] **Step 5: 实现 `all` / `clean` 与退出码**

`all` 依次执行 `check → (有 AUTHORS_FILE 时 authors) → fetch → verify → push → report`，任一步内单项目失败继续其余项目；`--fail-fast` 时直接退出。退出码取 `<WORK_DIR>/state/.last_run` 里累计的失败数：0 → 0，否则 1。`clean` 必须同时有 `--project` 与 `--yes`，否则用法错误退出 2；删除 `projects/<name>` 并把 `plan_status` 置 `clean`.

- [ ] **Step 6: 写 `README.md` 与 `tests/gitlab-smoke.sh`**

README：前置条件（spec §3.1 表格）、快速开始（复制 `.env.example` → 填值 → `svn2git check` → 单项目试跑 → `svn2git all`）、六步说明、常见错误（413、Author not defined、无 tty、分组 404）。`gitlab-smoke.sh`：人工跑，建测试仓库 → push → 查分支 → 提示手工删除。

- [ ] **Step 7: 跑全部测试**

Run: `bash tests/run-tests.sh && bash tests/e2e.sh`
Expected: 全绿。

- [ ] **Step 8: 提交**

```bash
git add steps/90-report.sh tests README.md svn2git
git commit -m "feat: report, all, clean, e2e and docs"
```

---

## 验收清单（全部任务完成后人工核对）

- [ ] 在 `work/` 之外 `git status` 干净，`work/`、`.env` 被忽略。
- [ ] 复制 `.env.example` 为 `.env` 并留空 token，`svn2git check --project <fixture 项目>` 能跑通。
- [ ] `svn2git all --project <单个真实项目> --dry-run` 输出将要执行的命令且不写盘。
- [ ] 真机跑一个最小项目：`check → fetch → verify → push`，GitLab 网页可见 master 与提交历史。
- [ ] 重跑 `svn2git all` 对已迁移项目无新增改动（幂等）。
- [ ] 日志与报告里 `grep` 不到密码/token 字面值。
