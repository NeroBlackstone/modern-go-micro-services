# Day 18 - 测试与验证指南

## 前置条件

Day 18 是纯清单层改动，**不需要重建集群**——在 Day 17 的集群上直接跑：

```bash
task k8s-deploy      # 重跑一遍也行：脚本已含 Day 18 的全部 apply（幂等）
```

## 验证检查清单

### 1. HPA 就绪

```bash
kubectl get hpa -n bookstore
```

预期：

```
NAME                 TARGETS   MINPODS   MAXPODS   REPLICAS
book-service-hpa     1%/70%    2         4         2
order-service-hpa    1%/70%    2         4         2
```

- `<unknown>` = metrics-server 还没采到数据，等 30 秒刷新
- `kubectl top nodes` 不通 = metrics-server 没起来（k3s 内置，正常不该出现）

### 2. QoS 分档

```bash
kubectl get pod -n bookstore \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.qosClass}{"\n"}{end}'
```

预期：`postgres-* / redis / rabbitmq` 四个 **Guaranteed**，其余 **Burstable**。

### 3. PDB 就绪

```bash
kubectl get pdb -n bookstore
```

预期：order/book `MIN AVAILABLE=1`、admin `MAX UNAVAILABLE=1`，`ALLOWED DISRUPTIONS ≥ 1`（order/book 是 1，admin 是 1）。

### 4. NetworkPolicy 就绪

```bash
kubectl get netpol -n bookstore            # 标准 NP ≥11 条
kubectl get ciliumnetworkpolicy -n bookstore  # CNP 2 条（gateway 放行）
```

### 5. 一键冒烟

```bash
task k8s-test
```

四段：Gateway 入口 → Pod 内健康检查 → HPA 冒烟 → NetworkPolicy 冒烟。**四段全过才算过。**

## 一、HPA 扩容演示（核心实验）

### 造数（book 库是空的，先 INSERT）

```bash
kubectl exec -n bookstore deploy/postgres-book -- psql -U bookstore -d book_db -c \
  "INSERT INTO books (title, author, price, stock, created_at, updated_at)
   VALUES ('K8s微服务实战', 'Nero', 59.90, 100000, now(), now());"
```

`stock=100000` 是刻意的——压测会打几百上千单，库存扣穿后 gRPC 返回错误，错误响应 CPU 消耗低，HPA 顶不上去（03 篇坑 5）。

### 压测（另开一个终端）

```bash
# 终端 A：实时观察（30 秒一刷）
kubectl get hpa -n bookstore -w

# 终端 B：压测（默认 30 并发 × 60 秒，可调）
task k8s-load              # 或 bash scripts/k8s-load.sh 30 90
```

预期时序：

```
0s      order-service-hpa   1%/70%   REPLICAS 2
~15s    CPU 飙升（实测 30 并发到 75%）
~30s    REPLICAS 2 → 3        ← scaleUp 稳定窗 = 0，立即扩
（如果继续压）3 → 4
停止压测
~1min   CPU 回落到 1%，REPLICAS 仍 3   ← 正常！
~5min   REPLICAS 3 → 2                  ← scaleDown 稳定窗 300s 到了
```

**两个"以为坏了其实是正常"的点**：

1. 停压后 5 分钟不缩 → 300s 防抖窗口（`kubectl describe hpa` 可见 scale-down 稳定窗状态）
2. `kubectl apply` 过服务清单后副本瞬间回 2 → apply 打回清单初始值，HPA 下周期按指标接管（03 篇坑 3）

缩容观察命令（如果不想干等，可看 HPA 内部状态）：

```bash
kubectl describe hpa order-service-hpa -n bookstore | grep -A3 Conditions
# ScalingActive=True 且 LastScaleTime 在变 = 控制器活着，只是稳定窗没到
```

## 二、PDB 驱逐演示（安全版）

单节点集群 `kubectl drain` 有把集群搞僵的风险，主演示走 **eviction API 直接驱逐单个 Pod**：

```bash
# 1. 看当前两副本
kubectl get pods -n bookstore -l app=order-service

# 2. 驱逐第一个（PDB ALLOWED=1，应成功 → 201）
POD1=<第一个 order pod 名>
kubectl -n bookstore create --raw \
  "/api/v1/namespaces/bookstore/pods/$POD1/eviction" \
  -f - <<EOF
{"apiVersion":"policy/v1","kind":"Eviction","metadata":{"name":"$POD1","namespace":"bookstore"}}
EOF
# 预期：{"kind":"Status",...,"code":201}

# 3. 立即驱逐第二个（可用副本将跌破 minAvailable=1 → 应被挡）
POD2=<第二个 order pod 名>
kubectl -n bookstore create --raw \
  "/api/v1/namespaces/bookstore/pods/$POD2/eviction" \
  -f - <<EOF
{"apiVersion":"policy/v1","kind":"Eviction","metadata":{"name":"$POD2","namespace":"bookstore"}}
EOF
# 预期：Error from server (TooManyRequests): Cannot evict pod as it would violate the pod's disruption budget.
```

预期结果（Day 18 实测）：

```
第 1 步：Success (201)，ReplicaSet 立刻补位新 Pod
第 2 步：TooManyRequests 被挡，PDB ALLOWED DISRUPTIONS 显示 0
等补位：kubectl rollout status deploy/order-service -n bookstore → 成功
```

注意 heredoc 别嵌套进 `||` 分支（03 篇坑 6），一条命令一个 JSON。

### drain 演示（选做，风险自负）

```bash
# 只看 PDB 会不会挡（server 端干跑，不真驱逐）：
kubectl drain k3d-bookstore-server-0 --ignore-daemonsets \
  --delete-emptydir-data --dry-run=server

# 真 drain 的恢复命令（先背下来再执行！单节点 drain = 集群没有调度能力）：
kubectl uncordon k3d-bookstore-server-0
```

单节点集群上 drain 期间所有新 Pod 无法调度，**testing-guide 级演示到 dry-run 为止**，真 drain 留给多节点环境。

## 三、NetworkPolicy 三板斧

### 正向：白名单内的流量全通

```bash
# ① Gateway 入口（ingress 身份 → CNP 放行）
curl -s -H "Host: order.bookstore.local" http://localhost/health
curl -s -H "Host: admin.bookstore.local" http://localhost/health

# ② 下单全链路（order→book→postgres/redis/rabbitmq 全套白名单）
TOKEN=$(python3 - <<'EOF'
import hmac, hashlib, base64, json, time
def b64(d): return base64.urlsafe_b64encode(d).rstrip(b'=')
h = b64(json.dumps({"alg":"HS256","typ":"JWT"}).encode())
p = b64(json.dumps({"sub":"1","email":"test@example.com","username":"tester",
                    "exp":int(time.time())+3600}).encode())
s = b64(hmac.new(b"your-secret-key-change-in-production",
                 h+b'.'+p, hashlib.sha256).digest())
print((h+b'.'+p+b'.'+s).decode())
EOF
)
curl -s -X POST -H "Host: order.bookstore.local" -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"items":[{"book_id":1,"quantity":1}]}' http://localhost/api/v1/orders
# 预期：{"code":0,"data":{...,"status":"paid",...}}
```

### 反向：白名单外的流量被拒

```bash
# 起一个谁也不是的临时 Pod，打 postgres-order:5432（不在任何白名单里）
kubectl run zz-np-test --rm -i --restart=Never --image=curlimages/curl:latest \
  -n bookstore -- curl -s -m 5 -o /dev/null -w "%{http_code}" http://postgres-order:5432/
```

预期：**无 HTTP 状态码输出 + 连接超时**（curl exit 28，打印 `000`）——不是拒绝连接（那是 fast fail），是**静默丢包**（eBPF 直接 DROP，客户端只能等到超时）。

### Hubble 判决：看见 DROP 本身

```bash
# 一边跑上面的反向测试，一边观察（--timeout 覆盖测试时长）
kubectl exec -n kube-system ds/cilium -- \
  hubble observe --namespace bookstore --to-port 5432 --timeout 15s
```

预期判决（Day 18 实测原文）：

```
bookstore/zz-np-test:57646 (ID:28140) <> bookstore/postgres-order-...:5432 (ID:26963)
  policy-verdict:none INGRESS DENIED (TCP Flags: SYN)
bookstore/zz-np-test:57646 (ID:28140) <> bookstore/postgres-order-...:5432 (ID:26963)
  Policy denied DROPPED (TCP Flags: SYN)
```

两行各管一半：`INGRESS DENIED` 是策略引擎的判决，`DROPPED` 是数据面真的丢了包。**只看到 DENIED 没看到 DROPPED**（或反之）都值得警惕——说明判决和执行脱节。

### Hubble UI 肉眼看（可选）

浏览器开 http://localhost:12000（NodePort 直达），选 namespace `bookstore`：能看到 order→postgres 的流、被拒的流标红，以及 source/destination 身份。

## 四、Gateway source 身份实验（进阶复现）

想复现 02 篇的三组 ipBlock 对照实验：

```bash
# 临时白名单：ipBlock 0.0.0.0/0（看似无敌的写法）
cat <<'EOF' | kubectl apply -f -
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: zz-test-ipblock
  namespace: bookstore
spec:
  podSelector:
    matchLabels:
      app: order-service
  policyTypes: [Ingress]
  ingress:
    - from:
        - ipBlock:
            cidr: 0.0.0.0/0
EOF

curl -s -m 5 -H "Host: order.bookstore.local" http://localhost/health
# 预期：超时！hubble 看到 (ingress) 身份 INGRESS DENIED

# 清理实验
kubectl delete netpol zz-test-ipblock -n bookstore
```

注意：order-service 同时被 `allow-gateway`（CNP）放行着，CNP 与 NP 叠加——**如果这条实验通了**，说明 Cilium 的叠加语义变了，值得去读 release note（正常结果是不通：叠加语义是"任一放行即放行"，但 ipBlock 匹配不上 = 这条 NP 没放行，而 CNP 应该放行……所以这个实验的预期其实是 **200**——CNP 兜着呢）。

更干净的复现方式是先删 CNP 再测：

```bash
kubectl delete ciliumnetworkpolicy allow-gateway-to-order -n bookstore
# 此时 ipBlock 0.0.0.0/0 是唯一放行规则 → 预期超时 + DENIED
kubectl apply -f k8s/network/allow-gateway.yaml   # 测完务必恢复！
```

## 五、常见问题排查

### 1. HPA 一直 `<unknown>`

```bash
kubectl top nodes                  # 不通 → metrics-server 问题
kubectl -n kube-system get pods -l k8s-app=metrics-server
kubectl -n kube-system logs deploy/metrics-server --tail=20
```

k3s 内置 metrics-server 通常不会坏；若被误删，`kubectl apply` 不了就重启 k3s 节点。

### 2. 压测打了半天 HPA 不动

按顺序排查：

```bash
# ① 指标在不在动
kubectl top pod -n bookstore -l app=order-service
# ② 分母够不够小：利用率 = 用量/requests。requests 150m 时需要 >105m 才触发
kubectl get deploy order-service -n bookstore -o jsonpath='{.spec.template.spec.containers[0].resources}'
# ③ 并发不够就加：task k8s-load 60 120（60 并发 × 120 秒）
# ④ 实在顶不动：把 HPA target 降到 50% 试试（单节点局限，文档如实记录即可）
```

最常见原因：**库存扣穿后下单全走错误分支**，CPU 顶不上去——回第一节重新 INSERT `stock=100000`。

### 3. apply 脚本后副本数"回退"

HPA 与 apply 抢 replicas（03 篇坑 3）。确认 HPA 还在：

```bash
kubectl get hpa -n bookstore   # 在 → 无需处理，HPA 按指标重新接管
# 不在（被 delete 了）→ kubectl apply -f k8s/autoscaling/hpa.yaml
```

### 4. Gateway 突然 `connection timeout` / 503

Day 18 最大坑的复发信号。查判决：

```bash
kubectl exec -n kube-system ds/cilium -- \
  hubble observe --namespace bookstore --to-port 8080 --timeout 5s | grep DENIED
```

- 看到 `(ingress) ... DENIED` → gateway 放行规则丢了/写错了：
  ```bash
  kubectl apply -f k8s/network/allow-gateway.yaml   # 必须是 CNP，不是标准 NP
  kubectl get ciliumnetworkpolicy -n bookstore
  ```
- 没有 DENIED → 查 Gateway 本身（Day 17 排障手册 1~3 条）

### 5. Pod 不 Ready / 探针反复失败

default-deny 误杀探针的可能（Day 18 实测未发生，但要会排）：

```bash
kubectl describe pod <pod> -n bookstore | grep -A5 Events   # 看 probe failure
kubectl exec -n kube-system ds/cilium -- \
  hubble observe --namespace bookstore --to-label app=<app> --timeout 5s | grep DENIED
```

- 探针流量被 DENIED → `allow-debug.yaml` 没 apply 或网段写错
- 快速止血：`kubectl delete networkpolicy default-deny-ingress -n bookstore`（只删兜底，白名单还在）
- 彻底回滚：`kubectl delete networkpolicy -n bookstore && kubectl delete ciliumnetworkpolicy -n bookstore`

### 6. 驱逐被挡 / drain 卡住

- 驱逐返回 `TooManyRequests` → **PDB 在正常工作**，不是故障；等补位完成（`ALLOWED DISRUPTIONS` 回到 ≥1）再驱下一个
- drain 卡死（单节点）→ `kubectl uncordon k3d-bookstore-server-0`
- 想解开 PDB：`kubectl delete pdb <name> -n bookstore`（删了就没有闸门了，想清楚）

### 7. `kubectl get netpol` 看不到 gateway 放行

正常——它是 CiliumNetworkPolicy，另一个资源类型：

```bash
kubectl get ciliumnetworkpolicy -n bookstore
```

`kubectl get netpol` 只列标准 NetworkPolicy。test 子命令两样都查。

## 清理

```bash
task k8s-delete          # 删整个集群
# 或只回滚 Day 18 的改动（保留 Day 17 集群）：
kubectl delete networkpolicy -n bookstore
kubectl delete ciliumnetworkpolicy -n bookstore
kubectl delete hpa,pdb -n bookstore
```

## 下一步学习建议（路线图）

- **Day 19**：Helm Charts 打包——本日手写的 13 条 NP + HPA + PDB 正好是 values 模板化的第一批素材
- **Day 20**：监控栈——book:9093 的 metrics 白名单已预留，Prometheus 直接来抓
- **Day 21**：认证体系——Oathkeeper ForwardAuth 挂 Gateway listener（Gateway API 的 `ReferenceGrant` + ext-auth 为它留的位）
- **Day 22**：Cilium Service Mesh——本日用到的 CiliumNetworkPolicy 只是 L3 身份放行，L7 授权（按 HTTP 方法/路径的 `fromToRules`）在那天展开

> Day 18 遗留（如实记录）：Egress 白名单未做；CNP 的 L7 能力未用；LimitRange/ResourceQuota 未引入；HPA 只有 CPU 指标（内存/自定义指标留 Day 20 之后）。
