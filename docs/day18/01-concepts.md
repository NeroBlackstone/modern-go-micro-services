# Day 18 - 容量与边界：为什么副本数不能手写死？

## 从 Day 17 的两块空地说起

Day 17 把网络层立住了（eBPF CNI + Gateway 入口 + Hubble），但回头看集群，还有两块空地：

```
Day 17 结束时的两个问题：

① 容量是静态的
   order-service replicas: 2   ← 手写死在清单里
   book-service   replicas: 2   ← 流量涨了不会动
   admin-service  replicas: 1   ← 节点维护时可能全灭

② 网络是全通的
   bookstore 命名空间里任何 Pod 可以连任何端口
   postgres:5432 对全集群敞开（Day 16 挂账、Day 17 顺延的 NetworkPolicy 至今没实操）
```

本日四个概念正好各管一摊：**HPA** 管自动扩缩，**requests/limits/QoS** 管资源计量，**PDB** 管维护时不全灭，**默认拒绝** 管网络边界。

## 一、HPA：让副本数跟着负载走

**HorizontalPodAutoscaler** 是一个持续工作的控制器：读 Pod 的实际指标，和目标值比较，调 Deployment 的 replicas。

```
              每 ~15 秒采样一次
                 │
                 ▼
  metrics-server ──▶ HPA 控制器 ──▶ 对比 target
  （kubectl top    （K8s 内置）      │
    的数据源）                      ▼
                     当前利用率 75% > 目标 70%
                     → replicas 2 → 3
```

三个必须搞清的语义：

1. **利用率的分母是 requests，不是 limits**。`averageUtilization: 70` 的意思是"实际 CPU 用量达到 requests 的 70%"。requests=100m 时 70m 就触发；requests 上调到 150m，触发线变成 105m——**requests 直接决定 HPA 的灵敏度**，这就是为什么本日要一起调资源。
2. **扩容立即生效，缩容默认等 300 秒**。缩容有 `scaleDown.stabilizationWindowSeconds`（默认 300s）：期间的最高水位决定是否缩。所以压测停了要等约 5 分钟才看到副本回落——**这是防抖设计，不是坏了**。
3. **前置条件是 metrics-server**。没有它，HPA 显示 `<unknown>`，什么都不会发生。k3s 内置了它，本集群开箱即用。

本仓库只给 order/book 加 HPA；admin 是单副本内部工具，加了意义不大（minReplicas=2 起步的服务才有扩缩的本钱）。

## 二、requests / limits / QoS：三个容易混的账

```
                    ┌─────────────────────────────────────┐
  limits: 500m ──── │████████████████████████ 超了被节流/杀 │  ← 天花板
                    │                                     │
  requests: 150m ── │██████                              │  ← 调度份额 + HPA 分母
                    │                                     │
  实际用量（浮动）   │██████████████                      │
                    └─────────────────────────────────────┘
```

- **requests = 预算**：调度器按它挑节点（"这台机器还得有 150m 空余才放得下"）；HPA 拿它当分母
- **limits = 天花板**：CPU 超了被节流（不杀进程），内存超了被 OOMKill（杀进程）
- **QoS 三档**（`kubectl get pod -o jsonpath='{.status.qosClass}'`）：

| 档位 | 条件 | 节点内存压力下的命运 |
|---|---|---|
| **Guaranteed** | 每个容器 requests = limits | 最后被驱逐 |
| **Burstable** | 有 requests 但 < limits | 中间 |
| **BestEffort** | 完全不写 resources | 最先被杀 |

Day 17 及之前全部是 Burstable。本日的策略是**按角色分档**：

- **有状态组件**（postgres×2 / redis / rabbitmq）→ 拉到 **Guaranteed**：它们被 OOMKill 的代价最大（数据面），且流量平稳不会浪费预算
- **关键路径服务**（order / book）→ 保持 **Burstable**，但 requests 上调一档（100m→150m）：服务要允许突发，同时给 HPA 一个合理的基数
- **admin** → 不动

## 三、PDB：给"自愿驱逐"装闸门

先分清两种驱逐：

```
非自愿（Node OOM、硬件故障、节点 NotReady）
  → PDB 管不着，该挂还是挂

自愿（kubectl drain、集群升级、节点缩容）
  → 调 Eviction API → PDB 先过一遍：
      "这次驱逐会让可用 Pod 低于 minAvailable 吗？"
      会 → 拒绝（429 TooManyRequests）
      不会 → 放行
```

所以 PDB **只保护计划内维护**——它的价值是：运维 drain 节点做升级时，K8s 替你保证"服务至少剩几个"。

关键的反例教学——**admin 只有 1 副本**：

```yaml
# ❌ 错误写法：minAvailable: 1
# 单副本服务"永远不可驱逐"→ kubectl drain 直接卡死，且无法恢复
```

单副本要么不设 PDB，要么 `maxUnavailable: 1`（明确"允许这一个挂"）。本仓库 admin 用后者，语义是"我知道它只有一个，别拦着运维"。

与 HPA 的分工要记牢：**HPA 管流量涨了自动加（非自愿扩容），PDB 管维护时别全杀了（自愿驱逐闸门）**——一个对内一个对外，互不替代。

## 四、默认拒绝：白名单是唯一可靠的边界

K8s NetworkPolicy 的核心语义只有一句话：

```
Pod 一旦被任何一条含 Ingress 的策略选中 → 进入白名单模式：
    策略里列出的来源 → 放行
    没列出的一切     → 拒绝（无论你有没有写"拒绝"）
```

所以结构永远是两步：**先拒后放**——

```yaml
# 第一步：default-deny（podSelector: {}，不列任何来源）
#   → 全员进入"默认拒绝入站"
# 第二步：allow-*（按依赖矩阵逐条放行）
#   → 白名单一条条加回来
```

顺序有讲究：**先 apply allow 规则验证无害，最后才 apply default-deny**——因为第一步 apply 完，白名单模式就已经生效了（本日实测：allow 一落地，没放行的路径立刻 DENIED）。出问题 `kubectl delete networkpolicy -n bookstore` 秒回滚。

本日只做 **Ingress 方向**（谁能连我）。Egress 白名单（禁 Pod 直连外网）是另一个维度，留作后续。

## 本日实测预告（详见 02/03 篇）

标准 NetworkPolicy 有一个所有文档都不明说的坑，Day 18 用三组对照实验实锤了：

```
Gateway（cilium-envoy，hostNetwork）转发到后端的流量，源身份是 reserved:ingress
  ❌ ipBlock 172.19.0.0/16   → DENIED
  ❌ ipBlock 10.42.0.0/16    → DENIED
  ❌ ipBlock 0.0.0.0/0       → DENIED（连全网段都匹配不上！）
  ✅ CiliumNetworkPolicy fromEntities: [ingress] → FORWARDED
```

**标准 NP 的 from 语义选不中保留身份**——Gateway 放行必须用 Cilium CRD。这是"以 Hubble verdict 为准"的最好例子：别猜，看判决。

## 概念与本日交付物的对应

| 概念 | 清单 | 验证方式 |
|---|---|---|
| HPA | `k8s/autoscaling/hpa.yaml` | 压测看 2→N，停压看缩回 |
| requests/QoS | `k8s/services/*.yaml`、有状态组件清单 | `qosClass` 对照 |
| PDB | `k8s/autoscaling/pdb.yaml` | eviction API 驱逐演示 |
| 默认拒绝 | `k8s/network/*.yaml` | 正向全通 + 反向超时 + Hubble 判决 |

下一步：依赖矩阵如何变成策略设计（02 篇），以及每个文件逐行讲解（03 篇）。
