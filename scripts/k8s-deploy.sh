#!/bin/bash
set -e

CLUSTER_NAME="bookstore"

# 颜色输出
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $1"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

# 计算配置文件内容哈希（取前 16 位），用于 Pod 模板的 checksum 注解。
# ConfigMap/Secret 更新不会重启 Pod，哈希变了 apply 时模板就变了 → 自动滚动更新。
file_hash() { sha256sum "$1" | cut -c1-16; }

# 渲染 Deployment：把 checksum 的 PLACEHOLDER 替换为配置文件真实哈希
render() {
  local src="$1"
  shift
  # 剩余参数: "注解名:配置文件" 对
  local sed_args=()
  while [ $# -gt 0 ]; do
    local key="$1" file="$2"; shift 2
    sed_args+=(-e "s|${key}: \"PLACEHOLDER\"|${key}: \"$(file_hash "$file")\"|")
  done
  sed "${sed_args[@]}" "$src"
}

# 检查工具
command -v kubectl >/dev/null 2>&1 || error "kubectl 未安装"
command -v k3d >/dev/null 2>&1 || error "k3d 未安装"
command -v helm >/dev/null 2>&1 || error "helm 未安装"
command -v docker >/dev/null 2>&1 || error "docker 未安装"

ACTION=${1:-deploy}

case $ACTION in
  deploy)
    info "=== Step 1: 创建 k3d 集群 ==="
    k3d cluster create $CLUSTER_NAME \
      --port 80:80@loadbalancer \
      --port 443:443@loadbalancer \
      --k3s-arg "--disable=traefik@server:0" 2>/dev/null || warn "集群已存在，跳过创建"

    info "=== Step 2: 构建并加载镜像 (book / order / admin) ==="
    docker build --target book-service -t bookstore-book-service:latest .
    docker build --target order-service -t bookstore-order-service:latest .
    docker build --target admin-service -t bookstore-admin-service:latest .
    k3d image import bookstore-book-service:latest bookstore-order-service:latest bookstore-admin-service:latest -c $CLUSTER_NAME
    # 基础设施镜像本地已有则直接导入，避免集群内再从 Docker Hub 拉取
    for img in postgres:18-alpine redis:8-alpine rabbitmq:4-management-alpine; do
      if docker image inspect "$img" >/dev/null 2>&1; then
        k3d image import "$img" -c $CLUSTER_NAME
      else
        warn "本地无 $img，由集群按需拉取"
      fi
    done

    info "=== Step 3: 部署应用 ==="
    kubectl apply -f k8s/namespace.yaml
    kubectl apply -f k8s/database/postgres.yaml
    kubectl apply -f k8s/database/postgres-order.yaml
    kubectl apply -f k8s/cache/redis.yaml
    kubectl apply -f k8s/messaging/rabbitmq.yaml
    kubectl apply -f k8s/config/book-configmap.yaml
    kubectl apply -f k8s/config/book-secret.yaml
    kubectl apply -f k8s/config/order-configmap.yaml
    kubectl apply -f k8s/config/order-secret.yaml
    kubectl apply -f k8s/config/admin-configmap.yaml
    kubectl apply -f k8s/config/admin-secret.yaml
    kubectl apply -f k8s/services/book-service.yaml
    # order/admin 的 Deployment 需要渲染配置哈希注解后再 apply
    render k8s/services/order-service.yaml \
      checksum/order-config k8s/config/order-configmap.yaml \
      checksum/order-secret k8s/config/order-secret.yaml | kubectl apply -f -
    render k8s/services/admin-service.yaml \
      checksum/admin-config k8s/config/admin-configmap.yaml \
      checksum/admin-secret k8s/config/admin-secret.yaml | kubectl apply -f -

    info "=== Step 4: 等待 Pod 就绪 ==="
    kubectl wait --for=condition=ready pod -l app=postgres-book -n bookstore --timeout=60s
    kubectl wait --for=condition=ready pod -l app=postgres-order -n bookstore --timeout=60s
    kubectl wait --for=condition=ready pod -l app=redis -n bookstore --timeout=60s
    kubectl wait --for=condition=ready pod -l app=rabbitmq -n bookstore --timeout=120s
    kubectl wait --for=condition=ready pod -l app=book-service -n bookstore --timeout=120s
    kubectl wait --for=condition=ready pod -l app=order-service -n bookstore --timeout=120s
    kubectl wait --for=condition=ready pod -l app=admin-service -n bookstore --timeout=120s

    info "=== 部署完成 ==="
    kubectl get all -n bookstore
    echo ""
    info "测试访问: bash scripts/k8s-deploy.sh test"
    info "HTTP 调试:   bash scripts/k8s-deploy.sh port-forward  (见 docs/day16)"
    ;;

  status)
    info "=== 集群状态 ==="
    kubectl get nodes
    echo ""
    info "=== bookstore 命名空间 ==="
    kubectl get all -n bookstore
    ;;

  logs)
    POD=${2:-book-service}
    kubectl logs -n bookstore -l app=$POD --tail=50 -f
    ;;

  test)
    info "=== 测试三个服务的健康检查 ==="
    for svc in book:9093 order:8080 admin:8084; do
      name="${svc%%:*}"; port="${svc##*:}"
      POD=$(kubectl get pod -n bookstore -l app=${name}-service -o jsonpath='{.items[0].metadata.name}')
      [ -n "$POD" ] || error "未找到 ${name}-service Pod"
      info "${name}-service (pod: $POD) /health:"
      kubectl exec -n bookstore "$POD" -- wget -qO- http://localhost:${port}/health
      echo ""
    done
    info "健康检查全部通过"
    info "gRPC/HTTP 业务验证需 port-forward 后调用（见 docs/day16/04-testing-guide.md）"
    ;;

  port-forward)
    info "=== 端口转发（保持运行，Ctrl+C 退出）==="
    info "order-service  → http://localhost:8080  (/health, /api/v1/...)"
    info "admin-service  → http://localhost:8084  (/health, /api/v1/admin/...)"
    info "book-service   → localhost:9092 (gRPC)   / localhost:9093 (metrics)"
    kubectl port-forward -n bookstore svc/order-service 8080:8080 &
    kubectl port-forward -n bookstore svc/admin-service 8084:8084 &
    kubectl port-forward -n bookstore svc/book-service 9092:9092 9093:9093 &
    wait
    ;;

  delete)
    warn "=== 清理资源 ==="
    k3d cluster delete $CLUSTER_NAME 2>/dev/null || warn "集群不存在"
    info "清理完成"
    ;;

  *)
    echo "用法: $0 {deploy|status|logs|test|port-forward|delete}"
    echo ""
    echo "  deploy       - 创建集群并部署所有服务（含配置哈希渲染）"
    echo "  status       - 查看部署状态"
    echo "  logs         - 查看日志 (logs [book-service|order-service|admin-service|redis|rabbitmq])"
    echo "  test         - 三个服务的健康检查"
    echo "  port-forward - 转发 order/admin/book 端口到本地"
    echo "  delete       - 删除集群"
    exit 1
    ;;
esac
