# Day 24 - 双门户 + OAuth2：两个网页、一个 IdP、两种客户端

## 从一个问题说起

> 想象一个微服务场景，两个网页，用户端和管理员端，它们都应该走
> Kratos 登录吗？后来又来了一个桌面客户端呢？

答案是**都应该走，但"走"的含义要在三层里分开算**。Day 21 把认证链
搬进 K8s 时留了两笔账（04 篇 §五）：

```
③ admin 授权正向用例缺失：roles.json 的 charlie 不是真实身份，
   非管理员 403 已测，管理员 200 需要先做身份引导
遗留：登录页 ui_url 指向 localhost:4455，没有实体，
   "浏览器打开页面点登录"一直走不通
```

本日把这两笔账一起还上——两个门户要登录，登录页就必须存在；管理员端
要能操作，真实身份就得能拿到 `Role:admin`。还顺手把 Day 21 明确挂账的
**Hydra（OAuth2/OIDC，Day 11 建于 Compose）**也收编进来：桌面客户端
是第一个拿不到父域 cookie 的客户端，它一出现，OAuth2 就该进场。

一天两个主题，一条主线：**身份只有一份（Kratos），客户端形态有多种，
每种用它该用的凭据形态。**

## 一、三层拆开：Who / Can / Where

双门户最容易犯的错是把三件事搅在一起：

| 层 | 问题 | 谁回答 | Day 24 的落点 |
|---|---|---|---|
| **身份 Who** | 你是谁？ | Kratos（一个） | 浏览器门户走会话 cookie，桌面走 OAuth2 token，源头是同一份身份 |
| **授权 Can** | 你能做什么？ | Keto（一个） | `Role:admin` 决定能不能进管理操作，**与从哪个门进、用哪种凭据无关** |
| **入口 Where** | 你从哪进？ | Gateway HTTPRoute | order./admin. 根路径 = 门户页；auth. = 统一登录页 + OAuth2 端点 |

登录环节**不区分**用户端/管理员端——区分放在授权层。这和 Day 12
（Keto 角色模型）、Day 22（"一处判决"）是同一条线：门禁只有一处，
到处设卡 = 到处漂移。

## 二、为什么不是一个门户一个 Kratos

双 IdP 的代价在本仓库的语境里很清楚：

- auth 四件套（kratos/oathkeeper/keto/webhook）是 Day 21 刚收编进
  Helm 的，翻倍 = 迁移、升级、webhook、DB 各来两遍；
- 管理员通常也是注册用户，两套 IdP = 同一人两个账号，Keto 的
  `Role:admin members=<identity_id>` 对不上审计；
- 真正要的隔离是**授权**（Keto 已有）和**门槛**（可以不同），不是身份存储。

一个 IdP、两个门户、N 个角色——这是标准形态。加了 Hydra 之后依然如此：
**Hydra 不是第二个 IdP**，它自己不存密码，登录时委托回 Kratos（见 §七）。

## 三、ui_url 是全局单值 → 统一登录页 + return_to 分流

Kratos 的每个 flow 只有**一个** `ui_url`（配置是实例级的）。两个门户
各自维护登录页意味着两份 UI 要同步维护——所以标准做法是：

```
用户端门户 ──点登录──▶ auth.bookstore.local/?return_to=<自己>
                              │
                    Kratos 发起 flow（校验 return_to 白名单）
                              │
                    302 → /?flow=<id>（统一登录页渲染）
                              │
                    登录成功 → 按 return_to 回跳发起方门户
```

配套两把锁：

1. **`selfservice.allowed_return_urls` 白名单**——`return_to` 是
   攻击者最爱的开放重定向参数。白名单外（如 `http://evil.example/`）
   在**发起 flow 时**就被 Kratos 以 400 拒掉，根本不进流程（实测见
   04 篇用例 3）。白名单共四条：两个门户、登录页自身，外加 OAuth2
   挑战回跳落点 `auth./oauth2-ui/login`（§七）。
2. **回跳由谁执行**——浏览器导航（303/302）由 Kratos 执行；JS 流
   （Accept: application/json）拿 `continue_with.redirect_browser_to`
   自己跳。两条路都在白名单约束下。

## 四、cookie 跨子域：一个 Domain 换来的三件事

登录发生在 `auth.bookstore.local`，但 order./admin. 门户和它们的 API
都要带上会话 cookie。浏览器的规则（Ory 文档原话）：

> 子域可以给父域设 cookie；host-only cookie 只回它的精确主机。

于是配置里只改一行：

```yaml
session:
  cookie:
    domain: bookstore.local   # auth 域下发，order/admin/auth 全带走
```

三个配套事实，缺一个链就断：

| 事实 | 为什么 |
|---|---|
| **CSRF cookie 保持 host-only** | 登录页和 Kratos 同域（网关把 `/self-service` 反代到 auth 域下），CSRF 根本不需要跨子域——只放宽 session 一个，攻击面最小 |
| **SameSite=Lax 够用** | order.↔auth. 同属 `bookstore.local`（同一个可注册域）= **同站**，Lax cookie 在同站子域间正常携带，不用降级 None/Secure |
| **CORS 要具体源** | 门户页面跨域调 `/sessions/whoami` 带 cookie → `allowed_origins` 必须列具体源 + `allow_credentials: true`，`*` 在带凭证时浏览器直接拒 |

## 五、Kratos 给会话上的三道"不给你"

这三个默认行为本日全部实测过，都是**安全默认**，学习栈要显式打开：

1. **注册不发 session**（防账号枚举——攻击者能靠 Set-Cookie 差异
   判断邮箱是否已存在）。要"注册完直接进"就加 `session` after-hook，
   且必须放最后（它改写响应，之后不再执行任何 hook）。
2. **登出是两步 token 流**：`GET /self-service/logout/browser` 只回
   `{logout_url, logout_token}`，必须再访问带 token 的 logout_url
   才真销会话——防 CSRF 登出（别人嵌你的链接把你登出）。门户页的
   退出按钮因此是 JS 两跳，不是裸链接。
3. **已登录再发起 login**：浏览器导航（Accept: text/html）→ 303 直接
   回 return_to（skip 登录页）；API 式（Accept: json）→ 400
   `session_already_available`。同一个端点，两种 Accept 两种行为——
   测试时别用错通道（04 篇排障表）。

## 六、角色真源仍然只有 Keto

Day 21 挂账③说"charlie 不是真实身份"——charlie 是种子元组里的占位
字符串，没有对应的 Kratos identity，永远登录不进去。本日的正向用例
必须走完整链：

```
注册（webhook 写 Group:users）→ 普通用户打管理 API → 403
   → 把真实 identity_id 写进 Role:admin members → 同一请求 → 200
```

登录页、门户页、return_to、OAuth2 consent 都不判断角色——页面最多
显示"你是谁"，"你能不能"永远由 Oathkeeper 规则 + Keto check 回答
（Day 22 一处判决）。桌面客户端拿 token 打 API 也一样过这条链。

## 七、桌面客户端一来，cookie 假设就破产了

前面六节全部建立在一个前提上：**客户端是浏览器，且和登录页同站**。
共享父域 cookie 是这个前提下最简单也最安全的 SSO——企业内网
`*.company.com` 几十年都这么做。但这个前提有边界：

| 客户端形态 | 能共享父域 cookie？ | 该用的凭据 |
|---|---|---|
| order./admin. 浏览器门户 | ✅ 同站 | session cookie（§四） |
| **桌面 App** | ❌ 系统浏览器/webview 里的 cookie，进程自己的 HTTP 请求带不上 | **OAuth2 授权码 + PKCE token** |

**第一个拿不到 cookie 的客户端出现之日，就是 OAuth2 该进场之日。**
但进场的姿势有讲究——这里同时否掉两个极端：

- **"全上 OAuth"（浏览器也改 token）**：授权码流程要 code 换 token，
  得有个后端（confidential client）或浏览器存 token（localStorage，
  比 HttpOnly cookie 更容易被 XSS 偷）。门户是 nginx 发的纯静态页
  （决策"一个 nginx 托管三页"），没有后端；为用不上的场景把已验收
  的 cookie 链推倒重来，纯付成本不收益。
- **"不上 OAuth"（桌面硬凑 cookie）**：从 webview 里抠 cookie 传给
  进程，脆弱、非标、永远做不干净。

所以落点是**双轨并存，一个 IdP**：

```
浏览器门户  ── session cookie（Domain=父域）──▶  auth 域登录，全门户共享
桌面客户端  ── 授权码 + PKCE → access/refresh token ──▶  Bearer 打 API
                                  │
                                  └─ Hydra 发 token，但登录仍是 Kratos：
                                     Hydra 把浏览器送回 auth 登录页，
                                     会话校验、return_to 白名单、注册钩子全部复用
```

### Hydra 在这里的分工（以及为什么不是"第二个 IdP"）

- **Hydra = OAuth2/OIDC provider**：发 code、发 token、refresh 轮换、
  discovery 文档。它自己**不存密码、不认身份**——授权码流程里它把
  浏览器重定向到登录页，登录完成后才继续发码。
- **Kratos 仍是唯一身份源**：登录页、注册、会话、return_to 白名单
  一个都不动。Day 11 在 Compose 建的 hydra + login-consent 桥就是
  这个形态，Day 21 认证迁移时以"OAuth2 授权码流是另一个故事"为由
  挂账（docs/day21/02 范围红线），本日收编——**不是重新设计，是
  把现成资产搬进 chart**（03 篇逐文件）。

### 桌面流一图流（细节见 02 篇）

```
桌面 App ─▶ 打开系统浏览器 auth./oauth2/auth?client_id=desktop&code_challenge=...&state=...
                │ Hydra 无会话 → 重定向登录桥 /oauth2-ui/login?login_challenge=...
                │   桥查 Kratos 会话：有 → 直接 accept；无 → 挑战存 cookie，
                │   送 auth 统一登录页（return_to 白名单 + auto=1 免点登录）
                │ 登录完成 → 回桥取 cookie 里的挑战 → accept → consent（自动批准）
                ▼
           302 桌面注册的 redirect_uri?code=...
桌面 App ─▶ code + code_verifier 换 token（public client，无 secret）
        ─▶ access_token（refresh 轮换，旧 AT 随即作废）+ refresh_token + id_token
        ─▶ Authorization: Bearer 打 order/admin API → Oathkeeper 照旧判决
```

## Day 24 要回答的三个问题

1. **两个门户长什么样、流量怎么走？桌面流量又怎么走？** → 02 篇：
   一个 nginx 三 vhost、网关 Exact/PathPrefix 分流、auth 子域同时
   承担 Kratos 反代与 Hydra 端点、挑战 cookie 与 URLRewrite 剥前缀
2. **配置要动哪些、为什么是这些？** → 03 篇：kratos.yml 六处改动 +
   hydra env 覆盖 + 门户模板 + 网络五件 + 桥代码修复
3. **怎么证明它真的通了？** → 04 篇：25 用例实测矩阵（双门户 13 +
   OAuth2 九 + 回归三，含 Day 21 挂账③的 403→200 对照）
4. **三方登录怎么加、为什么能复用？**（本日追加）→ 05 篇：mock-idp
   协议道具、Kratos 当 RP、门户/桌面共享一条链
5. **CLI/受限设备怎么进门？**（本日追加）→ 06 篇：RFC 8628 device
   flow——grant 按客户端形态选的最后一块拼图，确认页复用登录桥、
   网络对象零新增

## 范围红线（本日明确不做）

- **不动业务 API 的 CORS**：order/admin 路由的 `allowOrigins: "*"`
  保持原样——门户对业务 API 只用"顶层导航 + 同站自动带 cookie"，
  管理操作演示走 curl；桌面的 Bearer 走 Oathkeeper，不经 CORS 语义；
- **不迁 oauth-client-demo**（Day 11 的演示客户端）：1d 的 curl 九步
  就是它的等价物，挂账；
- ~~**Hydra logout 腿不修**~~ **销账（2026-12-20）**：当时"accept 端点
  全方法 405/404 疑似废弃"是误判——405 是桥拿 `http.Post` 打只收 PUT 的
  路由，404 是拿着假 challenge 直 curl 时 handler 查无此挑战的业务响应；
  端点一直是 `PUT /admin/oauth2/auth/requests/logout/accept`（官方
  OpenAPI 与 v26.2.0 SDK 同款）。桥改 `putJSON` + GET 请求信息后，
  RP-initiated logout 三跳 + 会话吊销实测全通（矩阵 30）；
- **不引入第二个身份存储（三方登录追加后的口径）**：`mock-idp`
  是协议道具不是 IdP——零存储零密码，身份仍只有 Kratos 一份，
  见 05 篇 §一；**不做门户 HPA/PDB、Compose 存档不复活**；
- **浏览器 E2E 不跑**（本环境无浏览器）：页面 JS 与 curl 走同一端点
  契约，"打开页面点按钮"的视觉链路挂账（04 篇 §五）。

下一步：链路与决策（02 篇）。
