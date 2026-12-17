# Day 23 - 测试指南：Egress 双态对照 + 出站判决现场

## 一、测试矩阵与实测结果（2026-12-13～14，Cilium 1.20.5 单节点 k3d）

### 基线（Egress 已上线，mtls-off）

`task k8s-test` **EXIT=0 全绿**：

| # | 用例 | 预期 | 实测 |
|---|---|---|---|
| 1 | 存量断言（Day 17-22：入口/认证/健康/HPA/L7/监控栈） | 全过 | ✅ EXIT=0 |
| 2 | NP 计数 | ≥26 | ✅ 27 条 NP + 4 CNP（18+9） |
| 3 | `kratos → order:8080` 反向 | 拒 | ✅ timeout（Day 23 起双侧判决） |
| 4 | 正向① `order → book:9093/health` | 200 | ✅ 通（同 ns 最短链） |
| 5 | 正向② `order → otelcol.monitoring:4318` | 有 HTTP 状态行 | ✅ DNS+TCP 通 |
| 6 | 正向③ `nslookup rabbitmq.…cluster.local` | 解析成功 | ✅ 通（FQDN，坑 2） |
| 7 | **反向 `book → grafana.monitoring:3000`** | 超时 | ✅ **拒——纯出站单侧判决** |
| 8 | 监控栈 5 组件 + Prometheus 指标到达 | 全过 | ✅ 跨 ns OTLP 出站活证据 |
| 9 | keto-init hook（随升级重跑） | Complete | ✅ 3s 完成 |
| 10 | 外网：`wget https://www.baidu.com` / `http://1.1.1.1` | 断 | ✅ **域名、裸 IP 双断**（Day 23 之前全通） |

### 注册后复测（`mtls-on`，全部重跑——官方 Limitations 的 Egress 场景）

`task k8s-test` **EXIT=0 全绿**：

| # | 用例 | 文档预期（Limitations "L4 失效"） | 基线（mtls-off） | 复测（mtls-on） |
|---|---|---|---|---|
| 7 | Egress L4 反向（book→grafana） | 失效（应通） | ✅ 拒 | ✅ **仍拒** |
| 3 | Ingress L3 反向（kratos→order） | 失效 | ✅ 拒 | ✅ 仍拒 |
| 4b | L7 段1/段2 拒绝 | 失效 | ✅ 403 ×2 | ✅ 仍 403 ×2 |
| 4-6 | 正向三链 + DNS + OTLP | 未知 | ✅ 通 | ✅ 通 |
| 1 | 存量全量断言 | — | ✅ | ✅ |
| 11 | `k8s-load.sh 3 6` 会话下单压测 | 未知 | — | ✅ **EXIT=0**（rabbitmq/postgres/book gRPC 出站全通） |

**结论：两轮对照完全一致——官方"L4 策略失效"在 Egress 方向也没有
复现**。Day 22 挂账①的 Egress 复测部分收口，方法论 caveat 见 §六①。

## 二、一键测试

```bash
task k8s-test        # 全量：Day17-22 存量 + Day 22 L7 双段 + Day 23 出站 4d
```

分段手测：

```bash
# 4d 正向②（跨 ns OTLP：有 "HTTP/" 状态行 = 出站通）
kubectl exec -n bookstore deploy/order-service -c order-service -- \
  wget -T 5 -S -O /dev/null http://otelcol.monitoring:4318/ 2>&1 | grep HTTP/

# 4d 反向（纯出站判决，期望超时；busybox wget 超时退出码 1）
kubectl exec -n bookstore deploy/book-service -c book-service -- \
  wget -T 4 -qO- http://grafana.monitoring:3000/api/health   # 期望 timeout

# 戏剧性对照：外网（Day 23 之前这条是通的）
kubectl exec -n bookstore deploy/order-service -c order-service -- \
  wget -T 5 -qO- https://www.baidu.com                       # 期望 timeout

# 双向判决拆开看（kratos 打 order：ingress/egress 任一侧都拒）
kubectl exec -n bookstore deploy/kratos -c kratos -- \
  wget -T 4 -qO- http://order-service:8080/health            # 期望 timeout
```

## 三、观测手段

### 1. Hubble observe（出站判决现场，双态各一份实录）

```bash
kubectl -n kube-system port-forward svc/hubble-relay 4245:80 &   # 端口 80！（Day 22 坑 2）
hubble observe --server 127.0.0.1:4245 --verdict DROPPED \
  --to-namespace monitoring -o compact
# 另开终端触发：kubectl exec … book-service -- wget -T 4 http://grafana.monitoring:3000/api/health
```

实录（基线态 15:57:39 / 注册态 15:58:30，**两态输出一致**）：

```
bookstore/book-service-…:47338 (ID:15693) <> monitoring/grafana-…:3000 (ID:4443)
  policy-verdict:none EGRESS DENIED (TCP Flags: SYN)
bookstore/book-service-…:47338 (ID:15693) <> monitoring/grafana-…:3000 (ID:4443)
  Policy denied DROPPED (TCP Flags: SYN)
```

`EGRESS DENIED` 是方向标记——入站矩阵的流量永远不会出现这个词，
这就是"出站判决独立存在"的现场证据。

### 2. ztunnel 代理在位（注册态）

```bash
kubectl -n kube-system logs ds/ztunnel-cilium --tail=200 | grep book-service
# 实录：direction="inbound" dst.workload="book-service-…" dst.addr=10.42.0.x:9092
# src.addr=10.42.0.175 ← 源被改写 = enrolled↔enrolled 流量在走 ztunnel，
# 而 4d 的判决/正向用例在同一批流量上全部照常——代理工作 ≠ 策略失效
```

### 3. 注册状态

```bash
kubectl get ns bookstore --show-labels | tr ',' '\n' | grep mtls   # io.cilium/mtls-enabled=true
kubectl -n kube-system get cm cilium-config -o yaml | grep enable-ztunnel
```

### 4. 指标

```bash
# 出站被拒没有专用计数器——drop 指标含全部方向（Day 20 起 Collector 代抓 hubble:9965）
kubectl exec -n monitoring deploy/prometheus -- wget -qO- \
  'http://localhost:9090/api/v1/query?query=hubble_drop_total'
```

## 四、排障速查

| 症状 | 先查 |
|---|---|
| **上线后业务链全断**（探针挂/启动失败） | `hubble observe --verdict DROPPED` 看 dst 是谁 → 漏镜像了哪一对；或 `helm template \| grep -A20 allow-<源>` 核对白名单 |
| 升级卡 pending-upgrade | 先看 keto-init Job（post-upgrade hook，坑 4）；老坑=Day 21 坑 7 `helm rollback bookstore` |
| 反向④"竟然通了" | ① default-deny-egress 渲染了吗（`kubectl get netpol default-deny-egress`）② 有没有哪条 egress 写宽了（叠加语义：任一放行即放行）③ 目的地真无入站策略吗（grafana 用例的前提） |
| 正向②失败 | DNS search 域 / `otelcol` svc selector / monitoring ns 标签；分不清 DNS 还是出站 → 换 `nslookup otelcol.monitoring.svc.cluster.local` 二分 |
| nslookup NXDOMAIN | 坑 2：busybox nslookup 不吃 search 域，手写 FQDN |
| 正向③以外的 DNS 报错 | allow-dns-egress 的 label 列表漏了该 Pod 的 app 标签 |
| 注册后想确认判决还活着 | 跑 4d 反向 + `hubble observe`（本日两态实录就是这么来的） |
| 摘出站回 Day 22 | `kubectl delete netpol -n bookstore default-deny-egress allow-dns-egress allow-order-egress allow-book-egress allow-admin-egress allow-oathkeeper-egress allow-kratos-egress allow-keto-egress allow-webhook-egress` |

## 五、清理

```bash
# 只摘出站（精确回到 Day 22 策略面）
kubectl delete netpol -n bookstore default-deny-egress allow-dns-egress \
  allow-order-egress allow-book-egress allow-admin-egress \
  allow-oathkeeper-egress allow-kratos-egress allow-keto-egress allow-webhook-egress
bash scripts/k8s-deploy.sh mtls-off     # 只摘 mTLS
helm rollback bookstore -n bookstore    # 撤 chart 改动
task k8s-delete                         # 删整个集群
```

## 六、Day 23 遗留（如实记录）

> ① **Limitations 方法论 caveat**：反向④的目的地 grafana 在非注册
>    ns（官方矩阵"不加密但通"），该判决未必走在 ztunnel 代理路径上；
>    而 enrolled↔enrolled 的"纯出站单侧判决"在逐对镜像的对称矩阵里
>    造不出来（同 ns 每一对要么双放行要么双拒）。现有证据链 =
>    反向③/④双态拒 + L7 双态 403 + ztunnel 日志代理在位 + 存量
>    kratos→order 双态拒；要"铁证"可临时放宽某条入站造隔离对，挂账
> ② **跨节点场景**仍做不了（单节点 k3d，Day 22 起挂账）
> ③ **DNS 内容层不设防**：白名单管连接不管查询内容，CoreDNS 转发
>    上游——DNS 隧道在模型之外（Rewrite/内容过滤未做）
> ④ **Egress L7 未做**：出站方向的 method/path 判决留接收端
>    （02 决策 2，一处判决原则）
> ⑤ **monitoring/kube-system 无任何策略**：出站白名单只覆盖
>    bookstore；监控栈/系统组件是集群级设施的账（反向④正是利用了
>    这一点，不是漏项而是前提）
> ⑥ **`reserved:world`/toFQDNs 写法未实践**：本栈零合法外联，
>    零出站比 FQDN 白名单更硬；等真有外联需求那天再上（Day 18
>    路线图里预留的写法）
> ⑦ Day 21/22 顺延项原样挂账：gRPC 拒绝路径实测、hubble 指标 path
>    标签、ztunnel 内置 CA→SPIRE、**CORS 预检 `curl -X OPTIONS`
>    复核**、**HTTPRoute ExternalAuth（GEP-1494，PR #45739）在
>    1.20.5 的可用性复核**（Day 21"网关无 ext-auth 挂点"结论可能
>    已过时）、Hydra 迁移、auth 栈 metrics、Vault 红线

## 七、下一步学习建议（路线图）

- **Istio 对照阶段**（README 第八阶段）：带着 Cilium 底子对照——
  AuthorizationPolicy ↔ rules.http、auto mTLS ↔ ztunnel、
  Sidecar vs ambient/ztunnel
- **网关流量管理日**：HTTPRoute 权重拆分（金丝雀）、RequestMirror、
  URLRewrite、头匹配——**只用 standard channel 已毕业字段**
  （Day 17 定案只装 standard CRD，experimental 字段 schema 层就
  过不了；Retry 等 experimental 字段不碰）
- 自行扩展：给 enrolled↔enrolled 造一个临时隔离对，拿纯出站判决
  在加密路径上的铁证（caveat ①的补完）；`hubble_drop_total` 按
  方向拆标签

> 有进展记得回填：`task k8s-test` 断言已含 Day 23 全部硬检查
> （NP ≥26 + 4d 四用例）。
