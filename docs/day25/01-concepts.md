# Day 25 · 概念：身份上提一个集群，授权下沉一个集群

Day 24 结束时，全栈在一个 k3d 集群里：`auth./order./admin./idp.` 四个域名、
一个网关、一个 namespace。本日回答的问题是——**当"登录"是公司级的事、
"书店"只是一个业务群时，部署形态应该长什么样**。

## 一、两级模型：身份是共享事实，授权是域内事实

```
公司层（corp 集群）                业务群层（shop 集群）
┌─────────────────────┐          ┌──────────────────────┐
│ 你是谁（Kratos）      │          │ 你能动什么（Keto）      │
│ 票口（Hydra）         │  跨集群   │ 业务 API + 门卫        │
│ 登录页 / 登录桥        │ ◄──────► │ (oathkeeper/webhook)  │
│ cookie Domain=corp.local        │ 书店的 Group:users     │
└─────────────────────┘          └──────────────────────┘
   共享事实：全公司一份                域内事实：每个业务群一份
```

沿用 Day 24 讨论定下的口径：

- **身份上提**：密码、会话、OAuth2 票据是全公司共享事实——一个 Kratos、
  一个登录页、一份 cookie，第二个业务群接入时零新增身份系统；
- **授权下沉**：`Group:users 能 read Order:*` 这类关系的生产者、消费者、
  被保护资源全在业务域内——Keto 跟着业务群走，谁也不替谁裁决。

## 二、集群边界 = 物理边界

Day 24 之前讨论过"逻辑拆（namespace）还是物理拆（集群）"，当时的结论是
"先逻辑拆，等第二个业务群再物理拆"。本日**直接跳到物理拆**——不是因为
条件变了，而是因为本日的目标变了：**尽可能模拟真实场景**。真实企业里
IAM 团队和业务团队的边界就是故障域、发布权限、网络的边界，namespace
给不了这三样：

- 书店把集群打爆，不应该带走全公司的登录（爆炸半径）；
- 业务的 CI/CD 权限，不应该摸得到身份服务的 Deployment（变更权限）；
- "跨边界"应该是一条真实的网络路径，而不是一条 NetworkPolicy 规则
  （网络边界）——代价、故障、排障全都真实发生。

## 三、edge：模拟公司 DNS/LB 的那层

浏览器只认域名，不认识集群。真实企业里 `auth.company.com` 的 DNS 解析
到 IAM 集群的 LB、`order.company.com` 解析到业务集群的 LB——实验室里用
一个宿主 nginx 复刻这层：

```
宿主 :80 (edge, --network host)
  ├─ server_name auth./idp.corp.local      → proxy_pass corp serverlb:80
  └─ server_name order/admin/grafana/internal.bookstore.corp.local
                                           → proxy_pass shop serverlb:80
  └─ 其余 Host                              → 404（域名即白名单）
```

edge 是**宿主层**设施，不属于任何一个集群——和真实世界里"DNS/LB 归
平台团队、不归任何一个业务集群"同构。

## 四、split-horizon DNS：服务端跨集群调用怎么找对门

浏览器流量经 edge 分流（宿主层解决），但**服务端到服务端**的跨集群调用
不经过浏览器——oathkeeper 每请求要打 `auth.corp.local/sessions/whoami`，
kratos 注册钩子要打 `internal.bookstore.corp.local`。这些名字在各自集群
里本来解析不了，用 CoreDNS `hosts` 插件注入（模拟内网 DNS 的 split-horizon：
**同一个名字，不同网络里解析到不同地方**）：

```
shop 集群 CoreDNS:  auth.corp.local        → 172.24.0.1（shop 桥网关 = edge）
corp 集群 CoreDNS:  internal.bookstore.corp.local → 172.19.0.1（corp 桥网关 = edge）
```

注入的是**本网关 IP** 而不是对端容器 IP——这是排障换来的（见 05 篇：
直接打对端容器 IP 会被 docker 反欺骗规则丢）。

## 五、跨集群只有三条流量

| 流量 | 方向 | 形态 | 性质 |
|---|---|---|---|
| whoami 热路径 | shop → corp | oathkeeper 每业务请求 → edge → corp 网关 → kratos | **每个 API 请求多一跳**——代价真实可见，优化（会话缓存/JWT 本地验签）才有讨论的锚点 |
| 注册钩子 | corp → shop | kratos → edge → shop 网关 → webhook → keto | 身份面发起、业务面落账（Group:users 是业务事实），方向反直觉 |
| 浏览器重定向 | 双向 | auth.corp.local ↔ order.bookstore.corp.local | 经 edge、跨集群，但浏览器无感——**SSO 的本质：拓扑在服务端，会话在域名上** |

集群内调用（桥→hydra、oathkeeper→keto、服务→库）一个字节没变。

## 六、cookie 跨越一切：Domain=corp.local

两级模型在浏览器侧的兑现点：登录发生在 `auth.corp.local`，会话 cookie
带 `Domain=corp.local`——`order.bookstore.corp.local` 与 `auth.corp.local`
同属 `corp.local` 站点（同站规则），顶层导航与 XHR 自动携带。**集群拆了，
会话不拆**：浏览器根本不知道背后是两个集群。

## 七、反面概念（本日排障的三个主角，详见 05 篇）

- **docker 反欺骗**：宿主 `raw PREROUTING` 里 `daddr=容器IP 且 iif≠自己桥 → 丢`，
  在 DNAT 之前执行——跨集群直连对端容器 IP 是死路；
- **ufw INPUT**：pod 打宿主 edge 要过宿主入站防火墙，默认拒绝；
- **Cilium egress NP**：pod 出集群的每一跳都在 default-deny 白名单里，
  新通路的网关 IP 不在旧白名单中——SYN 根本不出集群。

三层叠在一起的症状是同一个："curl 宿主通、pod 打不通"。**宿主通 ≠ pod 通**：
宿主走 OUTPUT 路径，pod 走 PREROUTING/FORWARD/INPUT 路径，三层防火墙
各管一段——这是本日最值钱的一条排障经验。

## 八、与 Day 24 的连续性

- 路由即白名单：从"路径维度"扩展到"**hostname 维度**"——auth 域的规则里
  永远看不到 order 域，反之亦然；
- 4445/4434 不出网关、admin API 不暴露——两集群各守各的；
- 同源义务（kratos.yml 两份逐字节、values、portal）——清单多了一项
  `scripts/k8s-deploy.sh` 的测试矩阵与 CoreDNS 注入。

链路与概念到此，拓扑与决策见 02 篇。
