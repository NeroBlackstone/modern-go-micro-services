# Day 18 - 架构设计：从依赖矩阵到策略边界

## 本日改造全景

```
Day 17 结束                          Day 18 结束
┌──────────────────────────┐        ┌──────────────────────────────────┐
│ 容量：静态                │        │ 容量：自动                        │
│  · replicas 手写死        │  ──▶   │  · HPA: order/book 2→4 (CPU 70%) │
│  · 全是 Burstable         │        │  · QoS: 有状态 Guaranteed        │
│  · 无 PDB                 │        │  · PDB: minAvailable=1           │
│                          │        │                                  │
│ 网络：全通                │        │ 网络：白名单                      │
│  · 任何 Pod 连任何端口     │  ──▶   │  · default-deny 入站             │
│  · NetworkPolicy 挂账     │        │  · 依赖矩阵逐条放行              │
│                          │        │  · Gateway 放行走 Cilium CNP     │
└──────────────────────────┘        └──────────────────────────────────┘
```

清单结构新增两个目录：

```
k8s/
├── autoscaling/
│   ├── hpa.yaml          # order + book 的 HPA（autoscaling/v2）
│   └── pdb.yaml          # order/book/admin 的 PDB
└── network/
    ├── default-deny.yaml # 命名空间级：拒绝所有入站（最后 apply）
    ├── allow-gateway.yaml# Gateway → order/admin（CiliumNetworkPolicy！）
    ├── allow-mesh.yaml   # 服务间依赖（标准 NP，Pod 身份）
    └── allow-debug.yaml  # kubelet 探针 + port-forward 通道
```

## 一、依赖矩阵：策略的唯一蓝本

NetworkPolicy 不是拍脑袋写的，先把"谁能连我"grep 一遍代码得出完整矩阵：

### 入站矩阵（谁能连我）

| 目标 | 端口 | 允许来源 | 放行文件 |
|---|---|---|---|
| order-service | 8080 | Gateway（ingress 身份）、kubelet 探针、port-forward | allow-gateway + allow-debug |
| admin-service | 8084 | 同上 | allow-gateway + allow-debug |
| book-service | 9092 | order-service（gRPC）、探针/调试 | allow-mesh + allow-debug |
| book-service | 9093 | metrics 抓取（Day 20 Prometheus 预留）、调试 | allow-mesh + allow-debug |
| postgres-book | 5432 | book-service | allow-mesh |
| postgres-order | 5432 | order-service、admin-service | allow-mesh |
| redis | 6379 | book-service | allow-mesh |
| rabbitmq | 5672 | order-service（producer） | allow-mesh |
| rabbitmq | 15672 | 管理台调试（port-forward） | allow-debug |

两个 grep 结论值得记录：

- **admin/book 都不连 RabbitMQ**（代码里只有 order 有 producer）→ rabbitmq:5672 只放 order
- **book-service 有两个端口**：9092 gRPC 是业务面，9093 metrics 是观测面——Day 20 Prometheus 来了要抓 9093，白名单提前留好

### 出站方向

**本日不做**（明确的范围红线）：Egress 白名单（比如禁 Pod 直连外网）留作后续。K8s NetworkPolicy 可以只声明 `policyTypes: [Ingress]`，出站完全不管。

## 二、Gateway source 身份：三组对照实验定案

这是本日最重要的实测。Day 17 的 Hubble 观察留下一个疑问：**Envoy 转发到后端的流量，源到底是谁？**

```
实测 hubble observe --to-port 8080：

10.42.0.175 (ingress) -> order-service:8080   ← 源身份 reserved:ingress
10.42.0.175 (host)    -> order-service:8080   ← kubelet 探针，源身份 host
```

`10.42.0.175` 是节点的 `cilium_host` 接口——cilium-envoy 是 hostNetwork，转发流量带着宿主侧 IP，但身份不是 host 也不是任何 Pod，而是保留身份 **`reserved:ingress`**。

对这种身份，标准 NetworkPolicy 的三种写法逐一试错（以 Hubble verdict 为准）：

| # | 写法 | 结果 | 判决 |
|---|---|---|---|
| 1 | `ipBlock: 172.19.0.0/16`（节点网段） | ❌ | `INGRESS DENIED` |
| 2 | `ipBlock: 10.42.0.0/16`（Pod 网段，覆盖 10.42.0.175） | ❌ | `INGRESS DENIED` |
| 3 | `ipBlock: 0.0.0.0/0`（全网段！） | ❌ | `INGRESS DENIED` |
| 4 | **CiliumNetworkPolicy `fromEntities: [ingress]`** | ✅ | `FORWARDED` + HTTP 200 |

```
为什么 ipBlock 连 0.0.0.0/0 都不行？

标准 NP 的 ipBlock 匹配的是"包的源 IP 属于该网段"。
但 reserved:ingress 身份的流量在 Cilium 策略引擎里走的是
身份匹配路径，不是 IP 匹配路径——ipBlock 分支根本不参与判决。
（同 IP 的 host 身份探针流量却能被 ipBlock 放行，正好反证
 问题出在身份而非 IP。）

CiliumNetworkPolicy 的 fromEntities 是显式的身份维度选择器：
fromEntities: [ingress] = "放行 ingress 保留身份"，语义严丝合缝。
```

### 决策 1：allow-gateway 用 CiliumNetworkPolicy，其余用标准 NP

```
                    ┌──────────────────────────────────┐
  Gateway 流量       │ CiliumNetworkPolicy              │
  (reserved:ingress) │   fromEntities: [ingress]        │  ← CRD，Cilium 特有
                    ├──────────────────────────────────┤
  服务间流量         │ 标准 NetworkPolicy               │
  (Pod 身份)         │   namespaceSelector+podSelector  │  ← 可移植，稳定
                    ├──────────────────────────────────┤
  探针/调试流量      │ 标准 NetworkPolicy               │
  (host 身份)        │   ipBlock: 10.42.0.0/16 等       │  ← 实测 host 身份可被 ipBlock 匹配
                    └──────────────────────────────────┘
```

为什么不用 CNP 一统天下？**能用标准 NP 的地方就用标准 NP**——它是 K8s 官方 API，换 CNI 不用改；CNP 只在标准语义表达不了的地方（fromEntities）出场。两者是**叠加**语义：任一策略放行即放行。

（Day 17 计划把 CiliumNetworkPolicy 归入"Day 22 Service Mesh 再上"，指的是 L7 授权（HTTP 层方法/路径级）；本日的 L3 身份放行是 NetworkPolicy 补债的必要组成，不算越界。）

### 决策 2：探针放行走 ipBlock，实测确认不误杀

kubelet 健康检查的源身份是 `host`（实测可被 ipBlock 匹配）。`allow-debug.yaml` 用 `ipBlock: 10.42.0.0/16 + 172.19.0.0/16` 双网段放行三个服务的探针端口。default-deny 落地后实测：**全部 Pod 保持 1/1 Ready，restarts 无增长**——Cilium 没有误杀探针。

## 三、策略结构：先拒后放的落地顺序

```
时间线（每步可独立验证、可回滚）：

① apply allow-gateway + allow-mesh + allow-debug
   → 此刻白名单模式已生效（Pod 被任一 Ingress 策略选中即收紧）
   → 验证：Gateway 下单全链路仍通、探针存活
   → ⚠️ 实测发现：allow 一落地，未放行路径立刻 DENIED
      （计划原以为"只 apply allow 无害"——不完全对，白名单已经生效，
       但因为放行矩阵完整，正向流量不受影响）

② apply default-deny（podSelector: {}，只列 Ingress）
   → 双保险：即使某条 allow 写漏了，兜底也是拒绝而非全通
   → 验证：正向全通 + 反向超时 + Hubble 看到 DENIED/DROPPED

③ 出问题的回滚：
   kubectl delete networkpolicy -n bookstore     # 删标准 NP
   kubectl delete ciliumnetworkpolicy -n bookstore  # 删 CNP
```

验证三板斧（04 篇有完整命令）：

- **正向**：Gateway curl + JWT 下单全链路仍通
- **反向**：临时 curl Pod 打 `postgres-order:5432` → 超时（exit 28），Hubble `policy-verdict:none INGRESS DENIED` + `Policy denied DROPPED`
- **观测**：Hubble UI（localhost:12000）肉眼看 bookstore 视图的流和判决

## 四、容量层设计

### HPA 参数（实测定案）

| 项 | order-service | book-service | admin-service |
|---|---|---|---|
| minReplicas | 2（=现状） | 2（=现状） | 不加 HPA |
| maxReplicas | 4 | 4 | — |
| 指标 | CPU 70%（分母=requests=150m） | 同左 | — |
| scaleUp 稳定窗 | 0s（立即扩） | 同左 | — |
| scaleDown 稳定窗 | 300s（默认，防抖） | 同左 | — |

maxReplicas 定 4 的依据：单节点集群，30 并发压测实测 2→3 就把利用率从 1% 拉到 75%，扩到 4 已有余量；贪 6 会让节点上的 requests 总和逼近容量（order 4×150m + book 4×150m + 有状态 Guaranteed 2.2 core ≈ 3.4 core）。

### 资源分档（QoS 设计）

```
Guaranteed（requests = limits）          Burstable（requests < limits）
├─ postgres-book   500m / 512Mi         ├─ order-service 150m→500m / 192Mi→256Mi
├─ postgres-order  500m / 512Mi         ├─ book-service  150m→500m / 192Mi→256Mi
├─ redis           200m / 128Mi         └─ admin-service  50m→250m / 64Mi→128Mi（不动）
└─ rabbitmq        1000m / 512Mi
   ↑ 数据面，OOMKill 代价最大            ↑ 业务面，要允许突发
   ↑ 流量平稳，预算不浪费                ↑ requests 兼作 HPA 分母
```

### PDB 分档

| 服务 | 策略 | 理由 |
|---|---|---|
| order/book（2 副本） | `minAvailable: 1` | 滚动维护时至少保 1 个 |
| admin（1 副本） | `maxUnavailable: 1` | 反例：`minAvailable: 1` 会让单副本永远不可驱逐，drain 卡死 |

### apply 与 HPA 抢 replicas 的坑（实测记录）

`kubectl apply` 带着清单里的 `replicas: 2`，会把 HPA 扩出来的 3 打回 2：

```
压测中 HPA 扩到 3 → 执行资源微调 apply → Deployment .spec.replicas 被改回 2
（HPA 控制器下个同步周期会按指标重新接管）
```

对策：清单里的 replicas 只当"初始值"理解；日常改资源用 apply 没问题（HPA 会接管回来），但要**知道**这个行为，别看到副本回退就慌。

## 五、路线图更新（Day 17 遗留债的了结）

```
Day 16 挂账 ──┐
Day 17 顺延 ──┴─▶ Day 18：NetworkPolicy 落地 ✅（本日还清）

Day 17 遗留的技术债状态：
  · HTTP 明文入口（TLS）          → 留给 Day 21 前后
  · book gRPC 未走网关            → GRPCRoute experimental，暂不动
  · NetworkPolicy 已就绪但未实操  → ✅ 本日还清
  · 容量静态（无 HPA/PDB/资源治理）→ ✅ 本日还清

后续路线（与学习者确认过的顺位）：
  Day 19  Helm Charts 打包
  Day 20  监控栈（Prometheus 抓 book:9093 已在白名单预留）
  Day 21  认证体系（Oathkeeper ForwardAuth 挂 Gateway listener）
  Day 22  Cilium Service Mesh（L7 授权：CNP 的 fromToRules/HTTP 规则）
```

## 范围红线（明确不做）

- ❌ Egress 网络策略、CNP 的 L7 授权 → Day 22
- ❌ VPA / KEDA / Cluster Autoscaler（单节点 k3d 无意义）
- ❌ LimitRange / ResourceQuota（可在学完本日后自行扩展）
- ❌ metrics-server 之外的监控栈 → Day 20
- ❌ 改动服务代码（本日纯 K8s 清单层）

下一步：每个文件逐行讲解 + 部署脚本改造 + 全部坑记录（03 篇）。
