# Day 23 - 架构：出站矩阵怎么聚，ztunnel 怎么复测

## 一、出站矩阵（镜像入站，外加两个入站没有的方向）

先对账再设计：把 Day 18/21/22 的入站白名单逐对翻转，加上入站矩阵
本来就不覆盖的两个方向（DNS、跨 ns OTLP），就是今天的出站矩阵。
每一条都经过运行时核对（03 篇 §二），**不给配置文件里存在但代码
零引用的"僵尸依赖"放行**：

| 发起端 | 目的地:端口 | 对应入站规则 | 备注 |
|---|---|---|---|
| order-service | book:9092 / 9093 | l7-order-to-book-grpc / allow-order-to-book | 9092 判决在接收端 L7 |
| | postgres-order:5432 | allow-apps-to-postgres-order | |
| | rabbitmq:5672 | allow-order-to-rabbitmq | |
| | **otelcol.monitoring:4318** | *（入站矩阵没有）* | 跨 ns · Day 20 OTLP 统一出口 |
| book-service | postgres-book:5432 / redis:6379 | allow-book-to-* | |
| | otelcol.monitoring:4318 | *（跨 ns）* | |
| admin-service | postgres-order:5432 | allow-apps-to-postgres-order | 配置带 rabbitmq 段但代码零引用，不放行 |
| | otelcol.monitoring:4318 | *（跨 ns）* | |
| oathkeeper | order:8080 / admin:8084 | l7-oathkeeper-to-* | 只放 L4 端口，方法/路径判决在接收端 |
| | kratos:4433 / keto:4466 | allow-oathkeeper-to-* | whoami / Check API |
| kratos | webhook:8080 | allow-kratos-to-webhook | 注册后钩子 |
| | postgres-kratos:5432 | allow-kratos-to-postgres | DSN |
| keto + keto-init | postgres-keto:5432 / keto:4467 | allow-keto-to-postgres / allow-keto-writers | init 只用 4467 |
| webhook | keto:4467 | allow-keto-writers | Group:users 写入 |
| rabbitmq | *仅 DNS* | — | 单节点无对端 |
| **postgres×4 / redis** | **零出站** | — | 不给任何 allow 条目，default-deny 全断 |
| 上述除存储外全员 | kube-dns:53 UDP/TCP | *（入站矩阵没有）* | allow-dns-egress 按 label 集中放行 |

核对掉的"幽灵依赖"（配置文件有、运行时不用，**不放行**）：

- order/admin 的 `kratos.public_url/admin_url` → grep 全仓库零引用
- admin-service 的 `rabbitmq:` 配置段 → 代码零引用（Day 18 已确认，今天复核）
- `vault.*` → K8s 模板置空 `VAULT_ADDR=""`，`vaultclient` 见空返回 nil
- kratos courier/SMTP → kratos.yml 无 courier 段，无外发邮件
- 任何 Pod → K8s API → 代码无 `InClusterConfig`

## 二、设计决策

### 决策 1：入站按"接收端"聚，出站按"发起端"聚

```
入站（Day 18）：一条 NP 守一个服务的门——"谁可以连我"
   语义轴 = 目的 Pod    → 18 条 NP 对应 18 个"门"

出站（Day 23）：一张 NP 列一个 Pod 能去哪——"我能连谁"
   语义轴 = 源 Pod      → default-deny-egress 的语义就是每个 Pod
   自己声明目的地，策略天然以 source 为轴；镜像入站的逐对写法会把
   NP 数翻倍（14+ 条），且不增加任何判决
   （双向判决 = 源 egress ∧ 目的 ingress，两边各写一半即可）
```

### 决策 2：出站只做 L4，L7 判决者仍然唯一

oathkeeper→order 的方法/路径白名单（Day 22 段2）**不镜像到出站侧**。
理由与 Day 22"一处判决"一致：镜像 = 第二处与 `rules.json` 的漂移
面，任何一边改了另一边不会报警。出站 L4 端口放行 + 接收端 L7 方法
判决，两层各判各的，叠加无交集（L7 的"叠加失效坑"是**同端点同
方向**的 L4/L7 竞争——出站在 oathkeeper、L7 在 order，不同端点）。

### 决策 3：DNS 单独成条、按 label 圈人

DNS 是全部服务发现的前提，漏一条业务链就断，所以不散进 8 条白名单，
集中一条 `allow-dns-egress`：9 个 label（8 个业务角色 + rabbitmq）
圈人，目的地钉死 `kube-system + k8s-app=kube-dns`（不是放行整个
kube-system，更不是 `0.0.0.0/0`）。**存储 Pod 连 DNS 都不给**——
它们没有出站需求，白名单最小面。

已知边界（如实记录）：白名单管的是"能不能发起连接"，查询**内容**
经 CoreDNS 转发上游，DNS 隧道类外泄在本模型之外——那需要
Rewrite/内容过滤，范围外挂账（04 篇 §六）。

### 决策 4：存储零出站——今天最硬的一句话

`postgres×4 / redis` 在 `allow-egress.yaml` 里**没有任何条目**：
default-deny-egress 选中它们，零放行 = 出站全断。数据层被攻陷也
无处可去（外泄、回连、横向三个方向同时断）。rabbitmq 只留 DNS
（erlang 名字解析），因为它还要活着接单。

## 三、与 ztunnel 的交互：官方 Limitations 复测设计

Day 22 的核心矛盾：官方文档说

> "Ztunnel interferes with Cilium network policy as traffic is
> encrypted before it leaves the pod, meaning **L4 policies won't
> work**…"（Limitations 原文，Day 22 02 篇引）

当时全量复测没有复现，解释猜想之一是"**全是 Ingress 策略**"——
Egress 场景没测过，因为当时根本没有出站策略可失效。今天补上：

```
对照设计（照抄 Day 22 的"先基线、后注册"）：

① Egress 上线 + mtls-off   → task k8s-test   ← 基线（04 篇 §一）
② mtls-on（命名空间注册）   → task k8s-test   ← 复测（04 篇 §一）
③ 两轮对照 + Hubble 现场    → 判决"复现/未复现"
```

加密矩阵对出站判决的影响（Day 22 表，出站方向补注）：

| 源 → 目标 | 加密/代理 | 出站判决落点 |
|---|---|---|
| Enrolled ↔ Enrolled | ✅ 走 ztunnel | 源侧 eBPF（投递前）——实测仍生效 |
| **Enrolled → 非注册 ns**（book→grafana） | ❌ 不加密但通 | **方法论 caveat**：该路径未必经过 ztunnel 代理，见 04 篇 §六① |
| Node/hostNetwork → 任何 | 不注册 | 不涉及（host 不受 NetworkPolicy 约束） |
| UDP（DNS） | 不重定向 | 照常 eBPF 判决 |

**enrolled↔enrolled 路径上"纯出站单侧判决"为什么造不出来**：入站
矩阵是逐对镜像的，同 ns 内每一对流量要么双放行、要么双拒——想找
"入站放行 + 出站拒绝"的对，等于要求矩阵有单边缺口，而缺口本身就是
bug。跨 ns 的 grafana 对是现成的单侧判决，但它的目的地是非注册 ns
（caveat 如实记录）。这是对称矩阵的固有性质，不是测试偷懒。

## 四、观测设计

```
出站判决的三个观察点：
① Hubble observe   --verdict DROPPED --to-namespace monitoring
                    → EGRESS DENIED + Policy denied DROPPED（04 有实录）
② 硬断言           task k8s-test 4d 段：正向三链 + 反向单侧判决
                    （HTTP 状态码/超时为准，observe 只做展示——Day 22 经验）
③ ztunnel 日志     kubectl -n kube-system logs ds/ztunnel-cilium
                    → src/dst.workload 归因（注册态下代理仍在工作）
```

## 五、范围红线（明确不做）

- **零 Gateway API 改动**（今日硬约束）：出站白名单与网关正交，不混
  一天；本仓库 Day 17 起只装 standard channel CRD，experimental 字段
  schema 层就过不了——后续网关日沿用此约束
- **Egress L7**（出站方向的 method/path 判决）→ 判决留接收端（决策 2）
- **`reserved:world` 通用出站白名单**（CNP toEntities 写法）→ 本栈
  无任何合法外联（03 §二核对），直接零出站更硬；等真有外联需求再上
- **跨节点场景** → 单节点 k3d 做不了（Day 22 起挂账）
- **DNS 内容过滤 / 隧道防护** → 范围外（决策 3 已知边界）
- **monitoring/kube-system 命名空间的策略** → 监控栈/系统组件的账，
  Day 20 起按"集群级设施"处理，今天不动（grafana 测试正是利用了
  monitoring 无策略这一点）
- Day 21/22 顺延项原样挂账（gRPC 拒绝路径、hubble 指标 path 标签、
  ztunnel SPIRE CA、Hydra/metrics/Vault）

## 六、路线图更新

```
Day 21  认证体系 ✅
Day 22  Cilium Service Mesh ✅
Day 23  Egress 白名单 + Limitations 复测 ✅（本日）
        · 出站矩阵 8 条白名单 + DNS 共享条；存储零出站
        · 注册前后两轮 k8s-test 全绿；EGRESS DENIED 双态实录
        · 官方"L4 失效"在 Egress 方向仍未复现——Day 22 挂账①收口
        （方法论 caveat 挂账，见 04 §六）
遗留    Limitations 跨节点复测、DNS 隧道、Egress L7、monitoring ns 策略、
        Day 21/22 顺延项（gRPC 拒绝路径 / SPIRE / CORS 预检复核等）
下一步    Istio 对照阶段（README 第八阶段）或网关流量管理日
        （只用 standard channel 已毕业字段——权重拆分/镜像/改写）
```

下一步：chart/脚本逐文件改动与核对过程（03 篇）。
