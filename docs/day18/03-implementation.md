# Day 18 - 实施：清单逐文件讲解与坑记录

## 新增清单

### `k8s/autoscaling/hpa.yaml`

```yaml
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: order-service-hpa
  namespace: bookstore
spec:
  scaleTargetRef:
    apiVersion: apps/v1
    kind: Deployment
    name: order-service
  minReplicas: 2
  maxReplicas: 4
  metrics:
    - type: Resource
      resource:
        name: cpu
        target:
          type: Utilization      # ← 分母 = Pod 的 cpu requests，不是 limits
          averageUtilization: 70
  behavior:
    scaleUp:
      stabilizationWindowSeconds: 0    # 扩容立即
    scaleDown:
      stabilizationWindowSeconds: 300  # 缩容等 5 分钟（默认值，写明是教学）
```

知识点：

1. **`autoscaling/v2`**（不是 v1/v2beta2）：v1 只支持 CPU，v2 支持多指标+自定义行为。K8s 1.31 里 v2 是稳定版
2. **`behavior` 显式写出**：`scaleDown` 的 300s 是默认值——不写也是它，但写出来文档里能指着说"等 5 分钟是设计不是 bug"。`scaleUp: 0` 同理（默认本来就是 0，显式表达"扩容不等"）
3. **admin 不加**：单副本内部工具，minReplicas 至少 2 才有扩缩意义，为 1 个副本引入 HPA 不值
4. **book 的 metrics 端口 9093 与 HPA 无关**：HPA 走 metrics-server（kubelet summary API），不走应用暴露的 Prometheus 指标——别混

apply 后预期（`kubectl get hpa`）：

```
NAME                 TARGETS   MINPODS   MAXPODS   REPLICAS
order-service-hpa    1%/70%    2         4         2
book-service-hpa     1%/70%    2         4         2
```

刚 apply 时短暂显示 `<unknown>` 是 metrics-server 还没采到数据，30 秒内变百分比。

### `k8s/autoscaling/pdb.yaml`

```yaml
# order/book：2 副本，维护时至少留 1 个
spec:
  minAvailable: 1
  selector:
    matchLabels:
      app: order-service

# admin：单副本反例——绝不能写 minAvailable: 1
spec:
  maxUnavailable: 1
  selector:
    matchLabels:
      app: admin-service
```

知识点：

- **selector 必须与 Deployment 的 `spec.template.metadata.labels` 匹配**，否则 PDB 挂空（`kubectl get pdb` 的 CURRENT PODS 为 0）
- `minAvailable` 和 `maxUnavailable` 二选一；写 `minAvailable: 1` 对单副本 = 永远不可驱逐 = drain 卡死
- PDB 不主动做任何事，只在 **Eviction API** 被调用时起作用（`kubectl drain`、集群升级都走它）

### `k8s/network/default-deny.yaml`

```yaml
spec:
  podSelector: {}          # 本命名空间所有 Pod
  policyTypes:
    - Ingress              # 只管入站，Egress 不声明 = 不管
  # 没有 ingress 规则 = 一律拒绝
```

一个字段的语义要抠准：`policyTypes` 声明"这条策略管理哪些方向"——只写 `Ingress` 时，Pod 的出站不受任何影响。**最后一个 apply**（见下文顺序）。

### `k8s/network/allow-gateway.yaml`（CiliumNetworkPolicy ⚠️）

```yaml
apiVersion: cilium.io/v2          # ← 不是 networking.k8s.io/v1！
kind: CiliumNetworkPolicy
spec:
  endpointSelector:               # ← 不叫 podSelector，CNP 用 endpointSelector
    matchLabels:
      app: order-service
  ingress:
    - fromEntities:               # ← 标准 NP 没有的维度：保留身份选择器
        - ingress                 #    reserved:ingress = Gateway 数据面
      toPorts:
        - ports:
            - port: "8080"        # ← CNP 里端口是字符串
              protocol: TCP
```

**这是本日改动风险最高的文件**，三组对照实验的结论（详见 02-architecture 决策 1）：

```
ipBlock 172.19.0.0/16  → DENIED
ipBlock 10.42.0.0/16   → DENIED
ipBlock 0.0.0.0/0      → DENIED     ← 连全网段都匹配不上
fromEntities: [ingress] → FORWARDED ✅
```

坑点备忘：

- CNP 与标准 NP 是**叠加**语义，任一放行即放行——所以 gateway 文件只写 ingress 身份这一路，其他流量靠标准 NP
- `endpointSelector`/`fromEntities`/`toPorts[].ports[].port` 都是 Cilium 的 schema，与标准 NP 不同名，别照抄
- `kubectl get ciliumnetworkpolicy -n bookstore` 查看（标准 `netpol` 命令看不到它）

### `k8s/network/allow-mesh.yaml`（标准 NP × 5）

按 02 篇依赖矩阵逐条落的 Pod 身份白名单，全部是同一个模式：

```yaml
spec:
  podSelector:
    matchLabels:
      app: postgres-order       # 谁被保护
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector:          # 谁可以连我（同命名空间 Pod 身份）
            matchLabels:
              app: order-service
        - podSelector:
            matchLabels:
              app: admin-service
      ports:
        - protocol: TCP
          port: 5432
```

5 条的分工：order→book:9092/9093、book→postgres-book、order/admin→postgres-order、book→redis、order→rabbitmq:5672。

为什么不用 Service 名做白名单？**NetworkPolicy 没有"按 Service 选来源"的语法**——只能按 Pod 标签（`podSelector`）、命名空间（`namespaceSelector`）或 IP 段（`ipBlock`）。Service 只是转发规则，不是策略对象。

### `k8s/network/allow-debug.yaml`（标准 NP × 5）

kubelet 探针 + port-forward 通道，双网段放行：

```yaml
    - from:
        - ipBlock:
            cidr: 10.42.0.0/16    # Pod 网段（host 身份流量经 cilium_host）
        - ipBlock:
            cidr: 172.19.0.0/16   # k3d 节点网段
```

实测确认：**host 身份的探针流量可以被 ipBlock 匹配**（hubble 显示 `L3-Only INGRESS ALLOWED`）——与 ingress 身份形成鲜明对比，反证问题出在身份维度而非 IP 维度。

另外放行了 rabbitmq:15672（管理台 port-forward）——5672 只给 order（allow-mesh），15672 只给调试通道，职责分开。

## 修改清单

### 资源微调（4 个文件）

| 文件 | 改动 | QoS 变化 |
|---|---|---|
| `k8s/services/order-service.yaml` | requests 100m/128Mi → **150m/192Mi** | Burstable（不变） |
| `k8s/services/book-service.yaml` | 同上 | Burstable（不变） |
| `k8s/database/postgres*.yaml` | requests 拉到 = limits（500m/512Mi） | Burstable → **Guaranteed** |
| `k8s/cache/redis.yaml` | requests 拉到 = limits（200m/128Mi） | Burstable → **Guaranteed** |
| `k8s/messaging/rabbitmq.yaml` | requests 拉到 = limits（1000m/512Mi） | Burstable → **Guaranteed** |

admin-service 不动（非关键路径，且不参与 HPA）。

对照命令（改动前后各跑一次）：

```bash
kubectl get pod -n bookstore \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.qosClass}{"\n"}{end}'
```

### `scripts/k8s-deploy.sh`

**Step 5 追加**（Gateway 之后）：

```bash
    # Day 18：容量管理（HPA + PDB）
    kubectl apply -f k8s/autoscaling/hpa.yaml
    kubectl apply -f k8s/autoscaling/pdb.yaml

    # Day 18：NetworkPolicy（先放行后拒绝——顺序有讲究）
    kubectl apply -f k8s/network/allow-gateway.yaml
    kubectl apply -f k8s/network/allow-mesh.yaml
    kubectl apply -f k8s/network/allow-debug.yaml
    kubectl apply -f k8s/network/default-deny.yaml   # 必须最后
```

**test 子命令追加两段冒烟**：

- HPA：`kubectl get hpa` 有百分比（`<unknown>` 时 WARN 不 FAIL——刚部署时 metrics 未采到是常态）
- NetworkPolicy：数标准 NP ≥9 条、CNP ≥2 条（数量不对 = 有文件没 apply）

### `Taskfile.yml`

```yaml
  k8s-load:
    desc: "HPA load test - usage: task k8s-load [concurrency] [seconds] (default 30 60)"
    cmd: bash scripts/k8s-load.sh {{.CLI_ARGS}}
```

### 新增 `scripts/k8s-load.sh`

宿主机没有 hey/ab/wrk，不引新依赖：python3（标准库）签 JWT + `xargs -P` 并发 curl 循环。

```bash
# 用法
bash scripts/k8s-load.sh 30 90     # 30 并发 × 90 秒
task k8s-load                      # 默认 30 × 60
```

流程：签 JWT（密钥 = order-secret 的 `JWT_SECRET`）→ 每轮 `seq $CONCURRENCY | xargs -P $CONCURRENCY` 并发 POST `/api/v1/orders` → 每轮等齐再发下一轮（避免无脑打爆连接）→ 结束打印"缩容要等 5 分钟"提示。

压测端点选下单而非 `/health`：链路是 HTTP → gRPC book → serviceauth → RabbitMQ → 双库，更容易把 CPU 顶上去；书库存量用 `stock=100000` 的 INSERT 造好，压测不会把库存打穿。

## 实施顺序与每步验证（实测记录）

| # | 步骤 | 实测结果 |
|---|---|---|
| 1 | apply hpa.yaml | `kubectl get hpa` 30s 内从 `<unknown>` 变 `1%/70%` ✅ |
| 2 | 造数 + JWT + 压测 30×90s | **order 2→3，峰值 75%/70%** ✅；book 升到 35% 未触发 |
| 3 | 资源微调 + QoS 对照 | 有状态 4 个 Burstable→Guaranteed，服务 Burstable 不变，全部 rollout 成功无重启 ✅ |
| 4 | apply allow-* 三条 | 全链路（Gateway 下单）通 ✅，**但发现白名单模式立即生效**（见坑 2） |
| 5 | 最后 apply default-deny | 探针全活 1/1、Gateway 200、下单链路通 ✅；反向 curl Pod → 超时 + Hubble `INGRESS DENIED`/`DROPPED` ✅ |
| 6 | apply pdb.yaml + 驱逐演示 | 第一个驱逐 `Success`，第二个 `TooManyRequests` 被挡，补位恢复 ✅ |
| 7 | 挂 deploy 脚本 + Taskfile | `bash scripts/k8s-deploy.sh test` 四段全过 ✅ |
| 8 | 文档四件套 | 本篇 |
| 9 | 路线图更新 | 02 篇末尾 |

## 坑记录（全部实测）

### 坑 1：标准 NP 的 ipBlock 选不中 Gateway 流量（本日最大坑）

现象：apply allow-gateway（ipBlock 写法）后 Gateway 立刻 `upstream connect error ... connection timeout`。

定位：hubble observe 看到 `10.42.0.175 (ingress) ... INGRESS DENIED`——源身份是 `reserved:ingress`；三组 ipBlock 对照（含 `0.0.0.0/0`）全部 DENIED，`fromEntities: [ingress]` 通过。

对策：`allow-gateway.yaml` 改用 CiliumNetworkPolicy。**以后凡是放行 Gateway → 后端的规则，直接抄这个文件，别再试 ipBlock。**

### 坑 2：只 apply allow 规则 ≠ 无害

计划原以为"先 apply allow 验证无害，最后才 default-deny"。实测：**Pod 一旦被任何 Ingress 策略选中，白名单模式立即生效**——allow 落地那一刻，未放行的路径已经 DENIED（当时 Gateway ipBlock 写法错误，立刻暴露）。

修正后的理解：allow 阶段的"无害"指的是**放行矩阵完整时正向流量不受影响**；default-deny 的作用是兜底（防 allow 写漏），不是"开关"。顺序仍然对：先 allow 后 deny，出错时回滚面最小。

### 坑 3：apply 与 HPA 抢 replicas（计划预告，实测坐实）

压测把 order 扩到 3 后，执行资源微调 `kubectl apply -f k8s/services/order-service.yaml`，`.spec.replicas` 被清单里的 2 打回：

```
HPA REPLICAS 列短暂还显示 3（缓存）→ 下个同步周期读到 2 → 按当前低负载维持 2
```

对策（写进部署脚本注释）：清单里的 replicas 是**初始值语义**；HPA 接管后 apply 不会丢策略（HPA 对象独立），只是副本数会回退再由 HPA 按指标重新接管。日常无感，但压测演示中途别顺手 apply 服务清单。

### 坑 4：缩容"不动"是 300s 稳定窗

压测停止后 order 停在 3 副本约 5 分钟才回落——`behavior.scaleDown.stabilizationWindowSeconds: 300` 的防抖行为。演示时提前说"等 5 分钟"，别让观众以为缩容坏了。

（本日实测里缩容被坑 3 的 apply 打断，未观察到自然回落——300s 语义以 `kubectl describe hpa` 的 `ScalingActive`/文档为准，04 篇给出观察命令。）

### 坑 5：压测端点与库存

压测打的是真下单链路（会写双库、扣库存）。书必须先 INSERT `stock=100000` 的书（Day 16/17 的 SQL 改一个数字），否则几十单就把库存扣成负数，gRPC 返回错误——**错误响应的 CPU 消耗远低于成功链路，HPA 可能顶不上去**。

### 坑 6：kubectl delete --raw 写 Eviction 的 heredoc 嵌套

演示驱逐时把 JSON heredoc 嵌进 `||` 分支，shell 把第二个 heredoc 内容当成了命令，报 `json parse error: invalid character 'e'`（解析到的是 `echo ===`）。对策：Eviction JSON 写临时文件，`kubectl create --raw .../eviction -f /tmp/evict.json`，一条命令一件事。

## 回滚手册

```bash
# 网络策略整体回滚（秒级）
kubectl delete networkpolicy -n bookstore
kubectl delete ciliumnetworkpolicy -n bookstore

# 只回滚 default-deny（保留白名单，相当于回到"全通"）
kubectl delete networkpolicy default-deny-ingress -n bookstore

# PDB 回滚
kubectl delete pdb -n bookstore

# HPA 回滚（Deployment 回到手动管理 replicas）
kubectl delete hpa -n bookstore

# 资源微调回滚
git checkout k8s/services k8s/database k8s/cache k8s/messaging && \
  bash scripts/k8s-deploy.sh deploy   # 或手动 kubectl apply
```

下一步：端到端验证与排障手册（04 篇）。
