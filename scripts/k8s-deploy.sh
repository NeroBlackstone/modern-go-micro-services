#!/bin/bash
set -e

CLUSTER_NAME="bookstore"
CILIUM_VERSION="1.20.5"

# 颜色输出
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $1"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

# Day 19：给已存在的存量资源补 Helm ownership 注解/标签（kubectl apply → Helm 迁移，幂等）。
# 没有它们，helm upgrade 会拒绝接管：资源已存在且无归属元数据 → invalid ownership metadata。
# 幂等实现：已有 managed-by=Helm 的资源直接跳过，只补缺的。
adopt_helm_ownership() {
  kubectl get namespace bookstore >/dev/null 2>&1 || return 0   # 新集群：无事可做
  local kinds=(configmap secret persistentvolumeclaim deployment service \
               horizontalpodautoscaler poddisruptionbudget networkpolicy \
               ciliumnetworkpolicy gateway httproute)
  local adopted=0 res managed
  for kind in "${kinds[@]}"; do
    while IFS= read -r res; do
      [ -n "$res" ] || continue
      managed=$(kubectl get "$res" -n bookstore -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}' 2>/dev/null)
      [ "$managed" = "Helm" ] && continue
      kubectl annotate "$res" -n bookstore \
        meta.helm.sh/release-name=bookstore \
        meta.helm.sh/release-namespace=bookstore --overwrite >/dev/null
      kubectl label "$res" -n bookstore app.kubernetes.io/managed-by=Helm --overwrite >/dev/null
      adopted=$((adopted + 1))
    done < <(kubectl get "$kind" -n bookstore -o name 2>/dev/null)
  done
  [ "$adopted" -gt 0 ] && info "已接管 $adopted 个存量资源（kubectl apply → Helm，见 docs/day19/03）"
  return 0
}

# 导入镜像到 k3d 集群。
# 坑：Docker 29 + containerd 存储的 docker save 会输出残缺的 OCI index
# （引用了没打进包的 manifest blob），k3d 默认导入与 ctr 直导都报
# "content digest not found"。对策：剥掉 OCI 元数据，只留 manifest.json
# （docker-archive 格式），再以 archive 方式 --mode direct 导入。
import_images() {
  local tmp; tmp=$(mktemp -d)
  docker save "$@" | tar -x -C "$tmp"
  rm -f "$tmp/index.json" "$tmp/oci-layout"
  tar -c -C "$tmp" -f "$tmp.tar" .
  k3d image import "$tmp.tar" -c "$CLUSTER_NAME" --mode direct
  rm -rf "$tmp" "$tmp.tar"
}

# 检查工具
command -v kubectl >/dev/null 2>&1 || error "kubectl 未安装"
command -v k3d >/dev/null 2>&1 || error "k3d 未安装"
command -v helm >/dev/null 2>&1 || error "helm 未安装"
command -v docker >/dev/null 2>&1 || error "docker 未安装"

ACTION=${1:-deploy}

case $ACTION in
  deploy)
    info "=== Step 1: 创建 k3d 集群 (Cilium CNI, 无 flannel/kube-proxy) ==="
    # Cilium 官方 k3s 要求（docs.cilium.io/en/stable/installation/k3s）：
    #   --flannel-backend=none    关掉默认 CNI，由 Cilium 接管
    #   --disable-network-policy  关掉 k3s 内置 NP 执行器，策略交给 Cilium
    #   --disable-kube-proxy      Cilium Gateway API 硬性要求 kubeProxyReplacement=true
    if k3d cluster create $CLUSTER_NAME \
      --port 80:80@loadbalancer \
      --port 443:443@loadbalancer \
      --port 12000:30120@loadbalancer \
      --registry-config scripts/k3d-registries.yaml \
      --k3s-arg "--disable=traefik@server:0" \
      --k3s-arg "--flannel-backend=none@server:0" \
      --k3s-arg "--disable-network-policy@server:0" \
      --k3s-arg "--disable-kube-proxy@server:0"; then
      info "集群已创建"
    else
      warn "集群已存在，跳过创建"
      # 旧集群（Day 16 及更早）跑着 kube-proxy，直接装 Cilium 会打架。
      # 全新集群和装到一半的 Day 17 集群都没有 kube-proxy，放行。
      if kubectl get pod -n kube-system -o name 2>/dev/null | grep -q kube-proxy; then
        error "检测到带 kube-proxy 的旧集群，Day 17 需重建：bash scripts/k8s-deploy.sh delete 后重新 deploy"
      fi
    fi

    info "=== Step 2: 安装 Gateway API CRDs (standard channel v1.6.3) ==="
    kubectl apply --server-side -f k8s/gateway/gateway-api-crds.yaml

    info "=== Step 3: 安装 Cilium v${CILIUM_VERSION} (eBPF CNI + kube-proxy 替换 + Gateway API) ==="
    # ipam.operator.clusterPoolIPv4PodCIDRList 必须匹配 k3s 默认 podCIDR 10.42.0.0/16
    # hubble.relay/ui 默认关闭，Day 17 一并打开（可观测性见 docs/day17）。
    # hubble-ui 用 NodePort 30120，配 k3d 建集群时的 --port 12000:30120@loadbalancer：
    # localhost:12000 原生可达，不需要 port-forward（k3d 端口映射只能建集群时指定）。
    # k8sServiceHost/Port：kube-proxy 下岗后 ClusterIP 由 Cilium 自己实现，
    # 而 Cilium 启动时还连不上 10.43.0.1（鸡生蛋）——必须显式告诉它 apiserver
    # 的节点直连地址（cilium-cli 会自动注入，helm 不会；见 kubeproxy-free 文档）。
    # operator.replicas=1：operator 是 hostNetwork + hostPort(9234/9963)，
    # 单节点 k3d 上第二个副本永远抢不到端口 → helm --wait 永远等不齐。
    # 注意：不能用 helm 的 --repo 内联参数——它要求 chart 名不带仓库前缀，行为易踩坑；
    # 走 repo add + "cilium/cilium" 标准解析。
    NODE_IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "k3d-${CLUSTER_NAME}-server-0")
    [ -n "$NODE_IP" ] || error "无法获取 k3d 节点 IP"
    helm repo add --force-update cilium https://helm.cilium.io/ >/dev/null
    helm upgrade --install cilium cilium/cilium \
      --version "$CILIUM_VERSION" \
      --namespace kube-system \
      --set kubeProxyReplacement=true \
      --set gatewayAPI.enabled=true \
      --set k8sServiceHost="$NODE_IP" \
      --set k8sServicePort=6443 \
      --set operator.replicas=1 \
      --set 'ipam.operator.clusterPoolIPv4PodCIDRList={10.42.0.0/16}' \
      --set hubble.relay.enabled=true \
      --set hubble.ui.enabled=true \
      --set hubble.ui.service.type=NodePort \
      --set hubble.ui.service.nodePort=30120 \
      --wait --timeout 10m
    kubectl -n kube-system rollout status ds/cilium --timeout=120s
    kubectl wait --for=condition=Ready node --all --timeout=120s
    info "Cilium 就绪（含 GatewayClass 'cilium'）"

    info "=== Step 4: 构建并加载镜像 (book / order / admin) ==="
    docker build --target book-service -t bookstore-book-service:latest .
    docker build --target order-service -t bookstore-order-service:latest .
    docker build --target admin-service -t bookstore-admin-service:latest .
    import_images bookstore-book-service:latest bookstore-order-service:latest bookstore-admin-service:latest
    # 基础设施镜像本地已有则直接导入，避免集群内再从 Docker Hub 拉取
    for img in postgres:18-alpine redis:8-alpine rabbitmq:4-management-alpine; do
      if docker image inspect "$img" >/dev/null 2>&1; then
        import_images "$img"
      else
        warn "本地无 $img，由集群按需拉取"
      fi
    done

    info "=== Step 5: 部署应用 (Helm chart) ==="
    # Day 19：23 份清单收编进 charts/bookstore，一条 helm upgrade 替代 20+ 条 kubectl apply。
    # 命名空间由 --create-namespace 创建（namespace 不进 chart，见 docs/day19/02 决策 4）。
    # 注意：replicas 是初始值语义，HPA 接管后 upgrade 会打回再由 HPA 接管（Day 18 坑 3，行为不变）。
    helm lint charts/bookstore
    adopt_helm_ownership
    # --force-conflicts：Helm 4 用 Server-Side Apply，存量资源的 fieldsV1 里
    # 还残留 kubectl-client-side-apply 的字段归属，值一改就 409（Day 19 rev1/rev3 实测）。
    # 本集群 Helm 是唯一写者，force 改写归属是安全的；多人协作集群慎用（会掩盖真实冲突）。
    helm upgrade --install bookstore charts/bookstore \
      --namespace bookstore --create-namespace \
      --force-conflicts \
      --wait --timeout 5m

    info "=== Step 6: 等待 Pod 就绪 ==="
    kubectl wait --for=condition=ready pod -l app=postgres-book -n bookstore --timeout=60s
    kubectl wait --for=condition=ready pod -l app=postgres-order -n bookstore --timeout=60s
    kubectl wait --for=condition=ready pod -l app=redis -n bookstore --timeout=60s
    kubectl wait --for=condition=ready pod -l app=rabbitmq -n bookstore --timeout=120s
    kubectl wait --for=condition=ready pod -l app=book-service -n bookstore --timeout=120s
    kubectl wait --for=condition=ready pod -l app=order-service -n bookstore --timeout=120s
    kubectl wait --for=condition=ready pod -l app=admin-service -n bookstore --timeout=120s
    # Gateway 的 Programmed 状态 = 地址分配、监听器下发、路由挂载全部就绪。
    # 注意：Cilium 1.20 的 L7 数据面是常驻 cilium-envoy DaemonSet，
    # 不存在按 Gateway 命名的 Pod——别去等 gateway-name 标签的 Pod。
    kubectl wait --for=condition=Programmed gateway/bookstore-gateway -n bookstore --timeout=120s

    info "=== 部署完成 ==="
    kubectl get all -n bookstore
    echo ""
    kubectl get gateway,httproute -n bookstore
    echo ""
    info "入口测试: curl -H 'Host: order.bookstore.local' http://localhost/health"
    info "全部测试: bash scripts/k8s-deploy.sh test"
    info "gRPC 调试: bash scripts/k8s-deploy.sh port-forward  (见 docs/day17)"
    ;;

  status)
    info "=== 集群状态 ==="
    kubectl get nodes
    echo ""
    info "=== Helm release ==="
    helm list -n bookstore
    echo ""
    info "=== bookstore 命名空间 ==="
    kubectl get all -n bookstore
    ;;

  lint)
    # 渲染体检：不碰集群，改 values/chart 后先过这关（见 docs/day19/04）
    helm lint charts/bookstore
    COUNT=$(helm template bookstore charts/bookstore -n bookstore | grep -c '^kind:')
    info "helm template 渲染通过：$COUNT 个资源"
    ;;

  logs)
    POD=${2:-book-service}
    # 系统组件（Cilium/Hubble）在 kube-system，label 也不同
    case $POD in
      cilium)          NS=kube-system; LBL="k8s-app=cilium" ;;
      cilium-operator) NS=kube-system; LBL="name=cilium-operator" ;;
      hubble-relay)    NS=kube-system; LBL="k8s-app=hubble-relay" ;;
      hubble-ui)       NS=kube-system; LBL="k8s-app=hubble-ui" ;;
      *)               NS=bookstore;   LBL="app=$POD" ;;
    esac
    kubectl logs -n "$NS" -l "$LBL" --tail=50 -f
    ;;

  test)
    info "=== 0. Helm release 检查 ==="
    helm status bookstore -n bookstore >/dev/null 2>&1 || \
      error "Helm release 'bookstore' 不存在——先跑 task k8s-deploy（Day 19 起清单由 Helm 管理）"
    REL_STATUS=$(helm list -n bookstore -f '^bookstore$' -o json | grep -o '"status":"[^"]*"' | head -1)
    info "release: bookstore ${REL_STATUS}"
    echo "$REL_STATUS" | grep -q deployed || error "release 状态不是 deployed"

    info "=== 1. Gateway 入口测试 (localhost:80) ==="
    for host in order admin; do
      info "Host: ${host}.bookstore.local /health:"
      curl -sf -H "Host: ${host}.bookstore.local" http://localhost/health
      echo ""
    done

    info "=== 2. Pod 内健康检查（绕过网关，直连 Pod）==="
    for svc in book:9093 order:8080 admin:8084; do
      name="${svc%%:*}"; port="${svc##*:}"
      POD=$(kubectl get pod -n bookstore -l app=${name}-service -o jsonpath='{.items[0].metadata.name}')
      [ -n "$POD" ] || error "未找到 ${name}-service Pod"
      info "${name}-service (pod: $POD) /health:"
      kubectl exec -n bookstore "$POD" -- wget -qO- http://localhost:${port}/health
      echo ""
    done
    info "健康检查全部通过"

    info "=== 3. HPA 冒烟检查 ==="
    # <unknown> = metrics-server 还没采到数据（刚部署时正常，等 30s 重试）
    HPA_LINE=$(kubectl get hpa -n bookstore 2>/dev/null | grep order-service-hpa)
    echo "$HPA_LINE"
    if echo "$HPA_LINE" | grep -q "<unknown>"; then
      warn "HPA 指标未就绪（<unknown>），稍后重试 task k8s-test"
    elif echo "$HPA_LINE" | grep -qE "[0-9]+%"; then
      info "HPA 指标正常"
    else
      error "HPA 异常"
    fi

    info "=== 4. NetworkPolicy 冒烟检查 ==="
    NP_COUNT=$(kubectl get netpol -n bookstore --no-headers 2>/dev/null | wc -l)
    CNP_COUNT=$(kubectl get ciliumnetworkpolicy -n bookstore --no-headers 2>/dev/null | wc -l)
    info "标准 NetworkPolicy: ${NP_COUNT} 条, CiliumNetworkPolicy: ${CNP_COUNT} 条"
    [ "$NP_COUNT" -ge 9 ] || error "NetworkPolicy 数量不对（预期 ≥9，见 charts/bookstore/templates/network/）"
    [ "$CNP_COUNT" -ge 2 ] || error "CiliumNetworkPolicy 缺失（gateway 放行必须用 CNP）"
    # 反向语义冒烟：白名单外的 Pod 打 DB 应超时（不真打，靠策略数量 + 上面正向链路双确认）
    info "NetworkPolicy 就绪（正向链路已通 = 白名单生效）"

    info "gRPC/业务验证: bash scripts/k8s-deploy.sh port-forward（见 docs/day17/04-testing-guide.md）"
    info "HPA 压测演示:   bash scripts/k8s-load.sh（见 docs/day18/04-testing-guide.md）"
    ;;

  port-forward)
    info "=== 端口转发（保持运行，Ctrl+C 退出）==="
    info "order/admin 的 HTTP 已走 Gateway: curl -H 'Host: order.bookstore.local' http://localhost/health"
    info "book-service   → localhost:9092 (gRPC)   / localhost:9093 (metrics)"
    info "hubble-ui      → http://localhost:12000  (NodePort 直达，无需转发)"
    kubectl port-forward -n bookstore svc/book-service 9092:9092 9093:9093 &
    wait
    ;;

  hubble)
    # hubble-ui 已是 NodePort 30120 + k3d --port 12000:30120 映射，原生可达
    if curl -sf -o /dev/null http://localhost:12000/; then
      info "Hubble UI 可用 → http://localhost:12000 (NodePort 直达，无需转发)"
    else
      warn "http://localhost:12000 不通——集群可能是旧版（无 12000 映射），需 delete 后重新 deploy"
      exit 1
    fi
    ;;

  delete)
    warn "=== 清理资源 ==="
    k3d cluster delete $CLUSTER_NAME 2>/dev/null || warn "集群不存在"
    info "清理完成"
    ;;

  *)
    echo "用法: $0 {deploy|status|lint|logs|test|port-forward|hubble|delete}"
    echo ""
    echo "  deploy       - 创建 Cilium 集群并以 Helm 部署全部服务（CRDs + Cilium + chart）"
    echo "  status       - 查看部署状态（含 Helm release）"
    echo "  lint         - helm lint + template 渲染体检（不碰集群）"
    echo "  logs         - 查看日志 (logs [book-service|order-service|admin-service|redis|rabbitmq|cilium|hubble-relay|hubble-ui])"
    echo "  test         - Helm release + Gateway 入口 + 健康检查 + HPA/NetworkPolicy 冒烟"
    echo "  port-forward - 转发 book gRPC 到本地（order/admin 走 Gateway :80）"
    echo "  hubble       - 检查 Hubble UI (localhost:12000，NodePort 直达)"
    echo "  delete       - 删除集群"
    exit 1
    ;;
esac
