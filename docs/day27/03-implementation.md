# Day 27 · 实现：逐文件改动、坑与测试记录

## 一、改动清单

| 文件 | 改动 |
|---|---|
| `internal/userctx/userctx.go` | **新建**（`serviceauth` 整包退役）：`CallerUserKey`/`CallerEmailKey` 保留；client 拦截器把 ctx 用户上下文写入明文 metadata `x-caller-user`/`x-caller-email`（空值不带空头）；server 拦截器读头注入 ctx，**永不拒绝**（头缺失 = 无上下文放行，改前是 401） |
| `internal/serviceauth/{config,token,interceptor}.go` | **删除**——`Config`（SharedSecret/TTL）、`ContextClaims`/`GenerateToken`/`ValidateToken`（HMAC JWT）、拦截器全没了，golang-jwt 在服务间链路退场（HTTP 用户 JWT 不受影响） |
| `internal/order/config/config.go` | `ServiceAuthConfig` **整体删除**；`SERVICE_AUTH_SECRET`+`SERVICE_AUTH_SERVICE_NAME` 两个注入点删除（各 15→13，注释记账） |
| `internal/book/config/config.go` | 同上（整段 + 两注入点） |
| `cmd/order-service/main.go` | Vault `secret/data/service-auth` 覆盖块删；TTL 解析 + `serviceAuthCfg` 组装删；拦截器换 `userctx.UnaryClientInterceptor()`（无参） |
| `cmd/book-service/main.go` | Vault 覆盖块删；`serviceAuthCfg` 删；`NewGRPCServer` 少一个参数 |
| `internal/book/server/server.go` | `NewGRPCServer` 去掉 `serviceAuthCfg` 参数；拦截器换 `userctx.UnaryServerInterceptor()` |
| `internal/order/handler/order_handler.go` | 注入点换包名（`serviceauth` → `userctx`），语义不变 |
| `configs/order-service.yaml` / `configs/book-service.yaml` | `service_auth:` 段整体删除 |
| `charts/bookstore/values.yaml` | book/order 两处 `SERVICE_AUTH_SECRET` 删（连同"跨 values 一致性"注释）；`SERVICE_AUTH_SERVICE_NAME` 步骤一已删 |
| `charts/bookstore/templates/config/order-secret.yaml` | 头注释同步（跨 values 一致性只剩 `JWT_SECRET` 一处） |
| `compose.yml` | 两处 `SERVICE_AUTH_SECRET` 环境变量删 |
| `scripts/vault-init.sh` | `secret/service-auth` 写入删（Vault 里不再有服务间共享密钥） |
| `cmd/session-cache/main.go` | **坑 1 修复**：`handleCheck` 去掉 GET-only 限制（头注释记账） |
| `scripts/k8s-deploy.sh` | 新增 `register_mtls_namespaces()`（deploy Step 6c 与 `mtls-on` 共用）；**新增 4g 测试段**（三条断言 + books 夹具；② 断言 `SERVICE_AUTH_*` 全删）；help 文案更新 |
| `docs/day27/` | 本三篇 |

**没动的**：Oathkeeper 配置/rules.json/`id_token` mutator、Keto、NP 清单
（注册不加对象）、admin-service（不参与 gRPC）、corp 侧全部、HTTP 层
用户 JWT 链（`JWT_SECRET`/`JWTAuth()` 与服务间链路无关，原样）。

## 二、关键实现点

- **明文语义**：server 拦截器不验任何东西、永不拒绝——"谁在调我"
  由 ztunnel mTLS + NP 判决（02 篇分工表），本层只搬运"替谁办事"；
- **两次 gRPC 各透传一次上下文**：`CreateOrder` → `GetBooks`（校验存在）
  → 本地建单 → `DeductStock`（Saga Step 2）——4g③ 的 200 覆盖两次
  metadata 注入/读取；
- **`register_mtls_namespaces` 幂等**：`label --overwrite`，deploy 重复跑
  零副作用；内含 `enable-ztunnel` 前置检查（Step 3 未开则 fail-fast）。

## 三、坑（按踩的顺序）

### 坑 1（重头戏）：session-cache `/check` 只收 GET——Day 26 暗伤，4g 抓出

**现象**：4g③ `POST /api/v1/orders` → 401（`ory-error-id`，Oathkeeper 发），
同一会话的 GET 却 200。

**排查路径**（每一步都值得复用）：
1. session-cache `/stats`：POST 前后 `hits/misses/upstream_calls` **零变化**
   + 无日志——第一反应"压根没发请求"；
2. 但 405 在 handler 之前也不计数——怀疑是"发了被方法拦了"；
3. **Hubble 实锤**：`hubble observe --to-port 8080 --to-label app=session-cache`
   ——POST 时刻确有完整 TCP 流到 session-cache（SYN/PSH/FIN 齐全）；
4. `wget --post-data="" http://session-cache:8080/check` 直测 → **405**。

**根因**：Oathkeeper 的 `cookie_session`/`bearer_token` 会把**原始请求的
HTTP 方法**转发到 `check_session_url`——POST 业务请求 → `POST /check` →
GET-only 限制 405 → 认证器 NotResponsible → 三认证器全灭 → 401。
**为什么以前没炸**：直连时代上游是 Kratos whoami，实测**全方法 200**；
Day 26 换成 session-cache 才引入方法语义差。**为什么 4f 没抓到**：4f 全是
GET——认证 POST 是 4g 的第一次（全测试集首例）。

**修复**：`handleCheck` 不再限制方法（判决与方法无关；回源恒 GET，
`forward()` 本来就写死 `http.MethodGet`）。

**教训**：判决缓存的**入口契约必须对着上游客户端的实际行为**测——
"语义上应该是 GET"是设计假设，不是协议保证。

### 坑 2：books 空表——仓库没有 seed

全仓无任何种子逻辑，`books` 表建表后恒空 → `POST /orders` 永远业务 400
（`book with id 1 not found`）。4g 加幂等夹具
（`INSERT ... ON CONFLICT (id) DO NOTHING`，容器名 `postgres`）。顺带发现：
**`k8s-load.sh` 的压测 POST 其实一直在吃 400**（它不校验状态码）——
Day 18 的 HPA"成功"口径存疑，记录不改（另一个话题）。

### 坑 3：k3d 集群名 ≠ context 名

`k3d image import -c k3d-shop` → `FATA No nodes found for given cluster`。
集群名是 `shop`（`k3d cluster list`），context 才是 `k3d-shop`。且**导入
失败后 rollout restart 会拿旧镜像滚动**——先 import 成功再 restart。

### 坑 4：postgres 容器名与工作负载

Deployment 名 `postgres-book`，**容器名是 `postgres`**（`-c postgres-book`
报 `out of: postgres`）；查询必须先 `\d books` 对列（`created_at/updated_at`
可空，但 `author/price` NOT NULL——夹具列别少写）。

### 坑 5：Day 22 的"ztunnel 干扰 L4 NP"警告——实测未兑现

注册后全量 test：`book→order 被拒`、`book→grafana 被拒`（反向）、L7 双段
403、NP 计数 25/13——**全部照常全绿**（Cilium 1.20.5）。警告注释保留
（官方 Limitations 原文仍有效），但本仓库断言集的实际口径记录在此：
注册不破坏现有判决。

## 四、测试记录

**复跑状态（明文化第二步后）**：4/4c/4d/4f/5 与 4g①③ 的断言语义
未变（那几条实测仍有效）；**4g② 断言已反转**（从"信封密钥在"改为
"`SERVICE_AUTH_*` 全删"），且 4g③ 要走新代码的明文透传——全绿记录
待 `deploy + test` 复跑后更新。下方为信封版（第一步）实测存档：

```
=== 4. NetworkPolicy 冒烟 === shop NP=25 CNP=6 | corp NP=13 CNP=5 ✓
=== 4c. ztunnel mTLS 状态 === 两集群 ztunnel 就绪 + 均已注册 ✓
=== 4d. Egress 白名单 === 正向三链 + 反向被拒 ✓
=== 4f. 会话判决缓存 === 回源 1 次、命中 9 次；kratos 宕机三态 ✓
=== 4g. 服务间信任下移 ===（信封版记录，②断言已反转待复跑）
  k3d-corp/iam 注册 + ztunnel 就绪 ✓
  k3d-shop/bookstore 注册 + ztunnel 就绪 ✓
  order-service: 服务名已删、信封密钥在 ✓   ← 旧断言，现应为"SERVICE_AUTH_* 全删"
  book-service: 服务名已删、信封密钥在 ✓
  ③ 注册会话 → POST /orders → 200 ✓（gRPC 经 mTLS 信道 + 上下文透传，明文化后语义不变）
=== 5. 监控栈 === 5 组件就绪 + 四链路 ✓
```

信道层证据（ztunnel access 日志）：
```
dst.addr=10.42.0.225:9092 dst.workload="book-service-684cd788f7-qx8xb"
dst.namespace="bookstore" direction="inbound"
```
