# Day 17 - 网络的主动权：为什么入口要交给 eBPF + Gateway API？

## 从 Day 16 的"没有入口"说起

Day 15/16 的服务暴露方式是 `kubectl port-forward`——它是开发调试的拐杖，不是架构：

```
Day 16 的访问路径（全部是点对点的临时隧道）：

本机 ──port-forward──▶ svc/order-service:8080
本机 ──port-forward──▶ svc/admin-service:8084
本机 ──port-forward──▶ svc/book-service:9092

问题：
- 每个服务一条隧道，端口靠人记
- 没有统一入口，路由规则（谁能访问什么）无处表达
- 集群内/外两套网络模型，早晚要补课
```

回看 Docker Compose 时代，入口是 Traefik + Oathkeeper（day11~13）；K8s 里这个位置不能一直空着。Day 17 的答案是两个东西一起上：**Cilium**（把网络底层换成 eBPF）和 **Gateway API**（把入口规则标准化）。

## Cilium 是什么：一个 eBPF 程序顶三个组件

先看 Kubernetes 网络里原来有哪几个"谁在干活"：

```
传统实现（Day 15 的集群就是这样的）：

┌─────────────────────────────────────────────────────┐
│  flannel（CNI）                                      │
│  · 给每个 Pod 分 IP、连 VXLAN 隧道                   │
│  · Pod 出节点的包套一层 overlay                      │
├─────────────────────────────────────────────────────┤
│  kube-proxy（Service 实现）                          │
│  · 每个 Service 在每台节点上刷一堆 iptables 规则      │
│  · 访问 clusterIP → 逐条匹配 → DNAT 到某个 Pod IP    │
│  · Service 多了，规则上万条，内核线性匹配，越来越慢    │
├─────────────────────────────────────────────────────┤
│  k3s 内置 network-policy 执行器                      │
│  · 另一套 iptables 规则实现 NetworkPolicy             │
└─────────────────────────────────────────────────────┘
```

**eBPF** 是内核里的可编程钩子：可以在不改内核源码、不重编译的前提下，把自定义程序挂到网络收发包的关键路径上，让内核以接近原生的速度执行你的逻辑。

**Cilium** 的思路：这三件事都是在"收发包路径上做判断/改写"，那就全用 eBPF 程序一次做掉——

```
Cilium（Day 17 之后）：

┌─────────────────────────────────────────────────────┐
│  Cilium = CNI + Service 转发 + 策略执行 + 可观测      │
│                                                     │
│  · Pod 网络：接管 flannel 的活（VXLAN/原生路由）      │
│  · Service：clusterIP 转发写成 eBPF 程序，           │
│             挂在网卡收发路径上，查哈希表而非刷 iptables│
│  · NetworkPolicy：同一套 eBPF 程序里做               │
│  · Gateway API：用内嵌 Envoy 做 L7（HTTP 层）代理    │
│  · Hubble：eBPF 天然看得见每个包，流量观测白送        │
└─────────────────────────────────────────────────────┘
```

三个与本日直接相关的推论：

1. **Cilium 是 CNI**，装它意味着替换 flannel——所以必须**重建集群**（`--flannel-backend=none`），不能往老集群里"加装"
2. **kube-proxy 可以被替换**（`kubeProxyReplacement=true`）：Service 转发不再靠 iptables 规则，直接由 eBPF 完成
3. **Hubble 不是独立系统**：它读的是 Cilium eBPF 程序导出的事件流，所以能回答"哪个 Pod 在和谁通信、HTTP 路径是什么"这类问题

## Gateway API：Ingress 的继任者

### Ingress 的问题（为什么社区不再推它）

Day 15 提过 IngressClass 但没用——这里补上原因：

```
Ingress 的典型形态：

apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  annotations:
    traefik.ingress.kubernetes.io/router.middlewares: ...   # ← Traefik 方言
    nginx.ingress.kubernetes.io/rewrite-target: /          # ← nginx 方言
spec:
  rules:
    - host: order.bookstore.local
      http:
        paths:
          - path: /
            backend: { service: { name: order-service } }   # ← 一个对象包打天下
```

问题清单：

- **注解方言**：路由、重定向、限流全靠各家 ingress controller 的私有注解，换实现就要重写
- **单对象多角色**：谁都能改一个 Ingress 对象，没有权限分层
- **表达力有限**：header 匹配、流量拆分、gRPC 路由等标准能力缺失

### Gateway API 的角色模型

Gateway API（SIG-Network 官方项目，Ingress 的精神续作）把"入口"拆成三层，**每层对应一类人**：

```
GatewayClass（基础设施提供者声明："我能提供什么样的网关"）
    │        本仓库用 Cilium 自动创建的 "cilium" 这个 Class
    ▼
Gateway（集群运维声明："我在这里开一个入口，监听 :80"）
    │        bookstore-gateway
    ▼
HTTPRoute（应用开发声明："我的流量规则是什么"）
           order-route:  Host: order.bookstore.local → order-service:8080
           admin-route:  Host: admin.bookstore.local → admin-service:8084
```

关键设计：**规则和网关解耦**。应用开发者只写 HTTPRoute（还声明在自己命名空间里），不需要动运维管理的 Gateway；一个 Gateway 可以被无数个 HTTPRoute 挂载。对比 Ingress 里"改个路由要动共享对象"的协作摩擦，这是质变。

### 我们选的路由方式：hostname 匹配

HTTPRoute 把请求分发到哪个服务，两种基本方式：

| 方式 | 做法 | 问题 |
|---|---|---|
| 路径路由 | `localhost/order/...` → 改写路径 → order | 服务收到的路径变了，**要配 URLRewrite 改写**，服务代码路径假设被破坏 |
| **hostname 路由（本仓库采用）** | `order.bookstore.local` → order | Host 头天然透传给后端，**零改写、零改造** |

代价是访问时要带 Host：`curl -H "Host: order.bookstore.local" http://localhost/health`（或把三个域名指到 127.0.0.1）。

### Cilium 与 Gateway API 的关系

Gateway API 只是**规范**（CRD + 语义），得有人实现。Cilium 的实现方式：

```
HTTPRoute 规则 ──Cilium operator──▶ 生成 Envoy 配置
                                      │
入站流量 :80 ──▶ cilium-gateway-xxx Service ──▶ Envoy（L7 代理）
                                                │ 匹配 Host / Path
                                                ▼
                                          后端 Service ──▶ Pod
```

- **L3/L4 部分**（把包送到 Envoy）：eBPF 完成
- **L7 部分**（看 HTTP 头、按 Host 分发、改 header）：内嵌 Envoy 完成——HTTP 协议解析没法用 eBPF 做（eBPF 程序有指令数上限，解析文本协议不现实）

官方硬性要求：Gateway API 必须 `kubeProxyReplacement=true`——因为 Gateway 的 LoadBalancer Service 流量路径依赖 Cilium 的 Service 实现，**这就是本日必须重建集群、关掉 kube-proxy 的直接原因**。

## Hubble：eBPF 白送的可观测性

```
没有 Hubble：kubectl get pod 只能看到"活着/死了"
有 Hubble：  每个连接都有事件流——
            source → destination :port  protocol=http  verdict=FORWARDED
            HTTP: GET /api/v1/orders  status=200
```

Cilium 在转发路径上埋了探针，Hubble 负责收集、过滤、展示（CLI / UI / Prometheus 指标）。Day 17 打开 relay + UI，Day 20 会把它接进监控栈。

## 本章要点

1. **Cilium 用一个 eBPF 数据面替掉了 flannel + kube-proxy + NP 执行器**——换 CNI 必须重建集群
2. **Gateway API 是分角色的三层模型**（GatewayClass/Gateway/HTTPRoute），取代注解驱动的 Ingress
3. **hostname 路由零改造**接入现有服务；路径路由需要 rewrite，本仓库不采用
4. **Cilium Gateway = eBPF（L4）+ Envoy（L7）**；官方要求 kubeProxyReplacement=true
5. **Hubble 是 eBPF 的副产品**，不是额外部署的一套监控

## 下一步

下一个文档中，我们将设计 Day 17 的完整架构：入口流量从 curl 到 Pod 经过哪些跳、清单怎么组织、哪些东西必须推倒重建。
