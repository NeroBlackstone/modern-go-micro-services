# Day 16 - 实施：清单文件与部署脚本

本篇按创建顺序走完所有改动。所有文件已在仓库中，可直接对照。

## 1. postgres-order：共享数据库

新建 `k8s/database/postgres-order.yaml`，结构与 Day 15 的 `postgres.yaml` 完全同构，只改三处名字：

```yaml
# ConfigMap / Secret / PVC / Deployment / Service 五件套
metadata:
  name: postgres-order-config      # ← 原 postgres-book-config
data:
  POSTGRES_DB: order_db            # ← 原 book_db
# ...
metadata:
  name: postgres-order             # Service 名 = 配置里的 database.host
```

**为什么这样写？**

- Service 名 `postgres-order` 必须与 `configs/order-service.yaml`、`configs/admin-service.yaml` 里的 `database.host` 一致——应用零修改
- order 和 admin **共用这一个实例**（同一个 `order_db`），只建一份清单
- 探针用 `pg_isready -U bookstore -d order_db`，`-d` 指向真实库名，比只探端口更真

## 2. RabbitMQ：第一个消息队列进 K8s

新建 `k8s/messaging/rabbitmq.yaml`：

```yaml
apiVersion: v1
kind: ConfigMap
metadata: { name: rabbitmq-config, namespace: bookstore }
data:
  RABBITMQ_DEFAULT_USER: guest
---
apiVersion: v1
kind: Secret
metadata: { name: rabbitmq-secret, namespace: bookstore }
stringData:
  RABBITMQ_DEFAULT_PASS: guest
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: { name: rabbitmq-data, namespace: bookstore }
spec:
  accessModes: [ReadWriteOnce]
  resources: { requests: { storage: 1Gi } }
---
apiVersion: apps/v1
kind: Deployment
metadata: { name: rabbitmq, namespace: bookstore }
spec:
  replicas: 1
  # ...
  template:
    spec:
      containers:
        - name: rabbitmq
          image: rabbitmq:4-management-alpine
          ports:
            - { name: amqp, containerPort: 5672 }
            - { name: management, containerPort: 15672 }
          env:
            - name: RABBITMQ_DEFAULT_USER
              valueFrom: { configMapKeyRef: { name: rabbitmq-config, key: RABBITMQ_DEFAULT_USER } }
            - name: RABBITMQ_DEFAULT_PASS
              valueFrom: { secretKeyRef: { name: rabbitmq-secret, key: RABBITMQ_DEFAULT_PASS } }
          volumeMounts: [{ name: data, mountPath: /var/lib/rabbitmq }]
          startupProbe:                      # Erlang 启动慢，给足 150s 窗口
            exec: { command: ["rabbitmq-diagnostics", "-q", "ping"] }
            initialDelaySeconds: 10
            periodSeconds: 5
            failureThreshold: 30
          livenessProbe:                     # 诊断命令查活整个节点，比 TCP 真
            exec: { command: ["rabbitmq-diagnostics", "-q", "ping"] }
            initialDelaySeconds: 30
            periodSeconds: 30
            timeoutSeconds: 10
          readinessProbe:                    # 就绪只需端口通，用轻量 TCP
            tcpSocket: { port: 5672 }
            initialDelaySeconds: 10
            periodSeconds: 5
---
# Service: 5672 (AMQP) + 15672 (管理台)
```

**为什么这样写？**

- `RABBITMQ_DEFAULT_USER/PASS` 是 RabbitMQ 官方的初始化环境变量——首次启动时创建用户，**改了之后对已初始化的数据卷无效**（和 Postgres 的 `POSTGRES_PASSWORD` 同理）
- 三种探针用三种策略：startup 等启动、liveness 查活、readiness 探端口——RabbitMQ 是练这套组合的好素材
- 管理台端口 15672 也开 ClusterIP：集群内 `kubectl port-forward` 可达，排障用

## 3. order-service 的 ConfigMap / Secret

新建 `k8s/config/order-configmap.yaml`：

```yaml
apiVersion: v1
kind: ConfigMap
metadata: { name: order-config, namespace: bookstore }
data:
  DATABASE_HOST: "postgres-order"     # ← K8s Service 名
  DATABASE_PORT: "5432"
  DATABASE_USER: "bookstore"
  DATABASE_DBNAME: "order_db"
  DATABASE_SSLMODE: "disable"
  RABBITMQ_HOST: "rabbitmq"           # ← K8s Service 名
  RABBITMQ_PORT: "5672"
  RABBITMQ_USER: "guest"
  GIN_MODE: "debug"
  LOG_LEVEL: "info"
  SERVICE_AUTH_SERVICE_NAME: "order-service"
```

新建 `k8s/config/order-secret.yaml`：

```yaml
apiVersion: v1
kind: Secret
metadata: { name: order-secret, namespace: bookstore }
type: Opaque
stringData:
  DATABASE_PASSWORD: "bookstore123"
  RABBITMQ_PASSWORD: "guest"
  JWT_SECRET: "your-secret-key-change-in-production"
  # ↓ 必须与 k8s/config/book-secret.yaml 一致，否则 Day 13 的服务间认证挂掉
  SERVICE_AUTH_SECRET: "super-secret-key-change-in-production"
```

**为什么这样写？**

- 键名 = `internal/order/config/config.go` 里 `configenv.Str/Int` 读取的环境变量名；**本文件 + order-secret 合起来覆盖 configenv 的全部 15 个注入点**（6×DATABASE + 4×RABBITMQ + JWT_SECRET + SERVICE_AUTH_SECRET + SERVICE_AUTH_SERVICE_NAME + LOG_LEVEL + GIN_MODE），缺一个就只能靠镜像内 YAML 默认值兜底
- `SERVICE_AUTH_SECRET` 与 book-secret **必须同值**：order 调 book 的 gRPC 拦截器用它签/验 JWT（Day 13），两边不一致直接 `Unauthenticated`
- `JWT_SECRET` 沿用配置文件默认值——让测试文档能本地签发 token（见 04 篇）
- Kratos 三个 URL 配置项**不注入**：`cmd/order-service/main.go` 运行时并不使用它们（身份验证由 JWT 中间件完成）

## 4. admin-service 的 ConfigMap / Secret

新建 `k8s/config/admin-configmap.yaml`：

```yaml
apiVersion: v1
kind: ConfigMap
metadata: { name: admin-config, namespace: bookstore }
data:
  DATABASE_HOST: "postgres-order"    # ← 与 order-service 同一个库
  DATABASE_PORT: "5432"
  DATABASE_USER: "bookstore"
  DATABASE_DBNAME: "order_db"
  DATABASE_SSLMODE: "disable"
  GIN_MODE: "debug"
  LOG_LEVEL: "info"
```

新建 `k8s/config/admin-secret.yaml`：

```yaml
stringData:
  DATABASE_PASSWORD: "bookstore123"
  JWT_SECRET: "your-secret-key-change-in-production"   # ← 与 order-secret 同值
```

**为什么这样写？**

- **没有 `RABBITMQ_*` 键**：读代码可知 `cmd/admin-service/main.go` 声明了 rabbitmq 配置但从未连接——配置文件里的 rabbitmq 段是遗留物，不迁就它
- `JWT_SECRET` 与 order 同值：一个 token 打通 `/api/v1/orders` 和 `/api/v1/admin/orders` 两组路由（两边用同一把 HMAC 密钥验签）

## 5. order-service Deployment + Service

新建 `k8s/services/order-service.yaml`（关键段落）：

```yaml
apiVersion: apps/v1
kind: Deployment
metadata: { name: order-service, namespace: bookstore }
spec:
  replicas: 2
  template:
    metadata:
      labels: { app: order-service }
      annotations:
        checksum/order-config: "PLACEHOLDER"   # ← 部署脚本渲染真实哈希
        checksum/order-secret: "PLACEHOLDER"
    spec:
      containers:
        - name: order-service
          image: bookstore-order-service:latest
          imagePullPolicy: Never
          ports:
            - { name: http, containerPort: 8080 }
          env:
            # ConfigMap: DATABASE_* / RABBITMQ_* / GIN_MODE / LOG_LEVEL / SERVICE_AUTH_SERVICE_NAME（逐键）
            # Secret:    DATABASE_PASSWORD / RABBITMQ_PASSWORD / JWT_SECRET / SERVICE_AUTH_SECRET
            - name: VAULT_ADDR
              value: ""          # ← 置空即禁用 Vault（vaultclient 见空返回 nil）
            - name: VAULT_TOKEN
              value: ""
            - name: VAULT_KV_PATH
              value: ""
          startupProbe:
            httpGet: { path: /health, port: 8080 }
            initialDelaySeconds: 5
            periodSeconds: 5
            failureThreshold: 30     # 最多等 150s：依赖没就绪就靠重启收敛
          livenessProbe:
            httpGet: { path: /health, port: 8080 }
            initialDelaySeconds: 15
            periodSeconds: 10
          readinessProbe:
            httpGet: { path: /health, port: 8080 }
            initialDelaySeconds: 5
            periodSeconds: 5
          resources:
            requests: { cpu: 100m, memory: 128Mi }
            limits:   { cpu: 500m, memory: 256Mi }
---
apiVersion: v1
kind: Service
metadata: { name: order-service, namespace: bookstore }
spec:
  type: ClusterIP
  selector: { app: order-service }
  ports: [{ name: http, port: 8080, targetPort: 8080 }]
```

**为什么这样写？**

- `/health` 在 `cmd/order-service/main.go` 里已存在（gin 路由），直接 httpGet 探它，比 TCP 探针多验证一层"HTTP 栈活着"
- 没有 `depends_on`——postgres-order/rabbitmq 未就绪时进程 `Fatal` 退出，CrashLoop 重试收敛，startupProbe 给窗口
- 8080 一个端口承载 HTTP + `/metrics`（同 gin 实例），所以 Service 只需要一个端口——与 book 的双端口（9092 gRPC / 9093 metrics）不同
- `replicas: 2`：顺带演示 ClusterIP 对 2 个 Pod 的负载分发

## 6. admin-service Deployment + Service

新建 `k8s/services/admin-service.yaml`，与 order 同构，差异点：

| 项 | order | admin |
|---|---|---|
| image | `bookstore-order-service:latest` | `bookstore-admin-service:latest` |
| 端口 | 8080 | 8084 |
| replicas | 2 | 1（后台管理流量小） |
| Secret | 4 个键 | 2 个键（无 rabbitmq/service_auth） |
| 资源 | 100m/128Mi | 50m/64Mi（更轻） |

## 7. 部署脚本改造

`scripts/k8s-deploy.sh` 三处关键改动：

**① 配置哈希渲染函数**：

```bash
file_hash() { sha256sum "$1" | cut -c1-16; }

render() {
  local src="$1"; shift
  local sed_args=()
  while [ $# -gt 0 ]; do
    local key="$1" file="$2"; shift 2
    sed_args+=(-e "s|${key}: \"PLACEHOLDER\"|${key}: \"$(file_hash "$file")\"|")
  done
  sed "${sed_args[@]}" "$src"
}
```

**② deploy 时先构建/导入三个应用镜像 + 三个基础设施镜像，再按序 apply**：

```bash
docker build --target book-service  -t bookstore-book-service:latest .
docker build --target order-service -t bookstore-order-service:latest .
docker build --target admin-service -t bookstore-admin-service:latest .
k3d image import bookstore-book-service:latest \
                   bookstore-order-service:latest \
                   bookstore-admin-service:latest -c bookstore

# order/admin 的 Deployment 走渲染，其余直接 apply
render k8s/services/order-service.yaml \
  checksum/order-config  k8s/config/order-configmap.yaml \
  checksum/order-secret  k8s/config/order-secret.yaml | kubectl apply -f -
render k8s/services/admin-service.yaml \
  checksum/admin-config  k8s/config/admin-configmap.yaml \
  checksum/admin-secret  k8s/config/admin-secret.yaml | kubectl apply -f -
```

**③ 新增 `port-forward` 子命令**（无网关时代的标准姿势）：

```bash
kubectl port-forward -n bookstore svc/order-service 8080:8080 &
kubectl port-forward -n bookstore svc/admin-service 8084:8084 &
kubectl port-forward -n bookstore svc/book-service 9092:9092 9093:9093 &
wait
```

`Taskfile.yml` 对应新增 `k8s-pf` 任务。

## 8. 执行部署

```bash
task k8s-deploy        # 或 bash scripts/k8s-deploy.sh deploy
task k8s-status        # 查看全部资源
task k8s-test          # 三个服务健康检查
```

**预期 Pod 清单（bookstore 命名空间）**：

```
postgres-book ×1   postgres-order ×1   redis ×1   rabbitmq ×1
book-service ×2    order-service ×2    admin-service ×1        共 9 个
```

## 下一步

下一个文档中，我们将验证迁移结果：健康检查、JWT 接口测试、配置变更滚动更新演练与排障手册。
