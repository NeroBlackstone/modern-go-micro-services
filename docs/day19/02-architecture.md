# Day 19 - 架构设计：一个 chart 装下全部

## 本日改造全景

```
Day 18 结束                              Day 19 结束
┌────────────────────────────┐          ┌────────────────────────────────┐
│ k8s/ 23 份手写 YAML        │          │ charts/bookstore/  1 个 Chart  │
│  · 硬编码散落各处           │   ──▶    │  · 25 个文件（模板 + values）   │
│  · 环境差异 = 复制目录       │          │  · 51 个资源，1 份 values.yaml  │
│ deploy 脚本：20+ 条 apply   │          │ deploy 脚本：1 条 helm upgrade  │
│  + sed 渲染 checksum        │          │  + 模板内 sha256sum            │
│ 问题：漂移、重复、越加越多    │          │ 回滚：helm rollback 秒级       │
└────────────────────────────┘          └────────────────────────────────┘
```

收编后的资源账本（`helm template` 渲染实数）：

| Kind | 数量 | 来源（原目录） |
|---|---|---|
| Deployment / Service | 7 / 7 | services×3 + database×2 + cache + messaging |
| ConfigMap / Secret | 6 / 6 | config×6 + 数据面自持×6 |
| NetworkPolicy / CiliumNetworkPolicy | 11 / 2 | network/（Day 18 的 13 条白名单） |
| PersistentVolumeClaim | 4 | database/cache/messaging（带 keep 注解） |
| PodDisruptionBudget / HPA | 3 / 2 | autoscaling/ |
| Gateway / HTTPRoute | 1 / 2 | gateway/ |
| **合计** | **51** | （原 23 份文件，namespace 不在其列，见决策 4） |

## 决策 1：单 chart，不按服务拆

设计时认真考虑过"book/order/admin 各一个 chart + 一个 umbrella"的拆法，最终选**单 chart**：

```
拆开的诱惑                          单 chart 的现实
├─ 每个服务独立版本、独立发布          ├─ 13 条网络策略横跨全部服务：
├─ 复用性（别的项目只装 book）           allow-order-to-book 引用两个服务的标签
└─ 看起来"更微服务"                   │ 拆开后 A chart 要知道 B 的标签约定
                                     ├─ config/secret 的跨服务一致性：
                                     │  SERVICE_AUTH_SECRET、JWT_SECRET 必须相同
                                     │  （拆开 = 两处 values 手工同步，漂移温床）
                                     ├─ 单命名空间、单集群、单人维护
                                     └─ Day 20-22 还要整体加组件，拆分收益为零
```

**什么时候才该拆**（写在这里当路标，不是本日范围）：某个服务要独立发布节奏、独立仓库、被多个环境按不同版本引用时。本仓库的服务永远一起改、一起发，拆了只增加同步成本。

## 决策 2：values 按组件分组，收录有红线

```yaml
domain: bookstore.local        # 全局一个值
networkPolicies: { enabled, hostCIDRs }   # 整组
gateway:        { enabled, name, className, port }
book:    { enabled, replicaCount, image, resources, config, secret, autoscaling, pdb }
order:   { … }                 # 同构
admin:   { … }
postgresBook / postgresOrder / redis / rabbitmq: { enabled, image, storage, resources, … }
```

分组键 = 组件（不是资源类型）。这样"把 admin 缩容参数改一下"只碰 `admin:` 一块，和集群里 `kubectl edit deploy/admin-service` 的心智对齐。

收录红线（01 篇的判据在这里落地）：**探针、端口、CORS、env 注入机制全部留在模板**。values 里只有 `replicaCount: 2` 这种"改了就该滚动"的值——所以改 values 的任何一处，影响面是可预期的。

## 决策 3：开关设计——整组还是单点

```
networkPolicies.enabled: true     ← 整组开关（一个开关控制 13 条策略）
   理由：default-deny 与 allow-* 同生共死。
   单独关 default-deny = 白名单形同虚设（Day 18 语义：任一策略选中即收紧），
   单独关 allow-*    = 全员断网。这种资源没有"开一半"的状态。

book.autoscaling.enabled: true    ← 按服务开关（order/book 开、admin 关）
pdb 同理：enabled + minAvailable / maxUnavailable 二选一
   理由：HPA/PDB 是逐服务的独立决策，admin 的"不加 HPA"必须能在 values 里表达。

postgresBook.enabled 等            ← 组件开关，给"最小化部署"留门（未实测，见 04 遗留）
```

## 决策 4：三样东西刻意不进 chart

| 东西 | 放哪 | 理由 |
|---|---|---|
| **Namespace** | `helm --create-namespace` | chart 管命名空间**内**的资源；namespace 是集群级前置，生命周期与 release 解耦（`helm uninstall` 不该顺手删掉整个命名空间和里面可能的孤儿资源） |
| **Gateway API CRDs**（1.1MB 上游文件） | `k8s/gateway/gateway-api-crds.yaml` + `kubectl apply --server-side` | 上游发布的原样文件，不是我们的模板；CRD 进 chart 的 `crds/` 目录后 Helm **升级时不会更新 CRD**（历史行为），而我们每轮 deploy 都要确保 CRD 版本对齐——server-side apply 每次重放最稳 |
| **Helm 自己的 release 数据** | 集群里 `sh.helm.release.*` Secret | 自动管理，无需关心 |

另外一处取舍：**Secret 明文进 values**。开发环境够用（原清单本来就是明文 `stringData`），生产该走 Vault（Day 14）/ ExternalSecrets，values 只放占位符——红线留给 Day 21 前后一起收。

PVC 则**进 chart 但带 `helm.sh/resource-policy: keep`**：storage 大小要参数化，但 `helm uninstall` 绝不能顺手删数据库卷（03 篇坑 5 讲解）。

## 决策 5：标签红线——迁移滚动范围的控制阀

给资源加标准标签（`app.kubernetes.io/*`）是 Helm 生态惯例，但加的位置有讲究：

```
metadata.labels（对象本身）        → ✅ 加：纯元数据，不影响任何行为
spec.selector.matchLabels         → ❌ 不动：不可变字段，改了 upgrade 直接报错
                                    （且必须与存量一致才能无痛接管）
spec.template.metadata.labels    → ❌ 不动：Pod 模板一变就触发滚动重启！
```

这条红线直接决定了**迁移的滚动范围**（`kubectl diff` 预演实测）：

```
4 个数据面 Deployment（postgres×2/redis/rabbitmq）
  模板零变化 → 不滚动，Pod 保持 5d 龄期 ✅

3 个业务服务（book/order/admin）
  变化 = checksum 注解（命名统一 + 值变化）+ env 按键名排序
  → 迁移时滚动一次（预期内，一次性的）
```

对比方案：如果给 Pod 模板也加标准标签，7 个 Deployment 全滚——postgres 滚一次 = 数据库断连重连，毫无必要。**迁移的正确姿势是让 diff 尽可能小。**

## 决策 6：env 自动生成——Day 16 约定的红利兑现

Day 16 把配置键名对齐了环境变量名（`config.go` 的 configenv 覆盖机制）。当时只是"少写一遍映射"，今天变成：

```yaml
env:
  {{- range $name, $_ := .Values.order.config }}    # ← 11 行手写 env 变 1 行 range
  - name: {{ $name }}
    valueFrom: { configMapKeyRef: { name: order-config, key: {{ $name }} } }
  {{- end }}
```

**加一个配置项的完整链路**：values 加键 → ConfigMap 自动多一行 → env 自动多一个注入 → checksum 自动变 → upgrade 自动滚动。四步零手工，这就是"约定变机制"。

（代价见 03 篇坑 1：`range` 单变量遍历 map 拿到的是 value 不是 key——约定再好，模板语法的坑还是得实测踩。）

## Helm 的应用顺序 vs Day 18 的"先拒后放"

Day 18 手工 apply 时强调"先 allow 后 default-deny，分步验证"。Helm 一次事务全落地，顺序变成实现细节——但值得知道渲染输出的实际顺序（实测）：

```
helm template 输出按 kind 分组（Helm 的 installOrder）：
  NetworkPolicy ×11 → PDB → Secret → ConfigMap → PVC → Service
  → Deployment → HPA → CiliumNetworkPolicy → Gateway → HTTPRoute

同 kind 内按文件名字母序：
  allow-debug.yaml → allow-mesh.yaml → default-deny.yaml
  （allow-* 永远在 default-deny 前，Day 18 的语义在 Helm 里天然保持）
```

语义上更要紧的一点：**Day 18 的分步验证是一次性的建设动作**——白名单矩阵已验证完整，之后的每次变更都是"整体状态 A → 整体状态 B"，中间态毫秒级且有 default-deny 兜底。分步验证的使命已经完成。

## 迁移设计：三件套

```
① adopt（接管）
   给存量资源补 meta.helm.sh/* 注解 + managed-by 标签
   → 解决 invalid ownership metadata（裸 upgrade 直接被拒）

② --force-conflicts（强制改写字段归属）
   → 解决存量 kubectl-client-side-apply 字段归属与 Helm SSA 的 409
   → 单写者集群安全；多人协作集群慎用（见 03 篇坑 2）

③ kubectl diff 预演（不装任何插件的"发布前审查"）
   helm template ... | kubectl diff -f -
   → 提前知道谁滚谁不滚，把"意外滚动"消灭在升级前
```

## 范围红线（明确不做）

- ❌ chart 仓库（Harbor/OCI push）、CI 发布流水线 → 第七阶段 CI/CD
- ❌ 子 chart 依赖、hooks、library chart → 单 chart 够用后再学
- ❌ values 多环境分层（values-prod.yaml）→ 概念在 01 篇讲过，单环境集群无真实需求
- ❌ 改动服务代码、镜像内容 → 与 Day 18 相同的红线
- ❌ `helm test` 探针 Pod、helm-docs → 留作自行扩展

## 路线图更新

```
Day 19  Helm Charts 打包           ✅ 本日（23 份清单 → 1 chart，51 资源）
Day 20  监控栈（Prometheus 抓 book:9093，白名单已预留）
Day 21  认证体系（Oathkeeper ForwardAuth 挂 Gateway listener）
Day 22  Cilium Service Mesh（L7 授权：CNP 的 fromToRules/HTTP 规则）

Day 19 挂账（如实记录）：
  · values 多环境分层未落地（单环境，机制未实测）
  · Secret 明文在 values（生产化 → Day 21 前后与 Vault 一起收）
  · 组件级 enabled 开关（postgresBook.enabled 等）渲染路径存在但未实测
  · helm uninstall 全链路未实测（04 篇只做了静态分析，怕真删）
```

下一步：chart 结构逐文件讲解 + 部署脚本改造 + 全部坑记录（03 篇）。
