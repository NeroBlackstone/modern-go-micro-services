# Day 24 - 架构：三域名一网关，门户是壳，Hydra 是票口

## 一、全链路（浏览器视角）

```
用户端                     管理员端                    统一登录页 + OAuth2
order.bookstore.local/    admin.bookstore.local/     auth.bookstore.local/
        │                        │                          │
        │  Exact `/`             │  Exact `/`               │  Exact `/` → portal（auth 页）
        ▼                        ▼                          │  PathPrefix /self-service, /sessions → kratos
   ┌─────────┐              ┌─────────┐                     │  PathPrefix /.well-known, /oauth2,
   │  portal │              │  portal │                     │          /userinfo, /jwks.json → hydra
   │ (nginx) │              │ (nginx) │                     │  PathPrefix /oauth2-ui → 登录桥
   └────┬────┘              └────┬────┘                     │       （URLRewrite 剥前缀）
        │ whoami 跨域带 cookie    │ whoami 跨域               ▼
        └───────────┬────────────┘                   ┌──────┴──────┐
                    ▼                                │   kratos    │
        http://auth.bookstore.local/sessions/whoami  │   hydra     │
                    │                                │   登录桥     │
   会话 cookie：auth 域下发，Domain=bookstore.local， └─────────────┘
   order./admin. 的页面与 API 请求自动携带（同站 + Lax）

桌面客户端（新）：
  系统浏览器 → auth./oauth2/auth?PKCE → 桥（会话校验）→ hydra 发码
  → redirect_uri?code= → code+verifier 换 token → Bearer 打 API

API 面（一个字节没动）：
  /api/v1/*, /health  ──PathPrefix──▶ oathkeeper:4456 ──▶ order/admin
                                        │ cookie_session → kratos whoami
                                        │ remote_json    → keto check
                                        └ id_token       → 后端验签
```

三个域名各司其职，**互不越界**：

| hostname | 路径 | backend | 说明 |
|---|---|---|---|
| order. | Exact `/` | portal:80 | 用户端门户页 |
| order. | PathPrefix `/` | oathkeeper:4456 | Day 21 原样（含 CORS filter） |
| admin. | Exact `/` | portal:80 | 管理员端门户页 |
| admin. | PathPrefix `/` | oathkeeper:4456 | Day 21 原样 |
| auth. | PathPrefix `/self-service`, `/sessions` | kratos:4433 | 统一登录页的后端（flow CRUD + whoami） |
| auth. | PathPrefix `/.well-known`, `/oauth2`, `/userinfo`, `/jwks.json` | hydra:4444 | **OIDC discovery / 授权 / token / userinfo / JWKS** |
| auth. | PathPrefix `/oauth2-ui` | hydra-login-consent:3001 | **登录/consent 桥（URLRewrite 剥掉前缀再转发）** |
| auth. | Exact `/` | portal:80 | 登录/注册页（通用 flow 渲染器） |
| grafana. | （Day 20，不动） | | |

**Exact `/` 与 PathPrefix `/` 并存的合法性**：Gateway API 匹配优先级
是 Exact > 更长的 PathPrefix > 更短的 PathPrefix，与规则书写顺序无关。
所以 `/` 精确命中门户，`/health`、`/api/...`、`/junk` 仍走原来的
PathPrefix 规则——Day 17/21/22 的全部断言语义不变。

**`/oauth2` 与 `/oauth2-ui` 不互串**：PathPrefix 按路径段匹配，
`/oauth2` 命中 `/oauth2/...` 但不命中 `/oauth2-ui/...`（连字符不是
分隔符），两条规则各归各。

**4445 / 4434 永不暴露**：Hydra 管理 API（client 导入、challenge
accept）和 Kratos 管理 API 都不出网关——管理动作走集群内
`kubectl exec`/port-forward（03 篇 Step 6b），网络层也只放公共端口。

## 二、十个决策

### 决策 1：单 Kratos 双门户（vs 双 Kratos）

理由在 01 篇 §二：身份是共享事实，授权才是分野。加了 Hydra 依然
成立——Hydra 不存密码，委托回 Kratos，IdP 还是一个。

### 决策 2：统一登录页 + return_to 分流（vs 每端一个登录页）

Kratos `ui_url` 是实例级单值，"每端一个登录页"实际是"两份 UI 手动
同步"。统一登录页 + `allowed_return_urls` 白名单是 Ory 官方推荐形态，
还附带一个安全收益：**回跳地址的校验集中在服务端一处**（04 篇用例 3
实测白名单外 400）。OAuth2 的挑战回跳也搭这班车（决策 8）。

### 决策 3：一个 nginx 托管三页（vs 每页一个 Deployment / vs Go 二进制）

- 比"每页一个 Deployment"省 2 份 Deployment/Service/探针/资源；
- 比 Go 二进制省一条构建链——门户没有服务端状态，nginx 一行
  `server_name` 就是全部逻辑；
- 代价：改页面要滚动更新（ConfigMap `checksum/files` 注解已处理）。

### 决策 4：路径白名单放 HTTPRoute，网关→后端的 CNP 只做 L4

- oathkeeper 后面是 rules.json——L7 镜像的目的是"认证之前先拒"，
  且路径集合有单一真源可镜像；
- kratos/hydra/桥 的"路径集合"就是 HTTPRoute 本身——**路由即白名单**，
  镜像到 CNP 只会造出第二处会漂移的判决面；
- 端口只放公共端口：4445/4434 不在任何路由里，网络层也不给。

### 决策 5：门户零出站

default-deny-egress 选中 portal Pod，白名单里没有它——静态页服务
没有任何出站需求，连 DNS 都不给（页面里的域名是**浏览器**去解析的）。

### 决策 6：Hydra 收编而非重设计（vs 新建 OAuth2 层）

Day 11 的 Compose 资产原样搬运：`oryd/hydra:v26.2.0`（与
kratos/oathkeeper/keto 同一套 CalVer，无版本断层）、422 行 Go 登录桥、
`clients.json`、Dockerfile target 全部现成；Day 21 范围红线明确挂账
（"OAuth2 授权码流是另一个故事"），本日还账。照 Day 21 收编 kratos
的同款三件套落地：一次性 migrate → initContainer、目录挂载 →
ConfigMap（`.Files.Get`）、compose 服务名 → K8s 短名（同 ns DNS
直接复用）。**唯一要改的是浏览器可达的 URL**（决策 10）。

### 决策 7：URLRewrite 剥 `/oauth2-ui` 前缀（vs 桥改路由 vs 网关不剥）

桥的 mux 注册的是 `/login` `/consent` `/logout`——Compose 里 hydra
直连桥、无前缀；K8s 里桥挂在 `/oauth2-ui` 下，**网关默认不剥前缀**，
桥收到 `/oauth2-ui/login` 只能回 Go 默认 404。三个选法：

| 选法 | 判 |
|---|---|
| 桥加 `/oauth2-ui/*` 路由 | 桥代码被 K8s 形态污染，Compose/K8s 两套路径 |
| **网关 URLRewrite ReplacePrefixMatch** | ✅ 标准 Gateway API 字段（本集群 standard channel CRD 含 `URLRewrite`，非实验），前缀语义归网关，桥保持 Compose 原样 |
| hydra 的 urls.login 直接指无前缀路径 | auth 域下无前缀路径没有路由可接 |

### 决策 8：挑战走 cookie，return_to 白名单保持静态

无会话时桥要把 `login_challenge` 带过一轮 Kratos 登录再回来。动态
challenge 塞进 `return_to` 会撞静态白名单（`allowed_return_urls`
逐条对表，加不胜加）。落法：重定向去登录页前 `Set-Cookie
hydra_login_challenge`（600s 过期，用完即清），回跳 URL 是静态的
`auth./oauth2-ui/login`（白名单第 4 条），登录页 JS 按 sessionStorage
里的 return_to 回来后，桥从 cookie 取挑战续上流程。auth 页为此加了
`auto=1` 参数：存完 return_to 直接发起 login flow，不多点一下。

### 决策 9：桌面 client = public + PKCE（vs confidential + secret）

桌面 App 没法安全保管 secret（二进制可被逆向），public client +
PKCE（S256）是 RFC 8252 的标准姿势；hydra `token_endpoint_auth_method:
none`，换 token 时只带 `client_id` + `code_verifier`。`state` ≥8 字符
是 hydra 的熵强度硬校验。web client（confidential）保留给
未迁的 oauth-client-demo，三个 client 同一份 `clients.json` 导入——
注意 `hydra import` 是纯 create 不是 upsert，`client_id` 必须写死
稳定值才查缺幂等（06 篇决策 2 实测踩坑后的口径）。

### 决策 10：hydra.yml 双份逐字节同源，URL 差异全走 env 覆盖

issuer/login/consent 在 Compose（localhost:4444、compose 服务名）和
K8s（auth 域）两个环境值不同——**文件内容保持与
`configs/hydra/hydra.yml` 逐字节一致**，K8s 侧用 env 覆盖：

```yaml
URLS_SELF_ISSUER: "http://auth.bookstore.local"
URLS_LOGIN/CONSENT/LOGOUT: "http://auth.bookstore.local/oauth2-ui/..."
```

依据是 compose 传 `DSN` env 覆盖文件的同款先例（Ory 配置系统的
env 覆盖语义）。这样"改配置要两份同步"的同源义务只剩逐字节拷贝，
没有分叉点。不覆盖的后果都是实测出来的：issuer 留 localhost →
discovery 的 iss 与浏览器可达性全错；login 留 compose 服务名 →
浏览器解析不了 `hydra-login-consent`。

## 三、网络矩阵增量（27 NP + 6 CNP → 33 NP + 9 CNP，含三方登录追加）

| 新增 | 类型 | 选择器 | 放行 |
|---|---|---|---|
| allow-gateway-to-hydra | CNP L4 | app=hydra | ingress 身份 → :4444 |
| allow-gateway-to-hydra-login-consent | CNP L4 | app=hydra-login-consent | ingress 身份 → :3001 |
| allow-hydra-egress | NP Egress | app=hydra | → postgres-hydra:5432（+DNS 列表入列） |
| allow-hydra-login-consent-egress | NP Egress | app=hydra-login-consent | → hydra:4445、kratos:4433（+DNS） |
| allow-hydra-login-consent-to-kratos | NP Ingress | app=kratos | ← 桥 :4433（与 oathkeeper 并列第二来源） |
| allow-hydra-login-consent-to-hydra | NP Ingress | app=hydra | ← 桥 :4445（challenge get/accept） |
| allow-hydra-to-postgres | NP Ingress | app=postgres-hydra | ← hydra :5432 |
| allow-gateway-to-mock-idp | CNP L4 | app=mock-idp | ingress 身份 → :8080（05 篇） |
| allow-kratos-to-mock-idp | NP Ingress | app=mock-idp | ← kratos :8080（RP 验签/换 token，05 篇） |

设计口径与 Day 23/24 一致：出站按发起端聚、入站按接收端聚、DNS 集中
一条、存储零出站（postgres-hydra 同样不给任何出站）。hydra 的
login/consent/logout 是**浏览器重定向**（urls.* 只进 Location 头），
服务端零外呼——它的出站只有 DSN 一条。CNP 断言 `≥6 → ≥9`、标准 NP
`≥26 → ≥33` 已同步进 `k8s-deploy.sh test`（含 05 篇三方登录追加的
两条 + kratos egress 规则——egress 不新增 NP 对象，只加规则）。
**06 篇 Device Flow 追加后仍 33+9 不变**：device 端点在 `/oauth2`
PathPrefix、确认页在 `/oauth2-ui`、桥的 4445 出站现成——零新增网络
对象（05 加两条、06 加零条，两个追加的网络代价对比见 06 篇 §一）。

## 四、配置面的改动

**kratos.yml 两份（同源同步义务）**——原五处 + 新一处：

```yaml
session.cookie.domain: bookstore.local                    # ① 跨子域会话
selfservice.allowed_return_urls: [order/admin/auth/oauth2-ui/login]  # ② +挑战回跳（新）
selfservice.flows.*.ui_url: http://auth.bookstore.local/  # ③ 统一登录页
selfservice.flows.registration.after.password.hooks += session  # ④ 注册即登录
serve.public.base_url: http://auth.bookstore.local        # ⑤ ui.action 计算基准
serve.public.cors.allowed_origins += 三个门户源           # ⑥ whoami 跨域
selfservice.methods.oidc → mock generic provider          # ⑦ 三方登录（05 篇）
selfservice.registration.after.oidc.hooks += Keto webhook # ⑧ OIDC 新身份补 Group:users
```

**hydra.yml（双份逐字节）+ env 覆盖（K8s 侧）**——文件不动，values
里四个 `URLS_*`；`dsn` env 与文件同值（双保险）。
**06 篇追加**：文件加 `urls.device.verification/success` 两键（确认页
落在登录桥——4445 不出网关，静态页够不着 admin API），values 加
`URLS_DEVICE_VERIFICATION/SUCCESS` 覆盖成 `auth./oauth2-ui/...`；
clients.json 加稳定 `client_id` 与 `bookstore-cli-client`（device_code
grant）。

**auth 页（portal ConfigMap）**：新增 `auto=1` 免点登录（挑战回跳用，
01 篇 §七）。

⑤的来由是 Day 24 实测发现：**Cilium Gateway 转发时把 Host 改写成
Pod DNS**（`X-Forwarded-Host` 才保留原 Host）。Kratos 的 `request_url`
拿到了正确值，但 `ui.action` 走 `SelfPublicURL()` → 变成
`http://<pod>:4433/...`，浏览器表单根本够不着。`base_url` 钉死后
实测 `ui.action` = `http://auth.bookstore.local/self-service/login?flow=...` ✓。
同理 hydra 侧的 issuer 也是钉死的——两处"URL 计算基准"同一哲学：
**对外可达的 URL 不猜，显式配**。

## 五、范围红线

- **不动业务 API 的 CORS**（order/admin 的 `allowOrigins: "*"` 原样），
  避免动 Day 21 测试 5 的预检语义；桌面 Bearer 走 Oathkeeper，不经 CORS；
- **4445/4434 不出网关**；hydra logout 腿已销账（2026-12-20：桥改
  `putJSON`，RP-initiated logout 三跳 + 会话吊销实测全通，矩阵 30）；
- **oauth-client-demo 不迁**；**门户/桥/ hydra 均单副本**（HPA 并入
  Day 21 §七认证栈同款挂账）；
- **Compose 存档只同步有同源义务的文件**（kratos.yml、hydra.yml、
  clients.json 三份逐字节），不复活 Compose 栈、不复测；
- **实验性 API 零引入**：URLRewrite 用的是 standard channel 已含字段。

链路与决策到此。逐文件改动见 03 篇。
