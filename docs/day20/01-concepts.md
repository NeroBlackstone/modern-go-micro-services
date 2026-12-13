# Day 20 - 可观测性：为什么三路信号要从 N 个入口收敛成一个？

## 从"三路信号、三个状态"说起

回看 Day 7-9（Compose 时代）就搭起来的可观测性，到 Day 19 结束时它其实是**三路信号、三个互不知情的入口**：

```
Day 19 结束时的观测面（能用，但到处是缝）：

traces : 服务 ──直连──▶ tempo:4318        （Day 8 起就这根线）
metrics: 服务 :9093 /metrics ◀──抓取── prometheus
         （K8s 里没人抓！Day 16 起 tracing 指向不存在的
          tempo:4318 静默丢弃，metrics 端点纯裸奔）
logs   : docker logs / kubectl logs      （压根不在观测栈里，
                                           出了问题还是人肉翻）

Grafana: 数据源 Prometheus + Tempo，没有 Loki
         （Day 8 的 tracesToLogs 指向 Prometheus——占位写法）
```

三个结构性问题：

```
① 入口 = 后端数 × 服务数              ② 抓取模型在 K8s 里寸步难行
   tempo 要每个服务配一个 endpoint        Prometheus 要抓 book:9093
   prometheus 要每个服务一个 scrape       → 得给"抓取方"开网络白名单
   加一个后端 = 改所有服务配置            → 得做服务发现/重标记
   （Day 16-19 每天都在交这笔税）        → 白名单矩阵里 9093 的
                                            "Day 20 预留"就是给它留的

③ 日志不是遥测，是散文
   kubectl logs 只能看一个 Pod、不能按 trace_id 关联、
   不能全文检索——链路断在哪一环，日志帮不上忙
```

Day 20 的答案是 **OpenTelemetry Collector**：所有信号先进一个采集器，再由它扇出到各后端。加上两件配套的事——**日志收编**（Loki）和 **zap → slog 迁移**（日志变成结构化数据）。

## 一、OTel Collector：管道模型

Collector 的本质是一组可组合的**管道**，每个管道三段：

```
receiver ──▶ processor ──▶ exporter
（收）        （加工）       （发）

本仓库 K8s 版的三条管道（charts/monitoring/files/otel-collector.yml）：

traces : otlp ──────────────▶ batch ──▶ otlphttp/tempo
metrics: otlp + prometheus ─▶ batch ──▶ prometheusremotewrite ──▶ Prometheus
logs   : filelog ───────────▶ batch ──▶ otlphttp/loki ──▶ Loki
```

四个本日实际用到的部件：

| 部件 | 干什么 | 为什么非它不可 |
|---|---|---|
| **otlp receiver** | 收服务推来的 OTLP（HTTP 4318，traces/metrics 同端口路径区分） | 服务侧只认这一个出口 |
| **filelog receiver** | 读节点上的 `/var/log/pods/...` 容器日志文件 | 日志在文件里，不在任何网络端口上 |
| **k8sattributes processor** | 按连接 IP / 日志路径给每条遥测补 `k8s.pod.name` 等元数据 | 没有它，Loki 里查不到"哪个 Pod"、Tempo 里看不到部署归属 |
| **batch processor** | 攒批再发 | 对后端的请求次数降一个量级（三后端通用） |

**为什么日志必须走 Collector 而不是 sidecar 或日志代理**：`/var/log/pods` 是**节点本地目录**，每个节点都得有一份采集器——这就是 Collector 在 K8s 里跑 **DaemonSet** 的原因（02 篇决策 3）。

## 二、推还是拉：本日最重要的模型反转

```
Day 19 及之前的计划（Day 18/19 文档都写了）：
  Prometheus ──pull──▶ 服务:9093/metrics
  （所以 Day 18 白名单特意给 9093 留了位）

Day 20 实际落地：
  服务 ──push(OTLP)──▶ Collector ──remote write──▶ Prometheus
  （9093/metrics 端点直接删掉，白名单那条变成健康检查）
```

为什么反转（02 篇决策 2 细讲）：

```
拉模型的三笔账                          推模型一笔付清
├─ 网络：抓取方要能进服务的白名单          ├─ 出口只有一个 otelcol:4318
│  （矩阵里多一类"谁能抓我"）              │  （网络策略不用为抓取开口子）
├─ 发现：每个环境一套 scrape 配置          ├─ traces/metrics 同一个 endpoint
│  （compose 一份、k8s 又一份）            │  （配置键 tracing→otlp 收编）
└─ 耦合：服务加一个后端 = 改抓取配置       └─ 后端增减只改 Collector 配置，
                                              服务零改动
```

代价也要如实记：**推送是异步的**，Collector 没起来时数据会丢首批（OTLP 客户端自动重试，实际观测到的只有启动瞬间几条 `connection refused`，见 03 篇坑 15）；拉模型里"目标挂了 = up{job}=0"这种语义，现在要靠 Collector 自身的管道指标来还原。

## 三、日志要成为遥测，先得是结构化数据

Collector 的 filelog 收上来的是**一行行文本**。要能按 `level=error`、`trace_id=xxx` 查，日志本身得是 JSON——这就是本日顺手做的 **zap → log/slog 迁移**：

```go
// 迁移前（zap）：生产也是 JSON，但那是 zap 自己的格式，且拖着一个大依赖
logger, _ = zap.NewProduction()
logger.Error("failed", zap.Error(err))

// 迁移后（标准库 slog）：debug 出人类可读文本，生产出 JSON
logger = slog.New(slog.NewJSONHandler(os.Stdout, &slog.HandlerOptions{Level: slog.LevelInfo}))
logger.Error("failed", "error", err)   // 键值对写法，字段名即 JSON 键
```

Collector 端 `json_parser` 直接把这些字段摊平进 Loki 的 attributes（03 篇坑 3/4 讲了两个实测的坑：非 JSON 行会把整批带崩、`severity` 映射没有 `warning` 这个键）。

选 slog 而不是留着 zap 的理由：**零新增依赖**（`go.mod` 里 `go.uber.org/zap` 整个删掉）、字段写法从 `zap.String("k", v)` 变成 `"k", v`、`log/slog` 是标准库——教学仓库少一个"为什么要引这个库"的问题。代价是全仓库 16 个文件的机械替换 + `logger.Fatal` 没有对应物（slog 没有 Fatal，改成 `logger.Error` + `os.Exit(1)`）。

## 四、Grafana：统一 UI + 跨命名空间暴露

三路信号收齐后，看的地方也得收齐。Grafana 本日补上第三块拼图：

```
数据源（provisioning 自动配好）：
  Prometheus ← 指标（含 Tempo 回写的 span metrics）
  Tempo      ← 链路（nodeGraph 开了）
  Loki       ← 日志（新）
联动：
  Tempo tracesToLogsV2 ──▶ Loki（点 span 跳到对应日志）
                          ↑ Day 8 占位指向 Prometheus，本日才真正成立
```

暴露方式是个新课题：Grafana 跑在 `monitoring` 命名空间，网关在 `bookstore`——**跨命名空间 backendRef**。Gateway API 规定放行的 `ReferenceGrant` 必须建在**被引用资源所在的命名空间**（02 篇决策 5）。于是两处配置"同生共死"：bookstore chart 的 `grafanaRoute.enabled` 和 monitoring chart 的 `gatewayReferenceGrant.enabled`。

## 本日交付物对应

| 概念 | 交付物 | 验证方式 |
|---|---|---|
| OTel Collector 三管道 | `charts/monitoring/files/otel-collector.yml` + `configs/otel-collector-compose.yml` | `task k8s-test` 第 5 段 |
| 指标推模型 | `internal/tracing/metrics.go`（otlpmetrichttp）+ `otlp:` 配置键 | Prometheus 查到 `http_requests_total` |
| 日志管道 | Collector filelog + Loki（Loki 3 原生 OTLP 端点） | Loki `/loki/api/v1/labels` 有 `k8s_namespace_name` |
| slog 迁移 | 16 个文件，`go.mod` 删 zap | `go build ./...` + 生产 JSON 日志进 Loki |
| 统一 UI | `charts/monitoring` Grafana（provisioning 三件套） | `curl -H 'Host: grafana.bookstore.local' localhost/api/health` |
| 第二个 Release | `charts/monitoring`（25 资源，独立命名空间） | `helm list -A` 见两个 release |

下一步：两个 chart 怎么分工、推模型的完整接线、跨命名空间放行怎么设计（02 篇）。
