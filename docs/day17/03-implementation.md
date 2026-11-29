# Day 17 - 实施：Gateway 清单与部署脚本改造

## 新增清单

### `k8s/gateway/gateway-api-crds.yaml`（vendored）

Gateway API 的 CRD 定义（standard channel v1.6.3，约 1.2MB），部署时第一个 apply：

```bash
kubectl apply --server-side -f k8s/gateway/gateway-api-crds.yaml
```

- **server-side apply**：CRD 这类大对象推荐 SSF，字段归属清晰，后续升级不打架
- 版本对齐 Cilium 1.20.5 文档构建所用的 v1.6.3——CRD 和控制器版本漂移是 Gateway API 升级时最常见的坑
- 只装 standard channel：`GRPCRoute`/`TCPRoute` 等 experimental 资源暂不装，Cilium 检测不到会自动禁用对应功能

### `k8s/gateway/gateway.yaml`

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: bookstore-gateway
  namespace: bookstore
spec:
  gatewayClassName: cilium        # ← Cilium 安装时自动创建的 GatewayClass
  listeners:
    - name: http
      protocol: HTTP
      port: 80                    # ← 不设 hostname，放宽给各 HTTPRoute 声明
```

三个知识点：

1. **`gatewayClassName: cilium`**：`helm upgrade --install` 时 `gatewayAPI.enabled=true` 会触发 Cilium operator 自动创建名为 `cilium` 的 GatewayClass（`kubectl get gatewayclass` 可见）。GatewayClass 是"驱动选择"——换一个 Class 就是换一个网关实现，Gateway 对象本身不用改
2. **listener 是网关侧的"合同"**：声明我监听什么端口/协议。hostname 留空 = 不在网关层限制域名，匹配权完全交给 HTTPRoute
3. **Gateway 创建后会发生什么**：Cilium operator 生成 Envoy 配置 + 创建 `type: LoadBalancer` 的 Service（`cilium-gateway-bookstore-gateway`）；L7 数据面是常驻的 `cilium-envoy` DaemonSet（不是每个 Gateway 一个 Pod）

### `k8s/gateway/httproutes.yaml`

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: order-route
  namespace: bookstore
spec:
  parentRefs:                      # ← 挂到哪个 Gateway 上
    - name: bookstore-gateway
  hostnames:                       # ← hostname 路由：Host 头匹配
    - order.bookstore.local
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /               # ← 所有路径都转发，路径原样透传
      backendRefs:
        - name: order-service      # ← 后端就是普通 ClusterIP Service
          port: 8080
```

- **`parentRefs`**：HTTPRoute 不内嵌网关，而是"挂载"到网关——一个 Gateway 可以被多个 HTTPRoute 挂，这就是 Ingress 做不到的解耦
- **`hostnames` + `PathPrefix /`**：按 Host 分发、路径不动。后端服务完全感知不到入口的存在
- admin-route 同理，Host → `admin-service:8084`
- **跨命名空间挂载**才需要 `ReferenceGrant`；这里 Gateway 和 Route 同在 `bookstore`，不需要

## 部署脚本改造（`scripts/k8s-deploy.sh`）

### Step 1：集群创建参数（推倒重来的部分）

```bash
k3d cluster create $CLUSTER_NAME \
  --port 80:80@loadbalancer \          # 入口流量（原来就有，Day 15 禁 Traefik 后一直空着）
  --port 443:443@loadbalancer \        # 为将来 TLS 预留
  --port 12000:30120@loadbalancer \    # Hubble UI：宿主 12000 → 节点 NodePort 30120
  --k3s-arg "--disable=traefik@server:0" \
  --k3s-arg "--flannel-backend=none@server:0" \       # CNI → Cilium
  --k3s-arg "--disable-network-policy@server:0" \     # NP 执行 → Cilium
  --k3s-arg "--disable-kube-proxy@server:0"           # Service 转发 → Cilium eBPF
```

后三条来自 Cilium 官方 k3s 安装指南。创建后有一个**旧集群检测**：

```bash
# 集群已存在时：还有 kube-proxy 就是 Day 16 的旧集群，拒绝继续
if kubectl get pod -n kube-system -o name | grep -q kube-proxy; then
  error "检测到带 kube-proxy 的旧集群，Day 17 需重建：... delete 后重新 deploy"
fi
```

目的：防止在 flannel+iptables 的旧集群里"加装"Cilium——那会产生两套网络栈打架的幽灵集群，排查极其痛苦。宁可报错要求重建。

> k3d 的 `--wait` 只等 k3s API 就绪（日志消息），**不等 Node Ready**——所以无 CNI 的新集群不会在 create 阶段死锁，Cilium 装好后 Node 自动转 Ready。

### Step 2/3：CRDs + Cilium（顺序有讲究）

```bash
# ① 先 CRD——没有 CRD，gatewayAPI.enabled 装了也不认 Gateway 资源
kubectl apply --server-side -f k8s/gateway/gateway-api-crds.yaml

# ② 再 Cilium（幂等：已有 release 时是 upgrade）
helm repo add --force-update cilium https://helm.cilium.io/
helm upgrade --install cilium cilium/cilium \
  --version 1.20.5 \
  --namespace kube-system \
  --set kubeProxyReplacement=true \              # Gateway API 硬性要求
  --set gatewayAPI.enabled=true \                # 打开 Gateway 控制器
  --set 'ipam.operator.clusterPoolIPv4PodCIDRList={10.42.0.0/16}' \  # 匹配 k3s podCIDR
  --set hubble.relay.enabled=true \              # Hubble 可观测（Day 17/20）
  --set hubble.ui.enabled=true \
  --set hubble.ui.service.type=NodePort \        # 配上面的 --port 12000:30120，
  --set hubble.ui.service.nodePort=30120 \       # localhost:12000 原生可达、零 port-forward
  --wait --timeout 5m

# ③ 等三样东西就绪
kubectl -n kube-system rollout status ds/cilium        # DaemonSet 就绪
kubectl wait --for=condition=Ready node --all          # Node Ready（CNI 生效的标志）
```

坑记录：

- **不能用 `helm --repo <url>` 内联参数配 `cilium/cilium` 这种带前缀的 chart 名**——内联模式下 chart 名按仓库内裸名解析，会报 `version not found`（哪怕版本存在）。走 `repo add` + 标准解析
- `ipam.operator.clusterPoolIPv4PodCIDRList` 必须等于 k3s 默认 podCIDR `10.42.0.0/16`，否则 Cilium 分的 Pod IP 和 k3s 控制器声明的节点 PodCIDR 对不上
- `--wait` 会连 Hubble relay/ui 一起等——首装要拉多个镜像，10 分钟超时是按冷启动全量拉取留的余量

### 坑 A：节点内 containerd 不认宿主机的镜像加速器

宿主机 `docker info` 里配的 Registry Mirrors **只作用于宿主机**；k3d 节点里的 containerd 是另一套配置。不配的后果极其隐蔽：

```
kubectl describe pod →
  FailedCreatePodSandBox: failed to pull image "rancher/mirrored-pause:3.6":
  dial tcp <被污染的IP>:443: i/o timeout
```

连 Pod 沙箱镜像都拉不下来 → **所有 Pod 永远 Pending，Cilium 自己也起不来**（鸡生蛋问题）。修复：`scripts/k3d-registries.yaml` 把宿主机同款加速器写给 k3s，`k3d cluster create --registry-config` 注入：

```yaml
mirrors:
  docker.io:
    endpoint:
      - "https://docker.1ms.run"
      - "https://docker.xuanyuan.me"
      - "https://docker.m.daocloud.io"
```

### 坑 C：quay.io 节点内直连被掐断（Cilium 镜像所在）

Cilium/Hubble 镜像都在 quay.io，节点内直连被 `connection reset by peer`。修复：`k3d-registries.yaml` 增加 quay.io 的 daocloud 镜像源。已装好的集群不用重建——把文件写进节点 `/etc/rancher/k3s/registries.yaml` 后 `docker restart k3d-bookstore-server-0`，k3s 重启即生效。

### 坑 D：kube-proxy 下岗后，Cilium 自己连不上 apiserver（鸡生蛋）

```
cilium agent/operator 启动 → 连 https://10.43.0.1:443（kubernetes Service ClusterIP）
                            → ClusterIP 转发由谁实现？由 Cilium 自己
                            → Cilium 还没起来 → i/o timeout → CrashLoop
```

官方 kubeproxy-free 文档要求 helm 显式设置 apiserver 直连地址（**cilium-cli 会自动从 kubeconfig 注入，helm 不会**）：

```bash
--set k8sServiceHost=<k3d节点IP> --set k8sServicePort=6443
```

脚本用 `docker inspect` 自动探测节点 IP。判定特征：日志里 `dial tcp 10.43.0.1:443: i/o timeout`——只要看到集群 Service IP 超时，就是这个坑。

### 坑 B：Docker 29 的 `docker save` 输出残缺，k3d image import 静默失败

```
k3d image import → "Successfully imported" 但 ctr images ls 是空的
手动 ctr 直导   → ctr: content digest sha256:4ec3ead...: not found
```

原因：Docker 29 + containerd 存储的 `docker save` 输出 OCI layout，其 index 引用了一个**没打进包里的 manifest blob**（docker-archive 格式的 `manifest.json` 反而是完整的）。脚本新增 `import_images()`：

```bash
docker save "$@" | tar -x -C "$tmp"
rm -f "$tmp/index.json" "$tmp/oci-layout"     # ← 剥掉残缺的 OCI 元数据
tar -c -C "$tmp" -f "$tmp.tar" .
k3d image import "$tmp.tar" -c $CLUSTER_NAME --mode direct
```

只留 `manifest.json` 走 docker-archive 路径导入——应用镜像（`bookstore-*`，不在任何 registry）必须靠导入，绕不开这个坑。

### Step 5/6：应用部署与就绪等待

应用清单与 Day 16 完全一致（含 checksum 渲染），只新增两行 apply 和两个等待：

```bash
kubectl apply -f k8s/gateway/gateway.yaml
kubectl apply -f k8s/gateway/httproutes.yaml

# Programmed 状态 = 地址分配、监听器下发、路由挂载全部就绪
kubectl wait --for=condition=Programmed gateway/bookstore-gateway -n bookstore
```

`Programmed` 是 Gateway API 自定义的健康语义：**网关已按声明把配置下发到数据面并可以接流量**——比"Pod 活着"更强的就绪信号。

> 踩坑记录：不要去等 `gateway.networking.k8s.io/gateway-name` 标签的 Pod——**Cilium 1.20 的 L7 数据面是常驻的 `cilium-envoy` DaemonSet**，不存在按 Gateway 命名的 Pod，这个 wait 会报 `no matching resources found`。

### 其余子命令的变化

| 子命令 | 变化 |
|---|---|
| `test` | 先测 Gateway 入口（`curl -H "Host: ..."` 打 :80），再回 Pod 直连测三个 `/health` |
| `port-forward` | order/admin 转发移除（走 Gateway），只保留 book gRPC；hubble-ui 改为 NodePort 直达 |
| `hubble`（新） | 检查 Hubble UI → localhost:12000（NodePort + k3d 端口映射，无需转发） |
| `logs` | 支持 `cilium` / `cilium-operator` / `hubble-relay` / `hubble-ui`（自动切 kube-system 和正确的 label） |

## Taskfile 变化

```yaml
k8s-deploy:  # 描述改为 "Create Cilium k3d cluster and deploy (Gateway API entry)"
k8s-test:    # "Test Gateway entry and service health"
k8s-hubble:  # 新增：检查 Hubble UI（localhost:12000，NodePort 直达）
k8s-pf:      # 只剩 book gRPC
```

## 本章要点

1. 清单侧只多了三个文件：CRDs（vendored）、Gateway、HTTPRoute——**应用 Deployment 一行没改**
2. 脚本侧核心是三件事：k3s 参数换血、CRD→Cilium 的安装顺序、Gateway 就绪等待
3. 两个实操坑：helm `--repo` 内联的 chart 名解析、旧集群必须拒绝而非将就
4. `Programmed` 条件是 Gateway API 特有的"配置已下发"信号，等它而不是只等 Pod

## 下一步

下一个文档中，我们将跑通完整验证：从 curl 到 Gateway 的端到端测试、Hubble 观测，以及排障手册。
