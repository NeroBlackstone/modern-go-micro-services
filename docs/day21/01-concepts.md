# Day 21 - 认证体系：为什么"ForwardAuth 挂 Gateway listener"要先过三关查证？

## 从"认证链还留在 Compose"说起

回看 Day 15-20 把业务面、网络、容量、Helm、可观测性逐一收编进 K8s，唯独有一块一直没动：

```
Day 20 结束时的认证现状：

Compose 侧（Day 10-13 建的，还在 compose.yml 里跑）：
  Kratos（身份） → Oathkeeper（认证+授权网关） → Keto（权限）
  Traefik forwardauth 中间件 ──▶ oathkeeper:4455/decisions

K8s 侧（Day 17 起的网关入口）：
  浏览器 ──▶ Cilium Gateway ──backendRef──▶ order-service   ← 裸奔
                                        └─▶ admin-service   ← 任何人可打
```

Day 17/18/19/20 的路线图里四次预告过同一件事：

> **Day 21：认证体系——Oathkeeper ForwardAuth 挂 Gateway listener**

本日就是兑现这句话。但"挂上去"之前，得先回答三个问题——每一个都得查证，而第一个查证就差点把我带沟里。

## 一、Compose 的 ForwardAuth 是怎么工作的

先回忆要复刻的语义（Day 10 的 Traefik 接法，[compose.yml:507](../../compose.yml)）：

```
浏览器 ──▶ Traefik ──(1) 影子请求──▶ Oathkeeper /decisions
              ▲                          │
              │                   (2) 200 允许 / 401 拒绝
              │                          │
              │            （200 时附带 mutator 生成的 Authorization 头）
              │◀─────────────────────────┘
              │
              └──(3) 同一个原始请求 ──▶ order-service（带上注入的头）
```

三个要点，缺一不可：

1. **先问后转**：每个请求先被"请示"一次鉴权服务，通过才转发——鉴权服务本身**不碰真实流量**；
2. **逐规则策略**：Oathkeeper 按 `rules.json` 决定这条路径要不要认证、过不过 Keto、注入什么头；
3. **头注入**：`authResponseHeaders=Authorization` 把 Oathkeeper 签的 JWT 带回原始请求，后端服务（order 的 `JWTAuth`）靠它拿用户身份。

K8s 里这套语义的行业标准名字叫 **ext_authz（External Authorization）**——Envoy 的成熟内置过滤器，工作方式与 Traefik forwardauth 逐项对应：

| Traefik | Envoy / Cilium |
|---|---|
| ForwardAuth 中间件 | `ext_authz` HTTP 过滤器 |
| auth URL（/decisions） | Authorization Service |
| 2xx 放行 / 401 拒绝 | 同左（302 还能透传跳转） |
| authResponseHeaders | `allowedResponse_headers` → 注入上游请求 |

**Envoy 这一层没有问题**——过滤器稳定、语义齐备。问题出在：谁来告诉 Envoy"这个路由要挂 ext_authz"？

## 二、查证链：Cilium Gateway 的配置入口只有一个

本栈的网关是 Cilium 1.20.5 的 Gateway API 实现（Day 17 选型）。Cilium 的规矩是：**Envoy 配置不许手写，全部由 operator 从 Gateway API 资源翻译生成**。所以问题变成——Gateway API 资源里有没有表达 ext_authz 的字段？

### 查证 1：Cilium 1.20 有没有原生支持？——有

第一轮我用正则在源码树里搜 `ext_authz`/`securitypolicy`，只搜到 vendor 目录，得出"没有"的结论。**这个结论是错的**——拼写漏了：Cilium 的实现文件叫 `http_external_auth`，示例目录叫 `external-authz`，都不匹配我搜的模式。换对关键词后全貌立刻出来：

```
examples/kubernetes/gateway/external-authz/        ← 官方示例（README + manifests + 测试服务）
operator/pkg/model/ingestion/gateway.go:459        ← case HTTPRouteFilterExternalAuth:
operator/pkg/model/ingestion/testdata/gateway/http_external_auth{,_grpc,_grpc_tls}/
                                                     72 个测试数据文件
```

官方示例的 HTTPRoute 片段（与 Gateway API 规范逐字段一致）：

```yaml
filters:
  - type: ExternalAuth
    externalAuth:
      protocol: HTTP                    # 还支持 GRPC（OPA 这类 gRPC 鉴权服务用）
      backendRef:
        name: auth-service              # 鉴权服务的 Service
        port: 8080
      http:
        path: /check                    # 鉴权请求路径前缀
        allowedResponseHeaders:         # 鉴权响应中允许注入上游请求的头
          - X-Test-Authz
```

**语义映射逐项核实**（读了 Cilium 翻译层和 Envoy proto 源码，不是看二手文档）：

- `http.path` → Envoy `path_prefix`。proto 注释原文：*"Sets a **prefix** to the value of authorization request Path"*——即鉴权请求路径 = `/decisions` + 原始路径。**与 Traefik `forwardauth.address=.../decisions` 的拼接语义完全一致**，Oathkeeper 的逐路径规则匹配照常工作；
- `allowedResponseHeaders` → Envoy `AllowedUpstreamHeaders`（*"added to the original client request"*）——鉴权响应里的 `Authorization`、`X-User-*` 会被合并进发往后端的原始请求。留空 = 全部放行。**这就是 `authResponseHeaders` 的等价物**；
- 返回码语义同 Traefik：2xx 放行、非 2xx 原样返回客户端。

### 查证 2：Gateway API 上游有没有这个字段？——有，但带实验标记

`HTTPRouteFilterExternalAuth` 在 Gateway API v1.6.3 的类型文件里（`HTTPRouteFilterType = "ExternalAuth"`），但每一处定义都挂着：

```go
// <gateway:experimental>
HTTPRouteFilterExternalAuth HTTPRouteFilterType = "ExternalAuth"
```

`<gateway:experimental>` 的含义：这个特性**只编译进 Experimental 通道的 CRD 文件**。Gateway API 把发布物分两条通道（同一版本号、不同内容）——Standard 只含毕业特性，Experimental 是超集。新特性一律先走实验通道，语义稳定后才毕业：Kubernetes 对 GA 字段有"发布后不可破坏兼容"的硬约束，这是 API 治理的标准做法。

### 查证 3：本项目装的是哪条通道？——Standard，没有这一页

```
k8s-deploy.sh:90   "=== Step 2: 安装 Gateway API CRDs (standard channel v1.6.3) ==="
k8s/gateway/gateway-api-crds.yaml   grep ExternalAuth → 0 处
```

对照实验（拉上游 v1.6.3 官方发布物）：

| 通道 | HTTPRoute CRD 文件 | `ExternalAuth` 出现次数 |
|---|---|---|
| standard | 429 KB | **0** |
| experimental | 530 KB | **40**（枚举值 + 字段 schema + CEL 校验） |

注意缺的不是"CRD 本身"——两条通道都有 `httproutes.gateway.networking.k8s.io` 这个 CRD，缺的是**这一个 CRD 里的一段 schema**。后果：往标准通道集群 apply `type: ExternalAuth` 的 HTTPRoute，**API Server 在校验阶段直接拒收（400）**，请求根本到不了 Cilium。Cilium 官方示例 README 也专门写了前提：

> This example assumes … Gateway API CRDs with `ExternalAuth` support are installed

### 查证方法论（本日最重要的教训）

第一轮查证我因为**搜索正则漏了拼写**（`ext_authz` 匹配不到 `external-auth`/`http_external_auth`），得出了"Cilium 没有 ext-auth 钩子"的假阴性结论，方案差点定成"反代兜底"。换关键词重搜源码树 + 读上游类型文件 + 对照官方示例三步之后，结论完全反转。

**排障与选型的查证顺序**：官方示例/源码实现（有没有）→ 上游类型定义（什么标记）→ 本地安装版本（装没装）→ 三者都对上才叫"可用"。任何一步用二手转述代替，都可能拿到假阴性或假阳性。

## 三、三关过后，摆在面前的三个方案

| 方案 | 机制 | 代价 |
|---|---|---|
| **A. Oathkeeper 反代模式**（proxy :4456） | 网关 `backendRef` 直指 Oathkeeper，它验完自己转发——纯标准 Gateway API 能表达 | 多一跳代理；Oathkeeper 进数据路径 |
| B. `HTTPRoute + ExternalAuth`（真 ForwardAuth） | Cilium 原生 ext_authz，网关直连后端，Oathkeeper 只做旁路顾问 | **必须把集群 CRD 换成 experimental 通道** |
| C. 手写 CiliumEnvoyConfig 注 ext_authz | 绕过 Gateway API 直配 Envoy | ❌ 查证不可行：1.20 的 CEC 只服务 Service L7 LB（`cilium.io/lb-l7` 注解），够不到 gateway 的 Envoy |

**决策：方案 A**（用户拍板）。理由很朴素：ExternalAuth 的唯一入场券是换 experimental CRD，而实验通道字段没有兼容承诺——为一个特性把整个集群的 CRD 换通道，收益配不上风险。方案 B 的查证过程不白费：它是 02 篇的对照决策，也是未来 Cilium/Gateway API 把这个特性毕业后的**升级路径**（届时只需把 `backendRef` 改回去 + 加 filter，Oathkeeper 的部署与规则全部复用）。

## 四、方案 A 到底改了什么

```
【改道前】                        【改道后（方案 A）】

Gateway(Envoy)                    Gateway(Envoy)
   │ backendRef: order-service        │ backendRef: oathkeeper:4456（只改这一处）
   ▼                                  ▼
order-service:8080                Oathkeeper:4456（反代）
                                     │ 按 rules.json 逐规则：
                                     │ ① authenticator 验证（cookie/bearer → Kratos whoami）
                                     │ ② authorizer 授权（remote_json → Keto Check API）
                                     │ ③ mutator 注入（id_token 签 JWT 进 Authorization）
                                     ▼
                                  order-service:8080 / admin-service:8084（upstream 由规则决定）
```

与 ForwardAuth 的语义对照——**决策粒度、认证链、头注入全部等价，差别只在"谁来转发"**：

| | Traefik ForwardAuth（Compose） | 方案 A（本日） |
|---|---|---|
| 谁转发业务请求 | Traefik（唯一反代） | Oathkeeper（第二跳反代） |
| Oathkeeper 角色 | 纯顾问（/decisions 只应答） | 反代（验完亲自转） |
| rules 的 `upstream` | 仅元数据 | **真正生效** |
| 与后端的连接 | 网关直连 | Oathkeeper 直连 |

方案 A 还有一个意外红利：**预检 OPTIONS 不用补规则**。Envoy 的过滤器链顺序是 `ext_authz → CORS → router`（方案 B 下预检会先打到鉴权服务），而方案 A 没有 ext_authz，CORS 滤器直接短路应答预测请求，根本到不了 Oathkeeper——Compose 时代的 CORS 行为原样保留。

## 五、要迁的不只是 Oathkeeper

Oathkeeper 的 rules.json 不是孤立的，它背后是一条完整依赖链（Day 10-12 建的）：

```
rules.json
  ├─ authenticators: cookie_session / bearer_token
  │     └──▶ Kratos :4433/sessions/whoami   （会话是谁的？）
  ├─ authorizers: remote_json（Day 21 改道，原 keto_engine_acp_ory 已失效）
  │     └──▶ Keto :4466/relation-tuples/check（这个人有没有权限？）
  ├─ mutators: id_token（签 JWT）
  │     └──▶ 需要签名密钥（见 02 篇决策 4：与后端验签的匹配问题）
  └─ 注册链：Kratos ──注册钩子──▶ webhook ──▶ Keto Group:users
        （没有 webhook，新注册用户不在 users 组 → 授权全挂）
```

所以本日迁移单位是 **Oathkeeper + Kratos + Keto + webhook + 两套 Postgres**——一个都不能少，少 webhook 则"注册成功但登录后 403"，少 keto 则授权链静默降级。

## 本日交付物对应

| 概念 | 落点 |
|---|---|
| ForwardAuth 语义复刻 | `gateway/httproutes.yaml` 的 backendRef 改道（02 决策 1） |
| 配置收编 + 同源两份 | `charts/bookstore/files/auth/`（02 决策 2） |
| migrate/init 的 K8s 落位 | initContainer + Helm hook Job（02 决策 3） |
| 签名密钥匹配修复 | jwks 从 JWT_SECRET 派生（02 决策 4） |
| 白名单跟着流量矩阵改 | `network/allow-*.yaml`（02 决策 5） |
| 压测脚本拿真会话 | `scripts/k8s-load.sh`（02 决策 6） |
| 授权器迁 remote_json | `files/auth/oathkeeper/*`（02 决策 7，实测倒逼） |

下一步：方案 A 的架构决策全文、资源预算与范围红线（02 篇）。
