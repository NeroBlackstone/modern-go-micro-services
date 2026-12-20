# Day 24-05 - 三方登录：Mock IdP 让门户和桌面都"用第三方登录"

## 一、问题与心智模型

01 篇 §七确立了"双轨并存，一个 IdP"：门户走 session cookie，桌面走
OAuth2 token，身份源头都是 Kratos。本篇再加一层：**登录方式本身也要
可扩展**——密码之外，用户端、管理员端、桌面客户端都要能"用第三方
账号登录"，且三处共享同一套机制。

先否掉两个错误姿势：

- **门户自己接三方 OAuth**（页面里 JS 跳 Google、换 token、自存）：
  门户是 nginx 发的纯静态页，没有后端；token 进 localStorage 比
  HttpOnly cookie 更容易被 XSS 偷；每个门户各接一遍 = 两份要同步的
  协议实现。01 篇"全上 OAuth"的否决理由原样适用。
- **给桌面单独接三方**：桌面链路的登录本来就委托回 auth 登录页
  （01 篇 §七），登录页加按钮，桌面自动继承——单接一遍才是重复。

正确姿势是 01 篇模型的自然延伸：**三方登录是 Kratos 的内部细节**。

```
                     ┌── 密码 ──────────────┐
auth 登录页 ─flow──▶ Kratos（RP）           ├──▶ ory_kratos_session（Domain=父域）
                     └── OIDC ──▶ Mock IdP ─┘        │
                                                      ├─▶ 门户 whoami / order API（cookie）
                                                      └─▶ 桥查会话 → 桌面 accept → OAuth2 code
```

Kratos 作为 OAuth2 **客户端（RP）**去对接第三方 **OP**；对浏览器、
门户、网关、Hydra 来说，登录成功后的产物没变——还是那颗 session
cookie。桌面客户端更是一行不用改：桥无会话时照旧把用户送去 auth
登录页，那页现在多了个按钮。

### 为什么需要一个 Mock OP

真实 OP（Google/GitHub）要求注册 redirect_uri 且强制 HTTPS——
`auth.bookstore.local` 是 hosts 文件里的本地域名，**Google 的服务器
没法把浏览器重定向到它**，真实凭证链路在本环境物理不通。于是自建
`cmd/mock-idp`：一个把 OIDC 对端演完整的小型 OP。

它的定位要钉死：**协议道具，不是身份源**。不存密码、不建账号、
登录表单任意邮箱放行；它只负责 authorize 表单、code 签发、token
兑换、discovery、JWKS 这五件事。身份仍然只有一份（Kratos），
01 篇"不引入第二个 IdP"的红线指的是**身份存储**——mock 没有存储，
红线不破。

## 二、mock-idp 设计

### 端点与两组地址

| 端点 | 谁访问 | 地址 |
|---|---|---|
| `GET /.well-known/openid-configuration` | Kratos 服务端 | `http://mock-idp:8080`（集群内） |
| `GET /jwks.json` | Kratos 服务端（验签） | 同上 |
| `GET /oauth2/authorize` | **浏览器** | `http://idp.bookstore.local/oauth2/authorize` |
| `POST /oauth2/login` | 浏览器（表单提交） | idp 域 |
| `POST /oauth2/token` | Kratos 服务端 | 集群内 |
| `GET /oauth2/userinfo` | 可选 | 集群内 |

**issuer 双地址是本设计的核心**：`issuer_url` 配集群内地址——
discovery 拉取与 id_token 验签都是 Kratos 服务端发起，浏览器从不
访问 issuer，也不出现在任何重定向里；浏览器只见 `auth_url`
（idp 子域）。两组地址受众不同，故意不一致（discovery 文档里
`authorization_endpoint` 是 idp 域、`token_endpoint` 是集群内，
各写各的）。

`idp.bookstore.local` 独立成域不是洁癖：**它和 `auth.` 不同源，
才演得出"第三方"的跨站重定向链**——这正是未来换真 Google 时
浏览器要走的同一条路径。

### 协议细节

- **RS256 自签**：启动时生成 RSA 密钥，JWKS 暴露公钥，id_token
  带 `kid`。重启换钥（教学栈可接受，挂账见 §五）。
- **授权事务（tx）**：authorize 把全部授权参数（redirect_uri、
  state、nonce、scope、code_challenge）绑进一次性事务，经表单
  hidden 字段来回——参数不进 URL，防篡改。
- **一次性 code + PKCE**：code 用后即焚；发码时带了
  `code_challenge` 就强制校验 `code_verifier`（S256）。
- **client 认证**：Basic 与表单两种都收（go-oauth2 客户端行为不保）。
- **IdP 内部 SSO**：`mock_idp_session` cookie（host-only）已有会话
  时 authorize 免表单直过——三方 OP 该有的行为。
- **redirect_uri 白名单**：只放行 Kratos 回调
  （`http://auth.bookstore.local/self-service/methods/oidc/callback/mock`，v26 路径）。

## 三、逐文件改动

| 文件 | 动了什么 |
|---|---|
| `cmd/mock-idp/main.go`（新） | 上述 OP 全实现，纯标准库（RS256 手搓签名），`go build` 独立编译 |
| `Dockerfile` | build 行 + `mock-idp` target（alpine，同 webhook 模式） |
| `templates/auth/mock-idp.yaml`（新） | ConfigMap(env) → Deployment(8080, /healthz 探针) → Service；纯 env 最简形态，照 hydra-login-consent |
| `values.yaml` | `mockIdp:` 段——`pullPolicy: Never`（k3d 本地导入）；`ISSUER`/`PUBLIC_BASE_URL`/client 凭证/回调白名单 |
| `templates/gateway/httproutes.yaml` | 追加 `idp-route`：`idp.` 域，`/oauth2`+discovery+jwks → mock-idp、`Exact /` 说明页（路由即白名单同款） |
| `templates/network/allow-gateway.yaml` | CNP：网关→mock-idp:8080（`fromEntities:[ingress]`，L4） |
| `templates/network/allow-mesh.yaml` | NP：kratos→mock-idp:8080 入站（与 egress 配对，双侧判决） |
| `templates/network/allow-egress.yaml` | kratos egress 追加 →mock-idp:8080（discovery/jwks/token 全是 RP 服务端发起） |
| `files/auth/kratos/kratos.yml` + `configs/kratos/kratos.yml` | ① `methods.oidc` 换成 mock generic provider（`issuer_url`/`auth_url`/`token_url`/凭证/mapper），删 google/github 占位；② `registration.after.oidc` 挂同款 Keto webhook；两份逐字节同步 |
| `files/auth/kratos/oidc.mock.jsonnet`（新） | email/username 映射，对齐 identity schema（additionalProperties=false，多给的 claim 会被拒）；同邮箱靠 identifier 合并到既有 identity |
| `templates/auth/kratos.yaml` | ConfigMap + checksum 换挂 `oidc.mock.jsonnet`，删 google/github 两个 jsonnet 引用（文件一并删除） |
| `templates/portal/portal.yaml`（auth 页） | 放开 provider 节点渲染：**独立小表单 + 原生提交**——Kratos 对 provider 提交回 302 到 IdP（跨站），fetch 跟不了重定向链；主表单 #f 的 fetch 处理器绑不到它们，天然分流 |
| `scripts/k8s-deploy.sh` | build/import `mock-idp`；rollout restart（latest+Never 不滚动的通病）；wait；CNP 断言 8→9、NP 32→33；test 新段 **1e**（四组冒烟，见 §四） |

### Kratos 侧配置（两份同源）

```yaml
selfservice:
  methods:
    oidc:
      enabled: true
      config:
        providers:
          - id: mock
            provider: generic
            label: "Mock IdP"
            issuer_url: http://mock-idp:8080          # 服务端验签/拉 discovery
            auth_url:   http://idp.bookstore.local/oauth2/authorize  # 浏览器跳
            token_url:  http://mock-idp:8080/oauth2/token            # 服务端换
            client_id: mock-idp-client
            client_secret: mock-idp-secret
            scope: [openid, email, profile]
            mapper_url: file:///etc/config/kratos/oidc.mock.jsonnet
  registration:
    after:
      oidc:                       # ← OIDC 首登新建身份不走 password 注册
        hooks:                    #   钩子，Keto Group:users 必须在这里补一份
          - hook: web_hook        #   （session 必须显式挂：v26 新身份 OIDC 默认不发）
            config: { ... 同 password 的 registration webhook ... }
          - hook: session         #   v26 OIDC 默认不发 session，最后执行
```

换真实 IdP 只动四个字段（`issuer_url`/`auth_url`/`token_url`/凭证），
链路一个字节不用改——这就是"三方登录是 Kratos 内部细节"的兑现。

## 四、测试（1e 段，四组）

`task k8s-test` 的 1e 段（复用 1d 的 `--resolve`、client_id、AUTH_URL）：

| # | 用例 | 预期 | 判据意义 |
|---|---|---|---|
| 26 | mock-idp discovery | `issuer`=集群内地址、`authorization_endpoint`=idp 域 | 两个 env（ISSUER/PUBLIC_BASE_URL）各就各位 |
| 27 | 门户链：`login/browser?provider=mock&return_to=order` → 表单 → 提交 → `-L` 跟全链 | 落点 order 门户；whoami `active=true` 且 `traits.email`=表单邮箱 | **同时验证**：provider 参数直发、mapper 生效、Kratos→mock-idp 的 egress/mesh 策略、session 默认下发、return_to 白名单 |
| 28 | 新身份 Keto check（`Group:users#members`） | `allowed=true` | `registration.after.oidc` 的 webhook 真触发（授权层不漏人） |
| 29 | 桌面变体：挑战 cookie + `provider=mock` 登录（return_to=桥）→ 逐跳走 accept/consent | 末跳 `redirect_uri?code=` → 换 token 成功 | 桌面链零改动复用第三方登录 |

手测（浏览器版）：hosts 加 `idp.bookstore.local` → 打开
`http://auth.bookstore.local/` → 点"注册/登录" → 登录页点
**Mock IdP** 按钮 → 表单默认邮箱直接提交 → 落回发起门户，badge
显示已登录。桌面变体：跑 1d 的 `AUTH_URL`（浏览器开）→ 桥跳登录页
→ 点 Mock IdP → 提交 → 桌面客户端拿到 code。

## 五、挂账

- **真实 OP 链路未测**：mock 验证的是 RP 侧（Kratos 配置、mapper、钩子、
  网络策略）；Google/GitHub 的真凭证链路（强制 HTTPS、userinfo 差异、
  account linking 边界）在本环境物理不通——换真 IdP 的清单见 §三末，
  联调挂账；
- **mock 重启换钥**：RS256 密钥进程内生成，重启即换——期间已发的未过期
  id_token 验签会失败（1 小时窗口内重登即可）。落盘生成挂账；
- **浏览器视觉链路**：本环境无浏览器，"点按钮 → 跳 IdP → 表单"的视觉
  链路与 04 篇 §五同款挂账——页面 JS 与 curl 走同一端点契约。

## 六、范围红线（本篇新增口径）

- **mock-idp 不是第二个身份源**：零存储、零密码、零账号——它是
  协议对端的道具；身份仍只有 Kratos 一份（01 篇红线不变，口径见
  §一）；
- **mock-idp 零出站**：回跳全靠浏览器 302，它自己不回调任何服务；
- **不给 mock 加登录页 i18n/consent 确认页/用户管理**：教学栈
  表单直过；
- **auth 登录页不改流程逻辑**：provider 只是多一种 flow 节点渲染，
  return_to 白名单、auto=1、挑战 cookie 全部原样。
