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

    info "=== Step 4: 构建并加载镜像 (book / order / admin / webhook / hydra-login-consent / mock-idp) ==="
    docker build --target book-service -t bookstore-book-service:latest .
    docker build --target order-service -t bookstore-order-service:latest .
    docker build --target admin-service -t bookstore-admin-service:latest .
    # Day 21: 注册 webhook（Kratos 注册钩子 → Keto Group:users），认证链一员
    docker build --target webhook -t bookstore-webhook:latest .
    # Day 24: OAuth2 登录/consent 桥（Day 11 的 Go 服务，Dockerfile target 现成）
    docker build --target hydra-login-consent -t bookstore-hydra-login-consent:latest .
    # Day 24 追加: 三方登录的 Mock OIDC IdP（协议道具）
    docker build --target mock-idp -t bookstore-mock-idp:latest .
    import_images bookstore-book-service:latest bookstore-order-service:latest \
                  bookstore-admin-service:latest bookstore-webhook:latest \
                  bookstore-hydra-login-consent:latest bookstore-mock-idp:latest
    # 基础设施镜像本地已有则直接导入，避免集群内再从 Docker Hub 拉取
    # （Day 20 起监控栈镜像同策略：本地有就导入，没有走 k3d 镜像加速拉取）
    # Ory 镜像（kratos/oathkeeper/keto/hydra）同理：本地有就导入
    for img in postgres:18-alpine redis:8-alpine rabbitmq:4-management-alpine \
               oryd/kratos:v26.2.0 oryd/oathkeeper:v26.2.0 oryd/keto:v26.2.0 \
               oryd/hydra:v26.2.0 \
               nginx:alpine \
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

    # Day 24：本地镜像 latest+Never 的通病——只改了 cmd/ 源码重新 build，
    # 镜像内容变了但 Pod 模板没变 → helm 认为无事发生不滚动，旧二进制继续跑。
    # 桥是无状态的，每次 deploy 显式滚一下保证跑的是新构建（新集群首装也无害）。
    kubectl -n bookstore rollout restart deploy/hydra-login-consent 2>/dev/null || true
    kubectl -n bookstore rollout restart deploy/mock-idp 2>/dev/null || true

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
    # Day 24: 三门户共用一个 nginx Deployment（app=portal）
    kubectl wait --for=condition=ready pod -l app=portal -n bookstore --timeout=60s
    # Day 24: OAuth2 链（hydra 的 migrate initContainer 先行，给足窗口）
    kubectl wait --for=condition=ready pod -l app=postgres-hydra -n bookstore --timeout=60s
    kubectl wait --for=condition=ready pod -l app=hydra -n bookstore --timeout=180s
    kubectl wait --for=condition=ready pod -l app=hydra-login-consent -n bookstore --timeout=60s
    # Day 24 追加: Mock IdP（三方登录对端）
    kubectl wait --for=condition=ready pod -l app=mock-idp -n bookstore --timeout=60s
    # Gateway 的 Programmed 状态 = 地址分配、监听器下发、路由挂载全部就绪。
    # 注意：Cilium 1.20 的 L7 数据面是常驻 cilium-envoy DaemonSet，
    # 不存在按 Gateway 命名的 Pod——别去等 gateway-name 标签的 Pod。
    kubectl wait --for=condition=Programmed gateway/bookstore-gateway -n bookstore --timeout=120s

    info "=== Step 6b: 导入 OAuth2 Client (Day 24, 幂等) ==="
    # 4445 管理 API 不出网关——port-forward 临时打通，查缺补漏后 kubectl exec 导入。
    # 按 cli client 的 client_id 查缺（最新加入的 client = 漂移探测器）。
    # clients.json 现在写死稳定 client_id（= client_name）：hydra import 是
    # 纯 create（不更新、撞 id 报错），没有 client_id 时每次导入都生成新
    # UUID → 重复 client（Day 24 后实测踩过）。有稳定 id 后：缺则整文件
    # create，已存在则跳过——不会产生副本。
    kubectl -n bookstore port-forward svc/hydra 4445:4445 >/dev/null 2>&1 &
    PF_PID=$!
    sleep 2
    CLI_ID=$(curl -sf http://localhost:4445/admin/clients 2>/dev/null | \
      jq -r '.[] | select(.client_id=="bookstore-cli-client") | .client_id' 2>/dev/null || true)
    if [ -n "$CLI_ID" ] && [ "$CLI_ID" != "null" ]; then
      info "OAuth2 Client 已存在，跳过导入 ($CLI_ID)"
    else
      info "导入 clients.json（web + desktop + cli，稳定 client_id）..."
      kubectl -n bookstore exec deploy/hydra -- \
        hydra import client /etc/config/hydra/clients.json \
        --endpoint http://127.0.0.1:4445 --format json
    fi
    kill "$PF_PID" 2>/dev/null || true
    wait "$PF_PID" 2>/dev/null || true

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

    info "=== 1c. 双门户冒烟 (Day 24: 三页 + Kratos 反代 + return_to 白名单) ==="
    # 三页：Exact `/` 落门户（PathPrefix API 路径不受影响，1b 已验）
    for h in order admin auth; do
      CODE=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: ${h}.bookstore.local" http://localhost/)
      [ "$CODE" = "200" ] || error "门户 ${h}.bookstore.local/ 预期 200，实际 $CODE"
      info "门户 ${h}.bookstore.local/ → 200 ✓"
    done
    # 网关→Kratos 反代：flow 发起（Accept: json 不吃 302，直接回 flow JSON）
    FLOW_JSON=$(curl -s -H "Host: auth.bookstore.local" -H "Accept: application/json" \
      http://localhost/self-service/login/browser)
    echo "$FLOW_JSON" | grep -q '"id"' || \
      error "auth 域 Kratos 反代不通或 flow 发起失败: $FLOW_JSON"
    info "auth 域 /self-service/login/browser → flow JSON ✓"
    # return_to 白名单：白名单外的回跳地址在发起 flow 时就被 Kratos 拒掉
    CODE=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: auth.bookstore.local" \
      -H "Accept: application/json" \
      "http://localhost/self-service/login/browser?return_to=http://evil.example/")
    [ "$CODE" = "400" ] || error "白名单外 return_to 预期 400，实际 $CODE（allowed_return_urls 失效？）"
    info "白名单外 return_to → 400 ✓（开放重定向防线在服务端）"

    info "=== 1d. OAuth2 冒烟 (Day 24: discovery + PKCE 授权码流 + token) ==="
    # --resolve 把三个子域钉到网关（不改 /etc/hosts，04 篇同款）；
    # 绝对重定向 URL（auth 域）由此直接可跟随
    R=(--resolve auth.bookstore.local:80:127.0.0.1 --resolve order.bookstore.local:80:127.0.0.1 --resolve admin.bookstore.local:80:127.0.0.1)
    # ① OIDC Discovery：issuer 必须是 auth 域（URLS_SELF_ISSUER env 覆盖生效的判据）
    DISC=$(curl -s "${R[@]}" http://auth.bookstore.local/.well-known/openid-configuration)
    echo "$DISC" | grep -q '"issuer":"http://auth.bookstore.local"' || \
      error "discovery issuer 不是 auth 域（URLS_SELF_ISSUER 没生效？）: $(echo "$DISC" | head -c 200)"
    info "OIDC discovery → issuer=http://auth.bookstore.local ✓"
    # ② 桌面 client（4445 不出网关，port-forward 查一次；后续 authorize 都要用真实 id——
    #    未知 client_id 会让 hydra 直接 400，不起重定向）
    kubectl -n bookstore port-forward svc/hydra 4445:4445 >/dev/null 2>&1 &
    PF2=$!
    sleep 2
    CLIENT_ID=$(curl -sf http://localhost:4445/admin/clients | \
      jq -r '.[] | select(.client_name=="bookstore-desktop-client") | .client_id')
    kill "$PF2" 2>/dev/null || true; wait "$PF2" 2>/dev/null || true
    [ -n "$CLIENT_ID" ] && [ "$CLIENT_ID" != "null" ] || error "desktop client 不存在（Step 6b 导入失败？）"
    REDIR="http://127.0.0.1:8082/callback"
    REDIR_ENC=$(python3 -c 'import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1],safe=""))' "$REDIR")
    # state 必须 ≥8 字符（hydra 熵强度校验，太短直接 invalid_state 不进流程）
    AUTH_URL="http://auth.bookstore.local/oauth2/auth?client_id=${CLIENT_ID}&redirect_uri=${REDIR_ENC}&scope=openid+offline+email+profile&state=day24-flow-state&response_type=code&code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM&code_challenge_method=S256"
    # ③ 无会话：/oauth2/auth → 302 到 urls.login（URLS_LOGIN 覆盖 + 路由的判据）
    LOC=$(curl -s "${R[@]}" -o /dev/null -w '%{redirect_url}' "$AUTH_URL")
    echo "$LOC" | grep -q "auth.bookstore.local/oauth2-ui/login?login_challenge=" || \
      error "Hydra 未重定向到 auth 域登录桥（URLS_LOGIN 覆盖失效？）: $LOC"
    info "无会话 /oauth2/auth → 桥 /oauth2-ui/login?login_challenge ✓"
    # ④ 无会话：桥查不到 Kratos 会话 → 挑战存 cookie，送去 auth 统一登录页
    #    （return_to 静态白名单 + auto=1 免点发起登录——浏览器段见 04 篇挂账）
    CHALLENGE=$(echo "$LOC" | sed 's/.*login_challenge=\([^&]*\).*/\1/')
    HOP=$(curl -s "${R[@]}" -D - -o /dev/null "http://auth.bookstore.local/oauth2-ui/login?login_challenge=$CHALLENGE")
    echo "$HOP" | grep -qi "set-cookie: hydra_login_challenge=" || \
      error "桥未下发 hydra_login_challenge cookie"
    LOC2=$(echo "$HOP" | tr -d '\r' | awk 'tolower($1)=="location:"{print $2; exit}')
    echo "$LOC2" | grep -q "auth.bookstore.local/?return_to=.*oauth2-ui" || \
      error "桥未把用户送去 auth 登录页（return_to 参数不对）: $LOC2"
    echo "$LOC2" | grep -q "auto=1" || error "回跳缺 auto=1（免点登录失效）: $LOC2"
    info "无会话 → cookie 挑战 + auth 登录页回跳 ✓"
    # ⑤ 注册拿会话（session hook 注册即登录；唯一邮箱防重跑冲突）
    JAR=$(mktemp)
    TS=$(date +%s)
    RF=$(curl -s "${R[@]}" -c "$JAR" -H "Accept: application/json" \
      "http://auth.bookstore.local/self-service/registration/browser" | jq -r '.id')
    CSRF=$(curl -s "${R[@]}" -c "$JAR" -b "$JAR" -H "Accept: application/json" \
      "http://auth.bookstore.local/self-service/registration/flows?id=$RF" | \
      jq -r '[.ui.nodes[] | select(.attributes.name=="csrf_token") | .attributes.value][0]')
    CODE=$(curl -s "${R[@]}" -c "$JAR" -b "$JAR" -o /dev/null -w '%{http_code}' \
      -X POST "http://auth.bookstore.local/self-service/registration?flow=$RF" \
      -H "Content-Type: application/json" -H "Accept: application/json" \
      -H "Origin: http://auth.bookstore.local" \
      -d "{\"method\":\"password\",\"traits\":{\"email\":\"day24-$TS@example.com\",\"username\":\"day24-$TS\"},\"password\":\"password-123\",\"csrf_token\":\"$CSRF\"}")
    [ "$CODE" = "200" ] || error "注册失败（拿不到会话，后续流程无从谈起）: $CODE"
    info "注册拿会话 → 200 ✓"
    # ⑥ 有会话全链：auth → 桥(accept) → hydra → consent → code（复用 ② 的 AUTH_URL）
    L1=$(curl -s "${R[@]}" -b "$JAR" -c "$JAR" -o /dev/null -w '%{redirect_url}' "$AUTH_URL")
    echo "$L1" | grep -q "oauth2-ui/login?login_challenge=" || error "有会话仍去登录桥？（应直接走 accept）: $L1"
    L2=$(curl -s "${R[@]}" -b "$JAR" -c "$JAR" -o /dev/null -w '%{redirect_url}' "$L1")
    echo "$L2" | grep -q "oauth2/auth" || error "accept login 后未回 hydra: $L2"
    L3=$(curl -s "${R[@]}" -b "$JAR" -c "$JAR" -o /dev/null -w '%{redirect_url}' "$L2")
    echo "$L3" | grep -q "oauth2-ui/consent?consent_challenge=" || error "未到 consent 桥: $L3"
    L4=$(curl -s "${R[@]}" -b "$JAR" -c "$JAR" -o /dev/null -w '%{redirect_url}' "$L3")
    L5=$(curl -s "${R[@]}" -b "$JAR" -c "$JAR" -o /dev/null -w '%{redirect_url}' "$L4")
    echo "$L5" | grep -q "^${REDIR}?code=" || error "最终未回 redirect_uri 带 code: $L5"
    echo "$L5" | grep -q "state=day24" || error "state 参数丢失: $L5"
    CODE_VAL=$(echo "$L5" | sed 's/.*[?&]code=\([^&]*\).*/\1/')
    info "PKCE 授权码流五跳 → code ✓"
    # ⑦ code 换 token（public client：只带 client_id，无 secret）
    TOKENS=$(curl -s "${R[@]}" -X POST "http://auth.bookstore.local/oauth2/token" \
      -H "Content-Type: application/x-www-form-urlencoded" \
      -d "grant_type=authorization_code&code=${CODE_VAL}&redirect_uri=$(python3 -c 'import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1],safe=""))' "$REDIR")&code_verifier=dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk&client_id=${CLIENT_ID}")
    echo "$TOKENS" | jq -e '.access_token and .refresh_token and .id_token' >/dev/null || \
      error "token 交换失败: $TOKENS"
    AT=$(echo "$TOKENS" | jq -r '.access_token')
    RT=$(echo "$TOKENS" | jq -r '.refresh_token')
    info "code → access_token + refresh_token + id_token ✓"
    # ⑧ refresh 静默续期（桌面客户端的核心诉求）
    NEW_AT=$(curl -s "${R[@]}" -X POST "http://auth.bookstore.local/oauth2/token" \
      -H "Content-Type: application/x-www-form-urlencoded" \
      -d "grant_type=refresh_token&refresh_token=${RT}&client_id=${CLIENT_ID}" | jq -r '.access_token // empty')
    [ -n "$NEW_AT" ] || error "refresh_token 换新 access_token 失败"
    info "refresh_token → 新 access_token ✓"
    # ⑨ userinfo：Bearer 打公共端点（令牌真的能用）
    # 用 NEW_AT 不用 AT：hydra v26 refresh 是轮换语义——旧 AT 随之吊销
    # （实测 refresh 前 200 → 后 401），桌面客户端此后持有的就是新 AT
    CODE=$(curl -s "${R[@]}" -o /dev/null -w '%{http_code}' \
      -H "Authorization: Bearer $NEW_AT" "http://auth.bookstore.local/userinfo")
    [ "$CODE" = "200" ] || error "userinfo 带 Bearer 预期 200，实际 $CODE"
    info "userinfo Bearer（refresh 后的新 AT）→ 200 ✓"
    # ⑩ RP-initiated logout（Day 24 挂账销账）：三跳 + 会话吊销判据。
    #    logout accept 与 login/consent 同款只收 PUT——早期"PUT 404 疑似
    #    废弃"是拿着假 challenge 直 curl 的误判（404 = 查无此挑战，405 才是
    #    方法不对）；桥当时留着 http.Post 没改，真跑第一步就 405。
    IDT=$(echo "$TOKENS" | jq -r '.id_token')
    [ -n "$IDT" ] && [ "$IDT" != "null" ] || error "⑩: 拿不到 id_token（id_token_hint 无从谈起）"
    POST_ENC=$(python3 -c 'import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1],safe=""))' "http://127.0.0.1:8082/")
    # 发起：hydra 校验 id_token_hint + post_logout_redirect_uri 白名单 → 302 到 urls.logout
    L6=$(curl -s "${R[@]}" -b "$JAR" -c "$JAR" -o /dev/null -w '%{redirect_url}' \
      "http://auth.bookstore.local/oauth2/sessions/logout?id_token_hint=${IDT}&post_logout_redirect_uri=${POST_ENC}&state=day24-logout-state")
    echo "$L6" | grep -q "oauth2-ui/logout?logout_challenge=" || \
      error "⑩: hydra 未重定向到 logout 桥（URLS_LOGOUT 覆盖失效？）: $L6"
    # 桥：GET 请求 + PUT accept → 拿 logout_verifier 回跳 hydra
    L7=$(curl -s "${R[@]}" -b "$JAR" -c "$JAR" -o /dev/null -w '%{redirect_url}' "$L6")
    echo "$L7" | grep -q "oauth2/sessions/logout?logout_verifier=" || \
      error "⑩: 桥 accept 后未回 hydra verifier（PUT 没生效？）: $L7"
    # hydra 删登录会话 → 回 post_logout_redirect_uri（带 state）
    L8=$(curl -s "${R[@]}" -b "$JAR" -c "$JAR" -o /dev/null -w '%{redirect_url}' "$L7")
    echo "$L8" | grep -q "^http://127.0.0.1:8082/?state=day24-logout-state" || \
      error "⑩: 未落 post_logout_redirect_uri（state 丢了？）: $L8"
    # 会话吊销判据：同 cookie jar 再授权必须回登录桥（否则是静默 skip 登录）
    A1=$(curl -s "${R[@]}" -b "$JAR" -c "$JAR" -o /dev/null -w '%{redirect_url}' "$AUTH_URL")
    echo "$A1" | grep -q "oauth2-ui/login?login_challenge=" || \
      error "⑩: 登出后 hydra 会话仍有效（未真正吊销）: $A1"
    info "RP-initiated logout 三跳 + 会话吊销 ✓（Day 24 挂账销账）"
    rm -f "$JAR"

    info "=== 1e. 三方登录冒烟 (Day 24 追加: Mock IdP → Kratos OIDC → 门户/桌面) ==="
    # 复用 1d 的 R/--resolve、CLIENT_ID、REDIR、AUTH_URL（同一 shell 作用域）
    R+=(--resolve idp.bookstore.local:80:127.0.0.1)
    # ① mock-idp discovery：issuer 必须是集群内地址（浏览器从不访问它）
    MDISC=$(curl -s "${R[@]}" http://idp.bookstore.local/.well-known/openid-configuration)
    echo "$MDISC" | grep -q '"issuer":"http://mock-idp:8080"' || \
      error "mock-idp discovery issuer 不对（ISSUER env 没生效？）: $(echo "$MDISC" | head -c 200)"
    echo "$MDISC" | grep -q 'authorization_endpoint":"http://idp.bookstore.local' || \
      error "discovery 的 authorization_endpoint 不是 idp 域（PUBLIC_BASE_URL 没生效？）"
    info "mock-idp discovery → issuer=集群内 + authorize=idp 域 ✓"
    # ② 门户链：起 flow → POST provider（portal 按钮同款）。
    #    GET login/browser?provider= 不生效（当普通 flow 起、跳回 ui_url）——
    #    provider 必须作为表单字段 POST 到 flow action，Kratos 回 303 到 IdP
    JAR2=$(mktemp)
    TS2=$(date +%s)
    RF=$(curl -s "${R[@]}" -c "$JAR2" -b "$JAR2" -H "Accept: application/json" \
      "http://auth.bookstore.local/self-service/login/browser?return_to=http://order.bookstore.local/" | jq -r '.id')
    [ -n "$RF" ] && [ "$RF" != "null" ] || error "1e: login flow 发起失败"
    CSRF2=$(curl -s "${R[@]}" -c "$JAR2" -b "$JAR2" -H "Accept: application/json" \
      "http://auth.bookstore.local/self-service/login/flows?id=$RF" | \
      jq -r '[.ui.nodes[] | select(.attributes.name=="csrf_token") | .attributes.value][0]')
    AUTHZ=$(curl -s "${R[@]}" -c "$JAR2" -b "$JAR2" -o /dev/null -w '%{redirect_url}' \
      -H "Content-Type: application/x-www-form-urlencoded" \
      --data-urlencode "provider=mock" --data-urlencode "csrf_token=$CSRF2" \
      "http://auth.bookstore.local/self-service/login?flow=$RF")
    echo "$AUTHZ" | grep -q "idp.bookstore.local/oauth2/authorize" || \
      error "provider=mock 未跳到 mock-idp authorize: $AUTHZ"
    # ③ 无 IdP 会话 → 200 登录表单（tx 在 hidden 字段里）
    FORM=$(curl -s "${R[@]}" -c "$JAR2" -b "$JAR2" "$AUTHZ")
    TX=$(echo "$FORM" | sed -n 's/.*name="tx" value="\([^"]*\)".*/\1/p')
    [ -n "$TX" ] || error "mock-idp 登录表单没渲染（tx hidden 缺失）: $(echo "$FORM" | head -c 200)"
    # ④ 提交表单，-L 跟完整 302 链：idp 发码 → Kratos callback（服务端换 token，
    #    这一跳同时考验 egress/mesh 网络策略）→ 302 回 order 门户 + 下发 session
    #    注意：用 -d 隐式 POST，别用 -X POST——-X 会把后续 302 也强制成 POST
    FINAL=$(curl -s "${R[@]}" -c "$JAR2" -b "$JAR2" -L -o /dev/null -w '%{http_code} %{url_effective}' \
      -d "tx=$TX&email=day24-oidc-$TS2@example.com&name=OIDC+User" \
      "http://idp.bookstore.local/oauth2/login")
    echo "$FINAL" | grep -q "order.bookstore.local" || \
      error "OIDC 链未回跳 order 门户: $FINAL"
    # ⑤ whoami：session 是 auth 域下发的 Domain=bookstore.local cookie，traits 来自 mapper
    WHO=$(curl -s "${R[@]}" -c "$JAR2" -b "$JAR2" -H "Accept: application/json" \
      http://auth.bookstore.local/sessions/whoami)
    echo "$WHO" | jq -e '.active == true' >/dev/null || error "OIDC 后 whoami 非 active: $WHO"
    echo "$WHO" | jq -r '.identity.traits.email' | grep -q "day24-oidc-$TS2@example.com" || \
      error "traits.email 不是表单提交的邮箱（oidc.mock.jsonnet mapper 没生效？）: $WHO"
    info "Mock IdP 登录 → session + traits.email ✓"
    # ⑥ OIDC 新身份必须写进 Keto Group:users（registration.after.oidc 钩子）
    OID=$(echo "$WHO" | jq -r '.identity.id')
    kubectl -n bookstore port-forward svc/keto 4466:4466 >/dev/null 2>&1 &
    PF3=$!
    sleep 2
    ALLOWED=$(curl -s -X POST http://localhost:4466/relation-tuples/check \
      -H "Content-Type: application/json" \
      -d "{\"namespace\":\"Group\",\"relation\":\"members\",\"object\":\"users\",\"subject_id\":\"$OID\"}" | \
      jq -r '.allowed // false')
    kill "$PF3" 2>/dev/null || true
    wait "$PF3" 2>/dev/null || true
    [ "$ALLOWED" = "true" ] || \
      error "OIDC 新身份未写入 Keto Group:users（registration.after.oidc 钩子没触发？）"
    info "OIDC 新身份 Group:users ✓（registration.after.oidc 钩子）"
    rm -f "$JAR2"
    # ⑦ 桌面变体：挑战 cookie（1d④ 同款）+ provider=mock 登录，return_to=桥 /login。
    #    桌面侧零改动——桥照旧把无会话用户送去 auth 登录页，只是那页现在有第三方按钮。
    JAR3=$(mktemp)
    # hydra 302 → 桥（login_challenge 在 URL 里）；Set-Cookie 是桥下发的，
    # 必须再打一跳桥才拿得到（1d④ 同款两跳）
    HOP=$(curl -s "${R[@]}" -c "$JAR3" -o /dev/null -w '%{redirect_url}' "$AUTH_URL")
    echo "$HOP" | grep -q "oauth2-ui/login?login_challenge=" || \
      error "1e: hydra 未重定向到登录桥: $HOP"
    HOP2=$(curl -s "${R[@]}" -c "$JAR3" -b "$JAR3" -D - -o /dev/null "$HOP")
    echo "$HOP2" | tr -d '\r' | grep -qi '^set-cookie: hydra_login_challenge=' || \
      error "1e: 桥未下发挑战 cookie"
    CHALLENGE=$(echo "$HOP" | sed 's/.*login_challenge=\([^&]*\).*/\1/')
    RF3=$(curl -s "${R[@]}" -c "$JAR3" -b "$JAR3" -H "Accept: application/json" \
      "http://auth.bookstore.local/self-service/login/browser?return_to=http://auth.bookstore.local/oauth2-ui/login" | jq -r '.id')
    [ -n "$RF3" ] && [ "$RF3" != "null" ] || error "1e: 桌面变体 flow 发起失败"
    CSRF3=$(curl -s "${R[@]}" -c "$JAR3" -b "$JAR3" -H "Accept: application/json" \
      "http://auth.bookstore.local/self-service/login/flows?id=$RF3" | \
      jq -r '[.ui.nodes[] | select(.attributes.name=="csrf_token") | .attributes.value][0]')
    AUTHZ3=$(curl -s "${R[@]}" -c "$JAR3" -b "$JAR3" -o /dev/null -w '%{redirect_url}' \
      -H "Content-Type: application/x-www-form-urlencoded" \
      --data-urlencode "provider=mock" --data-urlencode "csrf_token=$CSRF3" \
      "http://auth.bookstore.local/self-service/login?flow=$RF3")
    echo "$AUTHZ3" | grep -q "idp.bookstore.local/oauth2/authorize" || \
      error "1e: 桌面变体未跳 mock-idp: $AUTHZ3"
    FORM3=$(curl -s "${R[@]}" -c "$JAR3" -b "$JAR3" "$AUTHZ3")
    TX3=$(echo "$FORM3" | sed -n 's/.*name="tx" value="\([^"]*\)".*/\1/p')
    [ -n "$TX3" ] || error "1e: 桌面变体表单 tx 缺失"
    # ⑧ 提交 → 302 链逐跳手动走（终点 127.0.0.1 客户端没起，-L 会在最后一跳报连接拒绝）
    LOC=$(curl -s "${R[@]}" -c "$JAR3" -b "$JAR3" -o /dev/null -w '%{redirect_url}' \
      -d "tx=$TX3&email=day24-desktop-$TS2@example.com&name=Desktop+User" \
      "http://idp.bookstore.local/oauth2/login")
    echo "$LOC" | grep -q "self-service/methods/oidc/callback/mock" || \
      error "1e: mock-idp 未回跳 Kratos callback: $LOC"
    # Kratos callback：服务端 code 换 token → 302 回 return_to（桥 /login），此处下发 session
    LOC=$(curl -s "${R[@]}" -c "$JAR3" -b "$JAR3" -o /dev/null -w '%{redirect_url}' "$LOC")
    echo "$LOC" | grep -q "oauth2-ui/login" || \
      error "1e: callback 未回桥 /login（return_to 生效？）: $LOC"
    # 桥：挑战 cookie + 新鲜 session → accept → 回 hydra
    LOC=$(curl -s "${R[@]}" -c "$JAR3" -b "$JAR3" -o /dev/null -w '%{redirect_url}' "$LOC")
    echo "$LOC" | grep -q "oauth2/auth" || error "1e: accept 后未回 hydra: $LOC"
    # hydra → consent 桥（自动批准）→ hydra 验 consent → 回桌面 redirect_uri
    LOC=$(curl -s "${R[@]}" -c "$JAR3" -b "$JAR3" -o /dev/null -w '%{redirect_url}' "$LOC")
    echo "$LOC" | grep -q "oauth2-ui/consent?consent_challenge=" || error "1e: 未到 consent 桥: $LOC"
    LOC=$(curl -s "${R[@]}" -c "$JAR3" -b "$JAR3" -o /dev/null -w '%{redirect_url}' "$LOC")
    LOC=$(curl -s "${R[@]}" -c "$JAR3" -b "$JAR3" -o /dev/null -w '%{redirect_url}' "$LOC")
    echo "$LOC" | grep -q "^${REDIR}?code=" || error "1e: 最终未回桌面 redirect_uri 带 code: $LOC"
    CODE_E=$(echo "$LOC" | sed 's/.*[?&]code=\([^&]*\).*/\1/')
    # ⑨ code 换 token（复用 1d 的 PKCE verifier 与 client_id）
    TOKENS_E=$(curl -s "${R[@]}" -X POST "http://auth.bookstore.local/oauth2/token" \
      -H "Content-Type: application/x-www-form-urlencoded" \
      -d "grant_type=authorization_code&code=${CODE_E}&redirect_uri=$(python3 -c 'import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1],safe=""))' "$REDIR")&code_verifier=dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk&client_id=${CLIENT_ID}")
    echo "$TOKENS_E" | jq -e '.access_token and .id_token' >/dev/null || \
      error "1e: 桌面三方登录 code 换 token 失败: $TOKENS_E"
    info "桌面变体：挑战 cookie → Mock IdP 登录 → 桥 accept → code → token ✓"
    rm -f "$JAR3"

    info "=== 1f. Device Flow 冒烟 (RFC 8628: CLI client → 确认页 → 登录/consent 复用 → token) ==="
    # 前提（本日改动）：clients.json 写死稳定 client_id + urls.device.* 指桥。
    # 判据链：discovery 宣告 device_code → 确认页渲染（urls.device.verification
    # 生效）→ 批准 → login/consent 桥零改动复用 → device_code 换 token。
    echo "$DISC" | grep -q 'urn:ietf:params:oauth:grant-type:device_code' || \
      error "1f: discovery 未宣告 device_code grant"
    DISC_DEVICE=$(echo "$DISC" | jq -r '.device_authorization_endpoint // empty')
    [ -n "$DISC_DEVICE" ] || error "1f: discovery 缺 device_authorization_endpoint"
    info "discovery 宣告 device flow ✓ ($DISC_DEVICE)"
    JAR4=$(mktemp)
    TS4=$(date +%s)
    RF4=$(curl -s "${R[@]}" -c "$JAR4" -H "Accept: application/json" \
      "http://auth.bookstore.local/self-service/registration/browser" | jq -r '.id')
    CSRF4=$(curl -s "${R[@]}" -c "$JAR4" -b "$JAR4" -H "Accept: application/json" \
      "http://auth.bookstore.local/self-service/registration/flows?id=$RF4" | \
      jq -r '[.ui.nodes[] | select(.attributes.name=="csrf_token") | .attributes.value][0]')
    CODE4=$(curl -s "${R[@]}" -c "$JAR4" -b "$JAR4" -o /dev/null -w '%{http_code}' \
      -X POST "http://auth.bookstore.local/self-service/registration?flow=$RF4" \
      -H "Content-Type: application/json" -H "Accept: application/json" \
      -H "Origin: http://auth.bookstore.local" \
      -d "{\"method\":\"password\",\"traits\":{\"email\":\"day24-device-$TS4@example.com\",\"username\":\"day24-device-$TS4\"},\"password\":\"password-123\",\"csrf_token\":\"$CSRF4\"}")
    [ "$CODE4" = "200" ] || error "1f: 注册失败（拿不到会话）: $CODE4"
    # 设备侧申请（稳定 client_id，不用再查 admin）
    DEV_RESP=$(curl -s "${R[@]}" -X POST "http://auth.bookstore.local/oauth2/device/auth" \
      -d "client_id=bookstore-cli-client&scope=openid+offline+email+profile")
    DEV_CODE=$(echo "$DEV_RESP" | jq -r '.device_code // empty')
    USER_CODE=$(echo "$DEV_RESP" | jq -r '.user_code // empty')
    [ -n "$DEV_CODE" ] && [ -n "$USER_CODE" ] || error "1f: device/auth 失败: $DEV_RESP"
    # 用户还没批准 → 轮询必须 authorization_pending（判据：device_code 事务真的立起来了）
    PEND=$(curl -s "${R[@]}" -X POST "http://auth.bookstore.local/oauth2/token" \
      -d "grant_type=urn:ietf:params:oauth:grant-type:device_code&device_code=$DEV_CODE&client_id=bookstore-cli-client")
    echo "$PEND" | jq -r '.error // empty' | grep -q authorization_pending || \
      error "1f: 批准前轮询未回 authorization_pending: $PEND"
    info "device/auth → user_code=$USER_CODE，批准前轮询 authorization_pending ✓"
    # 浏览器侧：verify → 桥确认页（urls.device.verification 的判据）
    VLOC=$(curl -s "${R[@]}" -c "$JAR4" -b "$JAR4" -o /dev/null -w '%{redirect_url}' \
      "http://auth.bookstore.local/oauth2/device/verify?user_code=$USER_CODE")
    echo "$VLOC" | grep -q "oauth2-ui/device?" || error "1f: verify 未 302 到桥确认页: $VLOC"
    VPAGE=$(curl -s "${R[@]}" -c "$JAR4" -b "$JAR4" "$VLOC")
    echo "$VPAGE" | grep -q "设备登录确认" || error "1f: 桥确认页渲染失败"
    VCHAL=$(python3 - "$VLOC" <<'EOF'
import sys, urllib.parse
print(urllib.parse.parse_qs(urllib.parse.urlparse(sys.argv[1]).query)['device_challenge'][0])
EOF
)
    # 批准 → admin accept → verifier；此后 login/consent 桥零改动复用（与 1d 同款逐跳）
    L=$(curl -s "${R[@]}" -c "$JAR4" -b "$JAR4" -o /dev/null -w '%{redirect_url}' \
      --data-urlencode "device_challenge=$VCHAL" --data-urlencode "user_code=$USER_CODE" \
      --data-urlencode "action=approve" "http://auth.bookstore.local/oauth2-ui/device")
    echo "$L" | grep -q "device/verify?" && echo "$L" | grep -q "device_verifier=" || \
      error "1f: 批准后未回 hydra device/verify: $L"
    L=$(curl -s "${R[@]}" -c "$JAR4" -b "$JAR4" -o /dev/null -w '%{redirect_url}' "$L")
    echo "$L" | grep -q "oauth2-ui/login?login_challenge=" || error "1f: 未走登录桥: $L"
    L=$(curl -s "${R[@]}" -c "$JAR4" -b "$JAR4" -o /dev/null -w '%{redirect_url}' "$L")
    echo "$L" | grep -q "device/verify?" && echo "$L" | grep -q "login_verifier=" || \
      error "1f: 登录桥 accept 后未回 verify: $L"
    L=$(curl -s "${R[@]}" -c "$JAR4" -b "$JAR4" -o /dev/null -w '%{redirect_url}' "$L")
    echo "$L" | grep -q "oauth2-ui/consent?consent_challenge=" || error "1f: 未走 consent 桥: $L"
    L=$(curl -s "${R[@]}" -c "$JAR4" -b "$JAR4" -o /dev/null -w '%{redirect_url}' "$L")
    L=$(curl -s "${R[@]}" -c "$JAR4" -b "$JAR4" -o /dev/null -w '%{redirect_url}' "$L")
    echo "$L" | grep -q "device/done" || error "1f: 未落成功页（urls.device.success）: $L"
    info "确认页 → 批准 → 登录桥 → consent 桥 → 成功页 ✓"
    # 设备轮询换 token + refresh 轮换
    TOK4=$(curl -s "${R[@]}" -X POST "http://auth.bookstore.local/oauth2/token" \
      -d "grant_type=urn:ietf:params:oauth:grant-type:device_code&device_code=$DEV_CODE&client_id=bookstore-cli-client")
    echo "$TOK4" | jq -e '.access_token and .refresh_token and .id_token' >/dev/null || \
      error "1f: device_code 换 token 失败: $TOK4"
    TOK4R=$(curl -s "${R[@]}" -X POST "http://auth.bookstore.local/oauth2/token" \
      -d "grant_type=refresh_token&refresh_token=$(echo "$TOK4" | jq -r .refresh_token)&client_id=bookstore-cli-client")
    echo "$TOK4R" | jq -e '.access_token and .refresh_token' >/dev/null || \
      error "1f: refresh 轮换失败: $TOK4R"
    info "device_code → AT+RT+IDT → refresh 轮换 ✓"
    rm -f "$JAR4"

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
    # Day 23：+9 条 Egress NP（default-deny-egress + allow-egress 8 条，18→27）；
    # Day 24：CNP +2（网关→portal / 网关→kratos，4→6），标准 NP 不变；
    # Day 24：NP +5（egress hydra/桥 2 + mesh 桥→kratos/hydra、hydra→pg 3，27→32），
    #         CNP +2（网关→hydra / 网关→桥，6→8）
    # Day 24 追加三方登录：NP +1（mesh kratos→mock-idp，32→33），
    #         CNP +1（网关→mock-idp，8→9）
    [ "$NP_COUNT" -ge 33 ] || error "NetworkPolicy 数量不对（预期 ≥33，见 charts/bookstore/templates/network/）"
    [ "$CNP_COUNT" -ge 9 ] || error "CiliumNetworkPolicy 数量不对（预期 ≥9：Day22 四条 + Day24 hydra/桥/门户 + mock-idp）"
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
