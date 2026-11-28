# Day 16 - 测试与验证指南

## 前置条件检查

```bash
kubectl version --client
k3d version
docker info
task --version          # Go-Task（Day 15 引入）
```

## 一键部署

```bash
task k8s-deploy         # = bash scripts/k8s-deploy.sh deploy
# 或复用已有集群（幂等）：bash scripts/k8s-deploy.sh deploy
```

部署脚本会：建集群（已有则跳过）→ 构建并导入 3 个应用镜像 + 3 个基础设施镜像 →
按序 apply 全部清单（order/admin 走哈希渲染）→ 等待全部 Pod 就绪。

**预期结果**：bookstore 命名空间 9 个 Pod 全部 Running/Ready

```
postgres-book ×1   postgres-order ×1   redis ×1   rabbitmq ×1
book-service ×2    order-service ×2    admin-service ×1
```

## 验证检查清单

| # | 步骤 | 命令 | 预期结果（已实测） |
|---|------|------|------|
| 1 | 集群状态 | `task k8s-status` | 9 个 Pod 全部 1/1 Running |
| 2 | 健康检查 | `task k8s-test` | 三个 `/health` 都返回 `{"status":"ok"}` |
| 3 | 端口转发 | `task k8s-pf` | 转发 8080/8084/9092/9093 到本地 |
| 4 | 开放接口 | `curl localhost:8080/api/v1/reviews/book/1` | `{"code":0,...,"list":[]}` |
| 5 | 未带 token | `curl localhost:8080/api/v1/orders` | `401 missing authorization header` |
| 6 | 有效 JWT | 见下方签发脚本 | `200` + 订单列表 |
| 7 | 错误签名 | 换错误密钥签发 | `401 invalid or expired token` |
| 8 | 下单全链路 | 见下方 CreateOrder | `200`，`book_title` 来自 book-service gRPC |
| 9 | 配置变更演练 | 见下方"配置变更三部曲" | 快照/重启/自动滚动三种行为 |

## 端到端测试流程

### 1. 签发测试 JWT（Python 标准库，无需安装依赖）

环境变量里没有网关，我们本地扮演 Oathkeeper 签发 HMAC token——
这同时验证了 `JWT_SECRET` 确实从 K8s Secret 注入生效：

```bash
TOKEN=$(python3 - <<'EOF'
import hmac, hashlib, base64, json, time
def b64(d): return base64.urlsafe_b64encode(d).rstrip(b'=')
h = b64(json.dumps({"alg":"HS256","typ":"JWT"}).encode())
p = b64(json.dumps({
    "sub": "1",                     # 数字字符串 → handler 转成 uint(1)
    "email": "test@example.com",
    "username": "tester",
    "exp": int(time.time()) + 3600,
}).encode())
s = b64(hmac.new(b"your-secret-key-change-in-production",
                 h + b'.' + p, hashlib.sha256).digest())
print((h + b'.' + p + b'.' + s).decode())
EOF
)
```

### 2. 受保护接口

```bash
# 有效 token → 200
curl -s -H "Authorization: Bearer $TOKEN" http://localhost:8080/api/v1/orders

# 管理接口 → 404 order not found（认证已通过、查库正常，只是订单不存在）
curl -s -X PUT -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"status":"shipped"}' http://localhost:8084/api/v1/admin/orders/99999/status
```

### 3. 下单全链路（HTTP → gRPC → serviceauth → RabbitMQ → 双库）

先造一条书数据（book 库默认是空的）：

```bash
kubectl exec -n bookstore deploy/postgres-book -- psql -U bookstore -d book_db -c \
  "INSERT INTO books (title, author, price, stock, created_at, updated_at)
   VALUES ('K8s微服务实战', 'Nero', 59.90, 100, now(), now());"
```

下单——这一个请求穿过了 Day 16 迁移的全部组件：

```bash
curl -s -X POST -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"items":[{"book_id":1,"quantity":2}]}' http://localhost:8080/api/v1/orders
```

预期：`{"code":0,"data":{"total_amount":119.8,"items":[{"book_title":"K8s微服务实战",...}]}}`

- `book_title` 是 order-service 通过 **gRPC 调 book-service 查回来的**
  → 验证 K8s DNS（`book-service:9092`）+ Day 13 的 serviceauth（`SERVICE_AUTH_SECRET` 两边一致）
- 订单落 `order_db` → 验证共享数据库
- RabbitMQ producer 在启动时已建连 → 验证消息队列依赖

## 配置变更三部曲（核心教学演示）

以下完整走一遍 `LOG_LEVEL: info → debug → info`，三种行为全部实测：

### ① 只改 ConfigMap，不重启 → 不生效

```bash
kubectl apply -f k8s/config/order-configmap.yaml   # （先把文件里 LOG_LEVEL 改成 debug）
kubectl exec -n bookstore deploy/order-service -- sh -c 'echo $LOG_LEVEL'
# → info   （环境变量是启动时的快照，旧 Pod 感知不到变化）
```

### ② 手动重启 → 生效

```bash
kubectl rollout restart deployment/order-service -n bookstore
kubectl rollout status deployment/order-service -n bookstore --timeout=120s
kubectl exec -n bookstore deploy/order-service -- sh -c 'echo $LOG_LEVEL'
# → debug
```

### ③ 走部署脚本 → 哈希注解自动滚动（推荐姿势）

```bash
# 文件改回 info 后：
kubectl apply -f k8s/config/order-configmap.yaml
HASH=$(sha256sum k8s/config/order-configmap.yaml | cut -c1-16)
sed "s|checksum/order-config: \"PLACEHOLDER\"|checksum/order-config: \"$HASH\"|" \
  k8s/services/order-service.yaml | kubectl apply -f -
# 哈希变了 → Pod 模板变了 → 无需 restart 自动滚动
# 哈希没变 → apply 是无操作 → 不会无谓重启
```

**验证注解生效**：

```bash
kubectl get pod -n bookstore -l app=order-service \
  -o jsonpath='{.items[0].metadata.annotations.checksum/order-config}'
# → 40d9badb4bf7bbeb（真实哈希；手动 apply 而不渲染时会是 PLACEHOLDER 占位符）
```

## 常见问题排查

### 1. order-service CrashLoopBackOff（刚部署时）

```
FATAL failed to connect to rabbitmq: dial tcp ... connection refused
```

**这是预期行为**：K8s 没有 `depends_on`，order-service 启动时 rabbitmq 可能未就绪。
等 rabbitmq Ready 后，order-service 会在下一次重启中自动收敛（实测约 1-2 分钟）。
若持续 Crash，`kubectl logs -n bookstore -l app=order-service --previous` 查上次日志。

### 2. rabbitmq Pod 一直 ContainerCreating（镜像拉取卡住）

```
Pulling image "rabbitmq:4-management-alpine"   ← 卡几分钟不动
```

原因：本地 docker 里的该镜像是带 attestation 的多架构索引，`k3d image import`
可能报 `ctr: content digest ... not found` 导入失败，节点便去 Docker Hub 拉。

**修复**（扁平化重建后导入）：

```bash
mkdir -p /tmp/flatten && printf 'FROM rabbitmq:4-management-alpine\n' > /tmp/flatten/Dockerfile
docker build -t rabbitmq:4-management-alpine /tmp/flatten
k3d image import rabbitmq:4-management-alpine -c bookstore
kubectl delete pod -n bookstore -l app=rabbitmq   # 强制用本地镜像重建
```

### 3. rabbitmq 反复重启，事件里见 `Startup probe failed: command timed out ... after 1s`

**探针坑**：`timeoutSeconds` 不写默认只有 **1 秒**，而 `rabbitmq-diagnostics` 要 2s+。
`k8s/messaging/rabbitmq.yaml` 的 startupProbe 必须显式 `timeoutSeconds: 10`。
排查探针：`kubectl describe pod -n bookstore -l app=rabbitmq` 看 Events。

### 4. 改了配置文件但新 Pod 还是旧值

九成是**只 apply 了 Deployment、忘了 apply ConfigMap**（哈希变了会滚动，
但滚动读的还是集群里没更新的旧 ConfigMap）。正确顺序：

```bash
kubectl apply -f k8s/config/order-configmap.yaml    # 1. 先更数据
# 2. 再走渲染 apply（或 rollout restart）
```

### 5. gRPC 调用报 Unauthenticated

`SERVICE_AUTH_SECRET` 与 `k8s/config/book-secret.yaml` 不一致——
order-secret 里的值必须和 book-secret 完全相同（Day 13 的约定）。

## 清理

```bash
task k8s-delete          # 删除整个 k3d 集群
# 只清资源：
kubectl delete namespace bookstore && bash scripts/k8s-deploy.sh deploy
```

## 下一步学习建议（路线图更新）

- **Day 17**：**Cilium**——eBPF CNI 替换 flannel（重建集群：`--flannel-backend=none`）、
  Cilium Ingress/Gateway API（从此告别 Traefik）、NetworkPolicy、Hubble 流可观测
- **Day 18**：HPA 自动扩缩容、资源限制进阶、PodDisruptionBudget
- **Day 19**：Helm Charts 打包，参数化配置管理
- **Day 20**：完整监控栈迁移（Prometheus + Grafana + Tempo + Hubble 对照）
- **Day 21**：完整认证体系迁移（Kratos + Hydra + Keto + Oathkeeper）

> Day 16 遗留的技术债（如实记录）：共享库双 AutoMigrate 应改独立迁移工具；
> Secret 仍是明文存 etcd，敏感密钥回流 Vault 的时机在 Day 21 之后讨论。
