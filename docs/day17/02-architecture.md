# Day 17 - 架构设计：入口流量的完整路径

## 本日改造全景

```
Day 16 结束                          Day 17 结束
┌──────────────────────────┐        ┌──────────────────────────────────┐
│ k3d + k3s 默认网络栈      │        │ k3d + Cilium                     │
│  · flannel (CNI)         │        │  · Cilium eBPF (CNI+Service+策略) │
│  · kube-proxy (iptables) │  ──▶   │  · kube-proxy 已移除              │
│  · k3s 内置 NP 执行器     │        │  · 内置 NP 执行器已移除            │
│                          │        │                                  │
│ 入口：无（port-forward）  │        │ 入口：Gateway API (Cilium 实现)   │
│                          │        │  · :80 ← k3d loadbalancer        │
│                          │        │  · Host 分发 order/admin         │
│                          │        │  · Hubble relay + UI 打开         │
└──────────────────────────┘        └──────────────────────────────────┘
```

**必须推倒重来**：Cilium 是 CNI，不能在 flannel 集群里"加装"——Day 16 的集群已删除，`task k8s-deploy` 重建。所有 K8s 清单（namespace、Deployment、ConfigMap……）原样复用，**只有网络层和入口层是新的**。

## 入口流量的完整路径

一次 `curl http://order.bookstore.local/health` 在本仓库要经过这些跳：

```
① 本机 curl
      │  Host: order.bookstore.local
      ▼
② k3d loadbalancer 容器（host :80 映射进来）
      │  转发到所有 server 节点的 :80
      ▼
③ server 节点 :80
      │  谁在接 80？Cilium eBPF（kubeProxyReplacement）：节点 IP:80 直接命中
      │  LoadBalancer Service 规则（cilium service list 可见），包在网卡层
      │  就被截走——k3s 的 klipper-lb（svclb Pod）虽也占着 hostPort，
      │  实测 iptables 计数器恒为 0，是被旁路的备胎（见决策 6）
      ▼
④ svc/cilium-gateway-bookstore-gateway  (type: LoadBalancer)
      │  这条 LoadBalancer 规则由 Cilium eBPF 执行：包直送本机 Envoy 的
      │  L7 代理端口（127.0.0.1:18639），没有 kube-proxy，
      │  这正是 kubeProxyReplacement 的意义
      ▼
⑤ Envoy（Cilium Gateway 数据面 Pod）
      │  L7 解析：读 Host 头 → 查 HTTPRoute 规则
      │  Host: order.bookstore.local → 匹配 order-route → order-service:8080
      ▼
⑥ svc/order-service (ClusterIP :8080)
      ▼
⑦ order-service Pod（K8s DNS + eBPF 负载均衡选一个副本）
```

对照 Day 16 的 `port-forward`：那时是"本机直接隧道到 ⑥"，跳过了 ②~⑤——**这四跳就是"入口层"**，路由规则、将来 TLS 终止、Oathkeeper 认证（Day 21）都发生在这一层。

## 关键决策

### 决策 1：`kubeProxyReplacement=true`，kube-proxy 整个下岗

不是炫技——**Cilium Gateway API 官方硬性要求**（Gateway 的 LoadBalancer Service 流量路径依赖 Cilium 的 Service 实现）。连带要求：

| k3s 参数 | 关掉什么 | 为什么 |
|---|---|---|
| `--disable-kube-proxy` | kube-proxy | 不关的话两套 Service 转发（iptables + eBPF）打架 |
| `--flannel-backend=none` | flannel CNI | Cilium 接管 Pod 网络 |
| `--disable-network-policy` | k3s 内置 NP 执行器 | NetworkPolicy 也交给 Cilium，避免双重执行 |

这三条参数来自 Cilium 官方 k3s 安装指南，不是我们发明的。

### 决策 2：Gateway API 而非 Ingress

- Compose 时代的 Traefik Ingress 没有迁移价值（Day 21 才回 Oathkeeper 认证栈）
- 新入口直接上 Ingress 等于**先建一座要拆的桥**；Gateway API 是 K8s 官方继任者，Cilium 对它是一等公民支持（Core conformance 全过）
- 注解驱动 → 资源驱动：路由规则是 `kubectl get httproute` 能看到的 YAML，不是埋在 annotation 里的方言

### 决策 3：hostname 路由，不用路径 rewrite

```
order.bookstore.local/health  ─┐
admin.bookstore.local/health  ─┼─▶ 同一个 :80，按 Host 头分发
（未来）book.bookstore.local   ─┘

对比 Compose：traefik 里也是按 Host 规则路由的——心智模型连续
```

后端收到的路径原封不动（`/health` 还是 `/health`），三个服务**零改造**。代价：测试要带 Host 头（或 hosts 文件），写进 testing guide。

### 决策 4：book-service 暂不过网关

- book 是 **gRPC :9092** + metrics :9093，Gateway API 走 gRPC 要用 `GRPCRoute`（experimental channel，CRD 单独装）
- 本日聚焦 HTTP 入口主线；book 继续 `task k8s-pf` 调试
- 顺带留一个观察：**HTTP 和 gRPC 在入口层的待遇差异**，后面接 mTLS/TLS 时还会遇到

### 决策 5：Gateway API CRD 进仓库（vendor）

```
k8s/gateway/gateway-api-crds.yaml   ← standard channel v1.6.3 全量（~1.2MB）
```

- 版本与 Cilium 1.20.5 文档构建版本对齐（其 docs 用 v1.6.3），避免 CRD 与控制器版本漂移
- 部署时 `kubectl apply --server-side -f`，**不依赖部署时的外网**，且版本可审计——和镜像 pin 版本同理
- 只装 standard channel；GRPCRoute/TCPRoute 等 experimental 资源暂不装（Cilium 检测不到就自动禁用对应功能）

### 决策 6：LoadBalancer Service 的落地方案，以及 klipper-lb 的旁路

Cilium Gateway 会创建 `type: LoadBalancer` 的 Service。**k3s 侧**：k3s 自带的 **klipper-lb**（service LB）见不得 LoadBalancer Service 空着——为它起一个 svclb DaemonSet Pod，用 **hostPort** 占住节点的 80/443。**Cilium 侧**：`kubeProxyReplacement=true` 让 Cilium 把 `节点IP:80` 直接编程进 eBPF Service 表，包一进网卡就直送 Envoy。

两套实现并存时**eBPF 赢**：k3s 的 ServiceLB 控制器不感知 Cilium 照常起 svclb，但实测 svclb Pod 的 iptables DNAT 计数器恒为 0——流量根本不经过它，它是被旁路的备胎。

k3d `--port 80:80@loadbalancer` 之所以能接通，靠的是它把宿主机 :80 映射到**节点容器**的 :80，而节点 :80 正被 Cilium 的 LoadBalancer 规则接住（k3d 默认 Traefik 也是这条暴露路径，Day 15 禁用后端口一直留着）。

```
实际路径：host:80 → k3d-lb → 节点:80 (Cilium eBPF) → Envoy
备胎路径：host:80 → k3d-lb → 节点:80 (svclb hostPort) → clusterIP → Envoy   ← 0 流量
```

验证（连续 curl 后看计数器仍为 0 即旁路成立）：

```bash
kubectl exec -n kube-system -l app=svclb -- \
  iptables -t nat -L PREROUTING -n -v
```

#### klipper-lb 不能整个禁掉：ingress IP 是承重墙

klipper-lb 其实是**两个部件**，旁路的只是数据面：

| 部件 | 作用 | 在本架构中的角色 |
|---|---|---|
| svclb Pod（数据面） | hostPort + iptables DNAT | 被 eBPF 旁路，0 流量 |
| **ServiceLB 控制器（控制面）** | 把**节点 IP 写进** `status.loadBalancer.ingress` | **承重**：Cilium 只为分配了 external IP 的 LoadBalancer Service 编程 `节点IP:80 → Envoy` |

实测（删掉 ingress IP 后立刻）：`cilium service list` 里的 `节点IP:80` 规则消失，`curl` 直接 **connection refused**（k3d-proxy 日志同步 `connect() failed ... upstream: "172.19.0.2:80"`），连 svclb 备胎也没接住；把 ingress IP 写回去，规则和流量同时恢复。链条是：

```
ServiceLB 控制器写 ingress = 节点 IP
        ↓
Cilium 看到 external IP → 编程 节点IP:80 → Envoy
        ↓
k3d-proxy 转发到 节点IP:80 → 通
```

所以 **`--disable=servicelb` 现阶段不能加**——禁掉的是控制面，入口跟着断。真要移除，必须先解决 external IP 的新来源（CiliumLoadBalancerIPPool 分配的 IP 要和 k3d-proxy 的转发目标对上、或改走固定 NodePort、或手工维护 status——各有各的脆），收益只是少两个空转 Pod，不值得。现状"两套并存、数据面旁路、控制面共用"就是最优解。

## 新增目录结构

```
k8s/
├── ...（Day 15/16 全部原样复用）
└── gateway/                          # Day 17 新目录
    ├── gateway-api-crds.yaml         # Gateway API CRDs (vendored, standard v1.6.3)
    ├── gateway.yaml                  # Gateway（监听 :80，gatewayClassName: cilium）
    └── httproutes.yaml               # order-route / admin-route（hostname 分发）
```

GatewayClass 不进仓库：Cilium 安装时 `gatewayAPI.gatewayClass.create=auto` 自动创建名为 `cilium` 的实例——它是"基础设施层"，跟着 Cilium 走，不归应用仓库管。

## 更新后的路线图

| Day | 主题 | 状态 |
|---|---|---|
| 15 | Kubernetes 入门：book-service 栈迁移 | ✅ 已完成 |
| 16 | order/admin 迁移 + ConfigMap/Secret 进阶 | ✅ 已完成 |
| **17** | **Cilium：eBPF CNI、Gateway API 入口、Hubble** | **← 本日** |
| 18 | HPA 自动扩缩容、资源限制、PodDisruptionBudget | 计划 |
| 19 | Helm Charts 打包与参数化 | 计划 |
| 20 | 监控栈迁移（Prometheus / Grafana / Tempo + Hubble 对照） | 计划 |
| 21 | 认证体系迁移（Kratos / Hydra / Keto / Oathkeeper） | 计划 |

顺延说明：Day 16 路线图里把 NetworkPolicy 也挂在 Day 17——本日先保证 CNI + Gateway 主线，NetworkPolicy 留到 Day 18/20 随监控栈一起实操（Cilium 已就位，策略随时可写）。

## 下一步

下一个文档中，我们将逐个讲解 Gateway/HTTPRoute 清单的每一行，以及部署脚本为 Cilium 做的全部改造。
