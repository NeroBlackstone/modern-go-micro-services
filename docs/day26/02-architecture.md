# Day 26 · 架构：判决缓存 session-cache 与两通道优化

## 一、判决链改前 / 改后

```
改前（Day 25）：每业务请求一组跨集群往返
  浏览器 ─cookie─▶ edge → shop 网关 → oathkeeper
                                            │ 每请求
                                            ▼
                    edge → corp 网关 → Kratos → PG     ← 延迟 + 耦合 + 查库

改后（Day 26 · 方案 A）：
  浏览器 ─cookie─▶ edge → shop 网关 → oathkeeper
                                            │ 集群内
                                            ▼
                                      session-cache ─hit─▶ 直接返回判决
                                            │ miss（每 TTL ≈1 次）
                                            ▼
                    edge → corp 网关 → Kratos → PG     ← 只剩回源段

改后（Day 26 · 桌面/CLI 通道，已在树里）：
  桌面/CLI ─Bearer AT(JWT)─▶ ... → oathkeeper → jwt 认证器
                                      │ JWKS 后台拉取（非热路径）
                                      ▼
                              本地验签（零回源、零网络依赖）
```

**两个通道、两种优化、一个结论**：web cookie 是不透明 token → 只能缓存
判决（session-cache）；桌面/CLI 的 hydra AT 本来就要发 → 配成 JWT 走
本地验签（`STRATEGIES_ACCESS_TOKEN=jwt` + oathkeeper jwt 认证器）。
详见 01 篇决策表。

## 二、session-cache 组件设计

```
oathkeeper ─GET /check（Cookie / Authorization 透传）─▶ session-cache:8080
                                                          ├ /check   判决入口
                                                          ├ /stats   计数（只对 oathkeeper 可见）
                                                          └ /health  探活
```

| 设计点 | 选择 | 理由 |
|---|---|---|
| key | `sha256(kind + 凭据值)`（cookie / Authorization / X-Session-Token 三种凭据） | 定长、不存原文；同一会话多请求命中同一条 |
| 缓存内容 | whoami **200 响应体原样透传** | 对 oathkeeper 的 `subject_from/extra_from` 模板透明——缓存层不是新判决者，只是旧判决的快照 |
| 负缓存 | **不做**（401 不缓存） | 匿名流量缓存无收益；新登录的 cookie 与旧判决无关，但省容量、少语义 |
| 回源合并 | 手写 singleflight（同 key 并发 miss → 1 次回源） | TTL 到期瞬间的并发不打成回源风暴；不引 x/sync 依赖 |
| TTL | 30s + 0~10% 抖动 | 抖动防同批过期（雪崩最小防线）；30s 见 01 篇语义边界 2 |
| 上游错误 | 502（= 认证失败，fallthrough 到下探） | oathkeeper 只认 200；**绝不兜底放行** |
| 容量 | 10000 条，超限先清过期再按 map 序丢 | 教学场景够用，不值得上 LRU |
| Set-Cookie | 不透传 | kratos 会话续期默认关闭；将来开启要跟着补（头注释有账） |

## 三、oathkeeper 配置变化（唯一判决配置改动）

```yaml
cookie_session:                          bearer_token:
  check_session_url:                     check_session_url:
    http://session-cache:8080/check  # ←   http://session-cache:8080/check  # ←
    （原 http://auth.corp.local/sessions/whoami）
```

- `jwt` 认证器**不动**（本地验签本来就不打 whoami）；规则顺序
  `cookie_session → jwt → bearer_token` 不动；
- **Compose 存档故意分叉**：`configs/oathkeeper/oathkeeper.yml` 保持直连
  whoami——存档不引入 session-cache 组件（红线：不复活 Compose 栈）。
  两份头注释互指声明：**判决源语义一致，物理路径按部署形态各走各的**。

## 四、网络矩阵变化（Day 26）

| | 改前 | 改后 |
|---|---|---|
| shop 标准 NP | 23 | **25**（+allow-oathkeeper-to-session-cache 入站、+allow-session-cache-egress 出站；断言 23→25，只降不升才查） |
| oathkeeper 出站 | edgeCIDR:80（whoami 热路径）、keto、apps | **+session-cache:8080**；edgeCIDR:80 **保留但语义收窄**——只剩 jwt 认证器的 JWKS 后台拉取 + 4e 连通性直测 |
| session-cache 出站 | — | edgeCIDR:80（whoami 回源，热路径唯一剩下的跨集群段）+ DNS（allow-dns-egress label 集表新增 session-cache） |
| session-cache 入站 | — | 仅 oathkeeper:8080——`/stats` 也因此只对 oathkeeper 可见，管理端点不额外开口子 |
| corp 侧 | 不变 | **零改动**（NP、路由、kratos 全不动） |
| 跨集群 NP 总量 | 不新增对象 | 不新增——两条 ipBlock 的**归属**挪了（oathkeeper → session-cache），值还是 `crossCluster.edgeCIDR` |

**判决层次序（改后完整版）**：

```
Cilium egress NP（session-cache 侧，ipBlock 本网关/32:80）
  → 宿主 ufw INPUT（两网段 → :80）
    → edge nginx server_name（域名即白名单）
      → corp 网关 HTTPRoute（hostname + 路径白名单）
        → Kratos whoami（仅 miss 时到达）
```

## 五、测试设计（k8s-deploy.sh 4f，四条断言）

| # | 断言 | 证明什么 |
|---|---|---|
| ① | session-cache pod 内 wget whoami → HTTP/ | 回源通路（NP ipBlock / CoreDNS / edge 挪了发起端之后仍通） |
| ② | 注册拿会话 → 200 | 判决链的输入（含跨集群注册钩子） |
| ④⑤ | burst×10 → `/stats`：**回源增量 ≤2、命中增量 ≥8** | **缓存生效的直接判据**——4e 证明跨集群通，这里证明通了但不再每请求都走 |
| ⑥ | kratos 缩 0：TTL 内 200 且**回源零增量** → TTL 耗尽 401 → 恢复 200 | 可用性解耦**有界**：缓存独立放行 / 失败即认证失败 / 可重建 |

**⑥ 的隔离变量是回源计数，不是 pod 状态**——kratos 终止宽限期（30s）
内 pod 还活着，"缩 0 后还能 200"什么也证明不了；`upstream_calls` 零增量
才证明这条判决来自缓存。TTL 等待从**预热时刻**起算（`TTL+5-elapsed`），
确定性等待，不赌 pod 删除耗时。断言失败也先恢复 kratos 再 error——
不把故障态留给后续测试。

## 六、十个决策

1. **缓存 vs JWT 化**：缓存（标准）胜出，JWT 化 Kratos 实验特性 + 结构
   代价（01 篇对照表）——桌面/CLI 侧的 JWT 是 hydra 标准配置，不在此列；
2. **TTL=30s，接受吊销窗口**：登出传播延迟 ≤ TTL 是方案 A 固有语义，
   文档+测试钉住，不做登出主动失效（跨集群通知 webhook 是过度设计）；
3. **只缓存 200**：负缓存无收益（01 篇语义边界 1）；
4. **对 oathkeeper 透明**：只换 `check_session_url`，认证器契约
   （200+identity JSON）不变——rules.json、mutator、keto 判决零改动；
5. **/stats 借道 oathkeeper 读**：入站 NP 只开给 oathkeeper，测试 exec 进
   oathkeeper pod 读数——不为测试开第二个入口（路由即白名单同款思路）；
6. **oathkeeper 保留 edgeCIDR egress**：jwt 认证器的 JWKS 后台拉取仍需
   跨集群——"热路径挪走"≠"oathkeeper 不再出集群"，注释同步收窄语义；
7. **Compose 存档分叉声明**：同源义务从"URL 逐字节一致"降级为"判决源
   语义一致 + 头注释互指"——组件不存在的部署形态不硬凑 URL；
8. **singleflight 手写**：不为 20 行逻辑把 x/sync 从 indirect 提为直接
   依赖；
9. **edgeCIDR 未注入时 egress 全拒**：裸 helm install（非 deploy 流程）
   下 policyTypes 声明 Egress 零规则 = 全拒——宁可回源失败，不开无目的地
   的口子；
10. **NP 断言 23→25**：新增策略是常态，把下界抬到"当前应有的完整集合"
    ——只降不升才查的口径不变，基线跟着演进。

## 七、范围红线

- **不碰 corp 侧**：kratos/hydra/路由/NP 零改动（缓存是 shop 侧的优化）——
  唯一例外：4f 韧性测试炸出的 `secrets.cookie` 缺失暗伤（重启即全员登出），
  两份 kratos.yml 补静态密钥，见 03 篇坑 7；
- **不碰判决分工**：身份判决跨集群、授权判决本地，与 Day 25 相同；
- **不引入实验性 API**：纯 Go 组件 + 标准 NetworkPolicy；
- **不复活 Compose 栈**：存档只保持语义对齐（分叉声明）；
- **不做会话 JWT 化**（01 篇选型红线）、**不做登出主动失效**（决策 2）、
  **不做跨集群 mTLS**（Day 26+ 优化篇，C 方案）；
- **测试不弱化**：4e 跨集群通路断言保留（JWKS 还靠它），4f 是新增不是替代。

链路与决策到此，逐文件改动与坑见 03 篇。
