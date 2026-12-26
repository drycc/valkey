# Valkey 组件 E2E（kind + Helm）设计

日期：2026-12-07
状态：已实现（2026-12-07）

## 1. 目的

为 Valkey 仓库增加一套归组件所有的端到端测试：在一次性 kind 集群里安装真实的 Helm Chart，运行当前 commit 构建出来的镜像，验证 Chart/Kubernetes 层契约——StatefulSet 有序启动、headless Service DNS、Sentinel quorum 与复制、HAProxy 代理路由、Secret/ACL 认证、优雅与强制故障切换、PVC 持久化、扩缩容和滚动重启。

它补充而不是替代现有 `_test/test.sh`：现有测试在 podman 容器里验证镜像内部行为，新套件验证这些行为在真实 Kubernetes 对象、真实 Service DNS 和真实 Chart 渲染下仍然成立。

## 2. 为什么需要

`_test/test.sh` 已经覆盖镜像层的 Sentinel 选主、HAProxy 路由、多数派丢失、无配置重建和 ACL 认证，但它把容器手动接入一个 podman DNS 网络，绕过了：

- Helm Chart 的 StatefulSet、headless Service、Secret、NetworkPolicy 渲染；
- Kubernetes 的 Pod 生命周期、探针、有序启动/终止和 preStop；
- 真实 `<pod>.drycc-valkey.<ns>.svc.<domain>` DNS 与 `drycc-valkey:16379` 客户端入口；
- PVC 绑定、AOF 跨 Pod 重建恢复；
- 扩缩容、`helm upgrade`、`kubectl rollout restart`；
- 发布门禁：当前 `build-linux` 只依赖 `test-linux`，Chart 也没有运行时验证。

Registry 和 Database 的同级套件都证明了这类缺陷只有真实集群能抓到；Valkey 目前没有等价物。

## 3. 目标

- `make test-e2e` 一条命令：创建一次性 kind 集群，构建并预加载当前镜像，安装 Chart，运行核心场景。
- 核心档（PR 门禁）与扩展档（push/tag/cron）分离。
- 每个断言跨真实边界：Kubernetes 对象/状态、`valkey-cli` 经 headless Service 和代理端口、Sentinel 的 `get-master-addr-by-name`、`INFO replication`、`INFO server` 的 `run_id`、`/metrics`、PVC 上的 AOF。
- 新增 `.woodpecker/e2e-linux.yml`，并让发布等待 E2E 结果，与 Registry 一致。

## 4. 非目标

- 不重复 `_test/test.sh` 的镜像内容测试（HAProxy 版本、脚本级行为、haproxy-config 单元测试）。
- 不测试多节点 kind、跨节点网络分区或真实网络故障注入。
- 不测试 Valkey Cluster、TLS、只读副本负载均衡或新的 ACL 模型。
- 不修改生产默认值（`canary`、`imagePullPolicy: Always`、`replicas: 3`、`persistence.enabled: false`、Chart 版本）。E2E 专用 values 只用于选择已加载镜像和测试参数。
- 不验证 kind 默认 CNI 不实现的 NetworkPolicy 流量语义；只做 Chart 渲染断言。

## 5. 反目标

- 用 mock 代替 Kubernetes、Sentinel 或 Valkey。
- 在 PR 上跑慢、易抖的套件。
- 打印 `valkey-creds` 的密码、Secret 内容或含密码的配置文件。
- 删除不是本次运行创建的集群、namespace、PVC 或 PV。
- 修改宿主机的 kind/helm/kubectl 安装。

## 6. 约束

- 镜像由当前 commit 构建：`make podman-build DRYCC_REGISTRY=${DEV_REGISTRY} VERSION=<e2e-tag> CODENAME=${CODENAME}`，然后 `podman save --format docker-archive` + `kind load image-archive` 预加载。`CODENAME` 和 `DEV_REGISTRY` 都由 Woodpecker 注入，必填且没有默认值，不限定为固定值；Chart 通过 `--set imageRegistry=$DEV_REGISTRY` 使用同一 registry（`imageOrg` 仍为 `drycc`），并传 `--set imageTag=$VERSION --set imagePullPolicy=IfNotPresent`。
- Chart 依赖 `common ~1.1.6`（`oci://registry.drycc.dev/drycc/charts`），安装前必须 `helm dependency build`；生成的 `Chart.lock`、`charts/common` 应被 gitignore。
- Chart 的 `volumeClaimTemplates` 只在 `persistence.enabled=true` 时渲染。kind 没有默认 StorageClass，E2E 用三个静态 `hostPath` PV（`storageClassName: valkey-e2e-local`）绑定 PVC，不引入动态 provisioner 镜像。
- StatefulSet 的 `spec.volumeClaimTemplates` 是不可变字段，不能从 `persistence.enabled=false` 的 release 升级得到；持久化场景必须用新的 release/namespace 首次安装。
- `hostPath` 目录默认 root 所有，而容器以 uid/gid 1001 运行；安装前用一个 root Job `mkdir -p` 并 `chown 1001:1001`。
- 生产 Sentinel 配置是 `down-after-milliseconds 60000`、`failover-timeout 180000`、`parallel-syncs 1`。强制故障切换场景必须按这些默认值做有界等待（最长约 4 分钟），通过缩短生产默认值来加速是不可接受的。
- 优雅删除 master 依赖 Chart 的 preStop：`terminationGracePeriodSeconds` 60，preStop 超时 50 秒驱动受控 failover。持久化 values 把 grace period 降到 20 秒，避免缩容到 0 时无副本可提升导致的长等待。
- `valkey-start` 在首次启动时通过 headless Service 判断 ordinal 0 是否可自举；本次不改变这些脚本，只验证它们。
- 凭据只允许 `init.sh` 定义的模式：用户名以字母/数字开头，只含字母、数字、`_`、`.`、`-`；密码只含字母、数字和 `_ . ~ ! $ & * + = -`。E2E 固定用户名 `e2e-admin` 和固定密码，避免随机值导致的不可复现。
- E2E 只在 linux/amd64 上跑；现有 `test-linux` 保留 amd64/arm64 矩阵。
- 宿主 kind/helm/kubectl 版本是权威的：任何有效版本直接使用并记录，不固定；CI 的 e2e agent 需预装 podman、kind、kubectl、helm、python3、curl 和嵌套容器能力。
- 跟踪文件只用英文；本文档按仓库既有设计文档使用中文。

## 7. 考虑过的方案

| 方案 | 覆盖范围 | 代价 | 结论 |
|---|---|---|---|
| **A. Bash 编排 + kind + Helm**（`_tests/valkey-e2e.sh` + `e2e_lib.sh`） | Chart、Service DNS、K8s 生命周期、Sentinel/HAProxy、PVC、扩缩容、滚动重启 | 需要维护 Bash 断言库和假命令单测 | **采用**（与现有 `_test/*.sh` 和 Registry 一致） |
| B. Python 标准库 harness（Database 风格） | 同上，断言/重试更易维护 | 引入第二套测试语言；与现有 Bash 风格和 Make 目标不一致；本地依赖 python3 | 否 |
| C. 最小套件：只做 install + auth + failover | 入口和切换 | 不覆盖持久化、扩缩容、升级/滚动重启，Chart 的 PVC/升级契约仍无验证 | 否 |

## 8. 设计

### 8.1 拓扑

- 每次运行一个 kind 集群：`drycc-valkey-e2e-<pid>-<epoch>`；`E2E_REUSE=1` 使用固定 `drycc-valkey-e2e-dev`。
- 固定 namespace `drycc-valkey`：StatefulSet/Service/Secret/NetworkPolicy 名称由 Chart 硬编码，测试清单也使用该 namespace。
- 一个客户端 Pod `drycc-valkey-e2e-client`，运行同一个已加载镜像，`sleep infinity`，作为集群内客户端执行所有 `valkey-cli` 断言；这样验证的是真实的 `drycc-valkey:16379` 与 Pod DNS，不需要宿主安装 `valkey-cli`。
- 持久化场景使用独立的 namespace `drycc-valkey-persistence` 和同名 release，避免与基础 release 的 StatefulSet `volumeClaimTemplates` 不可变性冲突；Chart 资源名与 namespace 无关，helper 通过 `VALKEY_NAMESPACE` 参数化。
- 只有一个镜像需要预加载（构建出的 Valkey 镜像）；客户端 Pod 复用它，避免额外 fixture 镜像。

### 8.2 Harness 布局

```text
_tests/
  valkey-e2e.sh          # 编排：preflight、kind、构建/预加载、Chart、场景、清理
  e2e_lib.sh             # 共享 helper：等待、镜像、Secret、客户端、valkey-cli、拓扑断言
  values.yaml            # 核心 values：固定凭据、3 副本、不启用持久化、IfNotPresent
  values-persistence.yaml# 与 values.yaml 相同，除持久化与 grace period
  persistent-volumes.yaml# 3 个静态 hostPath PV + root 准备 Job
  test_chart.sh          # 纯渲染回归（helm template + Python 断言）
  test_e2e_lib.sh        # 假 kind/kubectl/helm/podman/make 的 harness 单测
  README.md              # 前置条件、档位、环境变量、失败产物
```

Bash 负责编排；API 断言用 `kubectl exec ... init-stack valkey-cli`；HTTP 指标断言用宿主 `curl` 经 port-forward。

### 8.3 场景矩阵

**核心档（PR 门禁）**：`install → auth → failover → persistence`

1. `install`
   - 构建镜像（默认 tag `e2e-<git short sha>-<epoch>`），预加载，`crictl images` 断言镜像在集群节点内。
   - `helm dependency build`，以 `_tests/values.yaml` 安装/升级 `valkey` release。
   - 有界等待 `statefulset/drycc-valkey` rollout 完成、3 个 Pod 全部 Ready（4 个容器）。
   - 断言 `valkey-creds` 的 `username`、`password` 非空（只判断存在，不打印值）。
   - 创建并等待客户端 Pod Ready。
   - 经 `drycc-valkey:16379` 用固定 ACL 用户执行 `PING` → `PONG`、`SET`/`GET` 往返。
   - 断言每个哨兵的 `SENTINEL get-master-addr-by-name drycc` 都指向 `drycc-valkey-0.drycc-valkey`，`SENTINEL ckquorum drycc` 返回 `OK`。
   - 断言恰好一个 master，其余为 `role:slave` 且 `master_link_status:up`，`master_host` 是 pod 0 的 announce 名称。
   - `port-forward pod/drycc-valkey-0 19121:9121`，断言 `/metrics` 返回 `redis_up 1`。

2. `auth`
   - ACL 用户 `e2e-admin` + 固定密码可经代理和 server 执行 `PING`。
   - `default` 用户可凭同一密码执行 `PING`（README 承诺的兼容路径）。
   - 错误密码被拒绝（输出包含 `WRONGPASS`/`AUTH failed`，且不是 `PONG`）。
   - 不存在的用户被拒绝。
   - 所有失败信息只包含用户名或错误类型，不包含密码。

3. `failover`
   - 通过扫描每个 Pod 的 `role` 确定当前 master 的 ordinal。
   - 经代理写入唯一 key 并确认复制。
   - 优雅删除 master Pod（`kubectl delete pod`，走 preStop 受控切换）。
   - 有界等待：出现新的 master（Sentinel 报告的主机名变化且该 Pod 的 server 报告 `role:master`）、新 Pod Ready、StatefulSet 3/3。
   - 断言代理的 `INFO server` `run_id` 等于新 master 的 `run_id`（HAProxy 确实路由到新主）。
   - 断言写入的 key 仍可读，新写入可读。
   - 断言重建后的旧 master Pod 以 `role:slave`、`master_link_status:up` 回归，且 `master_host` 指向新主。

4. `persistence`（独立 namespace，自包含）
   - StatefulSet 的 `spec.volumeClaimTemplates` 不可变，不能从非持久化 release 升级得到，因此本场景不复用 `ensure_base_install`：删除本 harness 拥有的整个 `drycc-valkey-persistence` namespace（原子清理 release/Pod/PVC，避免遗留 PVC finalizer）、删除三个 owned PV、重建 namespace，应用 `persistent-volumes.yaml` 并等待准备 Job 完成，然后用 `values-persistence.yaml` 首次安装（PVC、静态 PV、`size=1Gi`、grace period 20 秒）。
   - 等待 3 个 Pod Ready、3 个 PVC `Bound`；经代理写入唯一 key 并用 `WAIT 1 5000` 确认至少一个副本；然后执行 `INFO persistence`，断言 `aof_enabled:1` 且 `aof_current_size` 大于 0（AOF 已启用并写入；RDB 也可能存在，但启用 AOF 时恢复走 AOF）。
   - `helm upgrade` 到 `replicas=0`，等待所有 Pod 消失、PVC 仍为 `Bound`。
   - **配置重置（实现中发现的产品限制）**：缩容到 0 后，PVC 上持久化的 Sentinel peer 列表会在有序扩容时对尚不存在的 `drycc-valkey-N.drycc-valkey` 做 DNS 解析，阻塞 Sentinel 并让探针超时，形成启动死锁。E2E 用一个 Job 只删除每个 PVC 上的 `/data/N/server/valkey.conf` 和 `/data/N/sentinel/valkey-sentinel.conf`，保留 `appendonlydir`/RDB；这样验证的是数据面的 AOF/PVC 恢复，配置持久化的限制记录为产品 finding，不由 E2E 掩盖。
   - 再升级回 `replicas=3`（同一持久化 values），等待 3 个 Pod Ready、Sentinel quorum 和复制恢复；再次断言 `aof_enabled:1`。
   - 经代理读取之前的 key，值必须一致；在 pod 0 的 server 上直接读取也必须一致。证明数据从 PVC 上的 AOF 恢复，而不是进程内状态或复制残留。
   - 该场景自带安装，`E2E_ONLY=persistence` 可直接在空集群或 REUSE 集群上运行；它只清理自己 namespace 内的资源。

**扩展档（push/tag/cron）**：`scale → upgrade → force-failover`，每个场景先 `ensure_base_install`。

5. `scale`
   - 经代理持久写入 key（`WAIT 2 5000`，3 副本时要求两个副本确认），再直接 `kubectl scale statefulset/drycc-valkey --replicas=5`；等待 5 个 Pod Ready、Sentinel quorum、1 master + 4 slave 全部 `master_link_status:up`，代理可读写。
   - 直接缩回 `--replicas=3`，等待 3/3、拓扑恢复，之前写入的 key 仍可读。
   - 不通过 Helm 改 `replicas`：Chart 会因此改动 Pod 模板并同时滚动所有 Pod，当前会在没有持久化配置时触发 Sentinel 启动死锁（产品 finding，见 README）。Chart 的 `replicas` 渲染由 `make test-chart` 覆盖。

6. `upgrade`
   - 记录 `valkey-creds` 的密码；用同一 values 再执行一次 `helm upgrade`。
   - 断言密码未变、release 仍为 `deployed`（先捕获 `helm status` 再 grep，避免 `pipefail` 下的 SIGPIPE）、代理可写。
   - 执行 `kubectl rollout restart statefulset/drycc-valkey`，等待逐个 Pod 滚动完成（含 master 的 preStop 受控切换），断言 3/3、拓扑健康、代理路由和新写入成功。
   - **不要求升级前写入的 key 跨多次滚动存活**：观察到未改 values 的 `helm upgrade` 仍会滚动所有 Pod，且默认 Chart 没有持久化；数据持久化由 `persistence` 场景（PVC/AOF）和优雅 failover 场景覆盖。这一“无变更也滚动”的行为记录为产品 finding。

7. `force-failover`
   - 记录当前 master Pod 的 `run_id`，`kubectl delete pod <master> --grace-period=0 --force`。
   - 按生产 `down-after-milliseconds 60000` / `failover-timeout 180000` 做最长 240 秒的有界等待；断言出现 `run_id` 不同的新 master 进程、3/3 Ready、quorum、复制、代理 `run_id` 跟随，并验证新的写入成功。
   - **不要求旧 Pod 以副本回归，也不断言强杀前的写入存活**：强制删除后同一个 ordinal 可能被重新选主，且异步复制允许丢失最后一次已确认写入（README 已记录）。该场景验证可用性恢复，数据零丢失由优雅 failover 场景验证。
   - 该场景只放扩展档，避免拖慢 PR。

### 8.4 关键 helper 契约

- `e2e_cluster_name`：`E2E_REUSE=1` → `drycc-valkey-e2e-dev`，否则 `drycc-valkey-e2e-<pid>-<epoch>`。
- `setup_kind`：检查 `podman kind kubectl helm python3 curl`；默认 `KIND_EXPERIMENTAL_PROVIDER=podman`；kind 是权威版本并记录；helm 必须是 v3/v4；rootless podman 必须是 cgroup v2。
- `build_and_load`：唯一的 `VERSION`，执行 `make podman-build`，`podman save` + `kind load image-archive`（3 次重试），`crictl images` 验证精确的 `repository:tag`。
- `install_chart` / `upgrade_chart <values>`：先 `helm dependency build`；`upgrade_chart` 在 `VERSION` 未设置时从 live Deployment 推导 tag；始终传 `imagePullPolicy=IfNotPresent`。所有 release/客户端 helper 接受 `VALKEY_NAMESPACE`（默认 `drycc-valkey`；持久化场景为 `drycc-valkey-persistence`）。
- `ensure_base_install`：release 已存在则复用并等待 Ready，否则走完整安装。
- `ensure_persistence_install`：只用于持久化 namespace；删除本 harness 拥有的 namespace（原子清理 release/Pod/PVC）、删除三个 owned PV 并等待消失、重建 namespace、应用 PV fixture、等待准备 Job 完成、首次安装 `values-persistence.yaml`。绝不把非持久化 release 升级成带 `volumeClaimTemplates` 的 release。
- `registry` 风格的凭据 helper：`valkey_credentials` 从 `valkey-creds` base64 解码到 `VALKEY_USERNAME`/`VALKEY_PASSWORD`，永不打印。
- `client_valkey_cli`：`kubectl exec drycc-valkey-e2e-client -- init-stack valkey-cli ...`；密码通过 `-a` 传入但永不出现在日志/错误信息中。
- `sentinel_master`、`server_role`、`server_run_id`、`proxy_run_id`、`assert_proxy_ping`、`assert_proxy_set_get`、`wait_quorum`、`wait_replication`、`wait_statefulset_ready`、`master_pod`。
- `port_forward_metrics` / `stop_port_forward_metrics`：记录 PID，cleanup 停止。
- `dump_diagnostics`：Pod/Deployment/StatefulSet/Service/Event/describe；4 个容器的日志；节点与工具版本。所有输出经 `sed` 用当前密码做 redaction。
- `cleanup`：停止所有 port-forward；只在非 REUSE/KEEP 时删除本次创建的集群；只删除 `$E2E_TMP` 下自己创建的 kubeconfig；删除 `$E2E_TMP`。

### 8.5 PVC 与 AOF fixture

`_tests/persistent-volumes.yaml` 应用在持久化场景的 namespace `drycc-valkey-persistence`（PV 是集群级资源，准备 Job 是 namespace 级）：

- `PersistentVolume/valkey-e2e-data-{0,1,2}`：`1Gi`、`ReadWriteOnce`、`storageClassName: valkey-e2e-local`、`persistentVolumeReclaimPolicy: Retain`、`hostPath.path=/tmp/valkey-e2e-data/{0,1,2}`、`type: Directory`。
- `Job/valkey-e2e-prepare-data`：`runAsUser: 0`，挂载宿主 `/tmp/valkey-e2e-data`，`mkdir -p /tmp/valkey-e2e-data/{0,1,2}` 后 `chown -R 1001:1001 /tmp/valkey-e2e-data`；等待 `condition=complete` 后再安装 Chart。
- Chart 的 `volumeClaimTemplates` 产生的 `valkey-data-drycc-valkey-{0,1,2}` 会按 class/容量绑定到这三个 PV；缩容到 0 时 PVC 不删除，扩容后继续复用同一 PVC/PV，因此 AOF 落在宿主目录上。
- 不创建 bucket、不引入 S3；Valkey 的持久化就是本地 AOF。

### 8.6 断言规则

- 通过 Kubernetes 状态条件、`valkey-cli` 的真实返回、Sentinel 的真实主地址、`INFO replication` 的角色/链路、`INFO server` 的 `run_id`、`/metrics` 和 PVC 上的数据来判断，不靠日志。
- 有界轮询（`wait_for`），不使用固定 sleep 作为同步手段。
- 失败信息包含期望/实际状态和资源名，不包含密码。
- 所有名称使用精确匹配（Pod 名、hostname、`run_id`），不做子串猜测。

### 8.7 CI 与本地入口

- 新增 `.woodpecker/e2e-linux.yml`，`labels: type: e2e`，不带 matrix：
  - `e2e-smoke`：`make test-chart` + `PROFILE=core _tests/valkey-e2e.sh`，事件 `pull_request`、`push`、`tag`、`cron`；
  - `e2e-extended`：`PROFILE=extended _tests/valkey-e2e.sh`，事件 `push`、`tag`、`cron`；
  - `depends_on: test-linux`；
  - 只传 `CODENAME` 和 `DEV_REGISTRY` secret（Woodpecker 注入，不限定固定值），不传发布凭据。
- `test-linux.yml` 增加 `pull_request` 事件：当前它只在 push/tag/cron 上运行，Woodpecker 会跳过依赖未运行流水线的下游，因此不加这个事件时 `e2e-smoke` 在 PR 上根本不会执行。该改动同时让镜像/风格测试在 PR 上生效，与 Registry 一致。
- `build-linux.yml` 的 `depends_on` 增加 `e2e-linux`；`chart.yaml` 的 `depends_on` 增加 `e2e-linux`（保留 `manifest`），使镜像、manifest 和 Chart 发布都等待 E2E。
- `Makefile`：
  - `test-chart: _tests/test_chart.sh`
  - `test-e2e: _tests/valkey-e2e.sh`（`PROFILE=core`）
  - `test-e2e-extended: _tests/valkey-e2e.sh`（`PROFILE=extended`）
  - `SHELL_SCRIPTS` 增加 `_tests/*.sh`，让 shellcheck 覆盖新脚本；不把 e2e 加进现有 `test` 目标。
- 本地开发：`make test-e2e`、`E2E_REUSE=1 make test-e2e`、`E2E_ONLY=failover PROFILE=core _tests/valkey-e2e.sh`、`E2E_KEEP=1`。
- 环境变量：`PROFILE=core|extended`、`E2E_REUSE=1`、`E2E_KEEP=1`、`E2E_ONLY=<scenario>`、`VERSION`、`CODENAME`（必填，由 Woodpecker 注入，无默认值）、`DEV_REGISTRY`（必填，由 Woodpecker 注入，无默认值，同时用于镜像 tag 和 Chart `imageRegistry`）。

## 9. 本设计做出的决定

- **Bash + kind**，镜像 Registry 的目录/命名/档位/发布门禁约定，贴合现有 `_test/*.sh`。
- **PR 门禁**：`test-linux` 增加 `pull_request` 事件，使 `e2e-smoke` 的 `depends_on: test-linux` 在 PR 上成立；镜像/风格测试也随之在 PR 上运行。
- **固定 ACL 用户名 `e2e-admin` + 固定密码**，让认证、代理和故障切换可复现；随机密码的 `common.secrets.lookup` 路径由聚合升级场景隐式覆盖（升级后 Secret 不变）。
- **集群内客户端 Pod**，复用同一个 Valkey 镜像，而不是宿主 port-forward + 宿主 `valkey-cli`：真实覆盖 headless Service DNS 和 `drycc-valkey:16379`；少一个预加载镜像。
- **PVC 用静态 hostPath PV**，不引入 local-path-provisioner；kind 单节点足以验证 AOF 跨 Pod 重建。
- **持久化场景使用独立 namespace 并首次安装**：StatefulSet 的 `volumeClaimTemplates` 不可变，无法从默认 release 升级得到；独立 namespace 让核心/扩展/单场景复用互不污染，也不影响基础 release 的默认（无持久化）路径。
- **持久化验收标准是 PVC 上的 AOF 恢复**：场景在写入后断言 `INFO persistence` 的 `aof_enabled:1` 和 `aof_current_size>0`，再验证 key 跨完整重启存活；RDB 文件可能同时存在，但启用 AOF 时 Valkey 从 AOF 恢复，因此不接受仅凭 key 存活而没有 AOF 断言的结论。
- **持久化重启前重置生成的配置**：缩容到 0 后，持久化的 Sentinel peer 列表会让有序扩容对不存在的主机名做 DNS 解析并阻塞探针，形成启动死锁（已作为产品 finding 记录）。E2E 用 Job 只删除 `server/valkey.conf` 与 `sentinel/valkey-sentinel.conf`，保留 AOF/RDB，因此验证数据面持久化而不是把配置持久化的缺陷当成通过。
- **优雅切换进核心档，强制切换进扩展档**：前者走生产 preStop 路径且较快；后者受 60 秒 `down-after` 约束，只放 main/tag/cron。
- **破坏性操作前要求副本确认**：`persistence`、`scale` 写入后使用 `WAIT 2 5000`；强制切换只验证恢复和新写入，不承诺异步复制下的数据零丢失。
- **`upgrade` 不验证跨多次滚动的数据存活**：未改 values 的 Helm upgrade 仍可能滚动 Pod，默认 Chart 无持久化；该场景验证密码保持、release 状态、拓扑和代理可写，数据持久化交给 `persistence`。无变更仍滚动记录为产品 finding。
- **强制切换用 `run_id` 而不是 Pod 名判断新主**：强制删除后同一个 ordinal 可能被重新选主，进程身份比 Pod 名可靠。
- **`scale` 直接扩缩 StatefulSet**：Helm 改 `replicas` 会同时滚动所有 Pod 并触发 Sentinel 启动死锁（产品 finding）；直接 scale 验证数据/拓扑增长，Chart 渲染回归覆盖 `replicas` 值。
- **发布等待 E2E**，与 Registry 一致。
- **Chart 渲染回归独立于集群**（`make test-chart`），在 PR 上即使 E2E agent 不可用也能快速验证 Chart 形状。

## 10. 留给实现者

- 选择 CI e2e agent 上可用的 kind 版本；宿主 kind 是权威的，记录实际版本和节点镜像，不固定。
- 选择固定密码的具体值（必须满足 `init.sh` 的字符集），以及 `values.yaml` 中是否显式写 `imagePullPolicy`（已决定同时用 `--set` 保证）。
- 决定 `e2e-extended` 的 runner 超时与产物保留策略。
- 决定是否再增加 `metrics` 独立场景，或在 `install` 内断言即可（当前设计选后者）。
- 决定是否需要为 `scale` 补一个 `replicas=1` 的单副本自举场景（当前不纳入）。

## 11. 风险

- **镜像构建与 OCI 依赖**：`make podman-build` 需要 Woodpecker 注入的 `CODENAME` 基镜像、`DEV_REGISTRY`（两者必填、无默认值）和 `common` Chart 的网络访问；失败应在前置阶段明确报错。
- **强制切换较慢**：生产 `down-after` 60 秒，扩展场景可能耗时 3-4 分钟；只放非 PR 档。
- **PVC 绑定依赖静态 PV**：PV 名称/class/容量必须与 `values-persistence.yaml` 一致；准备 Job 必须早于 Chart 安装；持久化 release 必须在独立 namespace 首次安装，不能通过升级默认 release 启用。
- **kind 单节点**：Pod 被驱逐/重建都在同一节点，无法验证跨节点反亲和；这是刻意的单节点 fixture。
- **缩容到 0 的 preStop**：master 无副本可提升时会等 preStop 超时；持久化 values 的 20 秒 grace period 把这个代价限制在可接受范围。
- **持久化配置的全量重启死锁**：PVC 上持久化的 Sentinel peer 列表在有序扩容时会解析尚不存在的 Pod 主机名并阻塞探针；E2E 在缩容后重置生成的配置文件，保留 AOF 数据，产品侧修复留作后续。若修复启动脚本，应重新评估这个重置步骤。
- **Helm `replicas` 变更的滚动死锁**：改 `replicas` 会同时滚动所有 Pod，Sentinel 看到 peer 端点但无人应答时拒绝自举，探针反复重启。E2E 的 `scale` 因此直接扩缩 StatefulSet；产品侧启动加固留作后续。
- **共享 e2e agent 容量**：构建镜像 + kind + 5 副本扩展场景比纯渲染门禁重；核心档保持 3 副本、单集群。

## 12. 交付顺序

1. `values*.yaml`、`persistent-volumes.yaml`、`test_chart.sh`、`_tests/README.md` 骨架。
2. `e2e_lib.sh` + `valkey-e2e.sh` 的生命周期、preflight、构建/预加载、Chart 安装和 `install` 场景。
3. `auth`、`failover`、`persistence`，完成核心档。
4. 扩展档 `scale`、`upgrade`、`force-failover`。
5. `test_e2e_lib.sh` 假命令单测、CI pipeline、发布门禁、README 证据记录。
6. 在本地一次性 kind 集群上跑通核心档和扩展档，记录命令、工具版本、场景耗时；未在 CI 或等价环境真实跑通前，状态保持“已实现未运行验证”。