# Day 15 - 实践：从 Docker Compose 到 Kubernetes

## 目录结构

```
k8s/
├── namespace.yaml
├── database/
│   └── postgres.yaml
├── cache/
│   └── redis.yaml
├── config/
│   ├── book-configmap.yaml
│   └── book-secret.yaml
└── services/
    └── book-service.yaml
```

## Step 0: 搭建环境

```bash
# 创建 k3d 集群，映射端口 80
k3d cluster create bookstore \
  --port 80:80@loadbalancer \
  --port 443:443@loadbalancer

# 验证
kubectl cluster-info
kubectl get nodes
```

## Step 1: 创建 Namespace

```bash
kubectl apply -f k8s/namespace.yaml
```

所有后续资源都部署到 `bookstore` 命名空间。

## Step 2: 部署 PostgreSQL

```bash
kubectl apply -f k8s/database/postgres.yaml
```

### 配置详解：为什么这样写？

#### 1. ConfigMap — 非敏感配置

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: postgres-book-config
  namespace: bookstore
data:
  POSTGRES_DB: book_db      # 数据库名
  POSTGRES_USER: bookstore  # 用户名
```

**为什么用 ConfigMap？**
- 数据库名、用户名不属于敏感信息，不需要加密
- 后续可以方便修改，不用改 Deployment
- 遵循 K8s 最佳实践：配置与代码分离

#### 2. Secret — 敏感配置

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: postgres-book-secret
  namespace: bookstore
type: Opaque
stringData:
  POSTGRES_PASSWORD: bookstore123  # 密码（明文写入，K8s 自动 base64 编码）
```

**为什么用 Secret？**
- 密码需要保护，不能明文放在 ConfigMap 或 Pod 定义中
- Secret 存储在 etcd 中，可以配置加密
- 通过 volume 或环境变量注入 Pod，避免暴露

#### 3. PVC — 持久化存储

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: postgres-book-data
  namespace: bookstore
spec:
  accessModes:
    - ReadWriteOnce        # 单节点读写（Pod 重启数据不丢）
  resources:
    requests:
      storage: 1Gi         # 申请 1GB 存储
```

**为什么需要 PVC？**
- Pod 重启/删除后，临时存储会丢失
- PVC 绑定到持久化卷，数据持久保存
- PostgreSQL 数据必须持久化，否则重启就丢数据

#### 4. Deployment — 核心配置

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: postgres-book
  namespace: bookstore
spec:
  replicas: 1              # 单副本（学习阶段够用）
  selector:
    matchLabels:
      app: postgres-book   # 必须与 template.labels 一致
```

**为什么用 Deployment？**
- 学习阶段简单易懂，生产环境可换 StatefulSet
- 单副本时 Deployment 和 StatefulSet 差异不大
- 提供自动重启、滚动更新等基础能力

#### 5. 容器配置 — 环境变量注入

```yaml
containers:
  - name: postgres
    image: postgres:18-alpine
    ports:
      - containerPort: 5432
    env:
      - name: POSTGRES_DB
        valueFrom:
          configMapKeyRef:          # 从 ConfigMap 读取
            name: postgres-book-config
            key: POSTGRES_DB
      - name: POSTGRES_PASSWORD
        valueFrom:
          secretKeyRef:             # 从 Secret 读取
            name: postgres-book-secret
            key: POSTGRES_PASSWORD
```

**为什么这样注入？**
- 配置集中管理，修改 ConfigMap/Secret 即可生效
- 敏感信息不暴露在 yaml 文件中
- 符合 K8s 最佳实践

#### 6. 健康检查 — 三种探针

```yaml
startupProbe:                    # 启动探针（数据库启动慢，给足时间）
  exec:
    command: ["pg_isready", "-U", "bookstore", "-d", "book_db"]
  initialDelaySeconds: 5
  periodSeconds: 5
  failureThreshold: 10           # 最多等 50 秒启动

livenessProbe:                   # 存活探针（挂了就重启）
  exec:
    command: ["pg_isready", "-U", "bookstore", "-d", "book_db"]
  initialDelaySeconds: 15
  periodSeconds: 10

readinessProbe:                  # 就绪探针（没就绪就不接收流量）
  exec:
    command: ["pg_isready", "-U", "bookstore", "-d", "book_db"]
  initialDelaySeconds: 5
  periodSeconds: 5
```

**为什么需要三种探针？**
- `startupProbe`：数据库启动需要时间，给它时间初始化
- `livenessProbe`：检测进程是否存活，挂了自动重启
- `readinessProbe`：检测是否就绪，没就绪的 Pod 不接收请求

#### 7. 资源限制

```yaml
resources:
  requests:
    cpu: 100m        # 申请 0.1 核 CPU（调度用）
    memory: 256Mi    # 申请 256MB 内存
  limits:
    cpu: 500m        # 最多用 0.5 核 CPU
    memory: 512Mi    # 最多用 512MB 内存
```

**为什么要设置资源限制？**
- `requests`：调度器据此选择节点（确保节点有足够资源）
- `limits`：防止 Pod 吃掉所有资源，影响其他服务
- 不设置可能导致节点资源耗尽，整个集群不稳定

#### 8. Service — 网络入口

```yaml
apiVersion: v1
kind: Service
metadata:
  name: postgres-book      # 其他服务通过这个名字访问
  namespace: bookstore
spec:
  type: ClusterIP          # 仅集群内部可访问
  selector:
    app: postgres-book     # 路由到带这个标签的 Pod
  ports:
    - port: 5432           # Service 端口
      targetPort: 5432     # Pod 端口
```

**为什么需要 Service？**
- Pod IP 是动态的，重启后会变
- Service 提供稳定的 DNS 名称（`postgres-book.bookstore.svc.cluster.local`）
- 其他服务只需配置 `postgres-book` 即可访问数据库

等待 Pod 就绪：
```bash
kubectl wait --for=condition=ready pod -l app=postgres-book -n bookstore --timeout=60s
```

## Step 3: 部署 Redis

```bash
kubectl apply -f k8s/cache/redis.yaml
```

### 配置详解：为什么这样写？

#### 1. PVC — 持久化缓存数据

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: redis-data
  namespace: bookstore
spec:
  accessModes:
    - ReadWriteOnce
  resources:
    requests:
      storage: 1Gi
```

**为什么需要持久化 Redis？**
- 默认情况下 Redis 是内存数据库，Pod 重启数据丢失
- 如果用作持久缓存（如会话存储），需要持久化
- 如果只是临时缓存，可以不用 PVC（重启自动清空）

#### 2. Deployment — 简化配置

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: redis
  namespace: bookstore
spec:
  replicas: 1
```

**为什么没有 ConfigMap 和 Secret？**
- Redis 默认不需要密码（开发环境）
- 配置简单，直接在容器启动命令中设置即可
- 生产环境应该加上密码和配置文件

#### 3. 容器配置

```yaml
containers:
  - name: redis
    image: redis:8-alpine      # Alpine 版本更小
    ports:
      - containerPort: 6379
    volumeMounts:
      - name: data
        mountPath: /data       # Redis 数据目录
```

**为什么用 Alpine 版本？**
- 镜像更小（~30MB vs ~100MB）
- 启动更快
- 安全漏洞更少

#### 4. 健康检查

```yaml
startupProbe:
  exec:
    command: ["redis-cli", "ping"]  # 返回 PONG 表示正常
  initialDelaySeconds: 5
  periodSeconds: 5
  failureThreshold: 10

livenessProbe:
  exec:
    command: ["redis-cli", "ping"]
  initialDelaySeconds: 15
  periodSeconds: 10

readinessProbe:
  exec:
    command: ["redis-cli", "ping"]
  initialDelaySeconds: 5
  periodSeconds: 5
```

**为什么用 `redis-cli ping`？**
- Redis 官方健康检查命令
- 返回 `PONG` 表示服务正常
- 比 TCP Socket 检查更准确（能检测 Redis 进程卡死）

#### 5. 资源限制

```yaml
resources:
  requests:
    cpu: 50m          # Redis 非常轻量
    memory: 64Mi
  limits:
    cpu: 200m
    memory: 128Mi
```

**为什么资源比 PostgreSQL 少？**
- Redis 是内存数据库，主要消耗内存
- 开发环境数据量小，64MB-128MB 足够
- 生产环境根据数据量调整

#### 6. Service — 稳定访问入口

```yaml
apiVersion: v1
kind: Service
metadata:
  name: redis          # 其他服务通过这个名字访问
  namespace: bookstore
spec:
  type: ClusterIP
  selector:
    app: redis
  ports:
    - port: 6379
      targetPort: 6379
```

**为什么 Service 名称是 `redis`？**
- 与 book-service 配置中的 `redis.host: redis` 一致
- Kubernetes DNS 自动解析：`redis.bookstore.svc.cluster.local`
- 所有服务只需配置 `redis` 即可访问

等待 Pod 就绪：
```bash
kubectl wait --for=condition=ready pod -l app=redis -n bookstore --timeout=60s
```

## Step 4: 部署 book-service

### 4.1 构建并加载镜像

```bash
# 在项目根目录构建镜像
docker build --target book-service -t bookstore-book-service:latest .

# 导入到 k3d 集群
k3d image import bookstore-book-service:latest -c bookstore
```

### 4.2 部署配置

```bash
# 先部署 ConfigMap 和 Secret
kubectl apply -f k8s/config/book-configmap.yaml
kubectl apply -f k8s/config/book-secret.yaml

# 再部署 Deployment 和 Service
kubectl apply -f k8s/services/book-service.yaml
```

### 配置详解：为什么这样写？

#### 1. Deployment — 多副本部署

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: book-service
  namespace: bookstore
spec:
  replicas: 2              # 2 个副本，验证多副本能力
```

**为什么用 2 个副本？**
- 学习阶段验证 K8s 的负载均衡能力
- 演示滚动更新时不会中断服务
- 生产环境根据流量调整（3-5 个副本）

#### 2. 镜像配置

```yaml
containers:
  - name: book-service
    image: bookstore-book-service:latest
    imagePullPolicy: Never  # k3d 使用本地镜像，不从远程拉取
```

**为什么 `imagePullPolicy: Never`？**
- k3d 是本地 K8s 集群，镜像需要手动导入
- 设置为 Never 避免从 Docker Hub 拉取
- 必须先执行 `k3d image import` 导入镜像

#### 3. 端口配置

```yaml
ports:
  - name: grpc
    containerPort: 9092    # gRPC 服务端口
    protocol: TCP
  - name: metrics
    containerPort: 9093    # Prometheus 指标端口
    protocol: TCP
```

**为什么有两个端口？**
- `9092`：gRPC 服务端口，供其他服务调用
- `9093`：Prometheus 指标端口，用于监控
- 分离业务流量和监控流量

#### 4. 环境变量注入

```yaml
env:
  # 从 ConfigMap 注入非敏感配置
  - name: DATABASE_HOST
    valueFrom:
      configMapKeyRef:
        name: book-config
        key: DATABASE_HOST
  # 从 Secret 注入敏感配置
  - name: DATABASE_PASSWORD
    valueFrom:
      secretKeyRef:
        name: book-secret
        key: DATABASE_PASSWORD
```

**为什么这样注入？**
- ConfigMap 存储数据库地址、端口等非敏感配置
- Secret 存储密码、密钥等敏感信息
- 配置集中管理，修改 ConfigMap/Secret 即可生效

#### 5. 禁用 Vault 配置

```yaml
# K8s 中不需要的配置，禁用或跳过
- name: VAULT_ADDR
  value: ""
- name: VAULT_TOKEN
  value: ""
- name: VAULT_KV_PATH
  value: ""
```

**为什么禁用 Vault？**
- 本地学习环境不需要 Vault
- 通过 K8s Secret 替代 Vault 的配置管理功能
- 简化部署复杂度

#### 6. 健康检查 — TCP Socket

```yaml
startupProbe:
  tcpSocket:
    port: 9092             # 检测 gRPC 端口是否监听
  initialDelaySeconds: 10
  periodSeconds: 5
  failureThreshold: 30     # 最多等 150 秒启动

livenessProbe:
  tcpSocket:
    port: 9092
  initialDelaySeconds: 15
  periodSeconds: 10

readinessProbe:
  tcpSocket:
    port: 9092
  initialDelaySeconds: 5
  periodSeconds: 5
```

**为什么用 TCP Socket 而不是 HTTP？**
- book-service 是 gRPC 服务，没有 HTTP 健康检查端点
- TCP Socket 检测端口是否监听，简单有效
- 如果服务卡死但端口还监听，需要应用层健康检查（更复杂）

#### 7. 资源限制

```yaml
resources:
  requests:
    cpu: 100m
    memory: 128Mi
  limits:
    cpu: 500m
    memory: 256Mi
```

**为什么比 Redis 资源多？**
- book-service 是业务服务，处理请求需要 CPU
- gRPC 连接需要内存缓冲
- 生产环境根据 QPS 调整

#### 8. Service — 双端口暴露

```yaml
apiVersion: v1
kind: Service
metadata:
  name: book-service
  namespace: bookstore
spec:
  type: ClusterIP
  selector:
    app: book-service
  ports:
    - name: grpc
      port: 9092
      targetPort: 9092
    - name: metrics
      port: 9093
      targetPort: 9093
```

**为什么暴露两个端口？**
- `9092`：供其他服务调用（如 order-service）
- `9093`：供 Prometheus 抓取指标
- 同一个 Service 暴露多个端口

### 服务发现原理

```
order-service 访问 book-service 的流程：
┌─────────────────────────────────────────────────────────────┐
│ 1. order-service 发起 gRPC 请求                              │
│    目标地址：book-service:9092                               │
│                                                             │
│ 2. Kubernetes DNS 解析                                       │
│    book-service → ClusterIP（如 10.43.1.100）               │
│                                                             │
│ 3. kube-proxy 转发                                          │
│    ClusterIP → Pod IP（如 10.42.0.5:9092）                  │
│                                                             │
│ 4. 负载均衡                                                 │
│    多个 Pod 时，随机选择一个                                  │
└─────────────────────────────────────────────────────────────┘
```

**关键点**：
- 同一 Namespace 内，直接用服务名即可（`book-service`）
- 跨 Namespace 访问：`book-service.bookstore.svc.cluster.local`
- 无需额外配置 Consul/Eureka，K8s 内置服务发现

## Step 5: 验证

```bash
# 查看所有资源
kubectl get all -n bookstore

# 查看 Pod 状态
kubectl get pods -n bookstore -o wide

# 查看 Service
kubectl get svc -n bookstore

# 查看 book-service 日志
kubectl logs -l app=book-service -n bookstore --tail=50 -f
```

## Step 6: 清理

```bash
# 删除 bookstore 所有资源
kubectl delete namespace bookstore

# 删除集群
k3d cluster delete bookstore
```

## kubectl 常用命令速查

```bash
# 查看资源
kubectl get pods -n bookstore                    # 查看 Pod
kubectl get pods -n bookstore -o wide            # 查看 Pod（含节点信息）
kubectl get svc -n bookstore                     # 查看 Service
kubectl get all -n bookstore                     # 查看所有资源
kubectl get events -n bookstore --sort-by=.time  # 查看事件（按时间排序）

# 调试排查
kubectl describe pod <pod-name> -n bookstore     # 查看 Pod 详情
kubectl logs <pod-name> -n bookstore             # 查看 Pod 日志
kubectl logs <pod-name> -n bookstore -f          # 实时查看日志
kubectl exec -it <pod-name> -n bookstore -- sh   # 进入 Pod

# 扩缩容
kubectl scale deployment book-service --replicas=3 -n bookstore

# 滚动更新
kubectl rollout status deployment book-service -n bookstore
kubectl rollout history deployment book-service -n bookstore
kubectl rollout undo deployment book-service -n bookstore

# 配置管理
kubectl get configmap -n bookstore
kubectl get secret -n bookstore
kubectl describe configmap book-config -n bookstore
```

## 下一步

在下一个文档中，我们将进行完整的测试验证，并整理常见问题排查方法。
