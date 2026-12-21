#!/bin/bash
set -e

# ============================================================
# Day 25 · 双集群形态（docs/day25/）
#   corp 集群 = 公司身份面（charts/iam：kratos/hydra/登录桥/mock-idp/登录页）
#   shop 集群 = 书店业务群（charts/bookstore + charts/monitoring）
#   edge      = 宿主 :80 的 nginx，按域名把流量分到两个集群的入口
#               （模拟公司 DNS/LB：不同域名 → 不同集群）
# 跨集群服务端流量（whoami / 注册钩子）走对端 serverlb:80 + Host 分流，
# 主机名由两集群 CoreDNS hosts 注入解析（内网 split-horizon 模拟）。
# ============================================================
CORP_CLUSTER="corp"
SHOP_CLUSTER="shop"
KCTX_CORP="k3d-corp"
KCTX_SHOP="k3d-shop"
CILIUM_VERSION="1.20.5"
CLUSTER_LEGACY="bookstore"   # Day 24 单集群时代的遗留名（delete 时顺手清）

# 两级域名（与 charts/*/values.yaml 的 companyDomain/businessDomain 同源）
COMPANY_DOMAIN="corp.local"
BUSINESS_DOMAIN="bookstore.corp.local"

# 颜色输出
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $1"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

# 双集群 kubectl 包装——每个调用必须显式选集群，杜绝"忘了切 context 打错地方"
kc() { kubectl --context "$KCTX_CORP" "$@"; }
ks() { kubectl --context "$KCTX_SHOP" "$@"; }

# Day 19：给已存在的存量资源补 Helm ownership 注解/标签（kubectl apply → Helm 迁移，幂等）。
# Day 25：只作用于 shop 集群的 bookstore release——corp 是全新 iam release，无存量。
adopt_helm_ownership() {
  ks get namespace bookstore >/dev/null 2>&1 || return 0   # 新集群：无事可做
  local kinds=(configmap secret persistentvolumeclaim deployment service \
               horizontalpodautoscaler poddisruptionbudget networkpolicy \
               ciliumnetworkpolicy gateway httproute)
  local adopted=0 res managed
  for kind in "${kinds[@]}"; do
    while IFS= read -r res; do
      [ -n "$res" ] || continue
      managed=$(ks get "$res" -n bookstore -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}' 2>/dev/null)
      [ "$managed" = "Helm" ] && continue
      ks annotate "$res" -n bookstore \
        meta.helm.sh/release-name=bookstore \
        meta.helm.sh/release-namespace=bookstore --overwrite >/dev/null
      ks label "$res" -n bookstore app.kubernetes.io/managed-by=Helm --overwrite >/dev/null
      adopted=$((adopted + 1))
    done < <(ks get "$kind" -n bookstore -o name 2>/dev/null)
  done
  [ "$adopted" -gt 0 ] && info "已接管 $adopted 个存量资源（kubectl apply → Helm，见 docs/day19/03）"
  return 0
}

# Day 22: ztunnel mTLS 密钥（bootstrap + CA 四件套）——按集群各生成一份。
# 幂等：Secret 已存在直接跳过。密钥不进 git（重建集群会重新生成）。
ensure_ztunnel_secrets() {
  local ctx="$1"
  kubectl --context "$ctx" get secret cilium-ztunnel-secrets -n kube-system >/dev/null 2>&1 && return 0
  info "生成 ztunnel bootstrap/CA 密钥 → Secret cilium-ztunnel-secrets ($ctx)"
  local tmp; tmp=$(mktemp -d)
  (
    set -eu
    cd "$tmp"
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
authorityKeyIdentifier = keyid:always,issuer:always
basicConstraints = CA:FALSE
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth, clientAuth
subjectAltName = @alt_names

[alt_names]
DNS.1 = localhost
EOF
    openssl req -x509 -new -nodes -key bootstrap-private.key -sha256 -days 3650 \
      -out bootstrap-root.crt -config bootstrap.conf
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
authorityKeyIdentifier = keyid:always,issuer:always
basicConstraints = critical, CA:true
keyUsage = critical, digitalSignature, keyEncipherment, keyCertSign, cRLSign
EOF
    openssl req -x509 -new -nodes -key ca-private.key -sha256 -days 3650 \
      -out ca-root.crt -config ca.conf
  )
  kubectl --context "$ctx" --namespace kube-system create secret generic cilium-ztunnel-secrets \
    --from-file=bootstrap-private.key="$tmp/bootstrap-private.key" \
    --from-file=bootstrap-root.crt="$tmp/bootstrap-root.crt" \
    --from-file=ca-private.key="$tmp/ca-private.key" \
    --from-file=ca-root.crt="$tmp/ca-root.crt"
  rm -rf "$tmp"
}

# 注册两集群业务命名空间进 ztunnel mTLS（Day 22 机制；Day 27 起是
# 服务身份的信任前提——自证与 HMAC 已拆（用户上下文明文透传），
# 未注册 = 身份层真空）。
# 幂等：label --overwrite；deploy 与 mtls-on 子命令共用。
register_mtls_namespaces() {
  for PAIR in "$KCTX_CORP:iam" "$KCTX_SHOP:bookstore"; do
    CTX="${PAIR%%:*}"; NS="${PAIR##*:}"
    kubectl --context "$CTX" get cm -n kube-system cilium-config -o yaml 2>/dev/null | grep -q 'enable-ztunnel: "true"' || \
      error "$CTX: ztunnel 未启用——Step 3 应已开启（cm enable-ztunnel）"
    ensure_ztunnel_secrets "$CTX"
    kubectl --context "$CTX" label namespace "$NS" io.cilium/mtls-enabled=true --overwrite >/dev/null
    info "$CTX: 已注册 namespace/$NS → io.cilium/mtls-enabled=true"
  done
}

# 导入镜像到指定 k3d 集群（Day 24 的 OCI index 剥壳法，参数改为集群名在前）。
# 坑：Docker 29 + containerd 存储的 docker save 会输出残缺的 OCI index，
# 对策：剥掉 OCI 元数据，只留 manifest.json，再以 archive 方式 --mode direct 导入。
import_images() {
  local cluster="$1"; shift
  local tmp; tmp=$(mktemp -d)
  docker save "$@" | tar -x -C "$tmp"
  rm -f "$tmp/index.json" "$tmp/oci-layout"
  tar -c -C "$tmp" -f "$tmp.tar" .
  k3d image import "$tmp.tar" -c "$cluster" --mode direct
  rm -rf "$tmp" "$tmp.tar"
}

# CoreDNS split-horizon 注入（Day 25 跨集群主机名解析）。
# $1=k3d context  $2=Corefile 追加块（server block）
# 模拟内网 DNS：集群内 pods 解析"对端入口域名"→ 对方 serverlb IP。
patch_coredns() {
  local ctx="$1" block="$2"
  local zone; zone=$(echo "$block" | sed -n 1p | sed 's/ {.*//')
  local tmp; tmp=$(mktemp)
  kubectl --context "$ctx" get cm coredns -n kube-system -o jsonpath='{.data.Corefile}' > "$tmp"
  # 先删同 zone 的旧块再追加——IP 每次建集群都变，靠 grep 判存在会留下
  # 旧块，CoreDNS 撞重复 zone 拒绝加载（结构固定 5 行、闭合 }顶格）
  awk -v zone="$zone" '
    index($0, zone" {") == 1 { skip=1; next }
    skip && $0 == "}" { skip=0; next }
    !skip { print }
  ' "$tmp" > "$tmp.clean"
  mv "$tmp.clean" "$tmp"
  printf '\n%s\n' "$block" >> "$tmp"
  kubectl --context "$ctx" -n kube-system create configmap coredns --from-file=Corefile="$tmp" \
    --dry-run=client -o yaml | kubectl --context "$ctx" apply -f - >/dev/null
  rm -f "$tmp"
  # CoreDNS 不保证热载 ConfigMap——每次都显式滚动（幂等，几秒 DNS 抖动换确定性）。
  # rollout restart 不收 --timeout（那是 rollout status 的标志，实测踩过）。
  kubectl --context "$ctx" -n kube-system rollout restart deployment coredns
  kubectl --context "$ctx" -n kube-system rollout status deployment coredns --timeout=60s
  info "CoreDNS ($ctx) $zone → 已注入并滚动"
}

# 宿主防火墙放行：pod → 本桥网关:80（edge）走 INPUT，ufw 默认拒绝。
# 幂等：已有同款规则跳过。规则持久化在 ufw，但环境重建后仍由 deploy 补齐。
ensure_edge_firewall() {
  command -v ufw >/dev/null 2>&1 || { warn "未检测到 ufw，跳过 edge 防火墙放行"; return 0; }
  local net
  for net in "$CORP_NET_CIDR" "$SHOP_NET_CIDR"; do
    if sudo ufw status | grep -q "${net}.*80/tcp\|${net}.*80 "; then
      continue
    fi
    sudo ufw allow from "$net" to any port 80 proto tcp comment 'day25-edge' >/dev/null
    info "ufw allow from $net to :80 (edge)"
  done
}

# edge：宿主 :80 的 nginx（--network host 直绑），按 Host 分流两个集群入口。
# 用 --network host 是因为 docker 不同 bridge 网络默认互不可达——
# host 网络对每个 bridge 都有路由，直接 proxy_pass 到两个 serverlb IP。
start_edge() {
  local conf; conf=$(mktemp)
  cat > "$conf" <<EOF
worker_processes 1;
events { worker_connections 1024; }
http {
  include /etc/nginx/mime.types;
  default_type application/octet-stream;
  sendfile on;
  # 公司身份面 → corp 集群入口（serverlb:80 → corp 网关）
  server {
    listen 80;
    server_name auth.${COMPANY_DOMAIN} idp.${COMPANY_DOMAIN};
    location / {
      proxy_pass http://${CORP_LB_IP}:80;
      proxy_set_header Host \$host;
      proxy_set_header X-Real-IP \$remote_addr;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Proto \$scheme;
    }
  }
  # 业务群 → shop 集群入口（serverlb:80 → shop 网关）
  server {
    listen 80;
    server_name order.${BUSINESS_DOMAIN} admin.${BUSINESS_DOMAIN} grafana.${BUSINESS_DOMAIN} internal.${BUSINESS_DOMAIN};
    location / {
      proxy_pass http://${SHOP_LB_IP}:80;
      proxy_set_header Host \$host;
      proxy_set_header X-Real-IP \$remote_addr;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Proto \$scheme;
    }
  }
  # 未知 Host：404（域名即白名单——不在表里的 Host 进不了任何集群）
  server {
    listen 80 default_server;
    server_name _;
    return 404 "day25-edge: unknown host\\n";
  }
}
EOF
  docker rm -f day25-edge >/dev/null 2>&1 || true
  docker run -d --name day25-edge --network host \
    -v "$conf:/etc/nginx/nginx.conf:ro" nginx:alpine >/dev/null
  rm -f "$conf"
  sleep 1
  docker ps --filter name=day25-edge --format '{{.Names}} {{.Status}}' | grep -q Up || \
    error "edge 容器未启动（docker logs day25-edge）"
  info "edge 已启动：宿主 :80 → auth/idp.${COMPANY_DOMAIN}=${CORP_LB_IP}，*.${BUSINESS_DOMAIN}=${SHOP_LB_IP}"
}

# 检查工具
command -v kubectl >/dev/null 2>&1 || error "kubectl 未安装"
command -v k3d >/dev/null 2>&1 || error "k3d 未安装"
command -v helm >/dev/null 2>&1 || error "helm 未安装"
command -v docker >/dev/null 2>&1 || error "docker 未安装"
command -v jq >/dev/null 2>&1 || error "jq 未安装"

ACTION=${1:-deploy}

case $ACTION in
  deploy)
    info "=== Step 1: 创建双集群 (corp 身份面 / shop 业务群, Cilium CNI) ==="
    # k3s 官方 Cilium 参数（Day 17）两集群同款；端口规划（Day 25）：
    #   宿主 :80 归 edge（Step 5c），两集群都不占——各映射 18080/18081:80 仅供调试直连
    #   hubble-ui：shop 12000（原端口）、corp 12001
    create_cluster() { # $1=name $2=lb调试口 $3=hubble口
      # 先查再建：让 k3d 自己撞"already exists"会刷 FATA 噪音（且其退出码
      # 与真失败无法区分）——存在性判断前置，失败只剩一种含义
      if k3d cluster list -o json 2>/dev/null | jq -e --arg n "$1" 'any(.[]; .name == $n)' >/dev/null; then
        warn "集群 $1 已存在，跳过创建"
        if kubectl --context "k3d-$1" get pod -n kube-system -o name 2>/dev/null | grep -q kube-proxy; then
          error "集群 $1 带 kube-proxy（旧版），需重建：bash scripts/k8s-deploy.sh delete 后重新 deploy"
        fi
        return 0
      fi
      if k3d cluster create "$1" \
        --port "$2:80@loadbalancer" \
        --port "$3:30120@loadbalancer" \
        --registry-config scripts/k3d-registries.yaml \
        --k3s-arg "--disable=traefik@server:0" \
        --k3s-arg "--flannel-backend=none@server:0" \
        --k3s-arg "--disable-network-policy@server:0" \
        --k3s-arg "--disable-kube-proxy@server:0"; then
        info "集群 $1 已创建"
      else
        # 走到这里 = 不存在且创建失败（k3d 已回滚，如端口被占）——真错误
        error "集群 $1 创建失败（见上方 k3d 报错；常见原因：宿主端口被占）"
      fi
    }
    create_cluster "$CORP_CLUSTER" 18080 12001
    create_cluster "$SHOP_CLUSTER" 18081 12000

    info "=== Step 2: 安装 Gateway API CRDs (standard channel, 两集群) ==="
    kc apply --server-side -f k8s/gateway/gateway-api-crds.yaml
    ks apply --server-side -f k8s/gateway/gateway-api-crds.yaml

    info "=== Step 3: 安装 Cilium v${CILIUM_VERSION} ×2 (eBPF + Gateway API + ztunnel) ==="
    # 参数理由与 Day 17/22 相同（k8sServiceHost 鸡生蛋、operator 单副本、
    # ztunnel 先备密钥再开开关）——逐集群执行，NODE_IP 各取各的。
    helm repo add --force-update cilium https://helm.cilium.io/ >/dev/null
    for CL in "$CORP_CLUSTER" "$SHOP_CLUSTER"; do
      CTX="k3d-$CL"
      NODE_IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "k3d-${CL}-server-0")
      [ -n "$NODE_IP" ] || error "无法获取 $CL 节点 IP"
      ensure_ztunnel_secrets "$CTX"
      helm upgrade --install cilium cilium/cilium \
        --version "$CILIUM_VERSION" \
        --kube-context "$CTX" \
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
      kubectl --context "$CTX" -n kube-system rollout status ds/cilium --timeout=120s
      kubectl --context "$CTX" wait --for=condition=Ready node --all --timeout=120s
      info "Cilium 就绪 ($CL，含 GatewayClass 'cilium' + ztunnel 开关)"
    done

    info "=== Step 4: 构建镜像并导入两个集群 ==="
    docker build --target book-service -t bookstore-book-service:latest .
    docker build --target order-service -t bookstore-order-service:latest .
    docker build --target admin-service -t bookstore-admin-service:latest .
    docker build --target webhook -t bookstore-webhook:latest .
    docker build --target hydra-login-consent -t bookstore-hydra-login-consent:latest .
    docker build --target mock-idp -t bookstore-mock-idp:latest .
    docker build --target session-cache -t bookstore-session-cache:latest .
    # 业务镜像按需分发；基础镜像本地有就两集群都导（谁用谁有）。
    # 分发策略不精确到"哪个集群用哪个"——导入是幂等的，漏一个才是事故。
    APP_IMAGES=(bookstore-book-service:latest bookstore-order-service:latest \
                bookstore-admin-service:latest bookstore-webhook:latest \
                bookstore-hydra-login-consent:latest bookstore-mock-idp:latest \
                bookstore-session-cache:latest)
    INFRA_IMAGES=()
    for img in postgres:18-alpine redis:8-alpine rabbitmq:4-management-alpine \
               oryd/kratos:v26.2.0 oryd/oathkeeper:v26.2.0 oryd/keto:v26.2.0 \
               oryd/hydra:v26.2.0 \
               nginx:alpine \
               grafana/tempo:latest grafana/grafana:latest grafana/loki:latest \
               prom/prometheus:latest otel/opentelemetry-collector-contrib:latest; do
      if docker image inspect "$img" >/dev/null 2>&1; then
        INFRA_IMAGES+=("$img")
      else
        warn "本地无 $img，由集群按需拉取"
      fi
    done
    import_images "$CORP_CLUSTER" "${APP_IMAGES[@]}" "${INFRA_IMAGES[@]}"
    info "镜像 → $CORP_CLUSTER"
    import_images "$SHOP_CLUSTER" "${APP_IMAGES[@]}" "${INFRA_IMAGES[@]}"
    info "镜像 → $SHOP_CLUSTER"

    # edge 两侧地址：
    #   *_LB_IP  = serverlb 容器 IP——edge 从宿主侧转发的目的地
    #              （宿主发起不走 raw PREROUTING 反欺骗规则，直打可行）
    #   *_GW_IP  = 各桥的网关 IP = 宿主在该桥上的地址——集群内 pod 访问
    #              edge 的目的地（pod 直打对端容器 IP 会被 docker 反欺骗
    #              规则丢弃，实测踩过；经本桥网关进宿主 INPUT 才是通路）
    CORP_LB_IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "k3d-${CORP_CLUSTER}-serverlb")
    SHOP_LB_IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "k3d-${SHOP_CLUSTER}-serverlb")
    CORP_GW_IP=$(docker network inspect "k3d-${CORP_CLUSTER}" -f '{{(index .IPAM.Config 0).Gateway}}')
    SHOP_GW_IP=$(docker network inspect "k3d-${SHOP_CLUSTER}" -f '{{(index .IPAM.Config 0).Gateway}}')
    CORP_NET_CIDR=$(docker network inspect "k3d-${CORP_CLUSTER}" -f '{{(index .IPAM.Config 0).Subnet}}')
    SHOP_NET_CIDR=$(docker network inspect "k3d-${SHOP_CLUSTER}" -f '{{(index .IPAM.Config 0).Subnet}}')
    for v in CORP_LB_IP SHOP_LB_IP CORP_GW_IP SHOP_GW_IP CORP_NET_CIDR SHOP_NET_CIDR; do
      [ -n "${!v}" ] || error "无法获取 $v（集群未就绪？）"
    done

    info "=== Step 5: Helm 部署 (iam → corp / bookstore+monitoring → shop) ==="
    helm lint charts/iam
    helm lint charts/bookstore
    helm lint charts/monitoring
    adopt_helm_ownership
    # crossCluster 的 IP 是动态环境值（建集群才产生）——--set 注入，不进 values 默认值。
    # 顺序：iam 先行——shop 的 oathkeeper whoami 依赖 corp 身份面已就绪。
    helm upgrade --install iam charts/iam \
      --kube-context "$KCTX_CORP" \
      --namespace iam --create-namespace \
      --set "crossCluster.edgeCIDR=${CORP_GW_IP}/32" \
      --force-conflicts \
      --wait --timeout 5m
    # 本地镜像 latest+Never 通病：源码变了镜像内容变、Pod 模板没变 → 不滚动。
    # 桥/mock-idp 无状态，显式滚一下保证跑的是新构建。
    kc -n iam rollout restart deploy/hydra-login-consent 2>/dev/null || true
    kc -n iam rollout restart deploy/mock-idp 2>/dev/null || true

    helm upgrade --install bookstore charts/bookstore \
      --kube-context "$KCTX_SHOP" \
      --namespace bookstore --create-namespace \
      --set "crossCluster.edgeCIDR=${SHOP_GW_IP}/32" \
      --force-conflicts \
      --wait --timeout 5m
    # 本地镜像 latest+Never 通病（同 iam 侧注释）：session-cache 无状态，
    # 显式滚一下保证跑的是新构建
    ks -n bookstore rollout restart deploy/session-cache 2>/dev/null || true

    info "=== Step 5b: 部署监控栈 (charts/monitoring, shop 集群) ==="
    # Day 25 决策：监控跟业务群走（业务可观测性），corp 集群无监控栈。
    helm upgrade --install monitoring charts/monitoring \
      --kube-context "$KCTX_SHOP" \
      --namespace monitoring --create-namespace \
      --force-conflicts \
      --wait --timeout 5m
    ks wait --for=condition=ready pod -l app=opentelemetry-collector -n monitoring --timeout=120s

    info "=== Step 5c: CoreDNS split-horizon + edge ==="
    # CoreDNS 注入的是**本网关 IP**（= 宿主 edge），不是对端 lb 容器 IP：
    # pod 直打对端容器 IP 会被 docker raw PREROUTING 反欺骗规则丢（实测），
    # 经本桥网关进宿主、由 edge 按 Host 分流才是通路（且天然收敛到单一入口）。
    # shop 集群：auth/idp.corp.local → edge（oathkeeper whoami 等服务端调用）
    patch_coredns "$KCTX_SHOP" "corp.local:53 {
    hosts {
        ${SHOP_GW_IP} auth.${COMPANY_DOMAIN} idp.${COMPANY_DOMAIN}
    }
}"
    # corp 集群：internal.bookstore.corp.local → edge（注册钩子 → webhook）
    patch_coredns "$KCTX_CORP" "${BUSINESS_DOMAIN}:53 {
    hosts {
        ${CORP_GW_IP} internal.${BUSINESS_DOMAIN}
    }
}"
    ensure_edge_firewall
    start_edge

    info "=== Step 6: 等待 Pod 就绪 ==="
    # corp 身份面
    kc wait --for=condition=ready pod -l app=postgres-kratos -n iam --timeout=60s
    kc wait --for=condition=ready pod -l app=postgres-hydra -n iam --timeout=60s
    kc wait --for=condition=ready pod -l app=kratos -n iam --timeout=180s
    kc wait --for=condition=ready pod -l app=hydra -n iam --timeout=180s
    kc wait --for=condition=ready pod -l app=hydra-login-consent -n iam --timeout=60s
    kc wait --for=condition=ready pod -l app=mock-idp -n iam --timeout=60s
    kc wait --for=condition=ready pod -l app=portal -n iam --timeout=60s
    kc wait --for=condition=Programmed gateway/iam-gateway -n iam --timeout=120s
    # shop 业务群
    ks wait --for=condition=ready pod -l app=postgres-book -n bookstore --timeout=60s
    ks wait --for=condition=ready pod -l app=postgres-order -n bookstore --timeout=60s
    ks wait --for=condition=ready pod -l app=postgres-keto -n bookstore --timeout=60s
    ks wait --for=condition=ready pod -l app=redis -n bookstore --timeout=60s
    ks wait --for=condition=ready pod -l app=rabbitmq -n bookstore --timeout=120s
    ks wait --for=condition=ready pod -l app=book-service -n bookstore --timeout=120s
    ks wait --for=condition=ready pod -l app=order-service -n bookstore --timeout=120s
    ks wait --for=condition=ready pod -l app=admin-service -n bookstore --timeout=120s
    ks wait --for=condition=ready pod -l app=keto -n bookstore --timeout=180s
    ks wait --for=condition=ready pod -l app=oathkeeper -n bookstore --timeout=120s
    ks wait --for=condition=ready pod -l app=session-cache -n bookstore --timeout=60s
    ks wait --for=condition=ready pod -l app=webhook -n bookstore --timeout=60s
    ks wait --for=condition=ready pod -l app=portal -n bookstore --timeout=60s
    ks wait --for=condition=Programmed gateway/bookstore-gateway -n bookstore --timeout=120s

    info "=== Step 6b: 导入 OAuth2 Client (幂等) ==="
    # 4445 管理 API 不出网关——port-forward 临时打通，查缺补漏后导入。
    # clients.json 写死稳定 client_id：hydra import 是纯 create，有稳定 id
    # 才能"缺则建、有则跳"，不产生重复 client（Day 24 实测口径）。
    kc -n iam port-forward svc/hydra 4445:4445 >/dev/null 2>&1 &
    PF_PID=$!
    sleep 2
    CLI_ID=$(curl -sf http://localhost:4445/admin/clients 2>/dev/null | \
      jq -r '.[] | select(.client_id=="bookstore-cli-client") | .client_id' 2>/dev/null || true)
    if [ -n "$CLI_ID" ] && [ "$CLI_ID" != "null" ]; then
      info "OAuth2 Client 已存在，跳过导入 ($CLI_ID)"
    else
      info "导入 clients.json（web + desktop + cli，稳定 client_id）..."
      kc -n iam exec deploy/hydra -- \
        hydra import client /etc/config/hydra/clients.json \
        --endpoint http://127.0.0.1:4445 --format json
    fi
    kill "$PF_PID" 2>/dev/null || true
    wait "$PF_PID" 2>/dev/null || true

    info "=== Step 6c: 注册 ztunnel mTLS (Day 27 服务身份信任前提, 幂等) ==="
    # 信封自证已拆（docs/day27），服务身份由 ztunnel mTLS 承接——
    # 不注册则 4g 断言失败。命名空间级注册，reconciler 向存量 Pod 注入规则。
    register_mtls_namespaces

    info "=== 部署完成 ==="
    info "corp 集群 (身份面):"
    kc get all -n iam | head -30
    echo ""
    info "shop 集群 (业务群):"
    ks get all -n bookstore | head -40
    echo ""
    ks get gateway,httproute -n bookstore
    kc get gateway,httproute -n iam
    echo ""
    info "入口测试: curl -H 'Host: order.${BUSINESS_DOMAIN}' http://localhost/health"
    info "全部测试: bash scripts/k8s-deploy.sh test"
    ;;

  status)
    info "=== corp 集群 (k3d-corp, 身份面) ==="
    kc get nodes 2>/dev/null || warn "k3d-corp 不存在"
    echo ""
    helm list -n iam --kube-context "$KCTX_CORP" 2>/dev/null || true
    kc get all -n iam 2>/dev/null || true
    echo ""
    info "=== shop 集群 (k3d-shop, 业务群) ==="
    ks get nodes 2>/dev/null || warn "k3d-shop 不存在"
    echo ""
    helm list -n bookstore --kube-context "$KCTX_SHOP" 2>/dev/null || true
    helm list -n monitoring --kube-context "$KCTX_SHOP" 2>/dev/null || true
    ks get all -n bookstore 2>/dev/null || true
    echo ""
    info "=== edge ==="
    docker ps --filter name=day25-edge --format '{{.Names}} {{.Status}} {{.Ports}}' || true
    ;;

  lint)
    # 渲染体检：不碰集群，改 values/chart 后先过这关
    helm lint charts/iam
    ICOUNT=$(helm template iam charts/iam -n iam | grep -c '^kind:')
    info "iam 渲染通过：$ICOUNT 个资源"
    helm lint charts/bookstore
    COUNT=$(helm template bookstore charts/bookstore -n bookstore | grep -c '^kind:')
    info "bookstore 渲染通过：$COUNT 个资源"
    helm lint charts/monitoring
    MCOUNT=$(helm template monitoring charts/monitoring -n monitoring | grep -c '^kind:')
    info "monitoring 渲染通过：$MCOUNT 个资源"
    ;;

  logs)
    POD=${2:-book-service}
    # 按组件归属选集群/命名空间（Day 25 双集群）
    case $POD in
      cilium|cilium-operator|hubble-relay|hubble-ui)
        CTX=$KCTX_SHOP; NS=kube-system
        case $POD in
          cilium)          LBL="k8s-app=cilium" ;;
          cilium-operator) LBL="name=cilium-operator" ;;
          hubble-relay)    LBL="k8s-app=hubble-relay" ;;
          hubble-ui)       LBL="k8s-app=hubble-ui" ;;
        esac ;;
      otelcol|opentelemetry-collector) CTX=$KCTX_SHOP; NS=monitoring; LBL="app=opentelemetry-collector" ;;
      prometheus|tempo|loki|grafana)   CTX=$KCTX_SHOP; NS=monitoring; LBL="app=$POD" ;;
      kratos|hydra|hydra-login-consent|mock-idp)
        CTX=$KCTX_CORP; NS=iam; LBL="app=$POD" ;;
      portal-iam|iam-portal)
        CTX=$KCTX_CORP; NS=iam; LBL="app=portal" ;;
      *)               CTX=$KCTX_SHOP; NS=bookstore; LBL="app=$POD" ;;
    esac
    kubectl --context "$CTX" logs -n "$NS" -l "$LBL" --tail=50 -f
    ;;

  test)
    info "=== 0. Helm release 检查 (两集群) ==="
    helm status iam -n iam --kube-context "$KCTX_CORP" >/dev/null 2>&1 || \
      error "Helm release 'iam' 不存在——先跑 bash scripts/k8s-deploy.sh deploy"
    helm status bookstore -n bookstore --kube-context "$KCTX_SHOP" >/dev/null 2>&1 || \
      error "Helm release 'bookstore' 不存在——先跑 bash scripts/k8s-deploy.sh deploy"
    IREL=$(helm list -n iam --kube-context "$KCTX_CORP" -f '^iam$' -o json | grep -o '"status":"[^"]*"' | head -1)
    BREL=$(helm list -n bookstore --kube-context "$KCTX_SHOP" -f '^bookstore$' -o json | grep -o '"status":"[^"]*"' | head -1)
    info "release: iam ${IREL}"
    info "release: bookstore ${BREL}"
    echo "$IREL" | grep -q deployed || error "iam release 状态不是 deployed"
    echo "$BREL" | grep -q deployed || error "bookstore release 状态不是 deployed"

    info "=== 1. Gateway 入口测试 (edge: localhost:80) ==="
    for h in "order.${BUSINESS_DOMAIN}" "admin.${BUSINESS_DOMAIN}"; do
      info "Host: $h /health:"
      curl -sf -H "Host: $h" http://localhost/health
      echo ""
    done

    # 认证冒烟：/health 走 noop 规则；受保护路由必须 401。
    info "=== 1b. 认证冒烟 (网关 → Oathkeeper 反代) ==="
    CODE=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: order.${BUSINESS_DOMAIN}" http://localhost/api/v1/orders)
    [ "$CODE" = "401" ] || error "无凭证 GET /api/v1/orders 预期 401（Oathkeeper 拒绝），实际 $CODE"
    info "无凭证 /api/v1/orders → 401 OK"
    CODE=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: order.${BUSINESS_DOMAIN}" http://localhost/api/v1/reviews/book/1)
    [ "$CODE" = "200" ] || error "公开路由 GET /api/v1/reviews/book/1 预期 200（noop 规则），实际 $CODE"
    info "公开 /api/v1/reviews/book/1 → 200 OK"

    info "=== 1c. 三门户冒烟 (Day 25: 两集群三页 + Kratos 反代 + return_to 白名单) ==="
    # 门户页：Exact `/` 落 portal（order/admin 在 shop，auth 在 corp，edge 按域分流）
    for h in "order.${BUSINESS_DOMAIN}" "admin.${BUSINESS_DOMAIN}" "auth.${COMPANY_DOMAIN}"; do
      CODE=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: $h" http://localhost/)
      [ "$CODE" = "200" ] || error "门户 $h/ 预期 200，实际 $CODE"
      info "门户 $h/ → 200 ✓"
    done
    # 网关→Kratos 反代（corp 集群）：flow 发起
    FLOW_JSON=$(curl -s -H "Host: auth.${COMPANY_DOMAIN}" -H "Accept: application/json" \
      http://localhost/self-service/login/browser)
    echo "$FLOW_JSON" | grep -q '"id"' || \
      error "auth 域 Kratos 反代不通或 flow 发起失败: $FLOW_JSON"
    info "auth 域 /self-service/login/browser → flow JSON ✓"
    # return_to 白名单：白名单外的回跳地址在发起 flow 时就被 Kratos 拒掉
    CODE=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: auth.${COMPANY_DOMAIN}" \
      -H "Accept: application/json" \
      "http://localhost/self-service/login/browser?return_to=http://evil.example/")
    [ "$CODE" = "400" ] || error "白名单外 return_to 预期 400，实际 $CODE（allowed_return_urls 失效？）"
    info "白名单外 return_to → 400 ✓（开放重定向防线在服务端）"

    info "=== 1d. OAuth2 冒烟 (discovery + PKCE 授权码流 + token) ==="
    # --resolve 把域名钉到 edge（宿主 :80），绝对重定向 URL 由此直接可跟随
    R=(--resolve "auth.${COMPANY_DOMAIN}:80:127.0.0.1" \
       --resolve "order.${BUSINESS_DOMAIN}:80:127.0.0.1" \
       --resolve "admin.${BUSINESS_DOMAIN}:80:127.0.0.1")
    # ① OIDC Discovery：issuer 必须是 auth 域（URLS_SELF_ISSUER env 覆盖生效的判据）
    DISC=$(curl -s "${R[@]}" "http://auth.${COMPANY_DOMAIN}/.well-known/openid-configuration")
    echo "$DISC" | grep -q "\"issuer\":\"http://auth.${COMPANY_DOMAIN}\"" || \
      error "discovery issuer 不是 auth 域（URLS_SELF_ISSUER 没生效？）: $(echo "$DISC" | head -c 200)"
    info "OIDC discovery → issuer=http://auth.${COMPANY_DOMAIN} ✓"
    # ② 桌面 client（4445 不出网关，port-forward 查一次）
    kc -n iam port-forward svc/hydra 4445:4445 >/dev/null 2>&1 &
    PF2=$!
    sleep 2
    CLIENT_ID=$(curl -sf http://localhost:4445/admin/clients | \
      jq -r '.[] | select(.client_name=="bookstore-desktop-client") | .client_id')
    kill "$PF2" 2>/dev/null || true; wait "$PF2" 2>/dev/null || true
    [ -n "$CLIENT_ID" ] && [ "$CLIENT_ID" != "null" ] || error "desktop client 不存在（Step 6b 导入失败？）"
    REDIR="http://127.0.0.1:8082/callback"
    REDIR_ENC=$(python3 -c 'import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1],safe=""))' "$REDIR")
    # state 必须 ≥8 字符（hydra 熵强度校验）
    AUTH_URL="http://auth.${COMPANY_DOMAIN}/oauth2/auth?client_id=${CLIENT_ID}&redirect_uri=${REDIR_ENC}&scope=openid+offline+email+profile&state=day25-flow-state&response_type=code&code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM&code_challenge_method=S256"
    # ③ 无会话：/oauth2/auth → 302 到 urls.login
    LOC=$(curl -s "${R[@]}" -o /dev/null -w '%{redirect_url}' "$AUTH_URL")
    echo "$LOC" | grep -q "auth.${COMPANY_DOMAIN}/oauth2-ui/login?login_challenge=" || \
      error "Hydra 未重定向到 auth 域登录桥（URLS_LOGIN 覆盖失效？）: $LOC"
    info "无会话 /oauth2/auth → 桥 /oauth2-ui/login?login_challenge ✓"
    # ④ 桥查不到会话 → 挑战存 cookie，送去 auth 统一登录页
    CHALLENGE=$(echo "$LOC" | sed 's/.*login_challenge=\([^&]*\).*/\1/')
    HOP=$(curl -s "${R[@]}" -D - -o /dev/null "http://auth.${COMPANY_DOMAIN}/oauth2-ui/login?login_challenge=$CHALLENGE")
    echo "$HOP" | grep -qi "set-cookie: hydra_login_challenge=" || \
      error "桥未下发 hydra_login_challenge cookie"
    LOC2=$(echo "$HOP" | tr -d '\r' | awk 'tolower($1)=="location:"{print $2; exit}')
    echo "$LOC2" | grep -q "auth.${COMPANY_DOMAIN}/?return_to=.*oauth2-ui" || \
      error "桥未把用户送去 auth 登录页（return_to 参数不对）: $LOC2"
    echo "$LOC2" | grep -q "auto=1" || error "回跳缺 auto=1（免点登录失效）: $LOC2"
    info "无会话 → cookie 挑战 + auth 登录页回跳 ✓"
    # ⑤ 注册拿会话（session hook 注册即登录；唯一邮箱防重跑冲突）
    #    这一步同时验证跨集群注册钩子：kratos(corp) → internal...webhook(shop)
    JAR=$(mktemp)
    TS=$(date +%s)
    RF=$(curl -s "${R[@]}" -c "$JAR" -H "Accept: application/json" \
      "http://auth.${COMPANY_DOMAIN}/self-service/registration/browser" | jq -r '.id')
    CSRF=$(curl -s "${R[@]}" -c "$JAR" -b "$JAR" -H "Accept: application/json" \
      "http://auth.${COMPANY_DOMAIN}/self-service/registration/flows?id=$RF" | \
      jq -r '[.ui.nodes[] | select(.attributes.name=="csrf_token") | .attributes.value][0]')
    CODE=$(curl -s "${R[@]}" -c "$JAR" -b "$JAR" -o /dev/null -w '%{http_code}' \
      -X POST "http://auth.${COMPANY_DOMAIN}/self-service/registration?flow=$RF" \
      -H "Content-Type: application/json" -H "Accept: application/json" \
      -H "Origin: http://auth.${COMPANY_DOMAIN}" \
      -d "{\"method\":\"password\",\"traits\":{\"email\":\"day25-$TS@example.com\",\"username\":\"day25-$TS\"},\"password\":\"password-123\",\"csrf_token\":\"$CSRF\"}")
    [ "$CODE" = "200" ] || error "注册失败（拿不到会话；跨集群注册钩子不通也会在这里暴露）: $CODE"
    info "注册拿会话 → 200 ✓（含 corp→shop 跨集群注册钩子）"
    # ⑥ 有会话全链：auth → 桥(accept) → hydra → consent → code
    L1=$(curl -s "${R[@]}" -b "$JAR" -c "$JAR" -o /dev/null -w '%{redirect_url}' "$AUTH_URL")
    echo "$L1" | grep -q "oauth2-ui/login?login_challenge=" || error "有会话仍去登录桥？（应直接走 accept）: $L1"
    L2=$(curl -s "${R[@]}" -b "$JAR" -c "$JAR" -o /dev/null -w '%{redirect_url}' "$L1")
    echo "$L2" | grep -q "oauth2/auth" || error "accept login 后未回 hydra: $L2"
    L3=$(curl -s "${R[@]}" -b "$JAR" -c "$JAR" -o /dev/null -w '%{redirect_url}' "$L2")
    echo "$L3" | grep -q "oauth2-ui/consent?consent_challenge=" || error "未到 consent 桥: $L3"
    L4=$(curl -s "${R[@]}" -b "$JAR" -c "$JAR" -o /dev/null -w '%{redirect_url}' "$L3")
    L5=$(curl -s "${R[@]}" -b "$JAR" -c "$JAR" -o /dev/null -w '%{redirect_url}' "$L4")
    echo "$L5" | grep -q "^${REDIR}?code=" || error "最终未回 redirect_uri 带 code: $L5"
    echo "$L5" | grep -q "state=day25" || error "state 参数丢失: $L5"
    CODE_VAL=$(echo "$L5" | sed 's/.*[?&]code=\([^&]*\).*/\1/')
    info "PKCE 授权码流五跳 → code ✓"
    # ⑦ code 换 token（public client：只带 client_id，无 secret）
    TOKENS=$(curl -s "${R[@]}" -X POST "http://auth.${COMPANY_DOMAIN}/oauth2/token" \
      -H "Content-Type: application/x-www-form-urlencoded" \
      -d "grant_type=authorization_code&code=${CODE_VAL}&redirect_uri=$(python3 -c 'import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1],safe=""))' "$REDIR")&code_verifier=dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk&client_id=${CLIENT_ID}")
    echo "$TOKENS" | jq -e '.access_token and .refresh_token and .id_token' >/dev/null || \
      error "token 交换失败: $TOKENS"
    AT=$(echo "$TOKENS" | jq -r '.access_token')
    RT=$(echo "$TOKENS" | jq -r '.refresh_token')
    info "code → access_token + refresh_token + id_token ✓"
    # ⑦b AT 必须是 JWT——strategies.access_token=jwt 的判据。发不透明票
    # （ory_ac_ 前缀两段）时桌面/CLI 的 Bearer 过不了 oathkeeper 的 jwt
    # 认证器，打业务 API 必 401（day11 文档键名写错的坑就是这么暴露的）
    AT_SEGS=$(echo "$AT" | awk -F. '{print NF}')
    [ "$AT_SEGS" = "3" ] || error "access_token 非 JWT（segments=$AT_SEGS）——STRATEGIES_ACCESS_TOKEN 没生效？"
    AT_ALG=$(echo "$AT" | cut -d. -f1 | python3 -c 'import sys,base64,json; print(json.loads(base64.urlsafe_b64decode(sys.stdin.read().strip()+"==="))["alg"])' 2>/dev/null || echo "decode-failed")
    case "$AT_ALG" in RS256|PS256) ;; *) error "AT header alg 非 RSA：$AT_ALG" ;; esac
    info "access_token 为 JWT（alg=$AT_ALG）✓"
    # ⑧ refresh 静默续期（hydra v26 轮换语义：旧 AT 随之吊销，后续用 NEW_AT）
    NEW_AT=$(curl -s "${R[@]}" -X POST "http://auth.${COMPANY_DOMAIN}/oauth2/token" \
      -H "Content-Type: application/x-www-form-urlencoded" \
      -d "grant_type=refresh_token&refresh_token=${RT}&client_id=${CLIENT_ID}" | jq -r '.access_token // empty')
    [ -n "$NEW_AT" ] || error "refresh_token 换新 access_token 失败"
    info "refresh_token → 新 access_token ✓"
    # ⑨ userinfo：Bearer 打公共端点
    CODE=$(curl -s "${R[@]}" -o /dev/null -w '%{http_code}' \
      -H "Authorization: Bearer $NEW_AT" "http://auth.${COMPANY_DOMAIN}/userinfo")
    [ "$CODE" = "200" ] || error "userinfo 带 Bearer 预期 200，实际 $CODE"
    info "userinfo Bearer（refresh 后的新 AT）→ 200 ✓"
    # ⑨b Day 26 桌面通道：hydra AT 打业务 API——jwt 认证器本地验签 →
    # sub=identity ID → keto Order:viewers（注册钩子已入 Group:users）→ 200。
    # 这条通道在 Day 24 文档里声称存在、实际从未通也从未测（暗伤销账）
    CODE=$(curl -s "${R[@]}" -o /dev/null -w '%{http_code}' \
      -H "Authorization: Bearer $NEW_AT" "http://order.${BUSINESS_DOMAIN}/api/v1/orders")
    [ "$CODE" = "200" ] || error "桌面 AT 打 /api/v1/orders 预期 200，实际 $CODE（oathkeeper jwt 认证器没接上？）"
    info "桌面 AT Bearer → /api/v1/orders → 200 ✓（hydra JWT 本地验签通道）"
    # 反向①：非管理员打管理 API——认证过、授权拒（证明 keto 判的 subject 对）
    CODE=$(curl -s "${R[@]}" -o /dev/null -w '%{http_code}' -X PUT \
      -H "Authorization: Bearer $NEW_AT" -H "Content-Type: application/json" \
      -d '{"status":"shipped"}' "http://admin.${BUSINESS_DOMAIN}/api/v1/admin/orders/1/status")
    [ "$CODE" = "403" ] || error "桌面 AT 打管理 API 预期 403（非管理员），实际 $CODE"
    info "桌面 AT → 管理 API 403（keto managers 拒）✓"
    # 反向②：垃圾 Bearer 必须 401——jwt 拒不了的非 JWT 串 fallthrough 到
    # bearer_token 打 whoami 同样 401，两级都不许放行
    CODE=$(curl -s "${R[@]}" -o /dev/null -w '%{http_code}' \
      -H "Authorization: Bearer not-a-junk-token" "http://order.${BUSINESS_DOMAIN}/api/v1/orders")
    [ "$CODE" = "401" ] || error "垃圾 Bearer 预期 401，实际 $CODE"
    info "垃圾 Bearer → 401 ✓"
    # ⑩ RP-initiated logout：三跳 + 会话吊销判据（accept 系只收 PUT）
    IDT=$(echo "$TOKENS" | jq -r '.id_token')
    [ -n "$IDT" ] && [ "$IDT" != "null" ] || error "⑩: 拿不到 id_token（id_token_hint 无从谈起）"
    POST_ENC=$(python3 -c 'import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1],safe=""))' "http://127.0.0.1:8082/")
    L6=$(curl -s "${R[@]}" -b "$JAR" -c "$JAR" -o /dev/null -w '%{redirect_url}' \
      "http://auth.${COMPANY_DOMAIN}/oauth2/sessions/logout?id_token_hint=${IDT}&post_logout_redirect_uri=${POST_ENC}&state=day25-logout-state")
    echo "$L6" | grep -q "oauth2-ui/logout?logout_challenge=" || \
      error "⑩: hydra 未重定向到 logout 桥（URLS_LOGOUT 覆盖失效？）: $L6"
    L7=$(curl -s "${R[@]}" -b "$JAR" -c "$JAR" -o /dev/null -w '%{redirect_url}' "$L6")
    echo "$L7" | grep -q "oauth2/sessions/logout?logout_verifier=" || \
      error "⑩: 桥 accept 后未回 hydra verifier（PUT 没生效？）: $L7"
    L8=$(curl -s "${R[@]}" -b "$JAR" -c "$JAR" -o /dev/null -w '%{redirect_url}' "$L7")
    echo "$L8" | grep -q "^http://127.0.0.1:8082/?state=day25-logout-state" || \
      error "⑩: 未落 post_logout_redirect_uri（state 丢了？）: $L8"
    A1=$(curl -s "${R[@]}" -b "$JAR" -c "$JAR" -o /dev/null -w '%{redirect_url}' "$AUTH_URL")
    echo "$A1" | grep -q "oauth2-ui/login?login_challenge=" || \
      error "⑩: 登出后 hydra 会话仍有效（未真正吊销）: $A1"
    info "RP-initiated logout 三跳 + 会话吊销 ✓"
    rm -f "$JAR"

    info "=== 1e. 三方登录冒烟 (Mock IdP → Kratos OIDC → 门户/桌面) ==="
    R+=(--resolve "idp.${COMPANY_DOMAIN}:80:127.0.0.1")
    # ① mock-idp discovery：issuer 必须是集群内地址（浏览器从不访问它）
    MDISC=$(curl -s "${R[@]}" "http://idp.${COMPANY_DOMAIN}/.well-known/openid-configuration")
    echo "$MDISC" | grep -q '"issuer":"http://mock-idp:8080"' || \
      error "mock-idp discovery issuer 不对（ISSUER env 没生效？）: $(echo "$MDISC" | head -c 200)"
    echo "$MDISC" | grep -q "authorization_endpoint\":\"http://idp.${COMPANY_DOMAIN}" || \
      error "discovery 的 authorization_endpoint 不是 idp 域（PUBLIC_BASE_URL 没生效？）"
    info "mock-idp discovery → issuer=集群内 + authorize=idp 域 ✓"
    # ② 门户链：起 flow → POST provider（provider 必须作为表单字段 POST，303 到 IdP）
    JAR2=$(mktemp)
    TS2=$(date +%s)
    RF=$(curl -s "${R[@]}" -c "$JAR2" -b "$JAR2" -H "Accept: application/json" \
      "http://auth.${COMPANY_DOMAIN}/self-service/login/browser?return_to=http://order.${BUSINESS_DOMAIN}/" | jq -r '.id')
    [ -n "$RF" ] && [ "$RF" != "null" ] || error "1e: login flow 发起失败"
    CSRF2=$(curl -s "${R[@]}" -c "$JAR2" -b "$JAR2" -H "Accept: application/json" \
      "http://auth.${COMPANY_DOMAIN}/self-service/login/flows?id=$RF" | \
      jq -r '[.ui.nodes[] | select(.attributes.name=="csrf_token") | .attributes.value][0]')
    AUTHZ=$(curl -s "${R[@]}" -c "$JAR2" -b "$JAR2" -o /dev/null -w '%{redirect_url}' \
      -H "Content-Type: application/x-www-form-urlencoded" \
      --data-urlencode "provider=mock" --data-urlencode "csrf_token=$CSRF2" \
      "http://auth.${COMPANY_DOMAIN}/self-service/login?flow=$RF")
    echo "$AUTHZ" | grep -q "idp.${COMPANY_DOMAIN}/oauth2/authorize" || \
      error "provider=mock 未跳到 mock-idp authorize: $AUTHZ"
    # ③ 无 IdP 会话 → 200 登录表单（tx 在 hidden 字段里）
    FORM=$(curl -s "${R[@]}" -c "$JAR2" -b "$JAR2" "$AUTHZ")
    TX=$(echo "$FORM" | sed -n 's/.*name="tx" value="\([^"]*\)".*/\1/p')
    [ -n "$TX" ] || error "mock-idp 登录表单没渲染（tx hidden 缺失）: $(echo "$FORM" | head -c 200)"
    # ④ 提交表单，-L 跟完整 302 链：idp 发码 → Kratos callback（服务端换 token）→ 回 order 门户
    FINAL=$(curl -s "${R[@]}" -c "$JAR2" -b "$JAR2" -L -o /dev/null -w '%{http_code} %{url_effective}' \
      -d "tx=$TX&email=day25-oidc-$TS2@example.com&name=OIDC+User" \
      "http://idp.${COMPANY_DOMAIN}/oauth2/login")
    echo "$FINAL" | grep -q "order.${BUSINESS_DOMAIN}" || \
      error "OIDC 链未回跳 order 门户: $FINAL"
    # ⑤ whoami：session 是 auth 域下发的 Domain=${COMPANY_DOMAIN} cookie
    WHO=$(curl -s "${R[@]}" -c "$JAR2" -b "$JAR2" -H "Accept: application/json" \
      "http://auth.${COMPANY_DOMAIN}/sessions/whoami")
    echo "$WHO" | jq -e '.active == true' >/dev/null || error "OIDC 后 whoami 非 active: $WHO"
    echo "$WHO" | jq -r '.identity.traits.email' | grep -q "day25-oidc-$TS2@example.com" || \
      error "traits.email 不是表单提交的邮箱（oidc.mock.jsonnet mapper 没生效？）: $WHO"
    info "Mock IdP 登录 → session + traits.email ✓"
    # ⑥ OIDC 新身份必须写进 Keto Group:users（registration.after.oidc 钩子，跨集群）
    OID=$(echo "$WHO" | jq -r '.identity.id')
    ks -n bookstore port-forward svc/keto 4466:4466 >/dev/null 2>&1 &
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
    info "OIDC 新身份 Group:users ✓（registration.after.oidc 钩子，跨集群）"
    rm -f "$JAR2"
    # ⑦ 桌面变体：挑战 cookie + provider=mock 登录，return_to=桥 /login
    JAR3=$(mktemp)
    HOP=$(curl -s "${R[@]}" -c "$JAR3" -o /dev/null -w '%{redirect_url}' "$AUTH_URL")
    echo "$HOP" | grep -q "oauth2-ui/login?login_challenge=" || \
      error "1e: hydra 未重定向到登录桥: $HOP"
    HOP2=$(curl -s "${R[@]}" -c "$JAR3" -b "$JAR3" -D - -o /dev/null "$HOP")
    echo "$HOP2" | tr -d '\r' | grep -qi '^set-cookie: hydra_login_challenge=' || \
      error "1e: 桥未下发挑战 cookie"
    CHALLENGE=$(echo "$HOP" | sed 's/.*login_challenge=\([^&]*\).*/\1/')
    RF3=$(curl -s "${R[@]}" -c "$JAR3" -b "$JAR3" -H "Accept: application/json" \
      "http://auth.${COMPANY_DOMAIN}/self-service/login/browser?return_to=http://auth.${COMPANY_DOMAIN}/oauth2-ui/login" | jq -r '.id')
    [ -n "$RF3" ] && [ "$RF3" != "null" ] || error "1e: 桌面变体 flow 发起失败"
    CSRF3=$(curl -s "${R[@]}" -c "$JAR3" -b "$JAR3" -H "Accept: application/json" \
      "http://auth.${COMPANY_DOMAIN}/self-service/login/flows?id=$RF3" | \
      jq -r '[.ui.nodes[] | select(.attributes.name=="csrf_token") | .attributes.value][0]')
    AUTHZ3=$(curl -s "${R[@]}" -c "$JAR3" -b "$JAR3" -o /dev/null -w '%{redirect_url}' \
      -H "Content-Type: application/x-www-form-urlencoded" \
      --data-urlencode "provider=mock" --data-urlencode "csrf_token=$CSRF3" \
      "http://auth.${COMPANY_DOMAIN}/self-service/login?flow=$RF3")
    echo "$AUTHZ3" | grep -q "idp.${COMPANY_DOMAIN}/oauth2/authorize" || \
      error "1e: 桌面变体未跳 mock-idp: $AUTHZ3"
    FORM3=$(curl -s "${R[@]}" -c "$JAR3" -b "$JAR3" "$AUTHZ3")
    TX3=$(echo "$FORM3" | sed -n 's/.*name="tx" value="\([^"]*\)".*/\1/p')
    [ -n "$TX3" ] || error "1e: 桌面变体表单 tx 缺失"
    # ⑧ 提交 → 302 链逐跳手动走（终点 127.0.0.1 客户端没起，-L 会在最后一跳报连接拒绝）
    LOC=$(curl -s "${R[@]}" -c "$JAR3" -b "$JAR3" -o /dev/null -w '%{redirect_url}' \
      -d "tx=$TX3&email=day25-desktop-$TS2@example.com&name=Desktop+User" \
      "http://idp.${COMPANY_DOMAIN}/oauth2/login")
    echo "$LOC" | grep -q "self-service/methods/oidc/callback/mock" || \
      error "1e: mock-idp 未回跳 Kratos callback: $LOC"
    LOC=$(curl -s "${R[@]}" -c "$JAR3" -b "$JAR3" -o /dev/null -w '%{redirect_url}' "$LOC")
    echo "$LOC" | grep -q "oauth2-ui/login" || \
      error "1e: callback 未回桥 /login（return_to 生效？）: $LOC"
    LOC=$(curl -s "${R[@]}" -c "$JAR3" -b "$JAR3" -o /dev/null -w '%{redirect_url}' "$LOC")
    echo "$LOC" | grep -q "oauth2/auth" || error "1e: accept 后未回 hydra: $LOC"
    LOC=$(curl -s "${R[@]}" -c "$JAR3" -b "$JAR3" -o /dev/null -w '%{redirect_url}' "$LOC")
    echo "$LOC" | grep -q "oauth2-ui/consent?consent_challenge=" || error "1e: 未到 consent 桥: $LOC"
    LOC=$(curl -s "${R[@]}" -c "$JAR3" -b "$JAR3" -o /dev/null -w '%{redirect_url}' "$LOC")
    LOC=$(curl -s "${R[@]}" -c "$JAR3" -b "$JAR3" -o /dev/null -w '%{redirect_url}' "$LOC")
    echo "$LOC" | grep -q "^${REDIR}?code=" || error "1e: 最终未回桌面 redirect_uri 带 code: $LOC"
    CODE_E=$(echo "$LOC" | sed 's/.*[?&]code=\([^&]*\).*/\1/')
    # ⑨ code 换 token（复用 1d 的 PKCE verifier 与 client_id）
    TOKENS_E=$(curl -s "${R[@]}" -X POST "http://auth.${COMPANY_DOMAIN}/oauth2/token" \
      -H "Content-Type: application/x-www-form-urlencoded" \
      -d "grant_type=authorization_code&code=${CODE_E}&redirect_uri=$(python3 -c 'import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1],safe=""))' "$REDIR")&code_verifier=dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk&client_id=${CLIENT_ID}")
    echo "$TOKENS_E" | jq -e '.access_token and .id_token' >/dev/null || \
      error "1e: 桌面三方登录 code 换 token 失败: $TOKENS_E"
    info "桌面变体：挑战 cookie → Mock IdP 登录 → 桥 accept → code → token ✓"
    rm -f "$JAR3"

    info "=== 1f. Device Flow 冒烟 (RFC 8628: CLI client → 确认页 → 复用 → token) ==="
    echo "$DISC" | grep -q 'urn:ietf:params:oauth:grant-type:device_code' || \
      error "1f: discovery 未宣告 device_code grant"
    DISC_DEVICE=$(echo "$DISC" | jq -r '.device_authorization_endpoint // empty')
    [ -n "$DISC_DEVICE" ] || error "1f: discovery 缺 device_authorization_endpoint"
    info "discovery 宣告 device flow ✓ ($DISC_DEVICE)"
    JAR4=$(mktemp)
    TS4=$(date +%s)
    RF4=$(curl -s "${R[@]}" -c "$JAR4" -H "Accept: application/json" \
      "http://auth.${COMPANY_DOMAIN}/self-service/registration/browser" | jq -r '.id')
    CSRF4=$(curl -s "${R[@]}" -c "$JAR4" -b "$JAR4" -H "Accept: application/json" \
      "http://auth.${COMPANY_DOMAIN}/self-service/registration/flows?id=$RF4" | \
      jq -r '[.ui.nodes[] | select(.attributes.name=="csrf_token") | .attributes.value][0]')
    CODE4=$(curl -s "${R[@]}" -c "$JAR4" -b "$JAR4" -o /dev/null -w '%{http_code}' \
      -X POST "http://auth.${COMPANY_DOMAIN}/self-service/registration?flow=$RF4" \
      -H "Content-Type: application/json" -H "Accept: application/json" \
      -H "Origin: http://auth.${COMPANY_DOMAIN}" \
      -d "{\"method\":\"password\",\"traits\":{\"email\":\"day25-device-$TS4@example.com\",\"username\":\"day25-device-$TS4\"},\"password\":\"password-123\",\"csrf_token\":\"$CSRF4\"}")
    [ "$CODE4" = "200" ] || error "1f: 注册失败（拿不到会话）: $CODE4"
    # 设备侧申请（稳定 client_id）
    DEV_RESP=$(curl -s "${R[@]}" -X POST "http://auth.${COMPANY_DOMAIN}/oauth2/device/auth" \
      -d "client_id=bookstore-cli-client&scope=openid+offline+email+profile")
    DEV_CODE=$(echo "$DEV_RESP" | jq -r '.device_code // empty')
    USER_CODE=$(echo "$DEV_RESP" | jq -r '.user_code // empty')
    [ -n "$DEV_CODE" ] && [ -n "$USER_CODE" ] || error "1f: device/auth 失败: $DEV_RESP"
    # 用户还没批准 → 轮询必须 authorization_pending
    PEND=$(curl -s "${R[@]}" -X POST "http://auth.${COMPANY_DOMAIN}/oauth2/token" \
      -d "grant_type=urn:ietf:params:oauth:grant-type:device_code&device_code=$DEV_CODE&client_id=bookstore-cli-client")
    echo "$PEND" | jq -r '.error // empty' | grep -q authorization_pending || \
      error "1f: 批准前轮询未回 authorization_pending: $PEND"
    info "device/auth → user_code=$USER_CODE，批准前轮询 authorization_pending ✓"
    # 浏览器侧：verify → 桥确认页（urls.device.verification 的判据）
    VLOC=$(curl -s "${R[@]}" -c "$JAR4" -b "$JAR4" -o /dev/null -w '%{redirect_url}' \
      "http://auth.${COMPANY_DOMAIN}/oauth2/device/verify?user_code=$USER_CODE")
    echo "$VLOC" | grep -q "oauth2-ui/device?" || error "1f: verify 未 302 到桥确认页: $VLOC"
    VPAGE=$(curl -s "${R[@]}" -c "$JAR4" -b "$JAR4" "$VLOC")
    echo "$VPAGE" | grep -q "设备登录确认" || error "1f: 桥确认页渲染失败"
    VCHAL=$(python3 - "$VLOC" <<'EOF'
import sys, urllib.parse
print(urllib.parse.parse_qs(urllib.parse.urlparse(sys.argv[1]).query)['device_challenge'][0])
EOF
)
    # 批准 → admin accept → verifier；login/consent 桥复用
    L=$(curl -s "${R[@]}" -c "$JAR4" -b "$JAR4" -o /dev/null -w '%{redirect_url}' \
      --data-urlencode "device_challenge=$VCHAL" --data-urlencode "user_code=$USER_CODE" \
      --data-urlencode "action=approve" "http://auth.${COMPANY_DOMAIN}/oauth2-ui/device")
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
    TOK4=$(curl -s "${R[@]}" -X POST "http://auth.${COMPANY_DOMAIN}/oauth2/token" \
      -d "grant_type=urn:ietf:params:oauth:grant-type:device_code&device_code=$DEV_CODE&client_id=bookstore-cli-client")
    echo "$TOK4" | jq -e '.access_token and .refresh_token and .id_token' >/dev/null || \
      error "1f: device_code 换 token 失败: $TOK4"
    TOK4R=$(curl -s "${R[@]}" -X POST "http://auth.${COMPANY_DOMAIN}/oauth2/token" \
      -d "grant_type=refresh_token&refresh_token=$(echo "$TOK4" | jq -r .refresh_token)&client_id=bookstore-cli-client")
    echo "$TOK4R" | jq -e '.access_token and .refresh_token' >/dev/null || \
      error "1f: refresh 轮换失败: $TOK4R"
    info "device_code → AT+RT+IDT → refresh 轮换 ✓"
    # Day 26 CLI 通道：device flow 换的 AT 同样走 jwt 认证器打业务 API
    AT4=$(echo "$TOK4R" | jq -r '.access_token')
    CODE=$(curl -s "${R[@]}" -o /dev/null -w '%{http_code}' \
      -H "Authorization: Bearer $AT4" "http://order.${BUSINESS_DOMAIN}/api/v1/orders")
    [ "$CODE" = "200" ] || error "1f: CLI AT 打 /api/v1/orders 预期 200，实际 $CODE"
    info "CLI AT Bearer → /api/v1/orders → 200 ✓（device flow 同一 jwt 通道）"
    rm -f "$JAR4"

    info "=== 2. Pod 内健康检查（绕过网关，直连 Pod, shop 集群）==="
    for svc in book:9093 order:8080 admin:8084; do
      name="${svc%%:*}"; port="${svc##*:}"
      POD=$(ks get pod -n bookstore -l app=${name}-service -o jsonpath='{.items[0].metadata.name}')
      [ -n "$POD" ] || error "未找到 ${name}-service Pod"
      info "${name}-service (pod: $POD) /health:"
      ks exec -n bookstore "$POD" -- wget -qO- http://localhost:${port}/health
      echo ""
    done
    info "健康检查全部通过"

    info "=== 3. HPA 冒烟检查 ==="
    HPA_LINE=$(ks get hpa -n bookstore 2>/dev/null | grep order-service-hpa)
    echo "$HPA_LINE"
    if echo "$HPA_LINE" | grep -q "<unknown>"; then
      warn "HPA 指标未就绪（<unknown>），稍后重跑 test"
    elif echo "$HPA_LINE" | grep -qE "[0-9]+%"; then
      info "HPA 指标正常"
    else
      error "HPA 异常"
    fi

    info "=== 4. NetworkPolicy 冒烟检查（两集群分别断言）==="
    NP_COUNT=$(ks get netpol -n bookstore --no-headers 2>/dev/null | wc -l)
    CNP_COUNT=$(ks get ciliumnetworkpolicy -n bookstore --no-headers 2>/dev/null | wc -l)
    INP_COUNT=$(kc get netpol -n iam --no-headers 2>/dev/null | wc -l)
    ICNP_COUNT=$(kc get ciliumnetworkpolicy -n iam --no-headers 2>/dev/null | wc -l)
    info "shop/bookstore: NP=${NP_COUNT} CNP=${CNP_COUNT} | corp/iam: NP=${INP_COUNT} CNP=${ICNP_COUNT}"
    # Day 25 拆分基线（helm template 实测）：shop 23+6、corp 13+5。
    # 只降不升才查——新增策略是常态，凭空减少才是拆分漏搬。
    # Day 26: 23 → 25（session-cache 入站 + 出站各一条；只降不升才查）
    [ "$NP_COUNT" -ge 25 ] || error "shop NetworkPolicy 少于 25（拆分漏搬？ charts/bookstore/templates/network/）"
    [ "$CNP_COUNT" -ge 6 ] || error "shop CiliumNetworkPolicy 少于 6"
    [ "$INP_COUNT" -ge 13 ] || error "corp NetworkPolicy 少于 13（charts/iam/templates/network/）"
    [ "$ICNP_COUNT" -ge 5 ] || error "corp CiliumNetworkPolicy 少于 5"
    # 反向语义冒烟（同集群 NP 判决）：book 的 egress 白名单不含 order
    RC=0
    ks exec -n bookstore deploy/book-service -c book-service -- wget -T 4 -qO- \
      http://order-service:8080/health >/dev/null 2>&1 || RC=$?
    [ "$RC" -ne 0 ] || error "白名单外 book→order:8080 竟然通了（L3 矩阵失效）"
    info "反向冒烟: book→order 被拒 ✓（同集群 NP 判决实测）"
    info "NetworkPolicy 就绪（两集群计数 + 反向实测）"

    info "=== 4b. L7 授权冒烟 (CiliumNetworkPolicy rules.http) ==="
    CODE=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: order.${BUSINESS_DOMAIN}" http://localhost/api/v1/nonexistent)
    [ "$CODE" = "403" ] || error "段1 L7 拒绝失效：/api/v1/nonexistent 预期 403，实际 $CODE"
    info "段1 网关→oathkeeper: 白名单外路径 → 403 ✓"
    RC=0
    ks exec -n bookstore deploy/oathkeeper -c oathkeeper -- wget -S -O /dev/null \
      http://order-service:8080/api/v1/nonexistent 2>&1 | grep -q "403" || RC=$?
    [ "$RC" -eq 0 ] || error "段2 L7 拒绝失效：oathkeeper→order 垃圾路径预期 403"
    info "段2 oathkeeper→order: 白名单外路径 → 403 ✓"
    info "L7 授权就绪（方法/路径级判决，双向实测）"

    info "=== 4c. ztunnel mTLS 状态 (两集群) ==="
    for CTX in "$KCTX_CORP" "$KCTX_SHOP"; do
      if kubectl --context "$CTX" get cm -n kube-system cilium-config -o yaml 2>/dev/null | grep -q 'enable-ztunnel: "true"'; then
        kubectl --context "$CTX" -n kube-system rollout status ds/ztunnel-cilium --timeout=60s >/dev/null 2>&1 || \
          error "$CTX: ztunnel DaemonSet 未就绪"
        info "$CTX: ztunnel 就绪 ✓"
      else
        warn "$CTX: ztunnel 未启用"
      fi
    done
    if kc get ns iam -o jsonpath='{.metadata.labels.io\.cilium/mtls-enabled}' 2>/dev/null | grep -q true; then
      info "corp/iam 已注册 mTLS"
    else
      warn "corp/iam 未注册 mTLS（mtls-on 可注册；未注册=零影响）"
    fi
    if ks get ns bookstore -o jsonpath='{.metadata.labels.io\.cilium/mtls-enabled}' 2>/dev/null | grep -q true; then
      info "shop/bookstore 已注册 mTLS"
    else
      warn "shop/bookstore 未注册 mTLS"
    fi

    info "=== 4d. Egress 白名单冒烟 (shop 集群) ==="
    RC=0
    ks exec -n bookstore deploy/order-service -c order-service -- \
      wget -T 5 -qO- http://book-service:9093/health >/dev/null 2>&1 || RC=$?
    [ "$RC" -eq 0 ] || error "出站正向①失败：order→book:9093 不通（allow-order-egress / DNS）"
    info "正向①: order→book:9093 ✓"
    OT=$(ks exec -n bookstore deploy/order-service -c order-service -- \
      wget -T 5 -S -O /dev/null http://otelcol.monitoring:4318/ 2>&1 || true)
    echo "$OT" | grep -q "HTTP/" || \
      error "出站正向②失败：order→otelcol.monitoring:4318（$OT）"
    info "正向②: order→otelcol.monitoring:4318 ✓"
    ks exec -n bookstore deploy/order-service -c order-service -- \
      nslookup rabbitmq.bookstore.svc.cluster.local >/dev/null 2>&1 || \
      error "出站正向③失败：DNS 解析不通（allow-dns-egress → kube-dns:53）"
    info "正向③: DNS 解析 ✓"
    # 反向（egress 单侧判决）：book → grafana.monitoring（monitoring ns 无 NP）
    RC=0
    ks exec -n bookstore deploy/book-service -c book-service -- \
      wget -T 4 -qO- http://grafana.monitoring:3000/api/health >/dev/null 2>&1 || RC=$?
    [ "$RC" -ne 0 ] || error "出站白名单失效：book→grafana.monitoring 竟然通了（default-deny-egress 未生效）"
    info "反向: book→grafana.monitoring 被拒 ✓（egress 单侧判决）"
    info "Egress 白名单就绪（正向三链 + 反向单侧判决）"

    info "=== 4e. 跨集群边界冒烟 (Day 25: corp ↔ shop) ==="
    # 正向①：oathkeeper(shop) → auth.corp.local whoami
    # 链路 = CoreDNS hosts 解析 → corp serverlb:80 → corp 网关 → kratos。
    # 无 cookie 的 whoami 回 401/400，wget 视为失败——看 HTTP/ 状态行即可
    OUT=$(ks exec -n bookstore deploy/oathkeeper -c oathkeeper -- \
      wget -T 6 -S -O /dev/null "http://auth.${COMPANY_DOMAIN}/sessions/whoami" 2>&1 || true)
    echo "$OUT" | grep -q "HTTP/" || \
      error "跨集群 whoami 不通（CoreDNS 注入 / corp 入口 / NP ipBlock？）: $OUT"
    info "正向①: oathkeeper → auth.${COMPANY_DOMAIN}/sessions/whoami ✓"
    # 正向②：kratos(corp) → internal...webhook(shop)——注册钩子的通路
    # （1d⑤ 的注册 200 已隐式验证它，这里直连再钉一次）
    OUT=$(kc exec -n iam deploy/kratos -c kratos -- \
      wget -T 6 -S -O /dev/null "http://internal.${BUSINESS_DOMAIN}/health" 2>&1 || true)
    echo "$OUT" | grep -q "HTTP/" || \
      error "跨集群注册钩子不通（CoreDNS 注入 / shop 入口 / NP ipBlock？）: $OUT"
    info "正向②: kratos → internal.${BUSINESS_DOMAIN}/health ✓"
    # 反向①：corp 的 Pod 解析不了 shop 的 Service 短名——集群边界是物理的
    RC=0
    kc exec -n iam deploy/kratos -c kratos -- \
      wget -T 4 -qO- http://order-service:8080/health >/dev/null 2>&1 || RC=$?
    [ "$RC" -ne 0 ] || error "kratos 竟然解析到 order-service（集群边界失效？）"
    info "反向①: corp Pod 解析 shop 短名失败 ✓（边界是物理的）"
    # 反向②：shop 集群内 NP——webhook 的 egress 只有 keto，打不到 order
    RC=0
    ks exec -n bookstore deploy/webhook -c webhook -- \
      wget -T 4 -qO- http://order-service:8080/health >/dev/null 2>&1 || RC=$?
    [ "$RC" -ne 0 ] || error "白名单外 webhook→order:8080 竟然通了"
    info "反向②: webhook→order 被拒 ✓（同集群 egress 判决）"
    info "跨集群边界就绪（两正向 + 两反向）"

    info "=== 4f. 会话判决缓存冒烟 (Day 26: session-cache · 方案 A) ==="
    # ① 回源通路：session-cache → auth.corp.local whoami。跨集群 egress
    #    Day 26 从 oathkeeper 挪到本 Pod——NP ipBlock / CoreDNS hosts /
    #    edge 任一断了都在这里暴露
    OUT=$(ks exec -n bookstore deploy/session-cache -c session-cache -- \
      wget -T 6 -S -O /dev/null "http://auth.${COMPANY_DOMAIN}/sessions/whoami" 2>&1 || true)
    echo "$OUT" | grep -q "HTTP/" || \
      error "session-cache 回源不通（allow-session-cache-egress / CoreDNS hosts / edge？): $OUT"
    info "① session-cache → whoami 回源通路 ✓"
    # ② 注册拿会话（同 1d⑤：注册即登录，cookie Domain=corp.local；
    #    --resolve 钉真域名——curl 对 localhost 不存域 cookie，Host 头骗不了它）
    R=(--resolve "auth.${COMPANY_DOMAIN}:80:127.0.0.1" \
       --resolve "order.${BUSINESS_DOMAIN}:80:127.0.0.1" \
       --resolve "admin.${BUSINESS_DOMAIN}:80:127.0.0.1")
    JAR=$(mktemp)
    TS=$(date +%s)
    RF=$(curl -s "${R[@]}" -c "$JAR" -H "Accept: application/json" \
      "http://auth.${COMPANY_DOMAIN}/self-service/registration/browser" | jq -r '.id')
    CSRF=$(curl -s "${R[@]}" -c "$JAR" -b "$JAR" -H "Accept: application/json" \
      "http://auth.${COMPANY_DOMAIN}/self-service/registration/flows?id=$RF" | \
      jq -r '[.ui.nodes[] | select(.attributes.name=="csrf_token") | .attributes.value][0]')
    CODE=$(curl -s "${R[@]}" -c "$JAR" -b "$JAR" -o /dev/null -w '%{http_code}' \
      -X POST "http://auth.${COMPANY_DOMAIN}/self-service/registration?flow=$RF" \
      -H "Content-Type: application/json" -H "Accept: application/json" \
      -H "Origin: http://auth.${COMPANY_DOMAIN}" \
      -d "{\"method\":\"password\",\"traits\":{\"email\":\"day26-$TS@example.com\",\"username\":\"day26-$TS\"},\"password\":\"password-123\",\"csrf_token\":\"$CSRF\"}")
    [ "$CODE" = "200" ] || error "4f 注册失败（拿不到会话）: $CODE"
    info "② 注册拿会话 → 200 ✓"
    # ③ burst 前的 stats 基线（/stats 只对 oathkeeper 可见，借道它读）
    S0=$(ks exec -n bookstore deploy/oathkeeper -c oathkeeper -- \
      wget -qO- "http://session-cache:8080/stats" 2>/dev/null) || \
      error "4f 读 session-cache /stats 失败（allow-oathkeeper-to-session-cache 没生效？）"
    U0=$(echo "$S0" | jq -r .upstream_calls)
    H0=$(echo "$S0" | jq -r .hits)
    # ④ burst ×10：同一会话连打业务 API——判决缓存生效时回源应 ≈1
    for i in $(seq 1 10); do
      CODE=$(curl -s "${R[@]}" -b "$JAR" -o /dev/null -w '%{http_code}' \
        "http://order.${BUSINESS_DOMAIN}/api/v1/orders")
      [ "$CODE" = "200" ] || error "4f burst #$i 预期 200，实际 $CODE（cookie 判决链断了？）"
    done
    # ⑤ stats 增量断言：缓存生效的直接判据（4e 证明跨集群通，这里证明
    #    通了但不再每请求都走）
    S1=$(ks exec -n bookstore deploy/oathkeeper -c oathkeeper -- \
      wget -qO- "http://session-cache:8080/stats" 2>/dev/null) || \
      error "4f 读 session-cache /stats 失败"
    U1=$(echo "$S1" | jq -r .upstream_calls)
    H1=$(echo "$S1" | jq -r .hits)
    UD=$((U1 - U0)); HD=$((H1 - H0))
    [ "$UD" -le 2 ] || error "4f burst×10 回源 $UD 次（预期 ≤2）——判决缓存没生效？ S0=$S0 S1=$S1"
    [ "$HD" -ge 8 ] || error "4f burst×10 命中 $HD 次（预期 ≥8）——命中数不对？ S0=$S0 S1=$S1"
    info "④⑤ burst×10 → 回源 $UD 次、命中 $HD 次 ✓（TTL 窗口内判决缓存生效）"
    # ⑥ 可用性解耦（有界）：corp 身份面宕机时——
    #    a. TTL 内的判决由缓存独立提供（upstream 零增量，证明不依赖回源）；
    #    b. TTL 耗尽后回源失败 → 认证失败 401（解耦有界，不是无界兜底）；
    #    c. 恢复后回源重建判决。
    #    断言失败也必须恢复 kratos——不能把故障态留给后续测试。
    TTL_S=$(echo "$S1" | jq -r .ttl_seconds)
    WARM_TS=$(date +%s)
    CODE=$(curl -s "${R[@]}" -b "$JAR" -o /dev/null -w '%{http_code}' \
      "http://order.${BUSINESS_DOMAIN}/api/v1/orders")
    [ "$CODE" = "200" ] || error "4f 预热请求预期 200，实际 $CODE"
    kc -n iam scale deploy/kratos --replicas=0
    # 立刻打一条 + 查 upstream 增量：此时无论 kratos 是否还在终止中，
    # upstream 零增量都证明这条判决来自缓存（隔离变量是回源计数，不是 pod 状态）
    CODE=$(curl -s "${R[@]}" -b "$JAR" -o /dev/null -w '%{http_code}' \
      "http://order.${BUSINESS_DOMAIN}/api/v1/orders")
    U2=$(ks exec -n bookstore deploy/oathkeeper -c oathkeeper -- \
      wget -qO- "http://session-cache:8080/stats" 2>/dev/null | jq -r .upstream_calls)
    FAIL=""
    [ "$CODE" = "200" ] || FAIL="kratos 缩 0 后 TTL 内预期 200，实际 $CODE"
    [ "$U2" -eq "$U1" ] || FAIL="${FAIL:+$FAIL; }TTL 内请求回源了 $((U2 - U1)) 次（预期 0，缓存未接管）"
    # 等 pod 真消失 + TTL 窗口过期（从预热时刻起算，确定性等待）
    kc -n iam wait --for=delete pod -l app=kratos --timeout=120s 2>/dev/null || true
    REMAIN=$((TTL_S + 5 - ($(date +%s) - WARM_TS)))
    [ "$REMAIN" -gt 0 ] && sleep "$REMAIN"
    CODE=$(curl -s "${R[@]}" -b "$JAR" -o /dev/null -w '%{http_code}' \
      "http://order.${BUSINESS_DOMAIN}/api/v1/orders")
    [ "$CODE" = "401" ] || FAIL="${FAIL:+$FAIL; }TTL 耗尽+回源失败预期 401，实际 $CODE"
    kc -n iam scale deploy/kratos --replicas=1
    kc -n iam wait --for=condition=ready pod -l app=kratos --timeout=180s
    # ready ≠ 网关路由收敛：pod IP 变了，corp 网关要几秒才认新后端，
    # 窗口内 whoami 503（实测）。先轮询直打 whoami 到 200 把传播窗口
    # 从断言里剥掉——否则断言测的是网关收敛速度，不是缓存语义
    CONV=""
    for i in $(seq 1 30); do
      WCODE=$(curl -s "${R[@]}" -b "$JAR" -o /dev/null -w '%{http_code}' \
        "http://auth.${COMPANY_DOMAIN}/sessions/whoami")
      [ "$WCODE" = "200" ] && CONV=1 && break
      sleep 2
    done
    [ -n "$CONV" ] || FAIL="${FAIL:+$FAIL; }kratos 恢复后 whoami 60s 内未收敛到 200"
    CODE=$(curl -s "${R[@]}" -b "$JAR" -o /dev/null -w '%{http_code}' \
      "http://order.${BUSINESS_DOMAIN}/api/v1/orders")
    [ "$CODE" = "200" ] || FAIL="${FAIL:+$FAIL; }kratos 恢复后预期 200，实际 $CODE"
    [ -z "$FAIL" ] || error "4f 韧性断言失败：$FAIL"
    info "⑥ kratos 宕机 → TTL 内缓存独立放行 / TTL 耗尽 401 / 恢复 200 ✓（可用性解耦有界）"

    info "=== 4g. 服务间信任下移冒烟 (Day 27: ztunnel mTLS · 明文用户上下文) ==="
    # ① 信任前提：两集群命名空间已注册 ztunnel mTLS（Day 22 机制，Day 27 起
    #    承接服务身份——iss/aud 自证与 HMAC 信封都已拆，未注册 = 身份层真空）
    for PAIR in "$KCTX_CORP:iam" "$KCTX_SHOP:bookstore"; do
      CTX="${PAIR%%:*}"; NS="${PAIR##*:}"
      LBL=$(kubectl --context "$CTX" get ns "$NS" -o jsonpath='{.metadata.labels.io\.cilium/mtls-enabled}' 2>/dev/null || true)
      [ "$LBL" = "true" ] || \
        error "$CTX/ns/$NS 未注册 ztunnel mTLS——deploy Step 6c 应已注册（手动恢复: bash scripts/k8s-deploy.sh mtls-on，docs/day27）"
      kubectl --context "$CTX" -n kube-system rollout status ds/ztunnel-cilium --timeout=60s >/dev/null 2>&1 || \
        error "$CTX: ztunnel DaemonSet 未就绪"
      info "$CTX/$NS 注册 + ztunnel 就绪 ✓"
    done
    # ② 拆迁落地：SERVICE_AUTH_* 从两个服务的运行时环境整体消失
    #    （服务名 + HMAC 密钥都删干净，values/config 收缩的直接判据）
    for DEP in order-service book-service; do
      ENV_OUT=$(ks exec -n bookstore deploy/$DEP -c $DEP -- env 2>/dev/null) || \
        error "4g: exec deploy/$DEP env 失败"
      if echo "$ENV_OUT" | grep -q '^SERVICE_AUTH_'; then
        error "4g: $DEP 仍带 SERVICE_AUTH_*（values/config 没收缩？Day 27 应已全删）"
      fi
      info "$DEP: SERVICE_AUTH_*（服务名+HMAC 密钥）已全删 ✓"
    done
    # ③ 业务链：注册拿会话 → POST /api/v1/orders——CreateOrder 内部走
    #    order→book gRPC（DeductStock），用户上下文 metadata 透传挂了这里
    #    必炸；走完整认证链（cookie 判决 + Keto 授权 + id_token 注入）也顺带复检
    R=(--resolve "auth.${COMPANY_DOMAIN}:80:127.0.0.1" \
       --resolve "order.${BUSINESS_DOMAIN}:80:127.0.0.1")
    JAR=$(mktemp)
    TS=$(date +%s)
    RF=$(curl -s "${R[@]}" -c "$JAR" -H "Accept: application/json" \
      "http://auth.${COMPANY_DOMAIN}/self-service/registration/browser" | jq -r '.id')
    CSRF=$(curl -s "${R[@]}" -c "$JAR" -b "$JAR" -H "Accept: application/json" \
      "http://auth.${COMPANY_DOMAIN}/self-service/registration/flows?id=$RF" | \
      jq -r '[.ui.nodes[] | select(.attributes.name=="csrf_token") | .attributes.value][0]')
    CODE=$(curl -s "${R[@]}" -c "$JAR" -b "$JAR" -o /dev/null -w '%{http_code}' \
      -X POST "http://auth.${COMPANY_DOMAIN}/self-service/registration?flow=$RF" \
      -H "Content-Type: application/json" -H "Accept: application/json" \
      -H "Origin: http://auth.${COMPANY_DOMAIN}" \
      -d "{\"method\":\"password\",\"traits\":{\"email\":\"day27-$TS@example.com\",\"username\":\"day27-$TS\"},\"password\":\"password-123\",\"csrf_token\":\"$CSRF\"}")
    [ "$CODE" = "200" ] || error "4g 注册失败（拿不到会话）: $CODE"
    # 测试夹具：books 表无种子数据（仓库无 seed 逻辑，新建集群恒空表——
    # k8s-load 的 POST 其实一直在吃 400，只是它不校验状态码）。幂等插一条，
    # 让 CreateOrder 走完 GetBooks + DeductStock 两次 gRPC（上下文各透传一次）
    ks exec -n bookstore deploy/postgres-book -c postgres -- \
      psql -U bookstore -d book_db -c \
      "INSERT INTO books (id,title,author,price,stock,created_at,updated_at) \
       VALUES (1,'Day27 Test Book','tester',9.90,100,now(),now()) \
       ON CONFLICT (id) DO NOTHING" >/dev/null 2>&1 || \
      error "4g: books 种子夹具插入失败（deploy/postgres-book 不在？）"
    CODE=$(curl -s "${R[@]}" -b "$JAR" -o /dev/null -w '%{http_code}' \
      -X POST "http://order.${BUSINESS_DOMAIN}/api/v1/orders" \
      -H "Content-Type: application/json" \
      -d '{"items":[{"book_id":1,"quantity":1}]}')
    rm -f "$JAR"
    [ "$CODE" = "200" ] || error "4g POST /api/v1/orders 预期 200（order→book gRPC + 用户上下文透传断了？）实际 $CODE"
    info "③ 注册会话 → POST /orders → 200 ✓（gRPC 经 mTLS 信道 + 明文用户上下文透传）"

    info "=== 5. 监控栈冒烟 (shop 集群) ==="
    for d in prometheus tempo loki grafana; do
      ks rollout status "deployment/$d" -n monitoring --timeout=60s >/dev/null || \
        error "monitoring/$d 未就绪"
    done
    ks rollout status daemonset/opentelemetry-collector -n monitoring --timeout=60s >/dev/null || \
      error "opentelemetry-collector DaemonSet 未就绪"
    info "监控栈 5 组件全部就绪"
    # Grafana 入口（edge → shop 网关 → 跨 ns backendRef + ReferenceGrant）
    GH=$(curl -sf -H "Host: grafana.${BUSINESS_DOMAIN}" http://localhost/api/health) || \
      error "Grafana 网关入口不通（查 ReferenceGrant / grafana-route）"
    echo "$GH" | grep -q '"database": *"ok"' || error "Grafana /api/health 异常: $GH"
    info "Grafana 入口 (grafana.${BUSINESS_DOMAIN}): $GH"
    # 灌一点业务流量
    for i in 1 2 3; do
      curl -sf -H "Host: order.${BUSINESS_DOMAIN}" http://localhost/health >/dev/null
    done
    info "已灌 3 次 /health 流量，等一个指标推送周期 (25s)..."
    sleep 25
    MQ=$(ks exec -n monitoring deploy/prometheus -- \
      wget -qO- 'http://localhost:9090/api/v1/query?query=http_requests_total' 2>/dev/null) || \
      error "Prometheus 查询执行失败（镜像里没有 wget？改用 promtool）"
    echo "$MQ" | grep -q '"status":"success"' || error "Prometheus 查询返回非 success: $MQ"
    echo "$MQ" | grep -q 'http_requests_total' || \
      warn "http_requests_total 暂无样本（OTLP 推送在途，稍后重跑 test）"
    info "Prometheus ← OTLP 指标链路 OK"
    CQ=$(ks exec -n monitoring deploy/prometheus -- \
      wget -qO- 'http://localhost:9090/api/v1/query?query=up%7Bjob%3D%22cilium%22%7D' 2>/dev/null) || true
    if echo "$CQ" | grep -qE '"value":\[[0-9.]+,"1"\]'; then
      info "Collector 代抓 cilium:9962 OK (up=1)"
    else
      error "cilium 指标未抓到（需 prometheus.enabled=true + hubble.metrics.enabled）"
    fi
    LL=$(ks exec -n monitoring deploy/prometheus -- \
      wget -qO- 'http://loki:3100/loki/api/v1/labels' 2>/dev/null) || \
      error "Loki /labels 查询失败"
    echo "$LL" | grep -q 'k8s_namespace_name' || \
      warn "Loki 还没有 k8s_namespace_name 标签（日志在途，稍后重跑）"
    info "Loki 日志链路: $LL"
    TS=$(ks exec -n monitoring deploy/prometheus -- \
      wget -qO- 'http://tempo:3200/api/search?limit=5' 2>/dev/null) || \
      warn "Tempo /api/search 查询失败"
    echo "$TS" | grep -q '"traces":\[{' && info "Tempo 链路到达 OK" || \
      warn "Tempo 暂无 trace（等推送/重试 test）"

    info "监控栈验证完成（Grafana: curl -H 'Host: grafana.${BUSINESS_DOMAIN}' http://localhost/api/health）"
    info "gRPC/业务验证: bash scripts/k8s-deploy.sh port-forward（见 docs/day17/04-testing-guide.md）"
    info "HPA 压测演示:   bash scripts/k8s-load.sh（见 docs/day18/04-testing-guide.md）"
    ;;

  port-forward)
    info "=== 端口转发（shop 集群, 保持运行，Ctrl+C 退出）==="
    info "order/admin 的 HTTP 已走 edge: curl -H 'Host: order.${BUSINESS_DOMAIN}' http://localhost/health"
    info "book-service   → localhost:9092 (gRPC)   / localhost:9093 (metrics)"
    info "hubble-ui      → http://localhost:12000  (shop, NodePort 直达)"
    ks port-forward -n bookstore svc/book-service 9092:9092 9093:9093 &
    wait
    ;;

  hubble)
    # shop: NodePort 30120 → localhost:12000；corp: → localhost:12001
    if curl -sf -o /dev/null http://localhost:12000/; then
      info "Hubble UI (shop) → http://localhost:12000"
    else
      warn "http://localhost:12000 不通——shop 集群可能需 delete 后重新 deploy"
      exit 1
    fi
    if curl -sf -o /dev/null http://localhost:12001/; then
      info "Hubble UI (corp) → http://localhost:12001"
    else
      warn "http://localhost:12001 不通（corp 集群 hubble）"
    fi
    ;;

  mtls-on)
    # Day 22 引入的注册子命令；Day 27 起 deploy 已自动注册（信任前提），
    # 本命令保留用于 mtls-off 后手动恢复——逻辑与 deploy 共用。
    register_mtls_namespaces
    info "验证: kubectl get ns -l io.cilium/mtls-enabled=true（两集群各查）"
    ;;

  mtls-off)
    kc label namespace iam io.cilium/mtls-enabled- 2>/dev/null || true
    ks label namespace bookstore io.cilium/mtls-enabled- 2>/dev/null || true
    info "已摘除两集群 namespace 注册标签（Pod 内 iptables 规则由 reconciler 清理）"
    ;;

  delete)
    warn "=== 清理双集群 + edge ==="
    docker rm -f day25-edge 2>/dev/null || warn "edge 不存在"
    k3d cluster delete "$CORP_CLUSTER" 2>/dev/null || warn "集群 $CORP_CLUSTER 不存在"
    k3d cluster delete "$SHOP_CLUSTER" 2>/dev/null || warn "集群 $SHOP_CLUSTER 不存在"
    # Day 24 及以前的单集群遗留（占宿主 :80/:443/:12000，不清 shop 起不来）
    k3d cluster delete "$CLUSTER_LEGACY" 2>/dev/null || true
    info "清理完成"
    ;;

  *)
    echo "用法: $0 {deploy|status|lint|logs|test|port-forward|hubble|mtls-on|mtls-off|delete}"
    echo ""
    echo "  Day 25 双集群形态：corp=身份面(iam) / shop=业务群(bookstore+monitoring)"
    echo "  edge=宿主:80 按域名分流（auth/idp.${COMPANY_DOMAIN}→corp, *.${BUSINESS_DOMAIN}→shop）"
    echo ""
    echo "  deploy       - 创建双集群 + Cilium×2 + 双 release + CoreDNS + edge"
    echo "  status       - 查看两集群与 edge 状态"
    echo "  lint         - 三个 chart 的 helm lint + template 渲染体检（不碰集群）"
    echo "  logs         - 查看日志 (logs [组件名]，按组件自动选集群)"
    echo "  test         - release + 三门户 + OAuth2/三方/Device + NP/L7/Egress/跨集群边界 + 监控"
    echo "  port-forward - 转发 book gRPC 到本地（shop 集群）"
    echo "  hubble       - 检查 Hubble UI (shop:12000 / corp:12001)"
    echo "  mtls-on      - 手动恢复 ztunnel mTLS 注册（deploy 已自动注册，mtls-off 后用）"
    echo "  mtls-off     - 摘除注册标签（回滚）"
    echo "  delete       - 删除两集群 + edge"
    exit 1
    ;;
esac
