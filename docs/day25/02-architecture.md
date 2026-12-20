# Day 25 · 架构：两集群两网关一 edge，身份上提、授权下沉

## 一、全链路（浏览器视角）

```
用户端                      管理员端                     公司登录 + OAuth2
order.bookstore.corp.local  admin.bookstore.corp.local  auth.corp.local
        │                          │                          │
        └──────────┬───────────────┴──────────────────────────┘
                   ▼
        宿主 edge (:80, 按 Host 分流——模拟公司 DNS/LB)
                   │
       ┌───────────┴─────────────┐
       ▼                         ▼
 corp 集群（身份面）          shop 集群（业务群）
 ┌───────────────────┐      ┌────────────────────────────┐
 │ iam-gateway       │      │ bookstore-gateway          │
 │  auth./idp. 路由  │      │  order./admin./grafana./    │
 │ portal(auth页)    │      │  internal. 路由             │
 │ kratos hydra 桥   │      │ portal(order/admin页)       │
 │ mock-idp pg×2     │      │ oathkeeper keto webhook     │
 │ release: iam      │      │ order/admin/book 服务 pg×3  │
 └───────┬───────────┘      │ release: bookstore+monitoring│
         │                  └──────────┬───────────────────┘
         │  服务端跨集群（经 edge）：    │
         │  kratos ──internal...──▶ webhook（注册钩子）
         │  oathkeeper ──auth...──▶ kratos whoami（每请求热路径）
         │
   两集群 CoreDNS hosts 注入本网关 IP（split-horizon 模拟）
   cookie Domain=corp.local → 浏览器跨集群 SSO（拓扑在服务端，会话在域名上）
```

## 二、hostname 路由表（两个网关各管各的）

| 集群 | hostname | 路径 | backend | 说明 |
|---|---|---|---|---|
| corp | auth. | PathPrefix `/self-service`,`/sessions` | kratos:4433 | 统一登录页后端 |
| corp | auth. | PathPrefix `/.well-known`,`/oauth2`,`/userinfo`,`/jwks.json` | hydra:4444 | 4445 不在任何规则里 |
| corp | auth. | PathPrefix `/oauth2-ui` | 登录桥:3001（URLRewrite 剥前缀） | |
| corp | auth. | Exact `/` | portal:80 | 登录页 |
| corp | idp. | `/oauth2` 等 + Exact `/` | mock-idp:8080 | 与 auth 域两个 origin |
| shop | order./admin. | Exact `/` → portal；PathPrefix `/` → oathkeeper | Day 24 原样 | |
| shop | grafana. | PathPrefix `/` | monitoring 跨 ns（ReferenceGrant） | |
| shop | internal. | PathPrefix `/webhooks` + Exact `/health` | webhook:8080 | 跨集群注册钩子落点 |
| shop | 其余路径 | — | oathkeeper L7 403 | 路由即白名单 |

**hostname 即边界**：corp 网关的规则里永远看不到业务域，shop 网关的规则
里永远看不到 auth 域——"路由即白名单"从路径维度扩展到域名维度。
edge 的 `server_name` 是第一道分流，网关 HTTPRoute 是第二道，两者同源
（都钉着 companyDomain/businessDomain 两个值）。

## 三、十个决策

### 决策 1：双集群双网关（vs 单集群双 namespace + 共享网关）

原计划是同集群逻辑拆（两个 namespace、一个共享网关 + ReferenceGrant），
被"**尽可能模拟真实**"目标否决——真实企业里两个平面各有各的 LB、
故障域、发布权限，共享网关是为单实验室省下的优化，真实形态里不存在。
k3d 上两个 Gateway 抢宿主 :80 的问题由 edge 解决：**两集群都不占宿主
:80**（各映射 18080/18081 仅供调试），:80 归 edge。

### 决策 2：跨集群流量经 edge 中转（vs 直连对端容器 IP）

原设计（CoreDNS 注入对端 serverlb IP、pod 直连）**实测是死路**：
宿主 `raw PREROUTING` 有 docker 的反欺骗规则——`daddr=节点/lb 容器 IP
且 iif≠自己桥 → 丢`，在 DNAT 之前执行，宿主 curl 通（OUTPUT 路径）
不代表 pod 通（PREROUTING 路径）。修正为 `pod → 本桥网关:80（edge）→
edge 按 Host 分发`，附带收益：**跨集群流量收敛到单一入口**，edge 成为
天然的观测/限流点——和真实公司"所有跨域流量走统一入口"同构。

### 决策 3：CoreDNS 注入本网关 IP（vs 对端 IP / 宿主任意地址）

见决策 2——注入对端 IP 是死路；注入本桥网关 IP 是唯一既在 NP 白名单
可表达、又过得了 docker 反欺骗的地址。split-horizon 的语义也因此更正：
**每个集群里的"公司入口"就是自己脚下的网关**，谁也不用知道对端容器
长什么样。

### 决策 4：搬什么留什么（拆分清单）

| 去 corp（charts/iam） | 留 shop（charts/bookstore） | 理由 |
|---|---|---|
| kratos、hydra、登录桥、mock-idp | keto、oathkeeper、webhook | 身份 vs 授权（Day 24 讨论定案） |
| postgres-kratos、postgres-hydra | postgres-keto + 业务 pg×3 | 数据随平面走 |
| auth 登录页（portal 一半） | order/admin 门户页 | 一个 nginx 跨不了集群 |
| auth./idp. 路由 + 自有网关 | order/admin/grafana/internal 路由 | hostname 即边界 |
| 身份面 NP/CNP 13+5 | 业务面 NP/CNP 23+6 | 判决面各归各 |

**反向边界**：`kratos(corp) → internal.bookstore.corp.local → webhook(shop)`
——身份面发起、业务面落账。Group:users 是业务事实，这条线跨集群是
拆分的应有之义，不是妥协。

### 决策 5：cookie Domain=corp.local（两级模型的兑现点）

登录页在 `auth.corp.local`，会话要被 `order.bookstore.corp.local` 带走——
两者同属 `corp.local` 站点，子域给父域设 cookie、同站自动携带。
**集群拆了、会话不拆**：浏览器不知道拓扑。CSRF cookie 仍 host-only
（只放宽该放宽的，Day 24 口径不变）。

### 决策 6：监控留 shop（vs corp / 双份）

监控是业务可观测性（业务指标、日志、链路的消费者），跟业务群走；
corp 集群的身份服务基本无指标可推，不值得一套独立监控。范围红线：
**不拆双份**。

### 决策 7：ufw 放行两网段 → :80

pod → edge 走宿主 INPUT，宿主 UFW 默认拒绝。放行规则收窄到两个 k3d
桥网段的 80 端口（`comment 'day25-edge'`），deploy 幂等补齐。不放
`Anywhere`——edge 只对实验网段开门。

### 决策 8：动态值一律 --set 注入（不进 values 默认值）

edgeCIDR（本桥网关 /32）、serverlb IP、网段 CIDR 全是**建集群才产生**
的环境值——values 里留空键 + 注释说明语义，脚本探测后 `--set` 注入。
同 Day 19"环境间会不同的进 values"原则的延伸：**会随重建漂移的连
values 都不进**。

### 决策 9：同源义务清单扩容

改域名要同步的地方（kratos.yml 头注释的义务表 Day 25 版）：

```
· charts/iam/files/auth/kratos/kratos.yml + configs/kratos/kratos.yml（逐字节）
· charts/iam/values.yaml（businessPortals / mockIdp / hydra env）
· charts/bookstore/values.yaml（businessDomain —— 门户 origin）
· portal 页面（已模板化为 values 驱动，比 Day 24 少一处手工同步）
· scripts/k8s-deploy.sh（测试矩阵 Host 断言 + CoreDNS 注入块）
· charts/monitoring/values.yaml（grafana rootUrl）
```

oathkeeper 的 `check_session_url` 跨集群改指 `auth.corp.local`（两份同改，
charts 与 configs 本就有注释级差异，URL 需一致）。

### 决策 10：create_cluster 先查再建（失败语义收窄）

k3d 对"已存在"和"真失败"返回同样的非零退出码——直接 if/else 会把
端口冲突误判成"已存在"继续跑（实测踩过，死在下一步的 context 不存在）。
前置 `k3d cluster list | jq any()` 判断，失败只剩一种含义：真失败即
`error` 中止。

## 四、网络矩阵（Day 25 拆分后）

| | shop/bookstore | corp/iam |
|---|---|---|
| 标准 NP | 23（default-deny×2、debug×5、egress×7、mesh×9） | 13（default-deny×2、egress×4、mesh×5、debug×2） |
| CiliumNetworkPolicy | 6（gateway×3 + L7×3） | 5（gateway×5） |

跨集群**不新增任何 NP 对象**——判决面变化只是两条 ipBlock 的值
（`crossCluster.edgeCIDR`，--set 注入）+ CoreDNS 两个 hosts 块 + ufw
两条规则。CNP 断言 `≥6`、标准 NP 断言 `≥23`（shop）与 `≥13`（corp）
已进 `test`；**只降不升才查**——新增策略是常态，凭空减少才是拆分漏搬。

跨集群边界的实际判决层（三层，缺一不可）：

```
Cilium egress NP（pod 侧，ipBlock 本网关/32:80）
  → 宿主 ufw INPUT（两网段 → :80）
    → edge nginx server_name（域名即白名单）
      → 对端网关 HTTPRoute（hostname + 路径白名单）
```

## 五、配置面改动

**kratos.yml 两份（逐字节同步）**：cookie `domain: corp.local`、
`allowed_return_urls` 四条换域、`ui_url/base_url` → auth.corp.local、
CORS 三源、oidc `auth_url` → idp.corp.local、**注册钩子 webhook url →
`http://internal.bookstore.corp.local/webhooks/registration`（跨集群，
非域名改动）**、头注释义务表 Day 25 版。

**hydra.yml 两份**：文件不动（Compose 形态），K8s 侧 `URLS_*` 六个 env
覆盖成 auth.corp.local（Day 24 决策 10 的同款先例）。

**oathkeeper.yml 两份**：`check_session_url` → `http://auth.corp.local/sessions/whoami`
（跨集群热路径的配置端）。

**values**：`domain` 单键拆 `companyDomain` + `businessDomain`；
iam 侧新增 `businessPortals`（登录页 return_to 客户端预检的信赖方清单）。

## 六、范围红线

- **不拆 mTLS/Cluster Mesh**：ztunnel 两集群各开各的、注册与否照旧
  （mtls-on 已改为两集群各注册）；跨集群 mTLS 是 Day 26+ 的"优化篇"，
  前提是先让热路径代价被测试暴露（4e 已做到）；
- **实验性 API 零引入**：URLRewrite 仍是 standard channel 字段；
  CoreDNS `hosts` 插件、ufw、docker 原生能力都不是 K8s API；
- **oauth-client-demo 不迁、业务 CORS 不动、单副本挂账 HPA**：Day 24
  红线原样继承；
- **监控不拆双份**（决策 6）；
- **Compose 存档只同步有同源义务的文件**（kratos.yml、oathkeeper.yml
  的 URL），不复活 Compose 栈。

链路与决策到此。逐文件改动见 03 篇，跨集群排障实录见 05 篇。
