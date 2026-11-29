# Day 17 - 测试与验证指南

## 前置条件

Day 17 **必须重建集群**（Cilium 是 CNI，不能加装到旧集群）：

```bash
task k8s-delete && task k8s-deploy
```

脚本对旧集群有保护：检测到 kube-proxy 会直接报错要求重建，不会产生两套网络栈打架的幽灵集群。

## 验证检查清单

### 1. Cilium 数据面

```bash
kubectl -n kube-system get ds cilium                    # DaemonSet 1/1
kubectl wait --for=condition=Ready node --all           # Node Ready = CNI 生效
kubectl -n kube-system get pods | grep -E "cilium|hubble"
```

预期：`cilium` DaemonSet 全 Ready、`cilium-operator`、`hubble-relay`、`hubble-ui` 运行中；**没有 kube-proxy、没有 flannel**。

### 2. Gateway 三层对象

```bash
kubectl get gatewayclass                       # 名为 "cilium" 的 Class（Cilium 自动创建）
kubectl get gateway -n bookstore               # bookstore-gateway → Programmed=True
kubectl get httproute -n bookstore             # order-route / admin-route
kubectl get svc -n bookstore                   # cilium-gateway-bookstore-gateway (LoadBalancer)
```

```bash
kubectl get gateway -n bookstore \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.conditions[?(@.type=="Programmed")].status}{"\n"}{end}'
```

预期：`bookstore-gateway  True`

### 3. Gateway 入口（端到端，不用 port-forward）

```bash
curl -s -H "Host: order.bookstore.local" http://localhost/health
curl -s -H "Host: admin.bookstore.local" http://localhost/health
```

预期：两个都返回健康 JSON（与 Day 16 port-forward 时一致）。

想免去 `-H` 的话，把域名指到回环地址（可选）：

```bash
# /etc/hosts 追加（需要 sudo）：
127.0.0.1 order.bookstore.local admin.bookstore.local
# 之后直接：
curl http://order.bookstore.local/health
```

### 4. 一键测试

```bash
task k8s-test
```

脚本会先打 Gateway 入口（Host 头方式），再进 Pod 直连测三个 `/health`——两层都过才算过。

## 端到端业务测试

与 Day 16 相同的下单全链路，只是入口从 port-forward 换成 Gateway：

```bash
# ① 签发测试 JWT（与 Day 16 完全相同，密钥 = k8s/config/book-secret.yaml 的 JWT_SECRET）
TOKEN=$(python3 - <<'EOF'
import hmac, hashlib, base64, json, time
def b64(d): return base64.urlsafe_b64encode(d).rstrip(b'=')
h = b64(json.dumps({"alg":"HS256","typ":"JWT"}).encode())
p = b64(json.dumps({
    "sub": "1",                     # 数字字符串 → handler 转成 uint(1)
    "email": "test@example.com",
    "username": "tester",
    "exp": int(time.time()) + 3600,
}).encode())
s = b64(hmac.new(b"your-secret-key-change-in-production",
                 h + b'.' + p, hashlib.sha256).digest())
print((h + b'.' + p + b'.' + s).decode())
EOF
)

# ② 通过 Gateway 访问受保护接口（对比 Day 16：只是把 8080/8084 换成了 :80 + Host 头）
curl -s -H "Host: order.bookstore.local" -H "Authorization: Bearer $TOKEN" \
  http://localhost/api/v1/orders

# ③ 管理接口 → 404 order not found（认证通过、查库正常）
curl -s -X PUT -H "Host: admin.bookstore.local" -H "Authorization: Bearer $TOKEN" \
  -H 'Content-Type: application/json' -d '{"status":"shipped"}' \
  http://localhost/api/v1/admin/orders/99999/status

# ④ 下单全链路（HTTP → gRPC → serviceauth → RabbitMQ → 双库）
#    先造书数据（book 库默认是空的，同 Day 16）：
kubectl exec -n bookstore deploy/postgres-book -- psql -U bookstore -d book_db -c \
  "INSERT INTO books (title, author, price, stock, created_at, updated_at)
   VALUES ('K8s微服务实战', 'Nero', 59.90, 100, now(), now());"

curl -s -X POST -H "Host: order.bookstore.local" -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"items":[{"book_id":1,"quantity":2}]}' http://localhost/api/v1/orders
# 预期：{"code":0,"data":{"total_amount":119.8,"items":[{"book_title":"K8s微服务实战",...}]}}
```

链路与 Day 16 完全一致（HTTP → gRPC → serviceauth → RabbitMQ → 双库），**只多了入口层的四跳**——服务本身零感知。

## Hubble 流量观测

```bash
task k8s-hubble        # 检查 Hubble UI；浏览器直接开 http://localhost:12000
```

Hubble UI 走 NodePort 30120 + k3d `--port 12000:30120` 映射，**原生可达，不需要 port-forward**（旧集群没有 12000 映射，需 delete 后重新 deploy）。

在 UI 里选 namespace `bookstore`，可以看到 Gateway → order-service 的实时流（source/destination/HTTP verdict）。

CLI 方式（容器内自带 hubble 二进制）：

```bash
kubectl exec -n kube-system ds/cilium -- \
  hubble observe --namespace bookstore --to-label app=order-service --timeout 10s
```

一边另开终端跑 `curl -H "Host: order.bookstore.local" http://localhost/health`，一边观察事件流。

## 常见问题排查

### 1. `curl localhost/health` 连接被拒 / 超时

```bash
kubectl get svc -n bookstore                      # cilium-gateway-... 有没有 LB IP？
#   ingress 为空 = ServiceLB 控制面没写节点 IP = Cilium 不编程 节点IP:80 = 入口必断
#   （见 02-architecture 决策 6"ingress IP 是承重墙"）
kubectl -n kube-system get pods -l k8s-app=cilium  # Envoy 数据面是否就绪
kubectl exec -n kube-system ds/cilium -- cilium service list | grep ':80'
#   节点:80 的 LoadBalancer 规则在不在（在 → ③④ 正常；不在 → 先查上一行的 ingress）
```

路径逐跳排查：`host:80 → k3d-lb → 节点:80 (Cilium eBPF) → Envoy`，哪跳断了看哪跳。
svclb（klipper-lb）Pod 在这套架构里是被 Cilium 旁路的备胎，不承载流量——别在它身上浪费排查时间（见 02-architecture 决策 6）。

### 2. Gateway 一直不是 Programmed

```bash
kubectl describe gateway bookstore-gateway -n bookstore
kubectl describe httproute order-route -n bookstore
```

- `ResolvedRefs: False` → 后端 Service 名/端口写错
- `Accepted: False` → GatewayClass 不存在（Cilium 没装成功）或 listener 不匹配
- Gateway 对象正常但没 Pod → 看 Cilium operator 日志：`task k8s-logs cilium-operator`

### 3. curl 返回 404

Envoy 活着但没匹配到路由——九成是 **Host 头没带上**：

```bash
curl -v http://localhost/health                    # ← 少了 Host，匹配不到任何 HTTPRoute
curl -v -H "Host: order.bookstore.local" http://localhost/health   # ✓
```

HTTPRoute 按 Host 匹配，`localhost` 不在任何 Route 的 `hostnames` 里 → 404 是预期行为。

### 4. 部署时报 `chart version not found`（版本明明存在）

helm `--repo` 内联参数与带前缀 chart 名（`cilium/cilium`）的解析坑——脚本已改用 `repo add` + 标准解析。若手动复现，用：

```bash
helm repo add --force-update cilium https://helm.cilium.io/
helm upgrade --install cilium cilium/cilium --version 1.20.5 -n kube-system ...
# 而不是：helm upgrade --install cilium cilium/cilium --repo https://helm.cilium.io/ ...
```

### 5. Node 一直 NotReady

正常时序：无 CNI → Node NotReady → Cilium 装好 → Ready。若卡住：

```bash
kubectl -n kube-system describe pod -l k8s-app=cilium | grep -A5 Events
kubectl -n kube-system logs -l k8s-app=cilium --tail=50
```

常见原因：镜像拉取慢（等）、`ipam.operator.clusterPoolIPv4PodCIDRList` 与 podCIDR 不符（检查 helm values）。

### 6. 所有 Pod 卡在 FailedCreatePodSandBox（拉 pause 镜像超时）

```
failed to pull image "rancher/mirrored-pause:3.6": dial tcp ...:443: i/o timeout
```

节点内 containerd 没配 Docker Hub 加速器（宿主机的 `docker info` 镜像加速**不自动传递**给 k3d 节点）。确认 `k3d cluster create` 带了 `--registry-config scripts/k3d-registries.yaml`——没带就重建集群：

```bash
task k8s-delete && task k8s-deploy
```

### 7. cilium agent/operator CrashLoop，日志见 `dial tcp 10.43.0.1:443: i/o timeout`

kube-proxy 下岗后的经典死锁（见 docs/day17/03-implementation.md 坑 D）：Cilium 还没起来就没人给 ClusterIP 转发。确认 helm 安装带了 `k8sServiceHost=<节点IP>`：

```bash
NODE_IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' k3d-bookstore-server-0)
helm upgrade cilium cilium/cilium -n kube-system --reuse-values \
  --set k8sServiceHost=$NODE_IP --set k8sServicePort=6443 --wait --timeout 10m
```

（走 `task k8s-deploy` 重跑一遍也行，脚本已自动处理。）

### 8. `k3d image import` 报成功但集群里没有镜像 / `content digest not found`

Docker 29 + containerd 存储的 `docker save` 输出残缺 OCI index 的问题——脚本的 `import_images()` 已处理（剥掉 OCI 元数据只留 docker-archive）。手动导入镜像时也要走同样步骤，别直接 `k3d image import <镜像名>`。

### 9. 改了 HTTPRoute 不生效

HTTPRoute 是声明式对象，Cilium operator 监听变化并热更新 Envoy 配置——**通常几秒内生效，不需要重启任何东西**（对比 Day 16 的 ConfigMap 环境变量坑：那里才需要哈希注解滚动）。

```bash
kubectl get httproute order-route -n bookstore -o yaml   # 确认改动进了 etcd
# 不放心时：
kubectl -n kube-system rollout restart deploy/cilium-operator
```

## 清理

```bash
task k8s-delete          # 删整个集群（Cilium/CRDs/Gateway 随之消失）
```

## 下一步学习建议（路线图更新）

- **Day 18**：HPA 自动扩缩容、资源限制进阶、PodDisruptionBudget——网络层稳了，该管**容量**了
- **Day 19**：Helm Charts 打包——Day 17 手写的 `helm upgrade --install` 参数会变成 values.yaml
- **Day 20**：监控栈迁移——Hubble 的 Prometheus 指标届时并入 Grafana
- **Day 21**：认证体系迁移——Oathkeeper ForwardAuth 挂到本日 Gateway 的 listener 上（Gateway API 的 `ReferenceGrant` + ext-auth 就是为它留的位）

> Day 17 遗留的技术债（如实记录）：HTTP 明文入口（TLS 留给 Day 21 前后）；book gRPC 未走网关（GRPCRoute experimental）；NetworkPolicy 已就绪但未实操。
