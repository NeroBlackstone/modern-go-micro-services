# Day 15 - 架构设计：本地 Kubernetes 环境搭建

## 本地 K8s 环境选择

| 工具 | 说明 | 优点 | 缺点 |
|------|------|------|------|
| **k3d** | k3s in Docker | 轻量、启动快 | 功能比完整 K8s 少 |
| **kind** | K8s in Docker | 官方维护、兼容性好 | 稍重 |
| **Minikube** | 单节点 K8s | 功能完整、VM 隔离 | 资源占用大 |

**推荐 k3d**：启动最快，资源占用最小。

## 安装步骤

### 1. 安装 kubectl

```bash
curl -LO "https://dl.k8s.io/release/$(curl -L -s https://dl.k8s.io/release/stable.txt)/bin/linux/amd64/kubectl"
chmod +x kubectl
sudo mv kubectl /usr/local/bin/
```

### 2. 安装 k3d

```bash
curl -s https://raw.githubusercontent.com/k3d-io/k3d/main/install.sh | bash
```

### 3. 创建集群

```bash
# 创建集群，映射端口 80/443
k3d cluster create bookstore \
  --port 80:80@loadbalancer \
  --port 443:443@loadbalancer
```

### 4. 验证环境

```bash
# 检查集群状态
kubectl cluster-info

# 检查节点
kubectl get nodes
```

## 项目迁移到 K8s 的架构设计

### 整体架构图

```
┌────────────────────────────────────────────────────────────────────┐
│                        Kubernetes Cluster                           │
│                                                                     │
│  ┌─── bookstore namespace ───────────────────────────────────────┐ │
│  │                                                                │ │
│  │  ┌──────────────┐    ┌──────────────┐    ┌──────────────┐    │ │
│  │  │ book-service │    │ book-service │    │ book-service │    │ │
│  │  │   Pod (1)    │    │   Pod (2)    │    │   Pod (3)    │    │ │
│  │  │  :9092 gRPC  │    │  :9092 gRPC  │    │  :9092 gRPC  │    │ │
│  │  │  :9093 端口  │    │  :9093 端口  │    │  :9093 端口  │    │ │
│  │  └──────┬───────┘    └──────┬───────┘    └──────┬───────┘    │ │
│  │         └───────────────────┼───────────────────┘             │ │
│  │                             ▼                                  │ │
│  │                    ┌────────────────┐                          │ │
│  │                    │ book-service   │  Service (ClusterIP)     │ │
│  │                    │  :9092         │                          │ │
│  │                    └────────────────┘                          │ │
│  │                                                                │ │
│  │  ┌──────────────┐    ┌──────────────┐                         │ │
│  │  │ postgres-book│    │    redis      │                         │ │
│  │  │   Pod        │    │    Pod       │                         │ │
│  │  │   :5432      │    │    :6379     │                         │ │
│  │  └──────┬───────┘    └──────┬───────┘                         │ │
│  │         ▼                    ▼                                 │ │
│  │  ┌────────────┐      ┌────────────┐                           │ │
│  │  │ postgres-  │      │   redis    │  Services (ClusterIP)     │ │
│  │  │ book :5432 │      │   :6379    │                           │ │
│  │  └────────────┘      └────────────┘                           │ │
│  │                                                                │ │
│  │  ┌────────────────────────────────────┐                       │ │
│  │  │          PVC (持久化存储)            │                       │ │
│  │  │  postgres-book-pvc  redis-pvc      │                       │ │
│  │  └────────────────────────────────────┘                       │ │
│  └────────────────────────────────────────────────────────────────┘ │
└────────────────────────────────────────────────────────────────────┘
```

### Day 15 迁移范围（渐进式）

Day 15 只迁移最简单的基础链路，验证 K8s 环境可用：

```
迁移前 (Docker Compose)                迁移后 (Kubernetes)
┌─────────────────────┐              ┌─────────────────────┐
│ postgres-book       │    ──→       │ postgres-book       │
│ redis               │    ──→       │ redis               │
│ book-service        │    ──→       │ book-service        │
│ (gRPC + metrics)    │              │ (Deployment x 2)    │
└─────────────────────┘              └─────────────────────┘
```

**暂不迁移**（留给后续 Day）：
- order-service、admin-service（依赖更多组件）
- Vault（可用 K8s Secret 替代，后续再集成）
- Ory 系列（Kratos/Hydra/Keto/Oathkeeper）
- 监控栈（Prometheus/Grafana/Tempo）

### 关键配置映射

#### book-service.yaml → K8s 资源

```yaml
# configs/book-service.yaml 中的配置          → K8s 资源映射
database:
  host: postgres-book                    → Service 名称自动解析
  port: 5432                             → Service port
  user: bookstore                        → ConfigMap
  password: bookstore123                 → Secret
  dbname: book_db                        → ConfigMap
redis:
  host: redis                            → Service 名称自动解析
  port: 6379                             → Service port
service_auth:
  shared_secret: "${SERVICE_AUTH_SECRET}" → Secret
tracing:
  endpoint: "tempo:4318"                 → 暂时跳过（Day 16+ 再加）
```

### 目录结构

```
k8s/
├── namespace.yaml              # bookstore 命名空间
├── database/
│   └── postgres.yaml           # ConfigMap + Secret + PVC + Deployment + Service
├── cache/
│   └── redis.yaml              # PVC + Deployment + Service
├── config/
│   ├── book-configmap.yaml     # book-service 非敏感配置
│   └── book-secret.yaml        # book-service 敏感配置
└── services/
    └── book-service.yaml       # Deployment + Service
```

### 镜像构建策略

由于 book-service 使用项目的 Dockerfile 构建，需要先构建镜像再加载到 k3d 集群：

```bash
# 1. 构建镜像（使用项目 Dockerfile 的 book-service target）
docker build --target book-service -t bookstore-book-service:latest .

# 2. 导入到 k3d 集群
k3d image import bookstore-book-service:latest -c bookstore
```

### Service 名称一致性

K8s 中 Service 名称必须与应用配置中的 host 一致，这样应用无需修改代码：

```
book-service.yaml 中:       host: postgres-book
K8s Service 名称:          metadata.name: postgres-book
→ book-service 通过 DNS 解析 postgres-book → 获得 Service ClusterIP → 转发到 Pod
```

### 服务发现：K8s DNS 替代 Consul

K8s 内置了 DNS 服务发现，同 Namespace 内的服务可以直接用服务名访问：

```
Docker Compose (Consul):              Kubernetes (DNS):
┌─────────────────────────┐          ┌─────────────────────────┐
│ consul:///book-service  │    →     │ book-service:9092       │
│ 需要 Consul 注册/发现    │          │ K8s DNS 自动解析         │
└─────────────────────────┘          └─────────────────────────┘
```

**优势**：
- 无需额外部署 Consul
- K8s 自动维护服务列表
- 内置负载均衡（ClusterIP）

## 下一步

在下一个文档中，我们将逐步创建所有 K8s 清单文件，完成迁移实践。
