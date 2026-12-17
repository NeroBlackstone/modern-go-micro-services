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

# Day 22: ztunnel mTLS 密钥（bootstrap + CA 四件套）。
# 官方文档 "Generating secrets for authentication" 的 openssl 脚本照抄；
# 幂等：Secret 已存在直接跳过。密钥不进 git——生成到 mktemp 目录，
# 建完 Secret 即删（集群里的 Secret 是唯一持久化副本，重建集群会重新生成）。
ensure_ztunnel_secrets() {
  kubectl get secret cilium-ztunnel-secrets -n kube-system >/dev/null 2>&1 && return 0
  info "生成 ztunnel bootstrap/CA 密钥 → Secret cilium-ztunnel-secrets"
  local tmp; tmp=$(mktemp -d)
  (
    set -eu
    cd "$tmp"
    # === Bootstrap（ztunnel ↔ Cilium xDS/证书服务的连接保护）===
    openssl genrsa -out bootstrap-private.key 2048
    cat > bootstrap.conf <<'EOF'
[ req ]
distinguished_name = req_distinguished_name
x509_extensions = v3_ca
prompt = no

[ req_distinguished_name ]
O = cluster.local

[ v3_ca ]
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always,issuer
basicConstraints = CA:FALSE
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth, clientAuth
subjectAltName = @alt_names

[alt_names]
DNS.1 = localhost
EOF
    openssl req -x509 -new -nodes -key bootstrap-private.key -sha256 -days 3650 \
      -out bootstrap-root.crt -config bootstrap.conf
    # === CA（ztunnel 按需签发的临时工作负载证书的信任根）===
    # 官方标注内置 CA 仅测试用途（encryption.ztunnel.ca.type=internal）——教学集群适用
    openssl genrsa -out ca-private.key 2048
    cat > ca.conf <<'EOF'
[ req ]
distinguished_name = req_distinguished_name
x509_extensions = v3_ca
prompt = no

[ req_distinguished_name ]
O = cluster.local

[ v3_ca ]
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always,issuer
basicConstraints = critical, CA:true
keyUsage = critical, digitalSignature, cRLSign, keyCertSign
EOF
    openssl req -x509 -new -nodes -key ca-private.key -sha256 -days 3650 \
      -out ca-root.crt -config ca.conf
  )
  kubectl --namespace kube-system create secret generic cilium-ztunnel-secrets \
    --from-file=bootstrap-private.key="$tmp/bootstrap-private.key" \
    --from-file=bootstrap-root.crt="$tmp/bootstrap-root.crt" \
    --from-file=ca-private.key="$tmp/ca-private.key" \
    --from-file=ca-root.crt="$tmp/ca-root.crt"
  rm -rf "$tmp"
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
    # Day 22: ztunnel 透明 mTLS（Beta）——先备密钥再开开关（官方前置条件）。
    # 只开开关不注册命名空间 = 零影响；注册是独立步骤（见 mtls-on/mtls-off）。
    ensure_ztunnel_secrets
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
      --set 'hubble.metrics.enabled={dns,drop,tcp,http,port-distribution}' \
      --set prometheus.enabled=true \
      --set encryption.enabled=true \
      --set encryption.type=ztunnel \
      --wait --timeout 10m
    kubectl -n kube-system rollout status ds/cilium --timeout=120s
    kubectl wait --for=condition=Ready node --all --timeout=120s
    info "Cilium 就绪（含 GatewayClass 'cilium' + ztunnel 开关）"

    info "=== Step 4: 构建并加载镜像 (book / order / admin / webhook) ==="
    docker build --target book-service -t bookstore-book-service:latest .
    docker build --target order-service -t bookstore-order-service:latest .
    docker build --target admin-service -t bookstore-admin-service:latest .
    # Day 21: 注册 webhook（Kratos 注册钩子 → Keto Group:users），认证链一员
    docker build --target webhook -t bookstore-webhook:latest .
    import_images bookstore-book-service:latest bookstore-order-service:latest \
                  bookstore-admin-service:latest bookstore-webhook:latest
    # 基础设施镜像本地已有则直接导入，避免集群内再从 Docker Hub 拉取
    # （Day 20 起监控栈镜像同策略：本地有就导入，没有走 k3d 镜像加速拉取）
    # Ory 镜像（kratos/oathkeeper/keto）同理：本地有就导入
    for img in postgres:18-alpine redis:8-alpine rabbitmq:4-management-alpine \
               oryd/kratos:v26.2.0 oryd/oathkeeper:v26.2.0 oryd/keto:v26.2.0 \
               grafana/tempo:latest grafana/grafana:latest grafana/loki:latest \
               prom/prometheus:latest otel/opentelemetry-collector-contrib:latest; do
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
    helm lint charts/monitoring
    adopt_helm_ownership
    # --force-conflicts：Helm 4 用 Server-Side Apply，存量资源的 fieldsV1 里
    # 还残留 kubectl-client-side-apply 的字段归属，值一改就 409（Day 19 rev1/rev3 实测）。
    # 本集群 Helm 是唯一写者，force 改写归属是安全的；多人协作集群慎用（会掩盖真实冲突）。
    helm upgrade --install bookstore charts/bookstore \
      --namespace bookstore --create-namespace \
      --force-conflicts \
      --wait --timeout 5m

    info "=== Step 5b: 部署监控栈 (charts/monitoring) ==="
    # Day 20：独立 Release（-n monitoring）——监控是集群级设施，
    # 不随 helm uninstall bookstore 消失；两 chart 仅由 HTTPRoute/ReferenceGrant 耦合。
    helm upgrade --install monitoring charts/monitoring \
      --namespace monitoring --create-namespace \
      --force-conflicts \
      --wait --timeout 5m
    # OTLP 出口要等 Collector 就绪（服务启动即推送，Collector 没起来只丢首批数据，
    # OTLP 客户端会自动重试——但先等一步能让 test 阶段的验证一把过）
    kubectl wait --for=condition=ready pod -l app=opentelemetry-collector -n monitoring --timeout=120s

    info "=== Step 6: 等待 Pod 就绪 ==="
    kubectl wait --for=condition=ready pod -l app=postgres-book -n bookstore --timeout=60s
    kubectl wait --for=condition=ready pod -l app=postgres-order -n bookstore --timeout=60s
    kubectl wait --for=condition=ready pod -l app=redis -n bookstore --timeout=60s
    kubectl wait --for=condition=ready pod -l app=rabbitmq -n bookstore --timeout=120s
    kubectl wait --for=condition=ready pod -l app=book-service -n bookstore --timeout=120s
    kubectl wait --for=condition=ready pod -l app=order-service -n bookstore --timeout=120s
    kubectl wait --for=condition=ready pod -l app=admin-service -n bookstore --timeout=120s
    # Day 21: 认证栈（migrate initContainer 失败会重启收敛，给足窗口）
    kubectl wait --for=condition=ready pod -l app=postgres-kratos -n bookstore --timeout=60s
    kubectl wait --for=condition=ready pod -l app=postgres-keto -n bookstore --timeout=60s
    kubectl wait --for=condition=ready pod -l app=kratos -n bookstore --timeout=180s
    kubectl wait --for=condition=ready pod -l app=keto -n bookstore --timeout=180s
    kubectl wait --for=condition=ready pod -l app=oathkeeper -n bookstore --timeout=120s
    kubectl wait --for=condition=ready pod -l app=webhook -n bookstore --timeout=60s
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
    helm list -n monitoring 2>/dev/null || true
    echo ""
    info "=== bookstore 命名空间 ==="
    kubectl get all -n bookstore
    echo ""
    info "=== monitoring 命名空间 ==="
    kubectl get all -n monitoring 2>/dev/null || warn "monitoring 未部署（Day 20 起由 task k8s-deploy 创建）"
    ;;

  lint)
    # 渲染体检：不碰集群，改 values/chart 后先过这关（见 docs/day19/04）
    helm lint charts/bookstore
    COUNT=$(helm template bookstore charts/bookstore -n bookstore | grep -c '^kind:')
    info "bookstore 渲染通过：$COUNT 个资源"
    helm lint charts/monitoring
    MCOUNT=$(helm template monitoring charts/monitoring -n monitoring | grep -c '^kind:')
    info "monitoring 渲染通过：$MCOUNT 个资源"
    ;;

  logs)
    POD=${2:-book-service}
    # 系统组件（Cilium/Hubble）在 kube-system，label 也不同
    case $POD in
      cilium)          NS=kube-system; LBL="k8s-app=cilium" ;;
      cilium-operator) NS=kube-system; LBL="name=cilium-operator" ;;
      hubble-relay)    NS=kube-system; LBL="k8s-app=hubble-relay" ;;
      hubble-ui)       NS=kube-system; LBL="k8s-app=hubble-ui" ;;
      # Day 20 监控栈（monitoring 命名空间）
      otelcol|opentelemetry-collector) NS=monitoring; LBL="app=opentelemetry-collector" ;;
      prometheus|tempo|loki|grafana)   NS=monitoring; LBL="app=$POD" ;;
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

    # Day 21 认证冒烟：/health 走 noop 规则（上面已过）；受保护路由必须 401。
    # 完整的注册→登录→200 链路见 docs/day21/04-testing-guide.md（需要建会话，脚本不内置）。
    info "=== 1b. 认证冒烟 (Day 21: 网关 → Oathkeeper 反代) ==="
    CODE=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: order.bookstore.local" http://localhost/api/v1/orders)
    [ "$CODE" = "401" ] || error "无凭证 GET /api/v1/orders 预期 401（Oathkeeper 拒绝），实际 $CODE"
    info "无凭证 /api/v1/orders → 401 OK"
    CODE=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: order.bookstore.local" http://localhost/api/v1/reviews/book/1)
    [ "$CODE" = "200" ] || error "公开路由 GET /api/v1/reviews/book/1 预期 200（noop 规则），实际 $CODE"
    info "公开 /api/v1/reviews/book/1 → 200 OK"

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
    # Day 21：+8 条认证链 NP（原 11 → 19）；Day 22：oathkeeper→apps 的 L4-only NP
    # 删除升级为 L7 CNP（19→18），CNP 1→4（gateway 内嵌 L7 + 段2a/2b + gRPC）；
    # Day 23：+9 条 Egress NP（default-deny-egress + allow-egress 8 条，18→27）
    [ "$NP_COUNT" -ge 26 ] || error "NetworkPolicy 数量不对（预期 ≥26，见 charts/bookstore/templates/network/）"
    [ "$CNP_COUNT" -ge 4 ] || error "CiliumNetworkPolicy 数量不对（预期 ≥4：gateway L7 + 段2 两条 + gRPC，Day 22）"
    # 反向语义冒烟：白名单外的 Pod 打 order 应超时（实测法，Day 22 起真打）。
    # Day 23 起这条是"双侧判决"：kratos 的 egress 白名单同样不含 order
    # （allow-egress），ingress/egress 任一侧都会拒——"链路被拒"结论不变，
    # 但要单独看 ingress 判决用 hubble observe（见 docs/day23/04 §三）
    RC=0
    kubectl exec -n bookstore deploy/kratos -c kratos -- wget -T 4 -qO- \
      http://order-service:8080/health >/dev/null 2>&1 || RC=$?
    [ "$RC" -ne 0 ] || error "白名单外 kratos→order:8080 竟然通了（L3 矩阵失效）"
    info "反向冒烟: kratos→order 被拒 ✓（L3 矩阵实测；Day 23 起 ingress+egress 双侧判决）"
    info "NetworkPolicy 就绪（正向链路已通 + 反向实测被拒）"

    info "=== 4b. L7 授权冒烟 (Day 22: CiliumNetworkPolicy rules.http) ==="
    # 段1（网关→oathkeeper，Node→Pod）：白名单外路径在认证前被 Cilium 403
    CODE=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: order.bookstore.local" http://localhost/api/v1/nonexistent)
    [ "$CODE" = "403" ] || error "段1 L7 拒绝失效：/api/v1/nonexistent 预期 403，实际 $CODE"
    info "段1 网关→oathkeeper: 白名单外路径 → 403 ✓"
    # 段2（oathkeeper→order，Pod↔Pod，ztunnel 注册后仍须生效）：直打白名单外路径
    RC=0
    kubectl exec -n bookstore deploy/oathkeeper -c oathkeeper -- wget -S -O /dev/null \
      http://order-service:8080/api/v1/nonexistent 2>&1 | grep -q "403" || RC=$?
    [ "$RC" -eq 0 ] || error "段2 L7 拒绝失效：oathkeeper→order 垃圾路径预期 403"
    info "段2 oathkeeper→order: 白名单外路径 → 403 ✓"
    # 正向已在段 1b/4 覆盖（401/200 = 请求确实穿过了两段 L7 白名单）
    info "L7 授权就绪（方法/路径级判决，双向实测）"

    info "=== 4c. ztunnel mTLS 状态 (Day 22) ==="
    if kubectl get cm -n kube-system cilium-config -o yaml 2>/dev/null | grep -q 'enable-ztunnel: "true"'; then
      kubectl -n kube-system rollout status ds/ztunnel-cilium --timeout=60s >/dev/null 2>&1 || \
        error "ztunnel DaemonSet 未就绪"
      info "ztunnel 已启用，DaemonSet 就绪 ✓"
      if kubectl get ns bookstore -o jsonpath='{.metadata.labels.io\.cilium/mtls-enabled}' 2>/dev/null | grep -q true; then
        info "bookstore 已注册 mTLS（enrolled↔enrolled 流量走 HBONE:15008 加密）"
      else
        warn "bookstore 未注册 mTLS（task k8s-deploy.sh mtls-on 可注册；未注册=零影响）"
      fi
    else
      warn "ztunnel 未启用（Day 22 起 deploy 默认开启 encryption.type=ztunnel）"
    fi

    info "=== 4d. Egress 白名单冒烟 (Day 23: default-deny-egress + allow-egress) ==="
    # 正向①：同 ns 最短业务链（order egress → book ingress 9093 双侧放行）
    RC=0
    kubectl exec -n bookstore deploy/order-service -c order-service -- \
      wget -T 5 -qO- http://book-service:9093/health >/dev/null 2>&1 || RC=$?
    [ "$RC" -eq 0 ] || error "出站正向①失败：order→book:9093 不通（allow-order-egress / DNS）"
    info "正向①: order→book:9093 ✓"

    # 正向②：跨 ns OTLP 出站（5.x 的指标到达是它的活证据，这里直连再验一次）。
    # otelcol 对 GET / 回 HTTP 错误码（wget 视为失败）——用 -S 抓状态行，
    # 有 "HTTP/" 即 DNS+TCP 都通；没有 = 出站被拒或解析失败
    OT=$(kubectl exec -n bookstore deploy/order-service -c order-service -- \
      wget -T 5 -S -O /dev/null http://otelcol.monitoring:4318/ 2>&1 || true)
    echo "$OT" | grep -q "HTTP/" || \
      error "出站正向②失败：order→otelcol.monitoring:4318（$OT）"
    info "正向②: order→otelcol.monitoring:4318 ✓"

    # 正向③：DNS 出站（busybox nslookup 不吃 search 域——Day 22 坑，用 FQDN）
    kubectl exec -n bookstore deploy/order-service -c order-service -- \
      nslookup rabbitmq.bookstore.svc.cluster.local >/dev/null 2>&1 || \
      error "出站正向③失败：DNS 解析不通（allow-dns-egress → kube-dns:53）"
    info "正向③: DNS 解析 ✓"

    # 反向（egress 单侧判决）：book → grafana.monitoring:3000。
    # monitoring ns 无任何 NetworkPolicy → 入站侧必然放行，
    # 超时 = 纯出站判决——入站矩阵给不了这个隔离验证（Day 23 的标志性用例）
    RC=0
    kubectl exec -n bookstore deploy/book-service -c book-service -- \
      wget -T 4 -qO- http://grafana.monitoring:3000/api/health >/dev/null 2>&1 || RC=$?
    [ "$RC" -ne 0 ] || error "出站白名单失效：book→grafana.monitoring 竟然通了（default-deny-egress 未生效）"
    info "反向: book→grafana.monitoring 被拒 ✓（egress 单侧判决）"
    info "Egress 白名单就绪（正向三链 + 反向单侧判决）"

    info "=== 5. 监控栈冒烟 (Day 20) ==="
    # 5.1 全组件就绪
    for d in prometheus tempo loki grafana; do
      kubectl rollout status "deployment/$d" -n monitoring --timeout=60s >/dev/null || \
        error "monitoring/$d 未就绪"
    done
    kubectl rollout status daemonset/opentelemetry-collector -n monitoring --timeout=60s >/dev/null || \
      error "opentelemetry-collector DaemonSet 未就绪"
    info "监控栈 5 组件全部就绪"

    # 5.2 Grafana 入口（Gateway 跨 ns backendRef + ReferenceGrant 的端到端验证）
    GH=$(curl -sf -H "Host: grafana.bookstore.local" http://localhost/api/health) || \
      error "Grafana 网关入口不通（查 ReferenceGrant / grafana-route：kubectl get referencegrant -n monitoring）"
    echo "$GH" | grep -q '"database": *"ok"' || error "Grafana /api/health 异常: $GH"
    info "Grafana 入口 (grafana.bookstore.local): $GH"

    # 5.3 灌一点业务流量（生成 HTTP 指标 + 日志 + 链路）
    for i in 1 2 3; do
      curl -sf -H "Host: order.bookstore.local" http://localhost/health >/dev/null
    done
    info "已灌 3 次 /health 流量，等一个指标推送周期 (25s)..."
    sleep 25

    # 5.4 Prometheus：业务指标已从"服务→Collector→remote write"到达
    MQ=$(kubectl exec -n monitoring deploy/prometheus -- \
      wget -qO- 'http://localhost:9090/api/v1/query?query=http_requests_total' 2>/dev/null) || \
      error "Prometheus 查询执行失败（镜像里没有 wget？改用 promtool）"
    echo "$MQ" | grep -q '"status":"success"' || error "Prometheus 查询返回非 success: $MQ"
    echo "$MQ" | grep -q 'http_requests_total' || \
      warn "http_requests_total 暂无样本（OTLP 推送在途，稍后重跑 task k8s-test）"
    info "Prometheus ← OTLP 指标链路 OK"

    # 5.5 Prometheus：Collector 代抓的 cilium 指标（Hubble 接入监控栈的验证）
    # up==1 才算真抓到——只 grep "status:success" 会把"空结果"误判成通过（实测踩过）
    CQ=$(kubectl exec -n monitoring deploy/prometheus -- \
      wget -qO- 'http://localhost:9090/api/v1/query?query=up%7Bjob%3D%22cilium%22%7D' 2>/dev/null) || true
    if echo "$CQ" | grep -qE '"value":\[[0-9.]+,"1"\]'; then
      info "Collector 代抓 cilium:9962 OK (up=1)"
    else
      error "cilium 指标未抓到（需 prometheus.enabled=true + hubble.metrics.enabled，见 scripts/k8s-deploy.sh）"
    fi

    # 5.6 Loki：bookstore 的容器日志已到达（filelog → k8sattributes → OTLP → Loki）
    # 注意：loki/tempo 镜像是 distroless（无 sh/wget），统一借 prometheus Pod 当 HTTP 客户端
    LL=$(kubectl exec -n monitoring deploy/prometheus -- \
      wget -qO- 'http://loki:3100/loki/api/v1/labels' 2>/dev/null) || \
      error "Loki /labels 查询失败"
    echo "$LL" | grep -q 'k8s_namespace_name' || \
      warn "Loki 还没有 k8s_namespace_name 标签（日志在途，稍后重跑）"
    info "Loki 日志链路: $LL"

    # 5.7 Tempo：服务的链路已到达（服务→Collector→Tempo）
    TS=$(kubectl exec -n monitoring deploy/prometheus -- \
      wget -qO- 'http://tempo:3200/api/search?limit=5' 2>/dev/null) || \
      warn "Tempo /api/search 查询失败"
    echo "$TS" | grep -q '"traces":\[{' && info "Tempo 链路到达 OK" || \
      warn "Tempo 暂无 trace（等推送/重试 task k8s-test）"

    info "监控栈验证完成（Grafana: curl -H 'Host: grafana.bookstore.local' http://localhost/api/health）"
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

  mtls-on)
    # Day 22: 注册 bookstore 进 ztunnel mTLS（命名空间级，官方唯一注册粒度）。
    # 注册后 enrolled↔enrolled 流量走 HBONE:15008 加密；网关那跳
    # （hostNetwork cilium-envoy → Pod）不加密但照常通（官方加密矩阵表）。
    # ⚠️ 官方 Limitations：ztunnel 干扰 L4 网络策略——注册前先跑 task k8s-test
    # 留基线，注册后再跑对比（失效模式见 docs/day22）。
    helm status cilium -n kube-system >/dev/null 2>&1 || error "cilium release 不存在"
    kubectl get cm -n kube-system cilium-config -o yaml | grep -q "enable-ztunnel: \"true\"" || \
      error "ztunnel 未启用——先跑 task k8s-deploy（encryption.type=ztunnel）"
    ensure_ztunnel_secrets
    kubectl label namespace bookstore io.cilium/mtls-enabled=true --overwrite
    info "已注册 bookstore → io.cilium/mtls-enabled=true"
    info "验证: kubectl get ns -l io.cilium/mtls-enabled=true"
    info "加密实测: 见 docs/day22（tcpdump port 15008 / statedb dump）"
    ;;

  mtls-off)
    # 摘注册 = 完整回滚路径之一（另一条是 helm rollback cilium）
    kubectl label namespace bookstore io.cilium/mtls-enabled- 2>/dev/null || true
    info "已摘除 namespace 注册标签（Pod 内 iptables 规则由 reconciler 清理）"
    ;;

  delete)
    warn "=== 清理资源 ==="
    k3d cluster delete $CLUSTER_NAME 2>/dev/null || warn "集群不存在"
    info "清理完成"
    ;;

  *)
    echo "用法: $0 {deploy|status|lint|logs|test|port-forward|hubble|mtls-on|mtls-off|delete}"
    echo ""
    echo "  deploy       - 创建 Cilium 集群并以 Helm 部署全部服务（CRDs + Cilium + chart）"
    echo "  status       - 查看部署状态（含 Helm release）"
    echo "  lint         - helm lint + template 渲染体检（不碰集群）"
    echo "  logs         - 查看日志 (logs [book-service|order-service|admin-service|redis|rabbitmq|cilium|hubble-relay|hubble-ui])"
    echo "  test         - Helm release + Gateway 入口 + 健康检查 + HPA/NP/L7/Egress 冒烟"
    echo "  port-forward - 转发 book gRPC 到本地（order/admin 走 Gateway :80）"
    echo "  hubble       - 检查 Hubble UI (localhost:12000，NodePort 直达)"
    echo "  mtls-on      - 注册 bookstore 进 ztunnel mTLS（Day 22，注册前先留 k8s-test 基线）"
    echo "  mtls-off     - 摘除注册标签（回滚）"
    echo "  delete       - 删除集群"
    exit 1
    ;;
esac
