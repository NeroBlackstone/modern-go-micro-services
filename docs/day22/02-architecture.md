# Day 22 - 架构：两段 L7 怎么挂，ztunnel 怎么接

## 一、"L7 挂哪一跳"——答案：两段都挂

Day 21 改道后的流量拓扑（认证链）：

```
客户端 ──▶ [网关 cilium-envoy] ──段1──▶ [oathkeeper:4456] ──段2──▶ [order:8080 / admin:8084]
                                          │
                                          ├─▶ [kratos:4433] 会话校验
                                          └─▶ [keto:4466]    授权检查
         [order] ──段3 (gRPC)──▶ [book:9092]   ← 下单时的服务间调用
```

| 段 | 流量 | L7 规则位置 | 判决内容 | 拒绝效果 |
|---|---|---|---|---|
| 段1 | 网关(`reserved:ingress`) → oathkeeper:4456 | `allow-gateway-to-oathkeeper`（原地内嵌） | rules.json 六条规则的**路径并集** | 认证之前的 403（垃圾请求不进认证链） |
| 段2a | oathkeeper → order:8080 | 新 CNP `l7-oathkeeper-to-order` | **与 rules.json 逐规则镜像** | 403 |
| 段2b | oathkeeper → admin:8084 | 新 CNP `l7-oathkeeper-to-admin` | 同上（admin 只有 PUT+health） | 403 |
| 段3 | order → book:9092 (gRPC) | 新 CNP `l7-order-to-book-grpc` | `POST /bookstore.book.v1.BookService/{四个方法}` | gRPC `PERMISSION_DENIED` |

**为什么段2 是"镜像"而不是更宽的规则**——纵深防御：

- 段1 拦的是"没长进来的手"（未认证流量、扫描器）——快、便宜、在认证之前
- 段2 防的是"已进门但越界的手"：**即使 oathkeeper 被攻陷或 rules.json 配错
  upstream，它能打到 order 的也只有白名单内的方法+路径**——L7 规则与
  `files/auth/oathkeeper/rules.json` 的 match 一一对应，任何一边漂移都会
  在测试里暴露（403 ≠ 404 就是漂移信号）

段3 补的是服务间调用（Day 13 服务间 JWT 的网络层搭档）：JWT 证明"谁在调"，
L7 白名单限制"能调什么"——`book_client.go` 实际只用四个方法，其余 RPC
（哪怕来自 order 自己）一律 `PERMISSION_DENIED`。

## 二、叠加语义的坑（本日最重要的工程约束）

Cilium 官方 L7 文档原文：

> "If a layer 4 rule is specified in the policy, and a similar layer 4 rule
> with layer 7 rules is also specified, then **the layer 7 portions of the
> latter rule will have no effect**."

加上 Day 18 已实测的"跨策略叠加、任一放行即放行"，推论很直接：

```
白名单元组 (oathkeeper → order:8080) 上如果还留着一条 L4-only 放行，
新增的 L7 规则就是摆设——请求被 L4 那条放行，L7 根本没机会判。
```

所以本日做了两个"搬家"动作（白名单跟着流量矩阵走，Day 18 原则）：

| 动作 | 前 | 后 |
|---|---|---|
| 删 | `allow-mesh.yaml` 的 `allow-oathkeeper-to-apps`（L4-only，8080+8084） | 段2a/2b 的 L7 CNP 接管 |
| 挪 | `allow-order-to-book` NP 含 9092（gRPC） | 9092 挪进段3 L7 CNP；NP 只留 9093 健康检查 |

**没有被击穿的旁路**（逐一核对过）：

- `allow-debug` 的 `ipBlock: 10.42.0.0/16` 看着吓人（覆盖整个 Pod 网段），
  但 Day 18 已实测 + 本日复测：**ipBlock 只匹配 host 身份，不匹配 Pod 身份**
  （白名单外 Pod 打进去=超时）。它只服务探针/port-forward，不碰 L7 元组
- 网关段的流量源是 `reserved:ingress`，只有 CNP `fromEntities` 一条放行
  （Day 18 定案），没有第二条 L4 竞争者

## 三、ztunnel 接入设计

### 启用链（幂等，进 deploy 脚本）

```
① ensure_ztunnel_secrets   openssl 四件套 → Secret cilium-ztunnel-secrets
                           （mktemp 生成、建完即删、不进 git；已存在则跳过）
② helm upgrade cilium      --set encryption.enabled=true
                           --set encryption.type=ztunnel
③ 验证                    cm cilium-config: enable-ztunnel: "true"
                           ds/ztunnel-cilium 就绪
```

**不注册 = 零影响**：官方要求"先开关、后注册"，注册是独立的一步——这给了
我们留基线的窗口（本日实测流程就是：基线 → 注册 → 对比）。

### 注册（独立开关，可逆）

```bash
bash scripts/k8s-deploy.sh mtls-on     # kubectl label ns bookstore io.cilium/mtls-enabled=true
bash scripts/k8s-deploy.sh mtls-off    # 摘标签，reconciler 清理 Pod 内 iptables 规则
```

范围决策：**只注册 bookstore**。monitoring 不注册（业务→Collector 的 OTLP
是 enrolled→non-enrolled，官方矩阵=不加密但通，观测面不需要 mTLS）；
kube-system 不注册（系统组件）。

### 官方加密矩阵（照抄，实测相符）

| 源 → 目标 | 加密 | 本项目对应 |
|---|---|---|
| Enrolled ↔ Enrolled | ✅（同节点也加密） | 段2/段3、DB/MQ 全部业务流量 |
| **Node/hostNetwork → Enrolled** | ❌ 不加密但**通** | **段1 网关入口、kubelet 探针** |
| Enrolled → 非注册 ns | ❌ 不加密但通 | 业务 → monitoring OTLP |
| UDP | 不重定向 | DNS 天然安全 |

### ⚠️ 官方 Limitations vs 本集群实测（本日最重要的一条记录）

官方文档 Limitations 原文：

> "Ztunnel interferes with Cilium network policy as traffic is encrypted
> before it leaves the pod, meaning **L4 policies won't work** except for
> directly targeting the ztunnel HBONE port (15008)."

**本集群实测（Cilium 1.20.5，单节点 k3d，注册后全量复测）——没有复现**：

| 检查项 | 文档预期 | 实测结果 |
|---|---|---|
| L3 矩阵（白名单外 Pod 打 order） | 失效 | ✅ **仍被拒**（超时，task k8s-test 反向冒烟） |
| L4 正向（oathkeeper→order:8080） | 失效 | ✅ **仍放行**（200） |
| L7 段2 拒绝（垃圾路径） | 失效 | ✅ **仍 403** |
| L7 段1 拒绝（网关段） | 不受影响* | ✅ 403（*该段本就是 Node→Pod，不在加密路径） |
| 下单全链路（含 gRPC） | 未知 | ✅ 200 + 订单数据 |

**可能的解释**（如实记录，非定论）：

1. 文档的"L4 失效"可能针对**出站（Egress）策略**或**跨节点**场景——
   本项目策略全部是 Ingress，且单节点（Day 18 起就明确 Egress 不做）
2. Cilium 是 ztunnel 的一方（非黑盒集成）：投递连接在宿主侧可见
   `10.42.0.175 → pod:8080`（源被改写），但策略判决显然带着**原始
   工作负载身份**在走（否则 fromEndpoints 选不中 oathkeeper，L7 无从谈起）
3. 文档 11-17 更新，可能未覆盖1.20.5 的集成行为

**挂账**：Egress 策略 + 跨节点场景下的复测（单节点 k3d 做不了跨节点）。
在那之前，本仓库对这条 Limitations 的立场是：**以实测为准，文档存疑待复现**。

## 四、观测设计（兑现 Day 20 的预留）

```
L7 判决的三个观察点：
① Hubble observe    hubble observe --server localhost:4245 --from-identity ingress
                    → REDIRECTED（首包被代理接管）/ L7 类型 flow / DROPPED
② 指标              hubble_http_responses_total{status="403"} ← Collector 代抓 hubble:9965
                    （Day 20 起 hubble.metrics 含 http，本日开始出现 403 样本）
③ ztunnel 访问日志   kubectl -n kube-system logs ds/ztunnel-cilium
                    → src.workload/dst.workload 归因 + direction（outbound/inbound）
```

Hubble CLI 本机没有——临时下官方 release 二进制即可（v1.20.5 对齐 Cilium 版本）；
relay 服务端口是 **80**（不是文档示例里的 4245），`kubectl port-forward svc/hubble-relay 4245:80`。

## 五、范围红线（明确不做）

- **Egress L7/白名单** → 挂账（Day 18 起的既定红线；也是文档 Limitations 存疑点的复测前提）
- **gRPC 拒绝路径实测**（调一个白名单外方法看 `PERMISSION_DENIED`）→ 需要 grpcurl/自写客户端，挂账
- **ztunnel 接 SPIRE CA** → 内置 CA 官方 testing only，教学够用；生产路径 1.21 已迁 `encryption.ztunnel.spire.*`
- **跨节点加密实测** → 单节点 k3d 做不了
- **认证栈 metrics / Hydra 迁移 / Vault 红线** → Day 21 挂账原样顺延

## 六、路线图更新

```
Day 21  认证体系 ✅
Day 22  Cilium Service Mesh ✅（本日）
        · L7 授权三段落地：段1 网关 + 段2 反代镜像 + 段3 gRPC 方法级
        · ztunnel mTLS 启用+注册（Beta）；"L7 挂哪一跳"答案=两段都挂
        · 实测：注册后 L3/L4/L7 全部仍生效——与官方 Limitations 不符，挂账复测
遗留    Egress 策略（兼做 ztunnel Limitations 复测）、gRPC 拒绝路径实测、
        跨节点加密实测、ztunnel 内置 CA→SPIRE、Day 21 顺延项（Hydra/metrics/Vault）
```

下一步：chart/脚本逐文件改动与坑记录（03 篇）。
