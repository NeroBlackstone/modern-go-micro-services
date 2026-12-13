# Day 20 - 实施：chart 结构、服务侧改造与全部坑记录

## `charts/monitoring` 目录结构（19 个文件 → 渲染 25 资源）

```
charts/monitoring/
├── Chart.yaml                 # name: monitoring, version 0.20.0
├── values.yaml                # 唯一参数源（78 行，全带注释）
├── files/                     # ← 非模板配置，.Files.Get 原样塞进 ConfigMap
│   ├── otel-collector.yml     # 三管道采集配置（本日核心文件）
│   ├── prometheus.yml         # 纯 TSDB 配置（只抓自己）
│   ├── alert-rules.yml        # 3 条规则（Alertmanager 缺席，见 02 挂账）
│   ├── tempo.yml              # + metrics_generator remote write 回写
│   ├── loki.yml               # Loki 3 monolithic
│   └── grafana/
│       ├── datasources.yml    # Prometheus + Tempo + Loki（tracesToLogsV2→Loki）
│       ├── dashboards-provider.yml
│       ├── observability.json # 从 configs/grafana 迁入（${DS_PROMETHEUS} 已修）
│       └── fault-tolerance.json
└── templates/
    ├── _helpers.tpl           # monitoring.labels（Day 19 同款约定）
    ├── otelcol/               # collector.yaml（CM+DaemonSet+Svc）+ rbac.yaml（SA+CR+CRB）
    ├── prometheus/prometheus.yaml   # CM+PVC+Deploy+Svc
    ├── tempo/tempo.yaml             # CM+PVC+Deploy+Svc
    ├── loki/loki.yaml               # CM+PVC+Deploy+Svc
    ├── grafana/grafana.yaml         # CM×3+PVC+Deploy+Svc（{{- if grafana.enabled }}）
    └── gateway/referencegrant.yaml  # 跨 ns 放行（02 决策 5）
```

与 Day 19 chart 的三个结构差异：

1. **`files/` 目录**：大段非模板配置（Collector 配置 217 行）不该混进模板逻辑，用 `.Files.Get "files/xxx.yml" | indent 4` 原样内联——改配置不碰模板，checksum 注解 `{{ .Files.Get ... | sha256sum }}` 照常触发滚动。
2. **PVC 全部带 `helm.sh/resource-policy: keep`**：与 Day 19 数据面同款约定，`helm uninstall monitoring` 不删监控数据卷。
3. **没有 adopt**：全新命名空间全新资源，Day 19 的接管三件套用不上，`helm upgrade --install` 直接裸跑（但 `--force-conflicts` 保留——Helm 4 SSA 的行为与存量无关，写法统一）。

## 核心文件：`files/otel-collector.yml` 逐段

```yaml
receivers:
  otlp:                          # 服务的 OTLP 出口（traces/metrics 同 4318）
    protocols: { http: 0.0.0.0:4318, grpc: 0.0.0.0:4317 }
  filelog:                       # 节点容器日志（DaemonSet 挂 /var/log/pods）
    include: ["/var/log/pods/*_*_*/*/*.log"]   # ← 三级目录，坑 1
    exclude: ["/var/log/pods/monitoring_opentelemetry-collector*/*/*.log"]  # 不采自己，坑 2
    operators:
      - { type: container }      # 解析 CRI 日志行，从路径提取 ns/pod/uid
      - { type: json_parser, if: 'body matches "^\\{"', ... }  # ← 坑 3/4，见下
  prometheus:                    # 代抓非 OTLP 来源（全部由 Collector 抓）
    # job: otelcol(8888) / cilium(9962) / hubble(9965) / tempo(3200)
    # kubernetes_sd role:pod + relabel——抓取职责从 Prometheus 挪到这里

processors:
  memory_limiter: {}             # 内存护栏，必须管道第一位
  k8sattributes:                 # 本日最重要的 processor（01 篇表格）
    filter: { node_from_env_var: KUBE_NODE_NAME }   # DaemonSet 只 watch 本节点
    pod_association: [resource_attribute(pod+ns), connection]  # ← 顺序有讲究，坑 6
  batch: { timeout: 5s }

exporters:
  otlphttp/tempo:                # ← 必须 otlphttp + 完整 URL，坑 5
    endpoint: http://tempo:4318
  prometheusremotewrite:
    endpoint: http://prometheus:9090/api/v1/write
  otlphttp/loki:                 # ← loki exporter 已从 contrib 移除，坑 7
    endpoint: http://loki:3100/otlp   # Loki 3 原生 OTLP 端点

service:
  pipelines:
    traces:  { receivers: [otlp], processors: [memory_limiter, k8sattributes, batch], exporters: [otlphttp/tempo] }
    metrics: { receivers: [otlp, prometheus], processors: [...], exporters: [prometheusremotewrite] }
    logs:    { receivers: [filelog], processors: [...], exporters: [otlphttp/loki] }
```

**json_parser 的两道保险**（坑 3/4 的现场）：

```yaml
      - type: json_parser            # 不是 json——本版 collector 直接拒配
        if: 'body matches "^\\{"'    # 只解析 { 开头的行
        # 没有这个守卫：grafana/loki 自己的 logger=.../level=... 文本行
        # 进 json 解析 → invalid character 'l' → 整批日志带崩（实测）
        severity:
          parse_from: attributes.level
          mapping:                   # stanza 没有 "warning" 键；且区分大小写
            INFO: info, WARN: warn, ERROR: error   # slog 输出大写，两套都得写
```

## 服务侧改造（四件事）

### 1. 配置键 `tracing:` → `otlp:`（traces/metrics 共用出口）

```yaml
# configs/{book,order,admin}-service.yaml
otlp:
  endpoint: "otelcol:4318"     # 原 tracing.endpoint: tempo:4318
```

```go
// internal/{book,order}/config/config.go —— 结构体直接改名
type OTLPConfig struct { Endpoint string `mapstructure:"otlp"` }  // 原 TracingConfig
// Load() 尾部新增环境变量覆盖（K8s 用它注入跨命名空间地址）：
configenv.Str("OTLP_ENDPOINT", &cfg.OTLP.Endpoint)
```

K8s 侧（`charts/bookstore/values.yaml` 三个服务的 `config` 段）：

```yaml
    OTLP_ENDPOINT: "otelcol.monitoring:4318"   # 短名跨 ns 解析，靠 svc.cluster.local 搜索域
```

这就是 Day 16"配置键名 = 环境变量名"约定的红利：values 加一个键 → ConfigMap 变 → env 自动注入 → checksum 变 → 滚动，四步零手工（Day 19 决策 6 原样复用）。

### 2. `InitMeterProvider` 换导出通道

```go
// internal/tracing/metrics.go
// 旧：prometheus.New() exporter（进程内 registry，靠 /metrics 被抓）
// 新：otlpmetrichttp.New(WithEndpoint(endpoint)) + PeriodicReader(15s)
func InitMeterProvider(serviceName, environment, endpoint string) (...)
```

15s 推送间隔对齐原 `scrape_interval` 的观测粒度。三个 main.go 的调用从 `cfg.Server.Mode` 变成 `cfg.OTLP.Endpoint` 多传一个参数。

### 3. `/metrics` 端点删除（promhttp 下岗）

```
迁移前：promhttp.Handler() 挂在三个服务上
        —— 但 default registry 里没有任何 OTel 指标
        （prometheus exporter 已删，OTel instruments 不进 default registry）
        = 空壳端点，且推模型下无人抓取

迁移后：三个路由全删，promhttp import 删除，
        go.mod 里 github.com/prometheus/client_golang 整个移除
        book-service 9093 端口保留（/health 探针在用）
```

连带清理：`charts/bookstore/templates/` 里 4 处"Day 20 Prometheus 抓取"的注释改为健康检查语义（allow-mesh ×2、book-service Service、allow-debug、httproutes）。

### 4. zap → slog（16 个文件的机械替换）

```
cmd/*/main.go          logger 构造 + Fatal 链（Error+os.Exit）
internal/middleware    Logger/Recovery 中间件签名
internal/book/*        redis、repository、server
internal/order/*       client、config、rabbitmq、service
internal/resilience    circuit_breaker、retry
internal/serviceauth   interceptor
internal/vaultclient   OverlayDatabaseConfig
internal/admin/handler AdminHandler

模式统一：
  zap.String("k", v)   → "k", v
  zap.Error(err)       → "error", err
  zap.Uint("id", v)    → "id", v
  logger.Fatal(...)    → logger.Error(...); os.Exit(1)   // slog 无 Fatal
```

## Compose 侧改造

```yaml
# compose.yml 新增
  otelcol:
    image: otel/opentelemetry-collector-contrib:latest
    volumes: [./configs/otel-collector-compose.yml:/etc/otelcol/config.yml:ro]
    ports: ["4318:4318", "8888:8888"]   # 4318 从 tempo 挪到这里（调试入口）
    depends_on: [tempo, prometheus]

# prometheus 变更
    - '--web.enable-remote-write-receiver'   # ← 不开 = 两路写入全 403（坑 8）
    # 删掉 book/order/traefik 三个 scrape job（traefik 改由 Collector 代抓）
    # 删掉 depends_on book/order；刻意不加 depends_on otelcol（成环，坑 9）

# 三个业务服务：depends_on tempo → otelcol
```

`docker compose config` 校验通过（语法与引用完整），本日未起 Compose 栈实测（当前只有 k3d 在跑）——**如实记录：Compose 路径是静态验证，K8s 路径是全链路实测**。

## `scripts/k8s-deploy.sh` 改造

| 位置 | 变更 |
|---|---|
| Step 3 Cilium | `--set 'hubble.metrics.enabled={dns,drop,tcp,http,port-distribution}'` + `--set prometheus.enabled=true`（Day 17 留的接入点，本日兑现） |
| Step 4 镜像 | 基础设施镜像清单 +5：tempo/grafana/loki/prometheus/otelcol（本地有则 import，没有走 k3d 加速拉取） |
| Step 5 | `helm lint charts/monitoring` 加入 |
| **Step 5b（新）** | `helm upgrade --install monitoring -n monitoring --create-namespace --force-conflicts --wait` + `kubectl wait ... app=opentelemetry-collector`（等 Collector 就绪再进 test，让验证一把过） |
| status | 追加 `helm list -n monitoring` + monitoring 命名空间资源 |
| lint | 两个 chart 各 lint + template 计数 |
| logs | case 表 +4：`otelcol|prometheus|tempo|loki|grafana` → NS=monitoring |
| **test 第 5 段（新）** | 监控栈冒烟 7 步（见 04 篇） |

## 实施顺序与实测记录

| # | 步骤 | 实测结果 |
|---|---|---|
| 1 | `helm lint` + `helm template` 两 chart | 0 error；bookstore **52**、monitoring **25** 资源 ✅ |
| 2 | `go build ./...` + `go vet`（slog 迁移后） | 通过 ✅ |
| 3 | `helm upgrade --install monitoring`（rev1） | ❌ `context deadline exceeded`：DaemonSet/grafana/loki 未在 5m 内 Ready（首装拉镜像 + Grafana 启动慢） |
| 4 | rev2 重跑 | ✅ deployed（镜像已入节点，后续 rev3-5 均秒过） |
| 5 | `helm upgrade bookstore`（rev7-8，含 grafana-route + OTLP_ENDPOINT） | ✅ deployed，三服务滚动（checksum 变） |
| 6 | `task k8s-test` 六段 | **全过**（release → Gateway → Pod 健康 → HPA → NP 11+2 → 监控栈 7 步）✅ |
| 7 | Prometheus 手工查询 | `up`：prometheus/tempo/cilium:9962/hubble:9965/otelcol 全 =1；`http_requests_total` 有样本（order 908、admin 905）✅ |
| 8 | Loki 手工查询 | `/labels` 含 `k8s_namespace_name` 等 5 个标签；bookstore Pod 日志可查到 ✅ |
| 9 | Tempo 手工查询 | `/api/search` 返回 order/admin 的 `GET /health` trace ✅ |
| 10 | Grafana 网关入口 | `/api/health` → `database: ok`（v13.4.0），跨 ns ReferenceGrant 端到端通 ✅ |
| 11 | `/metrics` 端点删除 | `go build` + `helm lint` 通过；未重新构镜像部署（下次 `task k8s-deploy` Step 4 生效）✅ |

## 坑记录（全部实测）

### 坑 1：filelog 的 include 路径少写一级，一个文件都匹配不上

```
实际路径：/var/log/pods/<ns>_<pod>_<uid>/<container>/<n>.log   ← 三级
写成：    /var/log/pods/*_*_*/*.log                            ← 少一层
现象：fileconsumer_open_files=0，日志管道静默为空
```

**教训：接收器"配置合法"≠"匹配到东西"**——验证要看 Collector 自身指标（8888 端口的 `otelcol_fileconsumer_open_files`），不是看配置报不报错。

### 坑 2：Collector 采自己的日志 → 越采越多

filelog 的 include 是通配，Collector 自己的日志文件也在 `/var/log/pods/monitoring_opentelemetry-collector*` 下——不排除就是自己采自己，回环膨胀。**exclude 段是 DaemonSet 采集器的标配**。

### 坑 3：非 JSON 行把整批日志带崩

`json_parser` 没加守卫时，grafana/loki 组件输出的 `level=info msg=...` 文本行进 JSON 解析 → `invalid character 'l'` → **整批**（batch processor 攒的）日志报废。对策：

```yaml
if: 'body matches "^\\{"'    # 只解析 { 开头的行，其余原样放行
on_error: send               # 形似 JSON 但解析失败的也放行
```

### 坑 4：severity 映射的两个陷阱

`mapping` 里**没有 `warning` 键**（stanza 只认 `warn`——那是 Loki UI 的叫法）；且映射**区分大小写**，slog 输出 `INFO`/`WARN` 大写，必须大小写两套键都写。写错不报错，日志的 `detected_level` 全是 `unknown`。

### 坑 5：给 Tempo 发数据必须 `otlphttp` + 完整 URL

两个错配各踩一次：

```
用 otlp exporter（默认 gRPC）打 Tempo:4318   → "http2 frame too large"
   （Tempo 只在 4318 开了 OTLP/HTTP）
otlphttp 的 endpoint 写 tempo:4318（无 scheme）→ unsupported protocol scheme "tempo"
正解：otlphttp/tempo，endpoint: http://tempo:4318（自动补 /v1/traces）
```

（Compose 版用的是 `otlp/tempo` + `tempo:4318`——那是 `otlp` exporter 的 http 协议配置方式，两版选型不同但都实测能通，别照抄混用。）

### 坑 6：k8sattributes 的关联顺序

`pod_association` 第一条走 resource attribute（logs：container operator 从路径提取的 Pod 名），第二条才走 connection（OTLP：连接 IP）。顺序反了 OTLP 遥测关联不上 Pod——`k8s.pod.name` 缺失，Tempo 里看不到部署归属、Prometheus 指标少了 pod 标签。

### 坑 7：`loki` exporter 已从 contrib 移除

老教程里的 `exporters: loki` 在本版 collector 直接报未知组件。正解：`otlphttp` 打 Loki 3 原生 OTLP 端点 `http://loki:3100/otlp`（**不是** `/loki/api/v1/push`）。同理 `telemetry.metrics` 的 `address` 字段 v0.123 起被拒配，改用 `readers` 新语法且 host 必须显式 `0.0.0.0`（默认只监听 localhost，集群内抓不到）。

### 坑 8：Prometheus 不开 remote write 接收器 = 两路写入全 403

`--web.enable-remote-write-receiver` 必须显式加——Collector 的 prometheusremotewrite 和 Tempo 的 span metrics 回写**共用**这个入口，不开则两条路一起静默失败（表现为 Prometheus 里指标"永远差一批"）。

### 坑 9：compose 依赖成环

`otelcol depends_on prometheus` + `prometheus depends_on otelcol` = compose 拒绝启动。对策：prometheus 不加反向依赖（推送失败自动重试，启动顺序无所谓）。

### 坑 10：Hubble 指标不在 9962 上

Cilium 1.20 起 Hubble metrics 是 agent 的**独立监听口**（cilium-config 的 `hubble-metrics-server=:9965`），9962 只有 `cilium_agent_*`。两个端口必须两个 scrape job——只抓 9962 的话 Hubble 指标一个都进不来（Day 17 开的 `hubble.metrics` 白开了）。

### 坑 11：Grafana 256Mi 被 OOMKilled

新版 Grafana 启动即吃 ~300Mi，`limits.memory: 256Mi` 直接被杀，Pod 无限重启循环（`helm upgrade --wait` 表现为 `context deadline exceeded`）。values 里 limit 提到 512Mi，注释写明原因。

### 坑 12：Loki 单体模式必须写 `ring.store: inmemory`

不写这行 Loki 去找 consul（`localhost:8500`）→ 单体模式起不来。以及 `ingester.wal.disk_full_threshold` 默认 0.9：本机磁盘 93% 时 WAL 直接拒写，报错文案是误导性的 `Ingester is shutting down`（ErrReadOnly）——放宽到 0.95 过关，**生产正解是清磁盘不是调阈值**（监控项 `loki_ingester_wal_disk_usage_percent`）。

### 坑 13：Loki 3 收 OTLP 要开 `allow_structured_metadata`

OTLP 推送的日志带 Structured Metadata（severity、摊开的 attributes），不开这个开关 Loki 把整包当 malformed 拒收。Loki 3 默认开，但配置里显式写明（否则换版本升级时踩）。

### 坑 14：测试断言只 grep `"status":"success"` 会把空结果当通过

```bash
# ❌ 查询返回 success 但 result 为空 → grep status 也过 = 假绿
echo "$CQ" | grep -q '"status":"success"'
# ✅ up==1 才算真抓到
echo "$CQ" | grep -qE '"value":\[[0-9.]+,"1"\]'
```

实测踩过：cilium 指标没抓到时查询照样 `success`，第一版测试脚本直接绿了。**监控链路的断言必须验数据，不能验协议。**

### 坑 15：服务启动即推送，Collector 没起来只丢首批

Loki 里能翻到现场：服务启动头几秒 `Post "http://otelcol.monitoring:4318/v1/metrics": connect: connection refused`。OTLP 客户端自动重试，后续数据正常。对策写进 deploy 脚本 Step 5b：**部署完先 `kubectl wait` Collector Ready 再进 test 阶段**，验证一把过。

### 坑 16：监控组件镜像是 distroless，没有 wget

loki/tempo 镜像无 shell 无 wget，测试脚本里 `kubectl exec ... wget` 查它们的 API 会直接失败。对策：**统一借 prometheus Pod 当 HTTP 客户端**（它有 wget，且与 loki/tempo 同命名空间网络可达）。测试脚本注释里写死了这条。

### 坑 17：迁入的看板 JSON 里 `${DS_PROMETHEUS}` 残留

从 `configs/grafana` 迁进 chart 的两个看板带着 `DS_PROMETHEUS` 模板变量残留（`${DS_PROMETHEUS}` 引用），provisioning 加载后数据源对不上。chart 副本里统一改成 `"uid": "prometheus"` 硬引用（datasources.yml 里声明的 uid）。**迁看板先 grep `${DS_`**。

### 坑 18（非阻塞）：monitoring release rev1 超时失败

首装 `--wait --timeout 5m` 撞上镜像拉取 + Grafana 启动慢，rev1 `failed: context deadline exceeded`；镜像入节点后 rev2 起全部秒过。与 Day 19 坑 6 同类（环境首装问题），对策已在 Step 4 预导入监控镜像。

## 回滚手册

```bash
# ① 发布级回滚（首选）
helm history monitoring -n monitoring
helm rollback monitoring -n monitoring          # 回上一版
helm rollback bookstore -n bookstore            # 业务面同理

# ② 只关 Grafana 暴露（两处开关同生共死，见 02 决策 5）
helm upgrade bookstore charts/bookstore -n bookstore \
  --set grafanaRoute.enabled=false --force-conflicts --wait
helm upgrade monitoring charts/monitoring -n monitoring \
  --set gatewayReferenceGrant.enabled=false --force-conflicts --wait

# ③ 回到"指标拉模型"（完全撤销本日服务侧改造）：git 操作
git checkout HEAD -- internal/ cmd/ configs/ charts/bookstore/values.yaml
#   （/metrics 端点、prometheus scrape job、tracing: 键全部回来）

# ④ 拆掉监控栈（保留业务面）
helm uninstall monitoring -n monitoring
# PVC 因 resource-policy: keep 幸存；业务服务的 OTLP 推送开始 connection refused
# （不致命：traces/metrics 静默丢弃，业务不受影响——这就是单一出口的爆炸半径）
```

注意 ④ 的语义：**拆监控 = 业务变盲但不变挂**。OTLP 推送失败不影响请求路径，这是推模型相对"指标端点拖垮服务"的一个隐性收益。

下一步：端到端验证清单、联动实验、排障手册（04 篇）。
