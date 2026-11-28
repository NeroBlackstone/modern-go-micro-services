# Day 15 - Kubernetes：为什么微服务需要容器编排？

## 从 Docker Compose 的痛点说起

我们已经用 Docker Compose 运行了 20+ 个容器。但随着服务增多，问题逐渐暴露：

```
Docker Compose 的局限性
┌──────────────────────────────────────────────────────────────────┐
│  1. 单机编排：所有容器跑在同一台机器上，无法跨主机调度              │
│  2. 手动恢复：容器挂了需要手动 docker-compose up，没有自动故障转移  │
│  3. 无自动扩缩：流量突增时无法自动扩容，只能手动改 replicas         │
│  4. 服务发现弱：靠容器名 DNS 解析，跨网络不通                      │
│  5. 滚动更新粗糙：不支持真正的零停机更新                           │
│  6. 资源管理缺失：无法限制每个服务的 CPU / 内存使用上限              │
└──────────────────────────────────────────────────────────────────┘
```

对比表格：

| 能力 | Docker Compose | Kubernetes |
|------|---------------|------------|
| 编排范围 | 单机 | 集群（多节点） |
| 故障恢复 | 手动重启 | 自动重启 + 调度到健康节点 |
| 自动扩缩容 | 不支持 | HPA 基于 CPU/内存/自定义指标 |
| 服务发现 | 容器名 DNS（同网络） | 内置 Cluster DNS（全集群） |
| 滚动更新 | 有限支持 | 声明式滚动更新 + 回滚 |
| 资源限制 | 有限 | CPU/Memory requests & limits |
| 配置管理 | 环境变量 / 文件挂载 | ConfigMap + Secret |
| 负载均衡 | 不支持 | Service 内置负载均衡 |
| 声明式管理 | docker-compose.yml | YAML 清单 + 控制循环 |

## Kubernetes 是什么

Kubernetes（K8s）是 Google 开源的容器编排系统，核心能力是**声明式管理**：你告诉 K8s "我要 3 个 book-service 实例"，K8s 会持续确保这个状态成立。

```
Kubernetes 架构（简化版）

┌─────────────────────────────────────────────────────────┐
│                    Control Plane                         │
│                                                          │
│  ┌──────────────┐  ┌──────────────┐  ┌──────────────┐  │
│  │  API Server  │  │    etcd      │  │  Scheduler   │  │
│  │  (接收请求)   │  │  (状态存储)   │  │  (调度 Pod)   │  │
│  └──────────────┘  └──────────────┘  └──────────────┘  │
│                                                          │
│  ┌──────────────────────────────────────────────────┐   │
│  │          Controller Manager                       │   │
│  │  确保实际状态 = 期望状态（控制循环）                  │   │
│  └──────────────────────────────────────────────────┘   │
└─────────────────────────────────────────────────────────┘
                           │
                           ▼
┌─────────────────────────────────────────────────────────┐
│                    Worker Node                           │
│                                                          │
│  ┌──────────────┐  ┌──────────────┐  ┌──────────────┐  │
│  │   kubelet    │  │  kube-proxy  │  │   容器运行时   │  │
│  │  (管理 Pod)  │  │  (网络转发)   │  │  (containerd) │  │
│  └──────────────┘  └──────────────┘  └──────────────┘  │
│                                                          │
│  ┌──────────────┐  ┌──────────────┐                     │
│  │   Pod A      │  │   Pod B      │  ...更多 Pod        │
│  │ ┌──────────┐ │  │ ┌──────────┐ │                     │
│  │ │Container │ │  │ │Container │ │                     │
│  │ └──────────┘ │  │ └──────────┘ │                     │
│  └──────────────┘  └──────────────┘                     │
└─────────────────────────────────────────────────────────┘
```

## 核心概念详解

### 1. Pod — 最小部署单元

Pod 是 K8s 调度的最小单位，一个 Pod 包含一个或多个紧密关联的容器。

```
Pod vs Container

Docker: 一个容器 = 一个进程
K8s:    一个 Pod = 一组共享网络和存储的容器

┌──────────── Pod ─────────────┐
│                               │
│  ┌───────────┐ ┌───────────┐ │
│  │ book-     │ │  (可选)   │ │
│  │ service   │ │  sidecar  │ │
│  │ 容器      │ │  容器     │ │
│  └───────────┘ └───────────┘ │
│                               │
│  共享: localhost 网络         │
│        卷存储                 │
└───────────────────────────────┘
```

> **大多数情况：一个 Pod = 一个容器**。只有需要 sidecar（如日志收集、代理）时才在一个 Pod 里放多个容器。

### 2. Deployment — 声明式副本管理

Deployment 告诉 K8s "我要几个副本、用什么镜像、怎么更新"，Controller 负责持续维护。

```
Deployment 的控制循环

你声明: "我要 3 个 book-service 副本"
                │
                ▼
┌─────────────────────────────────────┐
│        Deployment Controller         │
│                                      │
│  期望状态: 3 个 Pod 运行中            │
│  实际状态: 2 个 Pod（有一个挂了）      │
│  → 差异: 需要创建 1 个新 Pod          │
└─────────────────────────────────────┘
                │
                ▼
    创建新 Pod → 调度到节点 → 启动容器
                │
                ▼
    实际状态 = 期望状态 = 3 个 Pod ✓
```

**滚动更新**：Deployment 默认使用滚动更新策略，逐步替换旧 Pod，保证零停机。

```
滚动更新过程

时间线 ──────────────────────────────────▶

v1: [Pod1] [Pod2] [Pod3]        ← 初始状态
v1: [Pod1] [Pod2] [Pod3] [Pod4] ← 创建新 Pod (v2)
v2: [Pod1] [Pod2]       [Pod4]  ← 删除一个旧 Pod
v2: [Pod1]       [Pod5] [Pod4]  ← 再创建新、删除旧
v2:       [Pod6] [Pod5] [Pod4]  ← 继续替换
v2:       [Pod6] [Pod5] [Pod4]  ← 完成，3 个 v2 Pod
```

### 3. Service — 稳定的网络入口

Pod 的 IP 是临时的（创建/销毁会变），Service 提供一个固定的 DNS 名称和 IP 来访问 Pod。

```
为什么需要 Service

Pod IP 不稳定:
  book-service-abc → 10.42.0.5  (Pod 重建后可能变成 10.42.0.12)
  book-service-xyz → 10.42.0.8

Service 提供稳定入口:
  book-service (DNS) → 10.43.0.100 (ClusterIP，固定)
                          │
              ┌───────────┼───────────┐
              ▼           ▼           ▼
         10.42.0.5   10.42.0.8   10.42.0.12
         (Pod-abc)   (Pod-xyz)   (Pod-new)
```

**Service 类型**：

| 类型 | 说明 | 使用场景 |
|------|------|----------|
| ClusterIP（默认） | 集群内部访问 | 微服务间通信 |
| NodePort | 在每个节点上暴露端口 | 开发测试 |
| LoadBalancer | 云平台负载均衡器 | 生产环境外部访问 |

### 4. ConfigMap & Secret — 配置与密钥管理

```
配置管理对比

Docker Compose:                    Kubernetes:
┌──────────────────┐              ┌──────────────────────────┐
│ environment:     │              │ ConfigMap (非敏感配置)     │
│   - DB_HOST=xxx  │      →       │   database.host: xxx      │
│   - DB_PASS=xxx  │              │                           │
└──────────────────┘              │ Secret (敏感配置)          │
                                  │   database.password: xxx  │
                                  │   (Base64 编码)            │
                                  └──────────────────────────┘
```

**挂载方式**：

```yaml
# 方式一：环境变量
env:
- name: DATABASE_HOST
  valueFrom:
    configMapKeyRef:
      name: book-config
      key: database.host

# 方式二：文件挂载（适合配置文件）
volumes:
- name: config
  configMap:
    name: book-config
```

### 5. PersistentVolumeClaim (PVC) — 持久化存储

Pod 重启后数据会丢失。PVC 声明需要多少存储，K8s 自动绑定实际存储。

```
PVC 工作流

Pod 声明: "我需要 1Gi 存储"
    │
    ▼
PVC: "申请 1Gi 存储"
    │
    ▼
PV:  "我有 1Gi 存储可用" (由管理员或 StorageClass 提供)
    │
    ▼
绑定: PVC ↔ PV → Pod 挂载使用
```

### 6. Namespace — 资源隔离

```
Namespace 的作用

┌─── default namespace ───┐  ┌─── bookstore namespace ───┐
│                          │  │                            │
│  其他项目的 Pod          │  │  book-service               │
│  其他的 Service          │  │  postgres-book              │
│                          │  │  redis                      │
│  默认隔离，互不影响       │  │  所有书店相关资源            │
└──────────────────────────┘  └────────────────────────────┘
```

## Docker Compose → Kubernetes 概念映射

| Docker Compose | Kubernetes | 说明 |
|---------------|------------|------|
| `service` | `Deployment` + `Service` | Deployment 管理副本，Service 提供网络入口 |
| `environment` | `ConfigMap` + `Secret` | 配置与敏感信息分离管理 |
| `volumes` | `PersistentVolumeClaim` | 声明式存储申请 |
| `ports` | `Service` (NodePort/LoadBalancer) | 通过 Service 暴露端口 |
| `networks` | `Namespace` | 默认同 Namespace 内互通 |
| `depends_on` | `initContainers` / `startupProbe` | 启动顺序和就绪检查 |
| `healthcheck` | `livenessProbe` + `readinessProbe` | 存活和就绪探针 |
| `restart` | `Deployment` 自动管理 | Deployment 自动重启挂掉的 Pod |
| Consul 服务发现 | K8s DNS 服务发现 | 同 Namespace 内直接用服务名访问 |

## 下一步

在下一个文档中，我们将搭建本地 K8s 环境，并设计从 Docker Compose 到 Kubernetes 的迁移架构。
