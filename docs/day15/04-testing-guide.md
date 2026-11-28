# Day 15 - 测试与验证指南

## 前置条件检查

```bash
# 检查工具安装
kubectl version --client        # kubectl 已安装
k3d version                     # k3d 已安装
helm version                    # helm 已安装
docker info                     # Docker 正在运行
```

## 验证检查清单

| 步骤 | 命令 | 预期结果 |
|------|------|----------|
| 集群状态 | `kubectl cluster-info` | 显示 control plane 地址 |
| 节点就绪 | `kubectl get nodes` | 所有节点 Ready |
| bookstore Pod | `kubectl get pods -n bookstore` | 全部 Running/Ready |
| Service 连通 | `kubectl exec -it ... -- nc postgres-book 5432` | 连接成功 |

## 常见问题排查

### 1. Pod 状态异常

```bash
# Pod CrashLoopBackOff / Error
kubectl describe pod <pod-name> -n bookstore    # 查看 Events 部分
kubectl logs <pod-name> -n bookstore             # 查看容器日志
kubectl logs <pod-name> -n bookstore --previous  # 查看上一次崩溃日志
```

**常见原因**：
- 镜像拉取失败 → 检查镜像名称和 k3d 集群中是否有该镜像
- 配置错误 → 检查 ConfigMap/Secret 是否正确创建
- 依赖服务未就绪 → 检查 PostgreSQL/Redis 是否 Running

### 2. Pod Pending

```bash
kubectl describe pod <pod-name> -n bookstore
# 查看 Events 中的 Reason：
# - Insufficient cpu/memory → 资源不足
# - 0/N nodes are available → 调度问题
```

### 3. Service 无法连通

```bash
# 检查 Service 是否存在
kubectl get svc -n bookstore

# 检查 Service 的 Endpoints（是否有后端 Pod）
kubectl describe svc book-service -n bookstore

# 在 Pod 内测试连通性
kubectl exec -it <book-service-pod> -n bookstore -- sh
  wget -qO- http://postgres-book:5432 || echo "Connection failed"
```

**常见原因**：
- Service 的 selector 标签与 Pod 标签不匹配
- Pod 的 readinessProbe 失败（不会被加入 Endpoints）

### 4. 端口映射问题

```bash
# 确认 k3d 集群映射了端口 80
k3d cluster list
docker ps | grep k3d
```

## 端到端测试流程

```bash
# 1. 搭建环境
k3d cluster create bookstore --port 80:80@loadbalancer

# 2. 部署应用
kubectl apply -f k8s/namespace.yaml
kubectl apply -f k8s/database/postgres.yaml
kubectl apply -f k8s/cache/redis.yaml
kubectl apply -f k8s/config/book-configmap.yaml
kubectl apply -f k8s/config/book-secret.yaml
kubectl apply -f k8s/services/book-service.yaml

# 3. 等待就绪
kubectl wait --for=condition=ready pod -l app=postgres-book -n bookstore --timeout=60s
kubectl wait --for=condition=ready pod -l app=redis -n bookstore --timeout=60s
kubectl wait --for=condition=ready pod -l app=book-service -n bookstore --timeout=120s

# 4. 验证
kubectl get all -n bookstore

# 5. 清理
k3d cluster delete bookstore
```

## 一键部署脚本

可以将部署步骤封装为脚本：

```bash
#!/bin/bash
set -e

echo "=== Step 1: 创建集群 ==="
k3d cluster create bookstore \
  --port 80:80@loadbalancer

echo "=== Step 2: 构建并加载镜像 ==="
docker build --target book-service -t bookstore-book-service:latest .
k3d image import bookstore-book-service:latest -c bookstore

echo "=== Step 3: 部署应用 ==="
kubectl apply -f k8s/namespace.yaml
kubectl apply -f k8s/database/postgres.yaml
kubectl apply -f k8s/cache/redis.yaml
kubectl apply -f k8s/config/book-configmap.yaml
kubectl apply -f k8s/config/book-secret.yaml
kubectl apply -f k8s/services/book-service.yaml

echo "=== Step 4: 等待就绪 ==="
kubectl wait --for=condition=ready pod -l app=postgres-book -n bookstore --timeout=60s
kubectl wait --for=condition=ready pod -l app=redis -n bookstore --timeout=60s
kubectl wait --for=condition=ready pod -l app=book-service -n bookstore --timeout=120s

echo "=== 部署完成 ==="
kubectl get all -n bookstore
```

## 下一步学习建议

- **Day 16**：迁移更多服务（order-service、admin-service），ConfigMap/Secret 深入
- **Day 17**：HPA 自动扩缩容、资源限制、PodDisruptionBudget
- **Day 18**：Helm Charts 打包，参数化配置管理
- **Day 19**：完整监控栈迁移（Prometheus + Grafana + Tempo）
- **Day 20**：完整认证体系迁移（Kratos + Hydra + Keto + Oathkeeper）
