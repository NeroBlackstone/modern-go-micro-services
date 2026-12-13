# Day 22 - 测试指南：L7 双段判决 + ztunnel 注册前后对比

## 一、测试矩阵与实测结果（2026-12-13，Cilium 1.20.5 单节点 k3d）

### 基线（L7 已上、未注册 ztunnel）

| # | 用例 | 预期 | 实测 |
|---|---|---|---|
| 1 | 网关 `GET /health` | 200 | ✅ 200 |
| 2 | 网关无凭证 `GET /api/v1/orders` | 401（到 oathkeeper 被会话校验拒） | ✅ 401 |
| 3 | 网关公开 `GET /api/v1/reviews/book/1` | 200 | ✅ 200 |
| 4 | 网关 `GET /api/v1/junkpath`（段1） | **403**（Cilium L7，不是 404） | ✅ 403 |
| 5 | 网关 `DELETE /health`（段1 方法不在白名单） | 403 | ✅ 403 |
| 6 | oathkeeper 内直打 `order:8080/api/v1/junk2`（段2） | 403 | ✅ `HTTP/1.1 403 Forbidden` |
| 7 | oathkeeper 内直打 `admin:8084` 用 GET（该路径只许 PUT） | 403 | ✅ 403 |
| 8 | 白名单外 `kratos → order:8080`（L3 反向） | 超时被拒 | ✅ timeout |
| 9 | 白名单外 `webhook → book:9093`（L3 反向） | 超时被拒 | ✅ timeout |
| 10 | 会话下单 `POST /api/v1/orders`（穿透段1+段2+gRPC 段3） | 200 + 订单 | ✅ `id:3350`，book_title 回填（GetBook 被调） |
| 11 | `k8s-load.sh 3 6` 压测 | 正常结束 | ✅ 会话获取 + 压测完成 |

### 注册后（`mtls-on`，全部复测）

| # | 用例 | 实测 |
|---|---|---|
| 全部 | `task k8s-test`（含 4b L7 冒烟 + 4c ztunnel 状态 + Day 17-21 存量断言） | ✅ **EXIT=0 全绿** |
| 8/9 | L3 反向 | ✅ **仍被拒**（官方预期"失效"未复现） |
| 6/7 | L7 段2 拒绝 | ✅ **仍 403**（Pod↔Pod 已走 ztunnel 代理） |
| 10 | 会话下单全链路 | ✅ `id:3351` 200 + 数据 |
| — | 探针 | ✅ 全部 1/1 Running，0 重启 |
| — | DNS（UDP 不重定向） | ✅ wget 正常解析（`nslookup` 手写 FQDN 少命名空间会 NXDOMAIN，是用法问题） |

**结论：注册前后测试结果完全一致**——官方 Limitations 警告的"L4 策略失效"
在本集群（Ingress 策略 + 单节点）没有复现，详见 02 篇第三节（挂账复测）。

## 二、一键测试

```bash
task k8s-test        # 全量：Day17-21 存量 + Day22 L7 双段 + ztunnel 状态
```

分段手测：

```bash
# 段1 拒绝（403 = Cilium 判的；404 = 漏到 oathkeeper 了，说明规则没挂上）
curl -s -o /dev/null -w "%{http_code}\n" -H "Host: order.bookstore.local" \
  http://localhost/api/v1/nonexistent          # 期望 403

# 段2 拒绝（wget -S 抓状态行；busybox wget 403 退出码是 1，别断言 8）
kubectl exec -n bookstore deploy/oathkeeper -c oathkeeper -- \
  wget -S -O /dev/null http://order-service:8080/api/v1/nonexistent 2>&1 | grep 403

# L3 反向（白名单外 Pod，期望超时）
kubectl exec -n bookstore deploy/kratos -c kratos -- \
  wget -T 4 -qO- http://order-service:8080/health   # 期望 timeout
```

## 三、观测手段

### 1. Hubble observe（L7 判决现场）

```bash
kubectl -n kube-system port-forward svc/hubble-relay 4245:80 &   # 端口是 80！见 03 坑 2
hubble observe --server 127.0.0.1:4245 --from-identity ingress --timeout 15s -o json
```

实测抓到的事件形态（注册前后一致）：

```
REDIRECTED  ingress → oathkeeper:4456  L3_L4   ← 首包被 cilium-envoy 接管（L7 策略存在）
FORWARDED   ingress → oathkeeper:4456  L7      ← 判决通过
DROPPED     ingress → oathkeeper:4456  L7      ← 判决拒绝（对应客户端 403）
```

> 事件流偶发漏抓（03 坑 3）——observe 只做展示，硬断言看 HTTP 状态码。

### 2. 指标（Day 20 预留的兑现）

```bash
# 403 计数（L7 deny 的趋势面；无 path/namespace 标签，全局计数）
kubectl exec -n monitoring deploy/prometheus -- wget -qO- \
  'http://localhost:9090/api/v1/query?query=hubble_http_responses_total'
# 实测样本：status=403 method=GET ×28、PUT ×1、DELETE ×2（含本日全部手测）
```

### 3. ztunnel 访问日志（谁在被代理）

```bash
kubectl -n kube-system logs ds/ztunnel-cilium --tail=100
# 归因日志：
# src.workload="oathkeeper-..." dst.workload="kratos-..." direction="outbound"
# direction="inbound" dst.workload="order-service-..." ← Pod↔Pod 确实在走 ztunnel
```

### 4. 加密在位证据（tcpdump 不可用时的替代链）

```bash
# ① 宿主 ztunnel 监听
docker exec k3d-bookstore-server-0 sh -c \
  'cat /proc/net/tcp | grep -i 3A98'        # 0100007F:3A98 ... 0A = 127.0.0.1:15008 LISTEN

# ② 投递连接痕迹（order pod 内，生成流量后立刻看）
kubectl exec -n bookstore deploy/order-service -c order-service -- sh -c \
  'awk "\$4==\"01\" {print \$2,\$3}" /proc/net/tcp'
# 注册后新增：10.42.0.175:xxxx → 10.42.0.118:8080（源被改写 = 走了 ztunnel 折返）

# ③ 官方直证（镜像可拉时）：pod 内 tcpdump port 15008（03 坑 5）
```

### 5. 注册状态

```bash
kubectl get ns bookstore --show-labels | tr ',' '\n' | grep mtls   # io.cilium/mtls-enabled=true
kubectl -n kube-system get cm cilium-config -o yaml | grep enable-ztunnel
kubectl -n kube-system get ds ztunnel-cilium
```

## 四、排障速查

| 症状 | 先查 |
|---|---|
| L7 拒绝变成 404（漏到应用） | ① CNP 是否渲染（`helm template \| grep l7-`）② 是否存在竞争性 L4-only 放行（02 叠加坑）③ `kubectl get cnp -o yaml` 看 `status` |
| L7 拒绝变成超时 | 退化成 L4 判决——rules.http 没被解析（YAML 缩进），看 cilium-agent 日志 |
| 注册后业务全断 | `bash scripts/k8s-deploy.sh mtls-off` 秒级回滚；再查 ztunnel 日志（`kubectl -n kube-system logs ds/ztunnel-cilium`） |
| `mtls-on` 报 ztunnel 未启用 | 先跑 `task k8s-deploy`（helm 缺 `encryption.type=ztunnel`） |
| hubble observe 连不上 | 端口：`port-forward svc/hubble-relay 4245:80`；CLI 版本对齐 Cilium |
| 下单 403（认证链） | Day 21 排障表继续有效——先分清是 Keto 拒（应用 403）还是 Cilium L7 拒（`Access denied` 体） |
| helm 卡 pending-upgrade | Day 21 坑 7：`helm rollback bookstore <好版本>` 清状态 |
| keto-init Job Failed | 03 坑 6；老坑=migrate 缺 `-y`（Day 21 坑 2） |

## 五、清理

```bash
bash scripts/k8s-deploy.sh mtls-off    # 只摘 mTLS
helm rollback bookstore -n bookstore   # 撤 chart 改动
task k8s-delete                        # 删整个集群（Secret 随集群消失，重建自动再生成）
```

## 六、Day 22 遗留（如实记录）

> ① **官方 Limitations 未复现挂账**：ztunnel 注册后 L3/L4/L7 实测全部仍生效
>    （02 篇对照表）——Egress 策略场景与跨节点场景未测（单节点 + 无 Egress
>    策略），补 Egress 白名单那天顺带复测；
> ② **gRPC 拒绝路径未实测**（白名单外方法 → `PERMISSION_DENIED`）——缺
>    grpcurl/客户端工具，正向（四方法下单链路）已实测通过；
> ③ **加密的直证缺位**：tcpdump 15008 因镜像拉取受阻未做，用 03 坑 5 的
>    四条替代证据链顶上；
> ④ `hubble observe` 事件流偶发漏抓（03 坑 3）；`hubble_http_responses_total`
>    无 path/namespace 标签下钻（默认指标配置，挂账）；
> ⑤ ztunnel 内置 CA 官方 testing only——生产路径挂账（1.21 起 SPIRE values
>    迁至 `encryption.ztunnel.spire.*`）；
> ⑥ 单注册粒度=命名空间，monitoring 未注册（OTLP 明文，按设计）；
> ⑦ Day 21 顺延项原样挂账：Compose 存档带病、登录页 UI、admin 正向用例、
>    auth 栈 metrics、Hydra 迁移、Vault 红线。

## 七、下一步学习建议（路线图）

- **Egress 白名单**（Day 18 挂账 + 本日 Limitations 复测的前提）：CNP egress
  规则 + `reserved:world` 控制，和 ztunnel 的交互是现成的实验题
- **Istio 对照阶段**（README 第八阶段）：带着 Cilium 底子对照学——
  AuthorizationPolicy ↔ rules.http、auto mTLS ↔ ztunnel、VirtualService ↔
  HTTPRoute 权重
- 自行扩展：gRPC 拒绝路径实测（写个 20 行 Go client 调白名单外方法）、
  hubble 指标补 path 标签、给 ztunnel 换 SPIRE CA

> 有进展记得回填：`task k8s-test` 断言已含 Day 22 全部硬检查。
