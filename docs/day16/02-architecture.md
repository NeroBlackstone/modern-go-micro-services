# Day 16 - 架构设计：迁移范围与关键决策

## 迁移全景

```
迁移前 (Docker Compose)                迁移后 (Kubernetes / bookstore)
┌──────────────────────┐              ┌──────────────────────────────────────┐
│ postgres-order       │──┐           │ postgres-order  (Deployment×1+PVC)   │
│ rabbitmq             │──┤   ──→     │ rabbitmq        (Deployment×1+PVC)   │
│ order-service        │──┤           │ order-service   (Deployment×2)       │
│ admin-service        │──┘           │ admin-service   (Deployment×1)       │
│ (依赖 book-service)  │              │ book-service    (Day 15 已迁移)       │
└──────────────────────┘              │ postgres-book / redis (Day 15 已迁移) │
                                      └──────────────────────────────────────┘
```

**仍然不迁移**（按更新后的路线图顺延）：

- Traefik / Oathkeeper 等网关与认证栈 → **Day 21**（Ory 全家桶迁移）
- Vault → 继续用空 `VAULT_ADDR` 禁用（K8s Secret 替代，回流时机在 Day 21 之后讨论）
- Prometheus / Grafana / Tempo → **Day 20**
- HPA / PDB / Helm → **Day 18 / 19**

## 新增目录结构

```
k8s/
├── namespace.yaml
├── database/
│   ├── postgres.yaml            # Day 15: book 库
│   └── postgres-order.yaml      # Day 16: order 库（order/admin 共享）
├── cache/
│   └── redis.yaml               # Day 15
├── messaging/
│   └── rabbitmq.yaml            # Day 16: 消息队列（新目录）
├── config/
│   ├── book-configmap.yaml      # Day 15
│   ├── book-secret.yaml         # Day 15
│   ├── order-configmap.yaml     # Day 16
│   ├── order-secret.yaml        # Day 16
│   ├── admin-configmap.yaml     # Day 16
│   └── admin-secret.yaml        # Day 16
└── services/
    ├── book-service.yaml        # Day 15
    ├── order-service.yaml       # Day 16
    └── admin-service.yaml       # Day 16
```

## 关键决策

### 决策 1：完全不引入网关，port-forward 测试

```
Day 16 的访问路径：

本机 ──kubectl port-forward──▶ svc/order-service:8080
本机 ──kubectl port-forward──▶ svc/admin-service:8084
        （脚本: task k8s-pf）

不引入：Traefik / IngressClass / Oathkeeper
引入时：Day 17 (Cilium Ingress) + Day 21 (Oathkeeper ForwardAuth)
```

- ClusterIP Service 只在集群内可达，**这本身就是安全默认**——不暴露就不需要网关
- 测试流量走 port-forward，业务逻辑（JWT、gRPC）不受影响
- Compose 里的 Traefik 限流/熔断/重试中间件**不带过来**：应用内已有 resilience 层（Day 9），网关层的那些是 Day 21 的事

### 决策 2：共享数据库如实迁移，标注技术债

- order-service 与 admin-service 指向同一个 `postgres-order` Service、同一个 `order_db`
- 两者都跑 `AutoMigrate`——迁移内容相同，Postgres DDL 锁让并发建表安全收敛
- 文档标注：生产应使用独立迁移工具 + 迁移 Job，本仓库留作后续改进

### 决策 3：RabbitMQ 探针策略

RabbitMQ（Erlang VM）启动比 PostgreSQL 慢得多，探针要区别对待：

| 探针 | 方式 | 理由 |
|---|---|---|
| startupProbe | `rabbitmq-diagnostics -q ping`，最多等 150s | 启动慢，给足窗口，期间 liveness 不计数 |
| liveness | 同上，30s 一次 | 诊断命令能查活整个 Erlang 节点，比 TCP 更真 |
| readiness | `tcpSocket: 5672` | 端口通即可接单，诊断命令太重不适合高频执行 |

### 决策 4：配置哈希注解由部署脚本渲染

Pod 模板里写占位符：

```yaml
annotations:
  checksum/order-config: "PLACEHOLDER"
```

`scripts/k8s-deploy.sh` 的 `render()` 在 apply 前用 `sha256sum` 把占位符替换成配置文件真实哈希。这样：

- 配置文件变了 → 哈希变 → apply 时 Pod 模板变 → 自动滚动更新
- 配置没变 → 哈希不变 → apply 无操作（不无谓重启）
- 手动 `kubectl apply -f`（不走脚本）时注解保持占位符——文档注明此时改配置需手动 `kubectl rollout restart`

### 决策 5：镜像与加载策略（沿用 Day 15）

```bash
docker build --target order-service -t bookstore-order-service:latest .
k3d image import bookstore-*.latest -c bookstore
```

- `imagePullPolicy: Never`：只用本地镜像，防止 `latest` 标签被误拉
- 基础设施镜像（postgres/redis/rabbitmq）若本地已有，直接 import 进集群，避免节点再走 Docker Hub

### 决策 6：Vault / Tracing 置空（沿用 Day 15 惯例）

```yaml
- name: VAULT_ADDR
  value: ""     # vaultclient.NewClientFromEnv 见空返回 nil → 走本地配置
```

Tracing 指向不存在的 `tempo:4318`：OTel exporter 连接是惰性的，启动不失败，导出在后台静默丢弃（Day 20 接上 Tempo 即自动恢复）。

## 服务寻址：全部走 K8s DNS

```
order-service 配置（env 注入后）:
  database.host  = postgres-order   ──K8s DNS──▶ ClusterIP ──▶ Pod
  rabbitmq.host  = rabbitmq         ──K8s DNS──▶ ClusterIP ──▶ Pod
  (gRPC 目标硬编码 book-service:9092) ──K8s DNS──▶ ClusterIP ──▶ 2 个 Pod（round_robin）

admin-service 配置:
  database.host  = postgres-order   ──同上──
```

- Service 名 = 配置里的 host，**应用代码零修改**
- order → book 的 gRPC 在 Day 15 已经硬编码为 `book-service:9092`（K8s DNS + round_robin 负载均衡）
- Compose 里的 Consul 服务发现继续弃用（Day 15 已删 `internal/discovery`）

## 更新后的路线图

| Day | 主题 | 状态 |
|---|---|---|
| 15 | Kubernetes 入门：book-service 栈迁移 | ✅ 已完成 |
| **16** | **order/admin 迁移 + ConfigMap/Secret 进阶** | **← 本日** |
| 17 | Cilium：eBPF CNI、Ingress、NetworkPolicy、Hubble | 计划 |
| 18 | HPA 自动扩缩容、资源限制、PodDisruptionBudget | 计划 |
| 19 | Helm Charts 打包与参数化 | 计划 |
| 20 | 监控栈迁移（Prometheus + Grafana + Tempo） | 计划 |
| 21 | 认证体系迁移（Kratos + Hydra + Keto + Oathkeeper） | 计划 |

## 下一步

下一个文档中，我们将逐个创建全部 K8s 清单文件，并改造部署脚本完成迁移实践。
