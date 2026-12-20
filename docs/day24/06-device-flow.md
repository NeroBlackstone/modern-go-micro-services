# Day 24-06 - Device Flow：CLI 客户端用 RFC 8628 进门

## 一、问题与定位

01 篇 §七确立了"凭据按客户端形态分轨"：浏览器门户走 cookie、桌面走
授权码 + PKCE。第三种形态出现——**CLI / 受限设备**（智能电视、没有
浏览器可弹的机器）：

| 客户端形态 | 拿不到什么 | 该走什么 |
|---|---|---|
| 浏览器门户 | — | session cookie |
| 桌面 App（有系统浏览器） | 父域 cookie | 授权码 + PKCE |
| **CLI / 受限设备** | **系统浏览器、redirect_uri** | **Device Flow（RFC 8628）** |

OAuth2 的 grant 本来就是按客户端形态选的，不是按业务角色。本篇给
`clients.json` 加第三个 client（`bookstore-cli-client`），把 hydra
v26.2.0 **内置但从未启用**的 RFC 8628 链路打通。

先钉三个事实（实测/读源码得出）：

1. **服务器能力是现成的**：上游 PR #3912（2025-02 合并）实现了
   RFC 8628，v26.2.0 树里有完整的 `fosite/device_*`、DB migration、
   admin API；线上 discovery 本来就宣告
   `urn:ietf:params:oauth:grant-type:device_code` 和
   `device_authorization_endpoint`——**一个字节不用改服务器**。
2. **差的是两件事**：client 没被授权 device_code grant（第一跳
   `invalid_client` 就拦下）；浏览器确认页没人提供（hydra 报
   `urls.device.verification is not set`）。
3. **网络层零新增**：device 端点全在 `/oauth2` PathPrefix 下、确认页
   走现成的 `/oauth2-ui` → 桥、桥的 4445 出站现成——HTTPRoute、
   NP、CNP 一条不动（这是本篇与 05 篇最大的区别：三方登录加了
   两条网络对象，device flow 加零条）。

## 二、设计

### 决策 1：确认页落在登录桥上（vs 静态页 vs 新服务）

`urls.device.verification` 指向的页面要完成一件事：调 hydra admin
`PUT /admin/oauth2/auth/requests/device/accept` 换 `device_verifier`。
而 **4445 永不出网关**（02 篇路由红线）——浏览器侧静态页够不着，
必须有个集群内的服务端。三个选法：

| 选法 | 判 |
|---|---|
| 门户页（nginx 静态） | ❌ 没有后端，打不到 4445 |
| 新起一个小服务 | ❌ 为一个页面加 Deployment/Service/网络策略，而桥本来就是"hydra 的服务端 UI" |
| **桥加 `/device` 路由** | ✅ 与 login/consent/logout 同款模式：桥 egress 已放行 `hydra:4445`，网关 `/oauth2-ui` 已有 |

页面本身极简：hydra **没有** `GET /admin/.../requests/device` 端点
（v26 只注册了 PUT accept），所以确认页不需要也不应该查 admin——
`device_challenge`（加密 flow blob，不可猜 ≈ CSRF token）和
`user_code` 已经在重定向 URL 的 query 里，渲染表单 + POST 回自己
即可。**拒绝**也顺带简单：v26 没有 device reject 端点，拒绝 =
不点批准，device_code 599s 过期自然作废——表单加个 deny 按钮回
静态提示页，不调任何 API。

### 决策 2：稳定 client_id（修掉 import 的真坑）

`hydra import client` 是**纯 create**（源码注释原文：
*"this command does not update existing clients. If the client exists
already, this command will fail"*），且 `client_name` 不是幂等键——
`clients.json` 不写 `client_id` 时**每次导入都生成新 UUID**。本篇
落地过程中实测踩中：重跑一次导入，web/desktop 各多出一份副本，
按 name 查 client 的测试段会拿到两行。

修法是把三个 client 的 `client_id` 写死成与 `client_name` 同名的
稳定字符串（`bookstore-web-client` 等）：

- 查缺逻辑从"按 name 查"变成"按 client_id 查"，漂移探测器 =
  最新加入的 cli client；
- 重建集群首装、存量集群补导入，同一条路径幂等；
- 全仓库无人引用旧 UUID（grep 核对过），重建零副作用。

### 决策 3：`urls.device.*` 双键 + env 覆盖（决策 10 同款）

`hydra.yml` 两份逐字节加：

```yaml
urls:
  device:
    verification: http://hydra-login-consent:3001/device   # Compose 服务名（存档形态，同 login 先例）
    success:      http://hydra-login-consent:3001/device/done
```

K8s 侧 values 覆盖成浏览器可达地址（不覆盖的后果是实测出来的——
hydra 302 到自带 fallback 页，报 `urls.device.verification is
not set`，浏览器腿到此为止）：

```yaml
URLS_DEVICE_VERIFICATION: "http://auth.bookstore.local/oauth2-ui/device"
URLS_DEVICE_SUCCESS:      "http://auth.bookstore.local/oauth2-ui/device/done"
```

带 `/oauth2-ui` 前缀的原因与登录桥同款：网关 URLRewrite 剥前缀再
转桥；确认页表单**不写 action 属性**（相对提交贴着浏览器可见路径，
写 `/device` 会打出 auth 域无路由的 404）。

### 全链（浏览器视角）

```
CLI: POST /oauth2/device/auth (client_id + scope)
   ← device_code + user_code + verification_uri
用户浏览器: GET /oauth2/device/verify?user_code=...
   → hydra 建 challenge，302 → auth./oauth2-ui/device?device_challenge=&user_code=
   → 桥确认页渲染（html/template 转义——query 进 HTML 不转义 = auth 域反射 XSS）
POST 批准 → 桥 PUT admin device/accept (challenge + user_code 对表)
   → 302 /oauth2/device/verify?device_verifier=...
   → login 桥（有 Kratos session 直接 accept，无则挑战 cookie → auth 登录页，01 篇 §七原样）
   → consent 桥（自动批准，原样）→ /oauth2/device/verify?consent_verifier=...
   → 落 urls.device.success（/oauth2-ui/device/done）
CLI: POST /oauth2/token (grant_type=device_code) → AT + RT + IDT → refresh 轮换
```

**login/consent 两腿零改动**——device flow 的挑战复用同一条桥，
这正是"桥是 hydra 的服务端 UI"这个抽象的兑现。

## 三、逐文件改动

| 文件 | 动了什么 |
|---|---|
| `configs/hydra/clients.json` + `files/auth/hydra/clients.json` | ① 三个 client 写死稳定 `client_id`；② 新增 `bookstore-cli-client`（`device_code`+`refresh_token`，`token_endpoint_auth_method: none`，无 redirect_uris——device flow 没有回调）。两份逐字节同步 |
| `configs/hydra/hydra.yml` + `files/auth/hydra/hydra.yml` | `urls.device.verification/success` 两键（决策 3），两份逐字节同步 |
| `values.yaml` | `hydra.config` 加 `URLS_DEVICE_VERIFICATION/SUCCESS`（auth 域 + `/oauth2-ui` 前缀） |
| `cmd/hydra-login-consent/main.go` | 新增 `/device`（GET 确认表单 `html/template` + POST 批准 → `putJSON` accept → 302；deny 静态提示）与 `/device/done` 成功页 |
| `scripts/k8s-deploy.sh` | Step 6b 查缺改按稳定 `client_id=bookstore-cli-client`；test 新段 **1f**（矩阵 31-35，见 04 篇） |

不改：HTTPRoute（`/oauth2` PathPrefix 已盖住 device 端点）、
网络策略（零新增）、Dockerfile（桥 target 现成）、kratos.yml。

## 四、测试（1f 段，五组）

`task k8s-test` 的 1f 段（复用 1c-1e 的 `--resolve` 与注册姿势）：

| # | 用例 | 预期 | 判据意义 |
|---|---|---|---|
| 31 | discovery 宣告 | `grant_types_supported` 含 `urn:...device_code`、有 `device_authorization_endpoint` | 服务器能力（v26 内置）没被配置改没 |
| 32 | `POST /oauth2/device/auth` + 批准前轮询 | 返回 `device_code`/`user_code`；轮询 `authorization_pending` | grant 授权 + 事务立起来（`urls.device` 与此无关，纯 client 层） |
| 33 | `GET /oauth2/device/verify?user_code=` | 302 到 `auth./oauth2-ui/device?device_challenge=` + 确认页渲染"设备登录确认" | **`URLS_DEVICE_VERIFICATION` env 生效** + 桥路由/URLRewrite |
| 34 | 批准 → 逐跳 | verifier → 登录桥 → consent 桥 → `device/done` 成功页 | admin accept 对表 + **login/consent 零改动复用** + `URLS_DEVICE_SUCCESS` |
| 35 | 轮询换 token + refresh | `access_token`+`refresh_token`+`id_token`（scope 四件齐）→ refresh 换新 AT/RT | 端到端兑现；**申请时不传 `scope` 会得空 scope、没有 RT/IDT**——这是测试脚本的坑不是 bug |

手测（浏览器版）：CLI 侧 `curl -X POST auth./oauth2/device/auth
-d client_id=bookstore-cli-client&scope=...` 拿 user_code → 浏览器开
`verification_uri_complete` → 核对代码 → 批准 → 回 CLI 轮询
`/oauth2/token`。视觉链同 04 篇 §五挂账（本环境无浏览器）。

排障（详见 04 篇排障表新增三行）：

- 确认页报 `urls.device.verification is not set` → `hydra.yml` 两份
  或 values 的 `URLS_DEVICE_*` 没配；
- device accept 404 → 测试脚本把 challenge 从 URL 抠出来时忘了
  `parse_qs` 解码，二次编码（浏览器表单无此问题）；
- 重跑导入后按 name 查 client 出现两行 → `clients.json` 丢了稳定
  `client_id`，删副本重建。

## 五、挂账

- **真浏览器视觉链**——确认页"点批准"的视觉链路同 04 篇 §五挂账，
  页面与 curl 走同一端点契约（1f 全过）；
- **CLI 真身不写**——`bookstore-cli-client` 注册 + 1f 的 curl 九步
  就是它的等价物（同 oauth-client-demo 的口径）；真 CLI 工具
  （Go cobra 持 refresh_token 调 API）自行扩展；
- **hydra 无 reject 端点**——拒绝靠过期（599s），无"立即作废"语义；
  要做即时拒绝得等 hydra 上游或自己调 admin 删除 device session；
- **mock-idp 同款：真实 OP 链路**——device flow 与三方登录正交，
  不互相依赖。

## 六、范围红线

- **零新增网络对象**：不加 NP/CNP/HTTPRoute——device 端点在
  `/oauth2`、确认页在 `/oauth2-ui`、admin 不出网关，全是既有判决面；
- **不给确认页加 i18n/设备信息展示**：hydra 没有 GET device
  request 端点，页面只知道 query 里的 code——教学栈够用；
- **不迁 oauth-client-demo、不动门户/桌面链**：1d/1e 回归全绿为证；
- **实验性 API 零引入**：本篇没碰 Gateway API 字段。
