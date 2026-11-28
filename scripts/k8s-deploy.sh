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

    info "=== Step 2: 构建并加载镜像 ==="
    docker build --target book-service -t bookstore-book-service:latest .
    k3d image import bookstore-book-service:latest -c $CLUSTER_NAME

    info "=== Step 3: 部署应用 ==="
    kubectl apply -f k8s/namespace.yaml
    kubectl apply -f k8s/database/postgres.yaml
    kubectl apply -f k8s/cache/redis.yaml
    kubectl apply -f k8s/config/book-configmap.yaml
    kubectl apply -f k8s/config/book-secret.yaml
    kubectl apply -f k8s/services/book-service.yaml

    info "=== Step 4: 等待 Pod 就绪 ==="
    kubectl wait --for=condition=ready pod -l app=postgres-book -n bookstore --timeout=60s
    kubectl wait --for=condition=ready pod -l app=redis -n bookstore --timeout=60s
    kubectl wait --for=condition=ready pod -l app=book-service -n bookstore --timeout=120s

    info "=== 部署完成 ==="
    kubectl get all -n bookstore
    echo ""
    info "测试访问: bash scripts/k8s-deploy.sh test"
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
    info "=== 测试 book-service 健康检查 ==="
    POD=$(kubectl get pod -n bookstore -l app=book-service -o jsonpath='{.items[0].metadata.name}')
    [ -n "$POD" ] || error "未找到 book-service Pod"
    info "Pod: $POD"
    kubectl exec -n bookstore "$POD" -- wget -qO- http://localhost:9093/health
    echo ""
    info "健康检查通过"
    info "gRPC 验证需 port-forward 后携带服务间 JWT 调用（见 docs/day15）"
    ;;

  delete)
    warn "=== 清理资源 ==="
    k3d cluster delete $CLUSTER_NAME 2>/dev/null || warn "集群不存在"
    info "清理完成"
    ;;

  *)
    echo "用法: $0 {deploy|status|logs|test|delete}"
    echo ""
    echo "  deploy  - 创建集群并部署所有服务"
    echo "  status  - 查看部署状态"
    echo "  logs    - 查看日志 (logs [book-service|redis])"
    echo "  test    - 健康检查 (exec 进 Pod 打 /health)"
    echo "  delete  - 删除集群"
    exit 1
    ;;
esac
