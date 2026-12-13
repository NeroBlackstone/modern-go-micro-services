# Day 20 - 架构设计：一个 Collector，两个 Release

## 本日改造全景

```
Day 19 结束                              Day 20 结束
┌────────────────────────────┐          ┌─────────────────────────────────┐
│ charts/bookstore 1 个 Release│          │ charts/bookstore   52 资源       │
│  · 51 资源                  │   ──▶    │   （+grafana-route，跨 ns 指向    │
│  · traces 直连 tempo        │          │    monitoring 的 grafana）       │
│  · metrics 靠抓（实际没人抓） │          │ charts/monitoring  25 资源  ←新  │
│  · 日志 = kubectl logs      │          │   otelcol(DS) + prometheus +     │
│  · zap 日志                 │          │   tempo + loki + grafana         │
│                             │          │   （独立 Release，-n monitoring） │
│                             │          │ 服务：OTLP 推 traces+metrics、   │
│                             │          │   slog JSON 日志、/metrics 已删  │
└────────────────────────────┘          └─────────────────────────────────┘
```

资源账本（`helm template` 渲染实数）：

| Release | Kind 分布 | 合计 |
|---|---|---|
| **bookstore**（51 → 52） | Deploy 7 / Svc 7 / CM 6 / Secret 6 / NP 11 / CNP 2 / PVC 4 / HPA 2 / PDB 3 / Gateway 1 / **HTTPRoute 3**（+grafana-route） | **52** |
| **monitoring**（新） | ConfigMap 7 / Deployment 4 / Service 5 / PVC 4 / DaemonSet 1 / ServiceAccount 1 / ClusterRole 1 / ClusterRoleBinding 1 / ReferenceGrant 1 | **25** |

## 决策 1：第二个 Chart、第二个 Release，不塞进 bookstore

Day 19 花了一整篇论证"单 chart"，Day 20 为什么不把监控栈塞进 `charts/bookstore`？因为判据（01 篇 day19：**"永远一起改、一起发的才进同一个 chart"**）这次给出了相反的答案：

```
bookstore 的东西                      monitoring 的东西
├─ 生命周期：跟着业务下线              ├─ 生命周期：集群级设施
│  （helm uninstall bookstore 该全删）  │  （uninstall bookstore 时监控必须活着，
│                                      │   否则下线瞬间变黑盒）
├─ 命名空间：bookstore                 ├─ 命名空间：monitoring
│  （网络策略 default-deny 管着它）      │  （无网络策略，且要被跨 ns 引用）
└─ 变更节奏：随业务代码发版              └─ 变更节奏：组件升级（Grafana 13.x 等）
```

**两者的耦合点被压缩到一根线**：bookstore chart 的 `grafana-route` HTTPRoute → monitoring chart 的 `grafana` Service。除此之外零耦合——连 `OTLP_ENDPOINT: otelcol.monitoring:4318` 都是环境变量注入的字符串，不是 chart 间引用。

```
helm upgrade bookstore  -n bookstore    # 业务面
helm upgrade monitoring -n monitoring   # 观测面（deploy 脚本 Step 5b 顺序执行）
```

**什么时候该合**：如果监控栈只服务这一个应用、随它同生共死，合进去省一个 release。本仓库选择分开，主要是教学上要演示"集群级设施 vs 应用级工作负载"的边界——这也和 Day 19 决策 4（namespace 不进 chart）的逻辑同源：**生命周期不同的东西不进同一个 release**。

## 决策 2：指标从"拉"反转为"推"（本日最大反转）

Day 18/19 文档白纸黑字写着"Day 20 Prometheus 抓 book:9093，白名单已预留"，本日实际落地的是反方向：

```
计划（拉）                                实际（推）
prometheus ──scrape──▶ :9093/metrics     服务 ──OTLP──▶ collector ──remote write──▶ prometheus
                                             └── 同一个 endpoint 还送 traces
```

三个理由，重要性递减：

1. **traces/metrics 配置收编**。原来 `tracing.endpoint`（traces 专用）+ 抓取配置（metrics 专用）两套；现在一个 `otlp.endpoint` 键管两路（`config.go` 里 `Tracing` 结构体直接改名 `OTLP`）。
2. **网络策略不用为抓取开口子**。拉模型里 Prometheus 得进 book:9093 的白名单（"谁能抓我"是矩阵里新的一类）；推模型里服务只出不进，9093 策略退化成纯健康检查。
3. **后端增减零改服务**。今天 Prometheus、明天加个 VictoriaMetrics，只改 Collector 的 exporter 段。

代价（如实记录）：

- **推送异步**：Collector 未就绪时丢首批数据（客户端自动重试，实际只看到启动瞬间的 `connection refused`）
- **`up{job}` 语义弱化**：服务存活不再有 scrape 天然暴露，改由 Collector 管道指标 + 业务请求指标间接反映
- **9093 端点成为半孤儿**：`/metrics` 路由已删（promhttp default registry 里没有任何 OTel 指标，端点是空的），端口本身留给 `/health` 探针

## 决策 3：Collector 用 DaemonSet，不拆 Agent/Gateway 两层

```
方案 A（本日）：DaemonSet 单体                方案 B（多节点标准式，未做）
每节点一份 Collector                          Agent(DaemonSet) → Gateway(Deployment)
├─ filelog 读的是节点本地                       ├─ 日志在节点侧先收
│  /var/log/pods，天然每节点一份                 ├─ 跨节点聚合在 Gateway 做
├─ OTLP Service 指向 DaemonSet Pod             ├─ 服务只连 Gateway（稳定 VIP）
│  （单节点 k3d 下等效网关）                      └─ 高可用：Gateway 多副本
└─ k8sattributes 的 node_from_env_var
   让它只 watch 本节点 Pod（省 API 压力）
```

单节点 k3d 上方案 B 的收益为零（Agent 和 Gateway 会落在同一个节点），所以选 A，**留作升级点写在模板注释里**。

`k8sattributes` 的 Pod 关联顺序是本日一个精细设计：

```
① resource_attribute: k8s.pod.name + k8s.namespace.name   ← logs 走这条
   （container operator 已从日志文件路径提取出 Pod 名）
② connection（连接 IP = 发送方 Pod IP）                     ← OTLP traces/metrics 走这条
```

两条路各归各的，第一条匹配不上才落第二条——顺序反了的话 OTLP 遥测会因为缺少 resource attribute 而关联失败。

## 决策 4：Prometheus 角色降级——从"抓取者"变"纯 TSDB"

```
Day 19 的 prometheus.yml              Day 20 的 prometheus.yml
scrape:                              scrape:
  book-service:9093                    prometheus（只剩自己）
  order-service:8080
  traefik:8080                       写入（两路 remote write）:
                                        ← collector 的 prometheusremotewrite
                                        ← tempo metrics_generator 回写
                                        （span metrics / service graphs）
                                      前置：--web.enable-remote-write-receiver
```

三条线各管一段：

- **业务指标**：服务 → OTLP → Collector → remote write
- **基础设施指标**（cilium:9962 / hubble:9965 / tempo / collector 自身）：Collector 的 prometheus receiver **代抓** → 同一条 remote write 管道——抓取职责没有消失，只是从 Prometheus 挪到了 Collector，统一享受 k8sattributes 富化
- **span metrics**：Tempo 的 `metrics_generator` 直接 remote write 回 Prometheus（`http.method`/`http.target` 维度）——**不经过 Collector**，这是唯一一条旁路

注意 `configs/prometheus.yml` 头注释里那句警告：**OTLP 推送后再保留服务抓取 = 同名指标双份，`rate()` 直接翻倍**。删旧 job 不是洁癖，是正确性。

## 决策 5：Grafana 跨命名空间暴露——ReferenceGrant 建在被引用侧

```
HTTPRoute grafana-route          Gateway            grafana Service
（bookstore ns，与 Gateway 同 ns）  （bookstore ns）      （monitoring ns！）
        │                                            ▲
        └──────── backendRef: monitoring/grafana ────┘
                        │
              跨 ns 引用必须有 ReferenceGrant
              且 Grant 必须建在【被引用资源】的 ns = monitoring
              （charts/monitoring/templates/gateway/referencegrant.yaml）
```

由此推出**两处开关同生共死**的约定（写在两边 values 注释里）：

```yaml
# charts/bookstore/values.yaml
grafanaRoute: { enabled: true, namespace: monitoring, ... }
# charts/monitoring/values.yaml
gatewayReferenceGrant: { enabled: true, fromNamespace: bookstore }
```

只开一边的后果：只开 route = envoy 拒绝 backendRef，Grafana 入口 500/404；只开 grant = 路由不存在，同样不通。`task k8s-test` 第 5.2 段就是这条链路的端到端验证。

另一个容易忽略的点：**Grafana 后端 Pod 不受 bookstore 的 default-deny 管**——它在 monitoring 命名空间，那里没有网络策略（Day 18 的 13 条全在 bookstore）。跨命名空间访问天然穿过了业务面的白名单体系，这是把监控放独立 ns 的隐性收益。

## 决策 6：zap → slog，日志升级为"结构化的遥测原料"

01 篇讲了动机（filelog 的 `json_parser` 要吃 JSON、砍依赖），这里记边界：

| 动 | 不动 |
|---|---|
| 16 个文件的 logger 类型和调用点 | 日志的**内容和时机**（一条不多一条不少） |
| `logger.Fatal` → `logger.Error` + `os.Exit(1)`（slog 无 Fatal） | 中间件的字段名（status/method/path 不变） |
| `go.mod` 删 zap、删 prometheus exporter | `internal/metrics` 的 OTel instruments（只是换了导出通道） |

**刻意保留**：`/health` 端点、book-service 9093 端口（探针在用）、`internal/middleware/metrics.go`（OTel 指标埋点，本日只是换了它的出口）。

## Compose 侧：同一模型的最小平移

K8s 的三管道在 Compose 里平移成（`configs/otel-collector-compose.yml`）：

```
traces : otlp ──▶ batch ──▶ otlp/tempo       （compose 版用 otlp 不是 otlphttp——
metrics: otlp + prometheus(traefik) ──▶       两边 exporter 选型不同，03 篇坑 5 讲）
          batch ──▶ prometheusremotewrite
logs   : ✗ 没有（compose 没有 Loki，日志留在 docker logs）
```

差异三处，都是环境使然：无 logs 管道（无 Loki）、多代抓 traefik（compose 独有组件）、tempo 的 4318 不再映射宿主机（OTLP 入口换成了 otelcol:4318，调试直连 `curl localhost:4318`）。

`compose.yml` 还有个拓扑细节：**prometheus 刻意不 `depends_on` otelcol**——otelcol 已经 depends_on prometheus，反向一加就成环，compose 直接拒绝启动。Collector 推送失败会自动重试，启动顺序无所谓。

## 范围红线（明确不做）

- ❌ **Alertmanager / 告警通知**：`alert-rules.yml` 规则文件在，但没有 Alertmanager——规则评估了也没人收（挂账）
- ❌ **Collector Agent/Gateway 两层拆分** → 多节点集群时再做（决策 3 的升级点）
- ❌ **日志的 trace_id 自动关联**（slog 里手动带 trace_id 进 context 的活）→ 留作扩展
- ❌ **TLS / 认证**：OTLP 明文、Grafana admin/admin、Loki `auth_enabled: false` → 教学环境红线同 Day 14，生产走 Vault 那条线
- ❌ **改业务逻辑**：slog 迁移是机械替换，业务代码零变化

## 路线图更新

```
Day 19  Helm Charts 打包           ✅ 上日（23 份清单 → 1 chart，51 资源）
Day 20  监控栈                     ✅ 本日（+monitoring chart 25 资源，三信号收敛）
Day 21  认证体系（Oathkeeper ForwardAuth 挂 Gateway listener）
Day 22  Cilium Service Mesh（L7 授权：CNP 的 fromToRules/HTTP 规则）

Day 20 挂账（如实记录）：
  · Alertmanager 缺席，alert-rules 是"写了没人收"的状态
  · 指标推模型的 up{} 语义弱化，服务存活监控待补（Collector 管道指标可作起点）
  · Collector Agent/Gateway 分层、多副本 HA 未做（单节点无意义）
  · compose 侧无 Loki，日志链路只有 K8s 版有
  · Grafana 看板只有迁入的 2 个，未针对新指标（span metrics 等）新建
```

下一步：chart 逐文件讲解、服务侧改造、全部实测坑记录（03 篇）。
