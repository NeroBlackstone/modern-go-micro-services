# Day 21 - 架构设计：改道一跳，白名单重排，配置同源两份

## 本日改造全景

```
【Day 20 结束】                              【Day 21 结束】

HTTPRoute order/admin                        HTTPRoute order/admin
  backendRef: order/admin-service              backendRef: oathkeeper:4456
        │                                            │
        ▼                                            ▼
  （无认证，任何人可打）                        Oathkeeper:4456 反代
                                                 │ rules.json 逐规则
                                                 ├─▶ Kratos:4433   会话校验
                                                 ├─▶ Keto:4466     权限 Check
                                                 └─▶ order/admin    upstream
                                                     （注入 Authorization）

网络白名单：11 NP + 2 CNP                 网络白名单：19 NP + 1 CNP
  网关 → order/admin (CNP)                   网关 → oathkeeper:4456 (CNP)
                                             oathkeeper → kratos/keto/order/admin
                                             kratos → webhook → keto / kratos → postgres ...

chart 渲染：52 资源                          chart 渲染：85 资源
```

## 决策 1：认证栈进 `charts/bookstore`，同命名空间

三个选项里选了最小耦合的：

| 选项 | 引用成本 | 结论 |
|---|---|---|
| **A. 进 bookstore chart，同 namespace** | `backendRef` 同 ns 直写，**零 ReferenceGrant**；NetworkPolicy 与现有 default-deny/allow-* 同一体系 | ✅ 本日选择 |
| B. 独立 `charts/auth`（照 monitoring 模式） | HTTPRoute 跨 ns backendRef + auth 侧 ReferenceGrant + 两 chart 网络策略协调——Day 20 刚为 Grafana 交过一遍这个税 | 收益为零：认证栈不是"集群级设施"，不随业务 release 拆分 |
| C. 继续散在 `k8s/` 手写清单 | 与 Day 19 的收编方向背道而驰 | ❌ |

同 ns 的另一个红利：**rules.json 的 upstream 不用改**——`http://order-service:8080` 在 Compose 和 K8s 是同一个短名（服务同名，DNS 同域）。这是方案 A 相对 ExternalAuth 方案省掉的一处改动（ExternalAuth 下 upstream 只是元数据，反代下它真正生效，本以为要重写，结果白捡）。

## 决策 2：配置文件收编 `files/auth/`，接受"同源两份"

Helm 的 `.Files.Get` **只能读 chart 目录内的文件**，仓库根的 `configs/` 够不着。三个选项：

| 选项 | 问题 |
|---|---|
| A. 部署脚本 `kubectl create configmap --from-file` | 配置绕过 Helm 管理，Day 19 的"一条 upgrade 管全部"破功 |
| B. 塞进 values（多行字符串） | kratos.yml 近 120 行，values 变成配置文件仓库，违背 Day 19 收录原则 |
| **C. 复制进 `charts/bookstore/files/auth/`** | ✅ 接受同源两份，写明同步义务 |

落地形态：

```
charts/bookstore/files/auth/
├── kratos/      ← configs/kratos 原样（kratos.yml、identity.schema.json、jsonnet×3）
├── keto/        ← configs/keto 原样（keto.yml、namespaces.keto.ts、relation-tuples×5）
└── oathkeeper/  ← 与存档有差异（见下），rules.json.README 写明同步义务
    ├── oathkeeper.yml   差异①：jwks_url 指向 jwks.json（派生密钥，见决策 4）
    │                    差异②：authorizer 迁移 remote_json（见决策 7）
    └── rules.json       差异③：match 主机名 localhost → 通配（见下）
                         差异④：三条受保护规则的 authorizer 改 remote_json（见决策 7）
```

**为什么 rules.json 必须有 K8s 变体**：Compose 的测试全打 `Host: localhost`，规则写死 `http://localhost(:[0-9]+)?/...`；K8s 里 Oathkeeper 反代收到的是 `http://order.bookstore.local/...`，主机名必须通配成 `https?://[^/]+/...`。另外两处 K8s 特有修补：

1. **`/health` 规则按主机名拆分**——通配后一条 `[^/]+/health` 会同时命中 order/admin 两个域名，把 admin 的健康检查转发到 order。拆成 `order[^/]*` / `admin[^/]*` 两条；
2. **新增 `admin-health-check` 规则**——`task k8s-test` 第 1 步打 `Host: admin.../health`，改道后必须过 Oathkeeper，存档规则里没有这条（Compose 时代 admin 的 health 走 Traefik 直连，从没经过 decisions）。

keto/kratos 的配置**零改动**：DSN 里的 `postgres-kratos:5432`、webhook 的 `http://webhook:8080`、Kratos 的注册钩子 URL，在 K8s 同命名空间全部原样可解析——Day 10 起服务同名的隐性红利。

## 决策 3：migrate → initContainer；keto-init → Helm hook Job

Compose 里三个一次性动作，K8s 里三种落位（各自的"为什么"）：

| Compose | K8s 落位 | 为什么 |
|---|---|---|
| `kratos-migrate` 服务 | Kratos Deployment 的 **initContainer**（`migrate sql up -e --yes`） | 目标是自己的库 `postgres-kratos`，独立 Pod，init 阶段可达；DB 未就绪 → init 失败 → Pod 重启收敛——与 Day 16 业务服务"靠重启收敛"同哲学，不引入 Job |
| `keto-migrate` 服务 | Keto Deployment 的 **initContainer** | 同上 |
| `keto-init` 服务（导入关系元组） | **Helm hook Job**（post-install/post-upgrade） | 它要调 **keto 自己的 Write API**——同 Pod 的 initContainer 够不到"还没启动的自己"，必须是独立 Pod。而普通 Job 有两个坑：① upgrade 时改元组内容 → Job spec 不可变 → **immutable field 报错**；② 不重跑。hook（`before-hook-creation` 删旧建新）是标准解法 |

hook Job 的时序兜底：`backoffLimit: 10`——hook 触发时 keto 未必就绪，Job 失败重试直到 Write API 可用（指数退避上限约 5 分钟，覆盖 helm `--wait` 前后的任意时序）。~~幂等性依赖 Keto 的**元组集合语义**：重复 create 同一元组是 no-op，每次 upgrade 重跑安全。~~
**Day 24 实测推翻**：v26 的 create 不去重，每次 upgrade 元组 +9（挂账）；**Day 24 当日销账**——Job 改为先 delete 后 create（空库 delete 回 NotFound，`|| true` 容错），见 04 篇 §五。

## 决策 4：签名密钥从 JWT_SECRET 派生——顺手修掉 Day 10 的结构性 Bug

写 Oathkeeper 模板时对了一遍上下游，发现一个**从 Day 10 就存在、大概率从未被 E2E 验证过的结构性不匹配**：

```
Oathkeeper id_token mutator          order/admin 的 JWTAuth
  jwks_url: rsa_private.jwks.json      HMAC-SHA256 验签
  → 签出 RS256 的 JWT        ──▶      → keyfunc 强制 SigningMethodHMAC
                                       → RS256 token 必然 401
```

- JWKS 文件是 **RSA/RS256**（Day 10 起就没改过）；
- order/admin 的 `JWTAuth` 只认 **HMAC**，密钥 = `JWT_SECRET`（Day 10 同一提交引入）；
- Day 13 文档白纸黑字写着 *"Oathkeeper 已经在使用 HMAC 签名的 JWT，保持一致"*——**文档描述的是设计意图，配置走的却是 RSA**。Day 10 测试文档里"带 cookie 预期 200"是预期值而非实测值：RS256 进 HMAC 校验，这条链从来没通过。

本日修法（配置层，零 Go 改动）：

```yaml
# 模板生成 Secret（charts/bookstore/templates/auth/oathkeeper.yaml）
jwks.json: |
  {"keys":[{"kty":"oct","alg":"HS256","k":"<base64url(JWT_SECRET)>"}]}
```

三个好处：

1. **单一密钥源**：JWKS 的 `k` 值由 `.Values.order.secret.JWT_SECRET` 派生，改一处两边同变——不会再漂移；
2. **与 Day 13 的设计声明对齐**（HMAC），与 `k8s-load.sh`（Day 16 起本地伪造 HMAC token 打单）用的同一把钥匙；
3. **oct 对称键进 JWKS 完全合法**（JWE/JWS 规范支持），Oathkeeper 的 JWKS loader 原生处理。

密钥进 **Secret**（不进 ConfigMap），挂载到**独立目录** `/etc/config/oathkeeper-secrets/`，`jwks_url` 指过去。最初写的 `subPath` 单文件叠挂进 ConfigMap 目录的方案在 containerd 下直接起不来（`not a directory`，实测坑 3），独立目录是实测后的落法。文件挂载天然不热更新，靠 checksum 注解兜底：`JWT_SECRET` 变 → 注解变 → 滚动。

## 决策 5：白名单跟着流量矩阵走（Day 18 原则的第一次改道）

Day 18 立的原则是"策略是流量矩阵的投影"。改道后矩阵变了，投影跟着变：

```
改道前的入站矩阵                     改道后的入站矩阵
  gateway → order:8080 (CNP)          gateway → oathkeeper:4456 (CNP)
  gateway → admin:8084 (CNP)          oathkeeper → kratos:4433    (NP)
                                      oathkeeper → keto:4466       (NP)
                                      oathkeeper → order:8080/admin:8084 (NP)
                                      kratos → webhook:8080        (NP)
                                      webhook/keto-init → keto:4467 (NP)
                                      kratos → postgres-kratos     (NP)
                                      keto → postgres-keto         (NP)
                                      host → kratos/oathkeeper/keto/webhook（探针+pf，NP）
                                      host → postgres-kratos/keto（探针，NP 扩 selector）
```

四条要点：

1. **CNP 2 → 1**：网关唯一后端变成 Oathkeeper，`allow-gateway-to-order/admin` 删除——Day 18 实测的 `fromEntities: [ingress]` 结论原样复用（第二跳 oathkeeper→order 是普通 Pod 身份，用标准 NP，不浪费 CNP）；
2. **+8 条标准 NP**：认证链的 Pod 间依赖全部白名单化（总 NP 11 → 19）；
3. **`allow-debug` 扩两处**：认证栈四件套的探针 + port-forward（4433/4434/4455/4466/8080），datastores 的 selector 补 `postgres-kratos/postgres-keto`；
4. **`task k8s-test` 断言同步**：NP ≥15、CNP ≥1（原 ≥2 是为两条网关 CNP 写的，断言必须跟着矩阵走，否则改道当天测试就红）。

## 决策 6：`k8s-load.sh` 从"伪造 JWT"改为"拿真会话"

Day 16-18 的压测脚本在本地用 `JWT_SECRET` 伪造 HMAC token 直接打网关——改道后**这条路过不了 Oathkeeper**：伪造 token 不是 Kratos 签发的 session，`cookie_session`/`bearer_token` 都会拒（这正是本日要的行为）。

新流程（脚本内自动完成）：

```
port-forward svc/kratos:14433
  → GET /self-service/registration/api 取 flow → 提交注册（容忍已存在）
  → GET /self-service/login/api 取 flow → 提交登录 → session_token
  → 压测请求带 Cookie: ory_kratos_session=<token>
       （日志里手动传 Cookie 即可绕过浏览器的域限制——cookie 域问题只存在于浏览器）
```

带会话后的完整链路：网关 → Oathkeeper（验会话 + Keto 授权 + id_token 注入）→ order（JWTAuth 验签）——压测流量走的正是生产链路，比伪造 token 更真实。

## 决策 7：授权器从 `keto_engine_acp_ory` 迁到 `remote_json`（实测倒逼）

Oathkeeper 的 `keto_engine_acp_ory` 授权器把请求发到**遗留 API**：

```
POST {base_url}/engines/acp/ory/{flavor}/allowed     ← 现代 Keto v26 已移除，实测 404
```

授权链当时的表现是：认证通过 → 授权 404 → `expected status 200 but got 404` → 请求 500。这不是配置写错，是 **Ory 自家组件间的版本断层**——Oathkeeper v26 还在调 Keto 早已删掉的接口（Compose 存档同样带病，Day 12 的授权测试与 Day 10 的 200 预期一样，属于"文档写的是预期"）。

替代方案是 `remote_json` 授权器——直调现代 Check API，且状态码语义**恰好对齐**：

```
POST http://keto:4466/relation-tuples/check
  {"namespace":"Order","object":"*","relation":"viewers","subject_id":"<会话主体>"}

Keto 返回：200 {"allowed":true} → remote_json 放行
          403 Forbidden        → remote_json 拒绝（客户端拿 403）
```

规则级 `payload` 模板逐条声明 namespace/relation 映射（原 `required_action` 的等价物）：

| 规则 | 原 action/resource | 现 relation |
|---|---|---|
| protected-order-routes | Order:read | `Order:*#viewers` |
| protected-review-routes | Review:write | `Review:*#writers` |
| admin-order-routes | Order:manage | `Order:*#managers` |

全局配置必须带 `remote`/`payload`（schema 必填，缺了启动 fatal——坑 6）和 `retry`（nil 指针会 panic）；规则级配置按字段覆盖全局。

## 资源预算

| | Day 20 结束 | Day 21 | 增量 |
|---|---|---|---|
| bookstore 渲染资源 | 52 | **85** | +33 |
| ├ Deployment | 7 | 13 | kratos/oathkeeper/keto/webhook + 2 Postgres |
| ├ Service | 7 | 13 | 上述 6 件 |
| ├ ConfigMap/Secret | 10 | 17 | 各组件 config + secret |
| ├ NetworkPolicy | 13 | 20 | +8 NP，CNP 2→1（净 +7） |
| ├ PVC | 4 | 6 | kratos/keto 库 |
| └ Job（hook） | 0 | 1 | keto-init |
| 监控栈 | 25 | 25 | 不变 |

## 范围红线（明确不做）

- **Hydra（OAuth2/OIDC，Day 11）不迁**——路线图 Day 21 的动词是"认证体系迁移"，OAuth2 授权码流是另一个故事；Compose 里保留，挂账；
- **不换 experimental CRD**——ExternalAuth 方案封存为对照决策（01 篇三关查证），等特性毕业再启用；
- **认证组件不加 HPA/PDB**——单副本教学部署，Day 18 的容量工具留给业务面（挂账）；
- **Vault 收 Secret 红线继续挂账**——本日只做到"密钥进 Secret 模板 + 单一派生源"，values 明文维持 Day 19 的开发环境约定；
- **auth 组件 metrics 不进监控栈**——Oathkeeper/Kratos/Keto 自带 metrics 端点（4455/4431/4468），但 Day 20 是推模型，接入要改 Collector 配置，挂账；
- **Compose 侧不复测**——`configs/` 存档保持原样（含 RSA/HMAC 不匹配的 Bug），复测时一并修，挂账如实记录。

## 路线图更新

```
Day 21  认证体系 ✅（方案 A 反代：迁 ORY 四件套 + 改道 + 白名单重排）
Day 22  Cilium Service Mesh（L7 授权：CNP 的 fromToRules/HTTP 规则）
        · 本日新链路给 Day 22 提了个问题：L7 策略现在要挂在哪一跳？
          网关→oathkeeper 与 oathkeeper→order 是两段独立流量，
          Hubble 的 hubble:9965 指标（Day 20 Collector 代抓）正好观察两段
遗留    ExternalAuth 毕业后的切换路径（backendRef 改回 + filter，Oathkeeper 全复用）
        Hydra 迁移、auth 栈 HPA、metrics 接入、Vault 红线、Compose 存档复测
```

下一步：chart 逐文件讲解、脚本改造与实测坑记录（03 篇）。
