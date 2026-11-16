# HAProxy Sentinel Proxy Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 用 HAProxy 3.4.0 原地替换 valkey-sentinel-proxy，并通过节点角色与 Sentinel 多数派校验将 `16379` 流量路由到唯一主节点。

**Architecture:** 保留每个 Valkey Pod 中的代理 sidecar。启动时按副本数生成 HAProxy 配置；HAProxy 独立检查所有 Valkey 与 Sentinel 节点，以 `role:master`、Sentinel 多数派和唯一性条件选择后端，不增加 watcher 或 reload 控制进程。

**Tech Stack:** Bash、HAProxy 3.4.0、Valkey 9.1.3 Sentinel、Docker/Podman、Helm/Kubernetes、ShellCheck。

**Spec:** `docs/superpowers/specs/2026-11-16-haproxy-sentinel-proxy-design.md`

## Global Constraints

- HAProxy 版本固定为 `3.4.0`，Drycc stack 名称为 `haproxy`。
- 保持 sidecar 拓扑、Sentinel master 名 `drycc` 和客户端入口 `drycc-valkey:16379` 不变。
- 仅当节点自报 `role:master`、获得 `floor(N/2)+1` 个 Sentinel 支持且没有其他多数派节点时路由。
- 不引入 watcher、独立 HAProxy Deployment、新数据 Service 或 Sentinel 配置重构。
- 密码只通过 HAProxy 环境变量引用，不写入生成的配置或日志。
- 不执行 Git commit、push、reset、rebase 等变更，除非用户另行明确授权。

## Review Focus

- 含 `$` 的密码：HAProxy 只能展开环境变量一次，不能二次展开密码内容；Task 1 用 `drycc-$test-123` 固定该行为，Task 2 用同一密码跑真实认证。
- 非默认副本数与非法输入：4 副本多数派必须为 3，0、负数、空值和非数字必须在启动前失败；Task 1 覆盖。
- DNS/后端尚未就绪：HAProxy 不得启动失败或把请求交给未验证节点；Task 1 固定 `init-state down`，Task 2 在其余节点启动前启动代理并验证自动恢复。
- Sentinel 多数派丢失：即使 Valkey 主节点仍健康，新连接也必须失败，恢复后无需重启代理；Task 2 覆盖。
- 已建立连接：旧主降级后必须断开并允许客户端重连新主；Task 2 用长-lived `SUBSCRIBE` 连接覆盖。

---

### Task 1: HAProxy 配置生成器与快速测试

**Files:**
- Create: `rootfs/scripts/haproxy-config.sh`
- Create: `_test/haproxy-config-test.sh`
- Modify: `Makefile:32-36`

**Interfaces:**
- Consumes: `DRYCC_VALKEY_REPLICAS`、`DRYCC_VALKEY_PASSWORD`、`POD_NAMESPACE`、`DRYCC_VALKEY_CLUSTER_DOMAIN`、`SERVER_PORT`、`SENTINEL_PORT`。
- Produces: 命令 `/scripts/haproxy-config.sh <output-file>`；成功时生成 HAProxy 配置并返回 0，输入非法时返回非零。配置定义 `valkey_write`、`health`、`valkey_master` 和每个节点的 `sentinel_master_<i>`。

- [ ] **Step 1: 编写失败的配置生成测试**

在 `_test/haproxy-config-test.sh` 中使用临时目录和自定义断言函数，覆盖：

- 3 副本生成 3 条 `use-server`，每个 `sentinel_master_<i>` 含 3 个 Sentinel server，多数派条件为 `ge 2`/`lt 2`。
- 后端地址采用 `drycc-valkey-<i>.drycc-valkey.testing.svc.cluster.local:<port>`，Sentinel 期望名称为短名称 `drycc-valkey-<i>.drycc-valkey`。
- 存在 `bind *:16379`、`bind *:8404`、`monitor-uri /healthz`、`role:master`、`init-state down`、`on-marked-down shutdown-sessions` 和 `timeout tunnel 24d`。
- 4 副本生成 4 条 `use-server`，多数派为 3，且不生成第 5 个节点。
- 副本数为 0、负数、空值和非数字时均失败。
- 测试密码设为 `drycc-$test-123`；该明文不出现在配置中，配置保留 `${DRYCC_VALKEY_PASSWORD}` 引用。

- [ ] **Step 2: 运行测试并确认因生成器缺失而失败**

Run: `./_test/haproxy-config-test.sh`

Expected: FAIL，提示 `rootfs/scripts/haproxy-config.sh` 不存在或无法执行。

- [ ] **Step 3: 实现 `/scripts/haproxy-config.sh <output-file>`**

脚本验证正整数副本数和必需环境变量，创建输出目录并以 0600 权限写配置。按规格生成公共设置、两个 frontend、Valkey 角色检查、每节点 Sentinel 后端及唯一性 `use-server` 规则；默认端口为 6379/26379，默认 cluster domain 为 `cluster.local`。脚本本身不启动 HAProxy，也不在日志中打印密码。

- [ ] **Step 4: 将快速测试接入现有测试入口**

在 Makefile 增加 `test-config` 目标执行 `_test/haproxy-config-test.sh`，并让它成为 `test` 的前置目标；现有 `SHELL_SCRIPTS` wildcard 自动覆盖新增脚本。

- [ ] **Step 5: 验证快速测试和语法**

Run: `./_test/haproxy-config-test.sh && bash -n rootfs/scripts/haproxy-config.sh _test/haproxy-config-test.sh`

Expected: 全部 PASS，非法输入用例均按预期失败且不泄露密码。

- [ ] **Step 6: 审查检查点**

检查本任务 diff，不执行 Git 提交。

### Task 2: 镜像、启动命令、Helm 与真实故障切换

**Files:**
- Modify: `rootfs/Dockerfile:4-20`
- Modify: `rootfs/bin/valkey-start:28-51`
- Modify: `rootfs/scripts/init.sh:47-59`
- Modify: `charts/valkey/values.yaml:1-5`
- Modify: `charts/valkey/templates/valkey-statefulset.yaml:24-73`
- Modify: `_test/test.sh`

**Interfaces:**
- Consumes: Task 1 的 `/scripts/haproxy-config.sh <output-file>` 及全部环境变量。
- Produces: `valkey-start proxy` 在 `/data/proxy/haproxy.cfg` 生成并校验配置，然后执行 HAProxy 3.4.0；Kubernetes 在 8404 提供 `/healthz` 探针。

- [ ] **Step 1: 先扩展集成测试并确认旧实现失败**

在 `_test/test.sh` 中：

- 为三个节点配置 `drycc-valkey-<i>.drycc-valkey` 及完整 FQDN 网络别名，设置 `DRYCC_VALKEY_REPLICAS=3`、`POD_NAMESPACE=testing`、`DRYCC_VALKEY_CLUSTER_DOMAIN=cluster.local`，密码使用 `drycc-$test-123`。
- 在其余副本前启动 proxy，随后启动两个副本；通过重试等待代理自动可用。
- 断言 `haproxy -vv` 为 3.4.0，且旧代理二进制不存在。
- 保留现有 benchmark/复制检查，增加经代理 SET/GET 及代理 `run_id` 与 Sentinel 当前主节点 `run_id` 相等的断言。
- 在旧主仍健康时停止两个副本容器，使多数 Sentinel 不可达，断言新代理连接失败；重建副本后断言代理自动恢复。
- 建立长-lived `SUBSCRIBE` 连接后执行 `SENTINEL FAILOVER drycc`，断言旧连接退出、主地址改变、代理恢复 SET/GET 且 `run_id` 等于新主。

Run: `make test`

Expected: FAIL，旧镜像中找不到 HAProxy，或新增路由/多数派断言失败。

- [ ] **Step 2: 替换镜像中的代理并接入启动流程**

Dockerfile 将旧版本参数和安装命令替换为 `HAPROXY_VERSION="3.4.0"`、`install-stack haproxy ${HAPROXY_VERSION}`。`init.sh` 创建 `/data/proxy`。`start_valkey_proxy` 调用 Task 1 生成器，执行 `haproxy -c -f /data/proxy/haproxy.cfg`，成功后以前台 master-worker 模式启动；删除旧代理参数及不再使用的 `wait_for_valkey`。

- [ ] **Step 3: 更新 Helm 输入与探针**

`values.yaml` 新增 `clusterDomain: cluster.local`。代理容器注入：

- `DRYCC_VALKEY_REPLICAS`：`.Values.replicas`。
- `POD_NAMESPACE`：`metadata.namespace` downward API。
- `DRYCC_VALKEY_CLUSTER_DOMAIN`：`.Values.clusterDomain`。

增加 8404 containerPort，将 startup/liveness/readiness 的 handler 改为 `httpGet.path=/healthz`、`httpGet.port=8404`，保留现有时间参数和资源设置。

- [ ] **Step 4: 运行真实镜像集成测试并迭代**

Run: `make test`

Expected: 配置校验、ShellCheck、正常代理、多数派丢失/恢复、受控 failover、长连接断开及原有检查全部 PASS，测试退出码为 0。

- [ ] **Step 5: 验证 Helm 渲染**

在 `/tmp/opencode` 的临时 Chart 副本中运行依赖更新、`helm lint` 和 `helm template`，避免在仓库留下依赖产物。对默认及 `replicas=4`、自定义 namespace/clusterDomain 的渲染结果断言新增环境变量、端口和三个 HTTP 探针正确，Service 端口与 headless 配置未改变。

Expected: lint/template 成功，所有断言 PASS，仓库无 Chart.lock 或依赖 tgz 等测试产物。

- [ ] **Step 6: 审查检查点**

检查镜像、启动、Chart 和集成测试 diff，不执行 Git 提交。

### Task 3: 文档与最终验收

**Files:**
- Modify: `README.md`
- Review: 本计划涉及的全部文件

**Interfaces:**
- Consumes: Task 1/2 已通过的实现和测试。
- Produces: 面向使用者的代理与故障语义说明，以及最终验证证据。

- [ ] **Step 1: 更新使用文档**

在 README 简要说明 HAProxy 3.4.0、客户端仍使用 16379、节点角色与 Sentinel 多数派路由、8404 仅用于内部健康探针，以及多数 Sentinel 不可达时新连接失败的行为。

- [ ] **Step 2: 运行最终验证**

Run: `make test`

Expected: 最新工作树全部测试 PASS。

另行检查临时 Chart 的 `helm lint`/`helm template`，并运行 `git diff --check`；搜索 Dockerfile 和启动脚本，确认不再引用 `valkey-sentinel-proxy`，生成配置及命令输出中不含测试密码明文。

- [ ] **Step 3: 汇总结果与剩余边界**

列出修改文件、实际执行的命令及结果、HAProxy 版本和故障切换验证证据。说明异步复制及网络分区的数据一致性不在本次保证范围内；不声称已运行不可用的平台测试，不执行 Git 提交。
