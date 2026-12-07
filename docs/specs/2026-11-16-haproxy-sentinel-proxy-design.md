# 使用 HAProxy 3.4.0 替换 valkey-sentinel-proxy 设计

日期：2026-11-16
状态：已确认（2026-11-16）

## 背景

当前镜像在每个 Valkey Pod 中运行 proxy、server、sentinel 和 metrics 四个容器。代理容器通过 `valkey-sentinel-proxy` 查询 Sentinel，并在 `16379` 端口向不支持 Sentinel 的客户端提供单一主节点入口。

本次以 HAProxy 3.4.0 替换 `valkey-sentinel-proxy` 2.1.0。路由机制参考 Valkey 官方 Helm Chart 1.0.0：候选节点必须同时被自身报告为 `role:master`，并被 Sentinel 多数派认定为主节点。该机制不需要独立 watcher 进程。

## 目标

- 使用 HAProxy 3.4.0，且明确固定该版本。
- 保持现有 sidecar 拓扑和 `drycc-valkey:16379` 客户端入口不变。
- 保持 Valkey、Sentinel、metrics、认证和复制配置职责不变。
- 主节点切换后自动路由到新主，不依赖客户端支持 Sentinel。
- 使用节点角色与 Sentinel 多数派共同确认唯一主节点，避免新连接写入尚未降级的旧主。
- 支持 StatefulSet Pod IP 变化和可配置的副本数量。
- 增加正常代理、受控故障切换和 Sentinel 多数派语义的自动化验证。

## 非目标

- 不引入独立 HAProxy Deployment 或新的客户端 Service。
- 不改变 Sentinel 的选主、复制、quorum 和超时配置。
- 不增加只读副本负载均衡、Valkey Cluster、TLS 或新的 ACL 模型。
- 不引入 Sentinel watcher、HAProxy Data Plane API 或配置 reload 控制进程。
- 不承诺消除异步复制和网络分区下所有已确认写入丢失。
- 不处理与本次替换无关的 Valkey 配置或 Chart 重构。

## 总体架构

```text
客户端
  |
  | drycc-valkey:16379
  v
任一 Valkey Pod 中的 HAProxy sidecar
  |
  | 仅选择同时满足以下条件的唯一节点：
  | 1. AUTH + INFO replication 返回 role:master
  | 2. 多数 Sentinel 返回该节点的 announce 名称
  | 3. 其他节点未同时获得 Sentinel 多数派
  v
当前 Valkey 主节点:6379
```

Sentinel 继续负责监控、选主和复制拓扑调整。HAProxy 负责健康检查、唯一主节点路由和客户端连接切换。每个 sidecar 独立检查所有 Valkey 与 Sentinel Pod，不需要互相协调。

## 配置生成与启动

新增 `rootfs/scripts/haproxy-config.sh`，由 `valkey-start proxy` 调用。脚本从环境变量生成 `/data/proxy/haproxy.cfg`，执行 `haproxy -c` 校验后再前台启动 HAProxy。

输入：

- `DRYCC_VALKEY_REPLICAS`：由 Helm 的 `.Values.replicas` 注入，必须是正整数。
- `DRYCC_VALKEY_PASSWORD`：同时用于 Valkey 默认用户和当前 Sentinel `requirepass` 认证，沿用现有认证模型。
- `POD_NAMESPACE`：通过 Kubernetes downward API 注入。
- `DRYCC_VALKEY_CLUSTER_DOMAIN`：默认 `cluster.local`，通过新增 Chart 值 `clusterDomain` 配置。
- `SERVER_PORT`、`SENTINEL_PORT`：沿用现有默认值 6379 和 26379。

第 `i` 个节点使用：

- HAProxy server 名称及 Sentinel 期望的 announce 名称：`drycc-valkey-<i>.drycc-valkey`。
- HAProxy 连接地址：`drycc-valkey-<i>.drycc-valkey.<namespace>.svc.<clusterDomain>`。

后端使用完整 DNS 名称，避免 HAProxy 内部 resolver 不依赖 libc search domain。配置中的密码写成 HAProxy 环境变量引用，不写入明文；配置文件权限设为仅所有者可读写。

## HAProxy 配置

### 公共设置

- `maxconn 4096`。
- `mode tcp`，`retries 3`。
- `timeout connect 5s`，`timeout client/server 1m`。
- `timeout tunnel 24d`，保护 Pub/Sub 等长连接。
- 启用客户端和服务端 TCP keepalive。
- resolver 读取 `/etc/resolv.conf`，运行期更新 Pod 地址。

### 客户端与健康探针前端

- `valkey_write` 监听 `*:16379`，默认进入 `valkey_master` 后端。
- `health` 监听 `*:8404`，以 HTTP `/healthz` 由 HAProxy 自身响应。
- Kubernetes startup、liveness、readiness 探针均使用 `/healthz`，不将探针流量转发到 Valkey，也不因暂时无主而重启 HAProxy。

### Valkey 角色检查

每个候选节点执行：

1. 建立 TCP 连接。
2. `AUTH <password>`，期望 `+OK`。
3. 发送 `INFO replication` 和 `QUIT`。
4. 期望响应包含 `role:master`，随后读取 `+OK`。

`QUIT` 与 `INFO` 连续发送，使副本检查无需等待检查超时才失败。所有 server 使用 `init-state down`、`init-addr last,libc,none`、`check inter 2s`、`fall 1`、`rise 1`。主节点角色检查失败后执行 `on-marked-down shutdown-sessions`，关闭已有会话并促使客户端重连。

### Sentinel 多数派检查

为每个候选 Valkey 节点建立独立的 `sentinel_master_<i>` 后端，其中每个 Sentinel server 执行：

1. 建立 TCP 连接。
2. `AUTH <password>`，期望 `+OK`。
3. `SENTINEL get-master-addr-by-name drycc`。
4. 先读取完整响应或错误，再精确匹配候选节点的 announce 名称。

Sentinel 数量与 Valkey 数量相同，均为 `.Values.replicas`。多数派为 `floor(N/2)+1`。Sentinel server 同样采用运行期 DNS、`init-state down`、`fall 1` 和 `rise 1`。

### 唯一主节点路由

`valkey_master` 中所有 server 权重为 0，只通过显式 `use-server` 规则路由。节点 `<i>` 必须满足：

- `srv_is_up(valkey_master/<node-i>)` 为真。
- `nbsrv(sentinel_master_<i>)` 大于等于多数派。
- 其他每个候选节点的 Sentinel 支持数均小于多数派。

没有唯一合格节点时，HAProxy 关闭新连接，而不是回退到任意节点。

## 故障与边界行为

| 场景 | 预期行为 |
| --- | --- |
| HAProxy 刚启动或 DNS 尚未就绪 | server 保持 DOWN，后台重试；`/healthz` 正常，数据连接暂时失败 |
| 副本可达但不是主节点 | `role:master` 检查失败，不接流量 |
| Sentinel 已选新主、旧主尚未降级 | 旧主失去 Sentinel 多数派后不再获得新连接 |
| 旧主完成降级 | Valkey 角色检查失败，已有连接被关闭 |
| 两个节点在检查过渡期中似乎都有多数派 | 唯一性条件不成立，不选择任一节点 |
| 多数 Sentinel 不可达 | 拒绝新连接；不猜测主节点 |
| 认证失败或配置无效 | 健康检查失败或启动前配置校验失败，不转发流量 |
| Sentinel 多数派恢复 | 健康检查自动恢复合格主节点，无需 reload |

与 Valkey 官方实现一致，Sentinel 多数派丢失主要阻止新连接；已有连接在 Valkey server 被标记 DOWN 时关闭。异步复制及网络分区导致的数据一致性风险不在本次替换中解决。

## Helm 与镜像变更

- `rootfs/Dockerfile`
  - 用 `HAPROXY_VERSION="3.4.0"` 替换旧代理版本参数。
  - 用 `install-stack haproxy` 替换 `install-stack valkey-sentinel-proxy`。
- `rootfs/bin/valkey-start`
  - `proxy` 命令生成、校验配置并启动 HAProxy。
- `rootfs/scripts/init.sh`
  - 创建 `/data/proxy`，保留现有 server/sentinel 初始化。
- `rootfs/scripts/haproxy-config.sh`
  - 新增配置生成与输入校验。
- `charts/valkey/values.yaml`
  - 新增 `clusterDomain: cluster.local`。
- `charts/valkey/templates/valkey-statefulset.yaml`
  - 注入副本数、namespace 和 cluster domain。
  - 增加 HAProxy health 端口，探针改为 `/healthz`。
- `_test/test.sh`
  - 使用与 Kubernetes 相同的稳定节点名称，补充 HAProxy 和故障切换验证。
- `README.md`
  - 简要记录 HAProxy 路由和多数 Sentinel 不可达时的 fail-closed 行为。

不调整 Chart 版本，除非后续另行要求发布。

## 测试与验收

1. Shell 脚本通过 ShellCheck。
2. 生成的三副本及非默认副本数配置均通过 `haproxy -c`，多数派计算正确。
3. 镜像中 HAProxy 报告 3.4.0，旧 `valkey-sentinel-proxy` 不再安装。
4. `helm template`/`helm lint` 验证新增环境变量和 HTTP 探针。
5. 通过 `16379` 完成认证、PING、SET/GET 和现有 benchmark。
6. 触发受控 Sentinel failover，确认主地址变化后代理恢复写入，并路由到 Sentinel 当前主节点。
7. 验证角色失效节点的已有连接被关闭，客户端重连后可访问新主。
8. 验证 Sentinel 多数派不可达时新连接失败，恢复后代理自动恢复。
9. 现有 server、Sentinel、replica 和 metrics 检查保持通过。
10. 在当前环境执行可用的构建与集成测试；CI 继续覆盖 linux/amd64 和 linux/arm64。

## 参考

- HAProxy 官方 Redis 健康检查：https://www.haproxy.com/blog/haproxy-advanced-redis-health-check
- Valkey 官方 HAProxy 配置：https://github.com/valkey-io/valkey-helm/blob/valkey-1.0.0/valkey/templates/haproxy-configmap.yaml
- Valkey Helm Chart 1.0.0：https://valkey.io/blog/valkey-helm-1.0.0-ga
- HAProxy 3.4 配置文档：https://docs.haproxy.org/3.4/configuration.html
