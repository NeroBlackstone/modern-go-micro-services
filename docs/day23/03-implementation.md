# Day 23 - 实现：逐文件改动、依赖核对与坑

## 一、逐文件改动

### 1. `charts/bookstore/templates/network/default-deny.yaml`（改）

头注释从"只列 Ingress → Egress 不管"改为双向说明，追加第二份清单：

```yaml
# Day 23: 出站 default-deny——入站孪生
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-egress
spec:
  podSelector: {}          # 选中全员
  policyTypes:
    - Egress               # 声明方向 = 该方向 default-deny，零规则 = 全拒
```

语义要点：K8s 里"被选中 + 声明了某方向 policyType" = 该方向默认拒绝，
放行全靠 allow-* 叠加。Ingress/Egress 拆成两条 NP 而不是一条声明两个
方向——两条各自独立、回滚粒度也独立（摘掉 egress 那条 = 精确回到
Day 22 状态）。

### 2. `charts/bookstore/templates/network/allow-egress.yaml`（新，96 行 → 9 份清单）

8 条白名单 + 1 条 DNS 共享条，全部标准 NetworkPolicy（出站没有
`reserved:ingress` 这类特殊身份问题，不需要 Cilium CNP——02 决策 1/3）：

| 清单 | 选择器 | 放行 |
|---|---|---|
| allow-dns-egress | matchExpressions 9 个 label | kube-system+kube-dns :53 UDP/TCP |
| allow-order-egress | app=order-service | book:9092/9093、postgres-order:5432、rabbitmq:5672、otelcol:4318 |
| allow-book-egress | app=book-service | postgres-book:5432、redis:6379、otelcol:4318 |
| allow-admin-egress | app=admin-service | postgres-order:5432、otelcol:4318 |
| allow-oathkeeper-egress | app=oathkeeper | order:8080、admin:8084、kratos:4433、keto:4466 |
| allow-kratos-egress | app=kratos | webhook:8080、postgres-kratos:5432 |
| allow-keto-egress | app∈{keto, keto-init} | postgres-keto:5432、keto:4467 |
| allow-webhook-egress | app=webhook | keto:4467 |

跨 ns 规则的标准写法（OTLP 两件套，namespaceSelector + podSelector
**放在同一个 to 元素里**才是 AND）：

```yaml
- to:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: monitoring
      podSelector:
        matchLabels:
          app: opentelemetry-collector
  ports:
    - protocol: TCP
      port: 4318        # 只放 4318：configs 里 4317 标注"备用，当前只用 HTTP"
```

### 3. `scripts/k8s-deploy.sh`（改）

- **NP 计数断言** `≥15` → `≥26`（实际 18+9=27），注释补 Day 23 行
- **4 段反向冒烟注释**：标注"Day 23 起是双侧判决"，单看 ingress
  判决去用 hubble observe
- **新增 4d 段**（Egress 白名单冒烟，插在 4c 与 5 之间）：

```bash
正向①  order → book:9093/health          # 同 ns 最短链，双侧放行
正向②  order → otelcol.monitoring:4318   # 跨 ns OTLP，wget -S 抓 "HTTP/"
正向③  nslookup rabbitmq.bookstore.svc.cluster.local   # DNS 出站（FQDN）
反向   book → grafana.monitoring:3000    # monitoring 无策略 → 纯出站判决
```

- usage 帮助行补 `Egress` 字样

### 4. `charts/bookstore/values.yaml`（改注释）

`networkPolicies.enabled` 的说明从"入站 default-deny"改为
"Ingress+Egress 双向，开关同生共死"——**无新增键**（出站矩阵没有
环境相关参数；hostCIDRs 仍只服务入站调试）。

## 二、依赖核对过程（矩阵跟着真实调用走）

写白名单之前先把"谁真的连谁"用 grep 全部核了一遍——白名单放行
僵尸依赖 = 白送攻击面：

| 疑点 | 核对方式 | 结论 |
|---|---|---|
| order/admin → kratos:4433/4434（配置有 public_url/admin_url） | grep `\.PublicURL\|\.AdminURL\|cfg.Kratos` 全仓库 | **零引用**，配置残留，不放行 |
| admin → rabbitmq（配置有 rabbitmq 段） | grep `rabbit\|amqp` internal/admin cmd/admin-service | **零引用**（Day 18 结论复核），不放行 |
| 任何服务 → Vault | 模板 `VAULT_ADDR=""` + vaultclient 见空返回 nil | K8s 已禁用，不放行 |
| kratos → 外网 SMTP（courier） | grep courier/smtp configs/kratos/kratos.yml | 无 courier 段，不放行 |
| 任何 Pod → K8s API | grep `InClusterConfig\|kubernetes.default` internal/ cmd/ | 无，不放行 |
| 服务 → tempo/prometheus 直连（Day 16 遗留） | grep configs：全部 `otelcol:4318` / `OTLP_ENDPOINT` | 已收敛 Collector，只放 4318 |
| order → book:9093（入站有这条白名单） | grep `9093` internal/order | 代码不用，但与入站对称（调试位）保留 |
| keto-init 出站 | 读 hook Job：`KETO_WRITE_REMOTE=keto:4467` + 入站只给 4467 | 只放 4467 + DNS |

另一个核对：**入站矩阵逐对翻转**——把 allow-mesh/l7/gateway 里每条
`from` 翻成源侧 `to`，确认没有漏对（漏一对 = 业务链上线即断，helm
升级后马上会在探针/冒烟里暴露）。

## 三、坑（本日实测）

### 坑 1：升级顺序——先摘 mtls，再上面单

Egress 上线和 ztunnel 注册**不能叠在同一步**，否则出了问题分不清
是白名单写错还是 Limitations 发作。顺序固定为：

```
mtls-off（摘标签，回 Day 22 状态）→ helm upgrade（只变策略）→
基线 k8s-test → mtls-on → 复测 k8s-test
```

对照实验的变量隔离，和 Day 22"先开关、后注册"是同一条纪律。

### 坑 2：busybox nslookup 不吃 search 域（Day 22 坑复用）

`nslookup rabbitmq` 在 order Pod 里报 `rabbitmq.svc.cluster.local
NXDOMAIN`——nslookup 绕过 resolv.conf 的 search 列表，短名直接查
FQDN 必挂；wget/go 等走标准解析器（search: bookstore.svc.cluster.local…）
才正常。**测试里一律手写全限定名**（Day 22 04 篇已记，今天直接
沿用结论）。

### 坑 3：otelcol 对 GET / 回 HTTP 错误码，wget 视为失败

正向②不能用 `wget -qO-` 的退出码断言（404/405 也会退出非零，和
"出站被拒"分不清）。用 `wget -S` 抓状态行、grep `HTTP/`：
**有状态行 = DNS+TCP 都通**（拿到应用层响应了），没状态行才是被拒。

### 坑 4：keto-init 是 post-upgrade hook，会随本次升级重跑

`helm.sh/hook: post-install,post-upgrade`——策略清单先落地、hook
后跑，时序天然正确（当天实测 3s 完成 = 它的出站白名单活过了自己
的首次实战）。但反过来说：**如果 allow-keto-egress 写错，升级会
卡在 hook 失败**（backoffLimit 10 后 pending-upgrade，Day 21 坑 7
的 `helm rollback` 是退路）。

### 坑 5：Hubble relay 端口（Day 22 坑复用）

`port-forward svc/hubble-relay 4245:80`——服务端口是 80 不是文档
示例的 4245（Day 22 03 篇坑 2）。本日抓 `EGRESS DENIED` 现场时
沿用。

## 四、验证与回滚

```bash
helm lint charts/bookstore                    # 渲染体检（0 修改碰集群）
bash scripts/k8s-deploy.sh lint               # 96 个资源，27 NP + 4 CNP
helm upgrade bookstore … --force-conflicts --wait
task k8s-test                                 # 基线（mtls-off）
bash scripts/k8s-deploy.sh mtls-on && task k8s-test   # 复测
bash scripts/k8s-load.sh 3 6                  # 下单全链路（含 rabbitmq 出站）
```

回滚路径（三级，由轻到重）：

```bash
# ① 只摘出站（精确回到 Day 22 策略面）
kubectl delete netpol default-deny-egress allow-egress -n bookstore   # 或按名逐条
# ② 整个 chart 回滚
helm rollback bookstore -n bookstore
# ③ 连 mTLS 一起摘
bash scripts/k8s-deploy.sh mtls-off
```
