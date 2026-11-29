# Day 16 - 扩大迁移版图：为什么配置管理不止"注个环境变量"？

## 从 Day 15 的"半成品"说起

Day 15 我们把 book-service 及其依赖（postgres-book、redis）搬进了 Kubernetes，但打开集群看：

```
Kubernetes (Day 15 结束时)              Docker Compose（还有 20+ 个容器在跑）
┌─────────────────────────┐           ┌──────────────────────────────────┐
│ book-service ×2         │           │ order-service     ← 还在这里      │
│ postgres-book           │           │ admin-service     ← 还在这里      │
│ redis                   │           │ postgres-order     ← 还在这里     │
│                         │           │ rabbitmq           ← 还在这里     │
│                         │           │ traefik / vault / ory / 监控栈... │
└─────────────────────────┘           └──────────────────────────────────┘
```

两个系统各跑一半，order → book 的 gRPC 调用横跨两个网络——这显然不是终态。

## 迁移 order/admin 比 book 难在哪

Day 15 的 book-service 是"最干净"的服务：一个数据库 + 一个缓存，无入站 HTTP 依赖。order/admin 则带出了三个新问题：

### 问题 1：一个数据库，两个写入者

```
order-service ──── AutoMigrate ──┐
                                ├──▶ 同一个 order_db（同一张 orders 表）
admin-service ──── AutoMigrate ──┘
```

- 两者共享 `postgres-order`，**都会在启动时执行 `db.AutoMigrate`**
- 并发建表/改表会在 Postgres 上抢 DDL 锁——通常无害（迁移内容相同），但要知道这个行为
- 这是反模式的典型场景：理想做法是独立迁移工具（Flyway/golang-migrate），Day 16 先如实迁移，文档里标注技术债

### 问题 2：RabbitMQ 是启动硬依赖

```go
// cmd/order-service/main.go
rabbitConn, err := rabbitmqpkg.NewConnection(&cfg.RabbitMQ, logger)
if err != nil {
    logger.Fatal("failed to connect to rabbitmq", err)  // ← 连不上直接退出
}
```

K8s 没有 compose 的 `depends_on`。Pod 启动时 rabbitmq 可能还没就绪 → 进程 Fatal → CrashLoopBackOff → 重启重试，直到依赖就绪才收敛。这是 K8s 的**"靠重启收敛"**模式，与 compose 的**"启动顺序保证"**模式根本不同：

| | Docker Compose | Kubernetes |
|---|---|---|
| 依赖未就绪 | `depends_on` 阻塞等待 | 启动失败 → CrashLoop → 自动重试 |
| 顺序保证 | 声明式（condition: service_healthy） | 无顺序保证，靠探针+重启收敛 |
| 依赖挂了之后 | 不会自动恢复 | liveness 失败 → 自动重启 |
| 复杂依赖编排 | depends_on 链 | initContainer / 启动探针 |

### 问题 3：对外暴露没有网关了

Compose 里 order/admin 通过 Traefik + Oathkeeper ForwardAuth 暴露；Day 15 已禁用 k3d 自带 Traefik，**Day 16 也不引入任何网关**——测试用 `kubectl port-forward`。网关的替代者是 Day 17 的 Cilium Ingress，认证网关是 Day 21 的 Oathkeeper 迁移。

## ConfigMap/Secret 进阶：Day 15 只是入门

Day 15 的做法是**逐键 env 注入**：Deployment 里一个 `env.valueFrom.configMapKeyRef` 写一个键。能用，但只是冰山一角。

### 进阶点 1：envFrom 批量注入

```yaml
# Day 15：逐键（啰嗦，键一多就爆炸）
env:
  - name: DATABASE_HOST
    valueFrom: { configMapKeyRef: { name: order-config, key: DATABASE_HOST } }
  - name: DATABASE_PORT
    valueFrom: { configMapKeyRef: { name: order-config, key: DATABASE_PORT } }

# 进阶：整个 ConfigMap 灌进去
envFrom:
  - configMapRef:
      name: order-config      # data 下所有键都变成同名环境变量
  - secretRef:
      name: order-secret
```

- **优点**：清单短，加键不用改 Deployment
- **缺点**：多一个键就悄悄多一个环境变量（可能撞名）；不能单键改名/必选校验
- **取舍**：键少而稳定 → 逐键（精确）；键多且同构 → envFrom（省事）。本仓库键少，继续逐键，但你要认识它

### 进阶点 2：配置变更不重启不生效（K8s 经典坑）

```
你改了 ConfigMap 并 kubectl apply
        │
        ▼
etcd 里的 ConfigMap 更新了 ✅
        │
        ▼
但运行中的 Pod 里的环境变量是启动时注入的快照 ❌
        │
        ▼
新配置要等 Pod 重启才可见
```

三种解法（前两种 Day 16 实操演示，第三种本仓库不适用）：

| 方法 | 做法 | 特点 |
|---|---|---|
| 手动重启 | `kubectl rollout restart deployment/order-service` | 简单粗暴，每次都全量滚动 |
| **哈希注解** | Pod 模板写 `checksum/order-config: "<配置文件sha256>"` | 配置文件没变就不滚动，变了自动滚动 |
| 挂载文件+子路径 | 配置以文件挂载，应用热加载 | 需要应用支持 reload，本仓库不适用 |

哈希注解的原理：

```yaml
template:
  metadata:
    annotations:
      checksum/order-config: "40d9badb4bf7bbeb"   # ← 部署脚本从配置文件算出
```

配置文件一变 → 哈希变 → Pod 模板变 → Deployment 检测到模板差异 → **自动滚动更新**。没变就什么都不发生（不会无谓重启）。

### 进阶点 3：敏感信息的暴露面——env vs 文件挂载

```bash
# 环境变量方式：容器内任何进程都能读到
kubectl exec pod -- sh -c 'echo $DATABASE_PASSWORD'   # 直接打印
kubectl exec pod -- cat /proc/1/environ | tr '\0' '\n' # 主进程环境变量全在

# 文件挂载方式：需要有权限读那个文件
kubectl exec pod -- cat /etc/secret/db-password
```

- **env**：方便，但暴露面大——RCE（远程代码执行）漏洞一旦出现，环境变量全泄
- **文件挂载**：可配合 `defaultMode: 0400` 限定属主；缺点是应用要改造成读文件
- 本仓库应用读 env，所以用 env——**但你要知道这是拿便利换了暴露面**，生产中高危密钥倾向文件挂载或 Vault

### 进阶点 4：Secret 的边界——它不是保险箱

```
K8s Secret 的真实保护范围：
┌────────────────────────────────────────────────────┐
│ base64 编码      → 防误读，不防任何攻击（可秒解）     │
│ 存在 etcd 里     → 集群管理员 + etcd 读权限者全可看   │
│ RBAC 控制谁能读  → 只防"没有 get secrets 权限的人"   │
│ 传输中 TLS       → 防网络嗅探                        │
└────────────────────────────────────────────────────┘
```

进阶手段（知道即可，不实操）：

- **RBAC 最小权限**：不给普通 Pod/用户 `get secrets` 权限；用 ServiceAccount 绑定只读自己需要的 Secret
- **etcd 静态加密**：EncryptionConfiguration 让 etcd 落盘就是密文（需重建集群开启）
- **immutable Secret**：`immutable: true`，创建后不可改——防误删，代价是改不了只能重建
- **对比 Day 14 的 Vault**：Vault 有审计日志、动态短时密钥、访问策略，K8s Secret 全没有。**Day 15/16 用 Secret 是学习期的合理简化；规模上来后，敏感密钥回流 Vault 是正解**——这正是 Day 14 教的东西没有白学

### 进阶点 5：ConfigMap 与 Secret 的分工

| | ConfigMap | Secret |
|---|---|---|
| 存的内容 | 明文配置 | 敏感信息（密码、token、key） |
| 编码 | 明文 | base64（`stringData` 写入时自动转） |
| 可用作 | env、文件挂载 | env、文件挂载 |
| 大小上限 | 1Mi | 1Mi |
| 典型误用 | **把密码写进去** ❌ | 放非敏感配置（浪费审计粒度）|

判断标准就一条：**这个值泄露了会不会出事？会 → Secret。**

## 本章要点

1. 迁移的难点从来不是"写 YAML"，而是**依赖拓扑**（共享库、硬依赖中间件、缺失的网关）
2. K8s 的依赖哲学是"**失败-重启-收敛**"，不是"等待-就绪-启动"
3. ConfigMap/Secret 的进阶 = **envFrom、变更生效机制、暴露面权衡、边界认知**
4. K8s Secret 不是保险箱——Day 14 的 Vault 才是终态方案之一

## 下一步

下一个文档中，我们将设计 Day 16 的迁移架构：新增哪些清单、目录怎么扩、无网关时代怎么测试。
