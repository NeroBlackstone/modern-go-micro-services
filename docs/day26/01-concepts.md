# Day 26 · 概念：热路径优化——本地验签与判决缓存

Day 25 把身份面拆上 corp 集群时，刻意留下了一条"贵"的路径：shop 集群的
oathkeeper **每个业务请求**都要跨集群打 `auth.corp.local/sessions/whoami`。
02 篇的原话是"代价真实可见，优化才有讨论的锚点"——本日就是那个讨论，
分两半落地：**桌面/CLI 通道换 JWT 本地验签**（已在树里，测试 ⑨b/1f 钉住），
**web cookie 通道加判决缓存**（本日主体，session-cache）。

## 一、热路径的三宗罪

```
shop pod → 本桥网关(host edge) → corp serverlb → corp 网关 → Kratos → PG
   └──────────── 每请求一组跨集群往返 ×4 跳 ────────────┘        └ 库查询 ┘
```

1. **延迟**：每个 API 请求多一组跨集群往返，还有宿主 nginx 用户态一跳；
2. **可用性耦合（最伤）**：corp 集群或 Kratos 一挂，shop 全部 API 的认证
   判决跟着 401——拆集群本来是为了隔离故障域，这条路径让爆炸半径反向
   穿透，拆了等于白拆；
3. **每请求查库**：会话是不透明 token，whoami 每次都要回 PG 校验。

## 二、凭证形态决定优化通道

同一套认证链上跑着三种凭证，形态不同，能用的优化也不同：

| 通道 | 凭证 | 形态 | 优化手段 |
|---|---|---|---|
| web 浏览器 | `ory_kratos_session` cookie | **不透明 token**（Kratos 签发，服务端存根） | 只能**缓存判决**（introspection cache） |
| 桌面/CLI | `Authorization: Bearer <hydra AT>` | Day 26 起是 **JWT**（`strategies.access_token=jwt`） | **本地验签**（JWKS 后台缓存，零回源） |
| 会话 token | `ory_st_*`（bearer_token 兜底） | 不透明 | 跟 cookie 同款缓存 |

**本地验签是理论上限**：JWKS 后台周期拉取，每个请求纯 CPU 验签，判决
零网络依赖。但它要求凭证本身是自包含的 JWT——Kratos 的会话 cookie 要
变 JWT 得开它的 **experimental 特性**（`session.issuer_url` 那套），
且带来三个结构性代价：cookie 从几十字节涨到 ~1KB（每请求都带着）、
服务端无法即时吊销（要吊销就得回到黑名单查询，绕回缓存问题）、
登出语义弱化。**按"规避实验性能力、推标准等价实现"的选型口径，不走这条。**

## 三、方案 A：判决缓存（introspection cache）

不透明 token 的标准答案——真实世界多数 IdP 就这么做（OAuth2 reference
token 的 introspection caching 同款模式）：

```
oathkeeper ──check──▶ session-cache（shop 本集群）
                        ├─ hit : 直接返回缓存的 whoami JSON（零跨集群）
                        └─ miss: 回源 auth.corp.local/sessions/whoami，200 才缓存
```

- **热路径从"每请求跨集群"变成"每 TTL 一次"**：burst 流量下回源≈1 次；
- **可用性解耦（有界）**：corp 挂了，已缓存判决继续放行到 TTL 耗尽——
  shop API 不再跟身份面同生共死；耗尽后回源失败 = 认证失败，绝不兜底放行；
- **代价：吊销/登出传播延迟 ≤ TTL**。corp 侧 logout 后会话已死，本侧
  最多还放行 TTL 秒——这是方案 A 的**固有语义**，不是实现瑕疵。
  TTL 30s 是教学取值（够短看得到语义，够长测得出收益）。

## 四、三方案对照与取舍

| 方案 | 削掉什么 | 代价 | 本日取舍 |
|---|---|---|---|
| A. 判决缓存 | 延迟 + 耦合（有界） | 吊销窗口 ≤ TTL | ✅ web cookie 通道采用 |
| B. 会话 JWT 本地验签 | 整条网络路径 + 查库 | Kratos experimental；cookie 膨胀；无法即时吊销 | ❌ 只作对照记录（选型红线） |
| C. 传输优化（mTLS/直连去 hairpin） | 只削延迟 | 不解耦；本 lab 被 docker 反欺骗堵着直连 | ⏸ Day 26+ 优化篇（前提"代价被测试暴露"已满足） |

**桌面/CLI 通道走的是 B 的形态但没有 B 的代价**：hydra AT 本来就要发
（协议要求），把它配成 JWT（`STRATEGIES_ACCESS_TOKEN=jwt`）是 hydra 的
标准配置而非实验特性——所以 Day 26 上半场给 Bearer 通道开 jwt 认证器
（本地验签），下半场给 cookie 通道上 A（缓存）。**两条通道各取所需，
共享同一个结论：热路径不该每请求跨集群。**

## 五、缓存的三条语义边界

写进 `cmd/session-cache` 头注释、测试逐条钉住的三条：

1. **只缓存 200**：401 不缓存——负缓存对匿名流量毫无收益，还白占容量；
2. **传播延迟 ≤ TTL**：登出/禁用类操作在本侧有界滞后（决策表里的
   "接受窗口"）；TTL 加 0~10% 抖动防同批过期（雪崩最小防线）；
3. **缓存的是判决结果不是会话本体**：whoami 响应体原样透传，
   oathkeeper 的 `subject_from`/`extra_from` 模板照常工作——缓存层对
   认证器**透明**。上游 Set-Cookie 不透传（kratos 会话续期默认关闭，
   将来开启要跟着补）。

## 六、与 Day 24/25 的连续性

- **路由即白名单**不变：session-cache 没有 hostname、不出网关，它是
  oathkeeper 与 whoami 之间的一段集群内路径；`/stats` 只对 oathkeeper
  可见（入站 NP 收窄），管理端点不额外开口子；
- **判决分工不变**：身份判决（whoami 结果）跨集群、授权判决（keto check）
  在本集群——本日只优化前者的数据来源，不碰分工；
- **两条跨集群流量的拓扑不变**（whoami 回源、注册钩子），变的只是
  whoami 回源的**发起频率**（每请求 → 每 TTL）与**发起端**（oathkeeper
  → session-cache）；
- **红线继承**：实验性 API 零引入（缓存是纯 Go 组件 + 标准 NP）、
  Compose 栈不复活（存档 oathkeeper.yml 保持直连 whoami，分叉声明）、
  监控不拆双份。

链路与概念到此，设计与决策见 02 篇。
