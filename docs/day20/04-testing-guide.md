# Day 20 - 测试与验证指南

## 前置条件

Day 20 新增一个 Release 和一批镜像，两种入口：

```bash
# 路径 A：一步到位（全新或存量集群都行，脚本幂等）
task k8s-deploy
#   = 集群检查 → CRDs → Cilium(含 hubble.metrics) → 构镜像
#     → lint(bookstore+monitoring) → helm upgrade ×2 → 等 Collector Ready

# 路径 B：镜像/集群已就绪，只走升级（本日实测路径）
helm lint charts/bookstore && helm lint charts/monitoring
helm upgrade --install monitoring charts/monitoring -n monitoring \
  --create-namespace --force-conflicts --wait --timeout 5m
kubectl wait --for=condition=ready pod -l app=opentelemetry-collector -n monitoring --timeout=120s
helm upgrade --install bookstore charts/bookstore -n bookstore \
  --force-conflicts --wait --timeout 5m
```

> 首装可能撞上 `context deadline exceeded`（镜像拉取 + Grafana 启动慢，03 篇坑 18）——`--wait` 失败不等于装坏，看 `helm history`：资源可能已就位，重跑一次即过。存量集群的 `--force-conflicts` 理由同 Day 19 坑 2。

## 验证检查清单

### 1. 渲染体检（不碰集群）

```bash
task k8s-lint
```

预期：`bookstore 渲染通过：52 个资源` + `monitoring 渲染通过：25 个资源`。数字对不上 = 有模板被 `enabled` 误关（最常见：`grafanaRoute` / `grafana.enabled` / `gatewayReferenceGrant`）。

### 2. 两个 Release 状态

```bash
helm list -A
```

预期：`bookstore`（bookstore ns）和 `monitoring`（monitoring ns）都是 `STATUS: deployed`。

### 3. 一键冒烟（六段）

```bash
task k8s-test
```

第 5 段是本日新增的监控栈冒烟，7 步：

| 步 | 验什么 | 预期 |
|---|---|---|
| 5.1 | prometheus/tempo/loki/grafana Deployment + otelcol DaemonSet 就绪 | 5 组件全 Ready |
| 5.2 | Grafana 经网关的端到端（跨 ns backendRef + ReferenceGrant） | `/api/health` → `database: ok` |
| 5.3 | 灌 3 次业务流量 + 等一个推送周期（25s > 15s PeriodicReader） | 脚本自动 sleep |
| 5.4 | Prometheus ← OTLP 指标链路 | 查 `http_requests_total` 返回 success |
| 5.5 | Collector 代抓 cilium:9962（Hubble 接入 Day 17 兜底验证） | `up{job="cilium"}` **= 1** |
| 5.6 | Loki ← filelog 日志链路 | `/labels` 含 `k8s_namespace_name` |
| 5.7 | Tempo ← OTLP traces 链路 | `/api/search` 返回 trace |

**六段全过才算过。**

### 4. 三路信号手工深查（Grafana 之外的原始验证）

```bash
# 指标：五类目标全部 up=1（prometheus 自己 + 代抓的四类）
kubectl exec -n monitoring deploy/prometheus -- wget -qO- \
  'http://localhost:9090/api/v1/query?query=up' | python3 -m json.tool
# 实测：prometheus/tempo/cilium:9962/hubble:9965/otelcol 全 =1

# 业务指标带着 k8sattributes 富化的标签
kubectl exec -n monitoring deploy/prometheus -- wget -qO- \
  'http://localhost:9090/api/v1/query?query=http_requests_total'
# 实测：{service="order-service", status="200", ...} 有样本

# 日志：Loki 标签 + 真实内容
kubectl exec -n monitoring deploy/prometheus -- wget -qO- \
  'http://loki:3100/loki/api/v1/labels'
# 实测：["k8s_container_name","k8s_deployment_name","k8s_namespace_name",
#        "k8s_pod_name","service_name"]

# 链路：Tempo 搜索
kubectl exec -n monitoring deploy/prometheus -- wget -qO- \
  'http://tempo:3200/api/search?limit=5'
# 实测：order-service / admin-service 的 GET /health trace
```

> 为什么都借 prometheus Pod 当客户端：loki/tempo 是 distroless 镜像，没有 wget（03 篇坑 16）。

### 5. Grafana UI 联动（人肉看一遍）

```bash
curl -H 'Host: grafana.bookstore.local' http://localhost/api/health
# 打开 http://localhost/ 登录 admin/admin（values 里声明的教学密码）
```

- **Explore → Loki**：查 `{k8s_namespace_name="bookstore"}`，确认 JSON 日志字段摊开（level/method/path 可单独筛选）
- **Explore → Tempo**：随便开一条 trace，点 span 的 **Logs** 联动 → 跳到 Loki 对应日志（tracesToLogsV2，Day 8 占位今天才真成立）
- **Dashboards → Bookstore 文件夹**：observability / fault-tolerance 两个看板有数据

### 6. 业务链路（与 Day 18/19 相同，确认没被本日改坏）

```bash
# 下单全链路（Day 19 04 篇同款 token 生成 + POST）
curl -s -X POST -H "Host: order.bookstore.local" -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"items":[{"book_id":1,"quantity":1}]}' http://localhost/api/v1/orders
# 预期：{"code":0,"data":{...,"status":"paid",...}}
```

顺带在 Tempo 里搜这笔订单的 trace：能看到 order → book 的 gRPC 跨服务 span（`k8s.pod.name` 都在）。

## 实验 1：切断一条管道，看断言是否报警（理解"验数据不验协议"）

```bash
# 临时把 Collector 的 traces 导出指错（模拟坑 5 的错配）
helm upgrade monitoring charts/monitoring -n monitoring \
  --set otelcol.image.tag=nonexistent --force-conflicts
# Pod 起不来 → 5.1 立即 error（组件就绪断言）
# 恢复：
helm upgrade monitoring charts/monitoring -n monitoring --force-conflicts --wait
```

重点观察：**5.4-5.7 每一步断言的都是查询结果里的数据**（`up=1`、`http_requests_total` 出现、labels 列表含关键标签），不是 HTTP 200——03 篇坑 14 的教训固化在脚本里。

## 实验 2：改配置 → checksum → 滚动（Day 19 机制在新 chart 上复验）

```bash
# 改 Collector 配置（files/otel-collector.yml 是 .Files.Get，checksum 照常生效）
# 例如给 metrics 管道的 batch timeout 改个值，然后：
helm upgrade monitoring charts/monitoring -n monitoring --force-conflicts --wait

kubectl get ds opentelemetry-collector -n monitoring \
  -o jsonpath='{.spec.template.metadata.annotations.checksum/config}'
# 哈希变了 → DaemonSet 滚动 → 日志断点续传（file_storage extension）不丢位置
```

## 实验 3：两处开关同生共死（02 决策 5 的反向验证）

```bash
# 只关 route、留着 grant → 入口应该断
helm upgrade bookstore charts/bookstore -n bookstore \
  --set grafanaRoute.enabled=false --force-conflicts --wait
curl -sf -H 'Host: grafana.bookstore.local' http://localhost/api/health
# 预期：失败（404/500）—— HTTPRoute 不存在

# 恢复
helm upgrade bookstore charts/bookstore -n bookstore --reuse-values \
  --set grafanaRoute.enabled=true --force-conflicts --wait
curl -sf -H 'Host: grafana.bookstore.local' http://localhost/api/health   # ok
```

只关 grant 的反向实验同理（`--set gatewayReferenceGrant.enabled=false` on monitoring）：路由还在但 envoy 拒绝跨 ns backendRef。**两边都开才通**——这就是 values 注释里"两处开关要同生共死"的含义。

## 实验 4：`/metrics` 端点确已删除

```bash
# 部署新镜像后（下次 task k8s-deploy 构建生效）：
kubectl exec -n bookstore deploy/order-service -- \
  wget -qO- -e 'http://localhost:8080/metrics' 2>&1 | head -3
# 预期：404（路由已删）
# 对照 /health 仍然 200——删的只是空壳指标端点
```

（当前集群跑的还是删除前的镜像，本实验待下次构建后复验——如实记录。）

## 常见问题排查

### 1. `task k8s-test` 第 5.2 段失败（Grafana 入口不通）

```bash
kubectl get referencegrant -n monitoring        # Grant 在不在（必须在 monitoring！）
kubectl get httproute -n bookstore              # grafana-route 在不在
kubectl get svc -n monitoring                   # grafana Service 在不在
kubectl get pods -n monitoring -l app=grafana   # Pod 起没起（坑 11：OOMKilled？）
```

### 2. 第 5.4 段：Prometheus 里没有业务指标

```bash
# ① Collector 管道活着吗（自身指标）
kubectl exec -n monitoring deploy/prometheus -- wget -qO- \
  'http://localhost:9090/api/v1/query?query=up%7Bjob%3D%22otelcol-contrib%22%7D'
# ② 服务在推吗
kubectl logs -n bookstore -l app=order-service --tail=20 | grep -i "failed to upload"
# 常见：启动瞬间 connection refused 是正常的（坑 15）；持续失败查 OTLP_ENDPOINT
# ③ remote write 接收器开了吗（坑 8）
kubectl get cm prometheus-config -n monitoring -o yaml | grep -A2 args || \
kubectl get deploy prometheus -n monitoring -o jsonpath='{.spec.template.spec.containers[0].args}'
```

### 3. 第 5.5 段：`up{job="cilium"}` 不是 1

```bash
# Cilium 的 prometheus.enabled 和 hubble.metrics 要在装 Cilium 时就开（deploy Step 3）
helm get values cilium -n kube-system | grep -E "prometheus|hubble.metrics"
# 改了要重装 Cilium：helm upgrade cilium ...（或 delete 后重新 deploy）
# 端口别搞混：9962=cilium agent，9965=Hubble（坑 10）
```

### 4. 第 5.6 段：Loki 没有 `k8s_namespace_name` 标签

```bash
kubectl logs -n monitoring -l app=opentelemetry-collector --tail=50
# 常见三连（03 篇坑 1/3/4）：
#   fileconsumer_open_files=0 → include 路径少写一级（坑 1）
#   invalid character 'x'     → json_parser 没守住卫（坑 3）
#   detected_level=unknown    → severity 映射缺大写键（坑 4）
```

### 5. Grafana Pod 无限重启 / `--wait` 超时

`kubectl describe pod -n monitoring -l app=grafana | grep -A3 State`——`OOMKilled` 就是坑 11（limit 提到 512Mi）。首装拉镜像慢则是坑 18，重跑即可。

### 6. 指标"永远差一批"（时多时少）

两路 remote write 有一路 403：查 `--web.enable-remote-write-receiver`（坑 8）。Tempo 的 span metrics 回写和 Collector 的业务指标**共用**这个开关，症状是两类指标不同步缺失。

### 7. `helm list -A` 只有一个 release

monitoring 是 Step 5b 装的——单独跑 `bash scripts/k8s-deploy.sh deploy` 或按"前置条件路径 B"手工 upgrade。

### 8. 想看 Collector 日志

```bash
task k8s-logs otelcol        # 脚本 case 表已认识 otelcol/prometheus/tempo/loki/grafana
```

## 清理

```bash
task k8s-delete              # 删整个集群（两个 release 随集群消失）
# 或只拆监控栈（保留业务面）：
helm uninstall monitoring -n monitoring
# PVC 因 resource-policy: keep 幸存；业务的 OTLP 推送开始 connection refused
# 但请求路径不受影响（03 篇回滚手册 ④：拆监控 = 变盲不变挂）
```

## 下一步学习建议（路线图）

- **Day 21**：认证体系——Oathkeeper ForwardAuth 挂 Gateway listener；`ReferenceGrant` 的清单模式本日已打样，ForwardAuth 的 ext-auth 清单照这个路子进 chart
- **Day 22**：Cilium Service Mesh——L7 授权；本日 Collector 代抓的 hubble:9965 指标正好用来观察 L7 策略生效
- 自行扩展：Alertmanager 接上 `alert-rules.yml`（本日最大挂账）；给 span metrics 新建 Grafana 看板；Collector Agent/Gateway 分层；slog 里手动带 trace_id 实现日志↔链路互查

> Day 20 遗留（如实记录）：Alertmanager 缺席（规则写了没人收）；指标推模型下 `up{job}` 服务存活语义弱化待补；Compose 路径仅静态验证（`docker compose config` 通过，未起栈实测）；`/metrics` 删除待下次构镜像部署后复验；Grafana 看板只有迁入的 2 个；Collector 单 DaemonSet 无 HA（单节点无意义）；Loki/Tempo/Grafana 数据保留策略未调（默认值）。
