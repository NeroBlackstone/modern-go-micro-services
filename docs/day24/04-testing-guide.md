# Day 24 - 测试指南：35 用例实测矩阵与手测全流程

## 一、测试矩阵与实测结果（2026-12-19，Cilium 1.20.5 单节点 k3d，rev22）

### A. 双门户主链

| # | 用例 | 预期 | 实测 |
|---|---|---|---|
| 1 | 三门户 `GET /`（Host: order/admin/auth） | 200 + 各自页面 | ✅ 三者 200，内容分别是用户端/管理端/统一登录页 |
| 2 | auth 域 flow 发起（Accept: json） | 200 + flow JSON，`ui.action` 同源 | ✅ action = `http://auth.bookstore.local/self-service/login?flow=...`（base_url 不配则算成 Pod DNS） |
| 3 | **白名单外** `return_to=http://evil.example/` | 400（服务端拒绝） | ✅ 400 |
| 4 | 白名单内 return_to | 200 flow | ✅ 200 |
| 5 | 浏览器流注册（CSRF 三件套穿网关） | 200 + `Set-Cookie: Domain=bookstore.local` + body 带 session | ✅ session hook 生效 |
| 6 | whoami（auth 域 + 会话 cookie） | 200 + identity | ✅ active=true |
| 7 | whoami 带 `Origin: http://order.bookstore.local` | ACAO=具体源 + `allow-credentials: true` | ✅ 两头都在 |
| 8 | **跨子域**：同一 cookie 打 order API | 200；无 cookie 对照 401 | ✅ 200 / 401 |
| 9 | 非管理员 `PUT /api/v1/admin/orders/<id>/status` | 403（Keto managers 拒） | ✅ 403 |
| 10 | 提权后**同一请求** | 200 | ✅ `{"code":0,"message":"order status updated"}` —— **Day 21 挂账③销账** |
| 11 | 非法状态转换对照（shipped→shipped） | 400 | ✅ 400（证明 10 不是无脑放行） |
| 12 | 已登录再发起 login + return_to（浏览器导航） | 303 直接回跳，跳过登录页 | ✅ 303 → admin 门户 |
| 13 | 两步登出（logout/browser → logout_url） | 303 回跳 + whoami 401 | ✅ 303 + 401 |

### B. OAuth2 / 桌面链（`k8s-deploy.sh test` 的 1d 段）

| # | 用例 | 预期 | 实测 |
|---|---|---|---|
| 17 | OIDC Discovery（auth 域） | `issuer` = `http://auth.bookstore.local` | ✅（`URLS_SELF_ISSUER` env 覆盖生效的判据） |
| 18 | 无会话 `GET /oauth2/auth`（真实 client + PKCE + state≥8） | 302 → `auth./oauth2-ui/login?login_challenge=` | ✅（`URLS_LOGIN` 覆盖 + 桥路由的判据） |
| 19 | 桥无 Kratos 会话 | `Set-Cookie: hydra_login_challenge` + 302 → `auth/?return_to=...oauth2-ui/login&auto=1` | ✅ cookie 与静态回跳都在 |
| 20 | 注册拿会话（唯一邮箱防重跑冲突） | 200 + 会话 cookie | ✅ |
| 21 | desktop client 存在（4445 port-forward 查） | `token_endpoint_auth_method: none` 的 client_id | ✅（Step 6b 按稳定 client_id 查缺的判据，06 篇决策 2） |
| 22 | **PKCE 授权码流五跳**（有会话：auth → 桥 accept → hydra → consent → code） | 末跳 `redirect_uri?code=...&state=day24-flow-state` | ✅ 五跳全通 |
| 23 | code + `code_verifier` 换 token（public client 无 secret） | `access_token` + `refresh_token` + `id_token` | ✅ 三张齐全，id_token `iss`=auth 域 |
| 24 | refresh 静默续期 | 新 `access_token` | ✅ |
| 24b | refresh 后**旧** AT 打 userinfo | 401（轮换语义） | ✅ 200→401（hydra refresh 轮换语义） |
| 25 | userinfo 带 Bearer（用 refresh 后的**新** AT） | 200 + `sub`/`iss` | ✅ 200 |
| 30 | **RP-initiated logout 三跳**（id_token_hint 发起 → 桥 PUT accept → verifier 删会话） | 末跳 `post_logout_redirect_uri?state=`；同 jar 再授权回登录桥（会话已吊销） | ✅ 三跳 + 吊销判据全过（1d ⑩，2026-12-20 销账） |

### C. 回归

| # | 用例 | 预期 | 实测 |
|---|---|---|---|
| 14 | Day 21 §5 四组对照（port-forward 通道） | 真 cookie whoami 200 / API token 当 cookie 401 / cookie 穿 oathkeeper 200 / Bearer 200 | ✅ 200 / 401 / 200 / 200（base_url + cookie domain 没有打断 CSRF 与通道语义） |
| 15 | `task k8s-test` 全量（含 1c/1d 新段） | EXIT=0 | ✅ 全绿：**32 NP + 8 CNP**、L7 双段 403、egress 三正一反、监控栈五件 |
| 16 | 旧 API 语义抽查：无凭证 orders / junk 路径 / health | 401 / 403 / 200 | ✅ Exact `/` 分流与 OAuth2 新路由都未动 PathPrefix 侧任何行为 |

### D. 三方登录（`k8s-deploy.sh test` 的 1e 段，05 篇；编号 26-29）

| # | 用例 | 预期 | 实测 |
|---|---|---|---|
| 26 | mock-idp discovery | `issuer`=集群内 `http://mock-idp:8080`、`authorization_endpoint`=idp 域 | ✅ 两头地址各就各位 |
| 27 | 门户链：flow + POST provider → 表单 → 全链 302 | 落点 order 门户；whoami active + `traits.email`=表单邮箱（mapper/session/网络策略/return_to 四合一判据） | ✅ |
| 28 | 新身份 Keto check `Group:users#members` | `allowed=true`（`registration.after.oidc` webhook 守门） | ✅ |
| 29 | 桌面变体：挑战 cookie + mock 登录（return_to=桥） | 逐跳到 `redirect_uri?code=` → 换 token 三张齐 | ✅ |

### E. Device Flow（`k8s-deploy.sh test` 的 1f 段，06 篇；编号 31-35）

| # | 用例 | 预期 | 实测 |
|---|---|---|---|
| 31 | discovery 宣告 device flow | `grant_types_supported` 含 `urn:ietf:params:oauth:grant-type:device_code` + `device_authorization_endpoint` | ✅（v26.2.0 内置能力，PR #3912 起） |
| 32 | `POST /oauth2/device/auth`（稳定 client_id）+ 批准前轮询 | `device_code`/`user_code`；轮询 `authorization_pending` | ✅ client 授权层通 |
| 33 | `GET /oauth2/device/verify?user_code=` | 302 → `auth./oauth2-ui/device?device_challenge=` + 确认页渲染 | ✅ `URLS_DEVICE_VERIFICATION` 生效 + 桥路由 |
| 34 | 批准 → 逐跳 | verifier → 登录桥 → consent 桥 → `device/done` 成功页 | ✅ login/consent 零改动复用 + `URLS_DEVICE_SUCCESS` |
| 35 | 轮询换 token + refresh | `access_token`+`refresh_token`+`id_token` → refresh 换新对 | ✅ 端到端（申请不传 `scope` 得空 scope——测试脚本坑，非 bug） |

> 计数变化：1e 落地后 NP 32→33、CNP 8→9——已实测 ✅（`task k8s-test`
> 2026-12-20 全绿 EXIT 0：33 NP + 9 CNP，含 1e 四组）。
> **Device flow（06 篇）零新增网络对象**，33/9 不变；
> 2026-12-20 rev33 全量再验 EXIT 0（含 1f 五组）。

> 1-16 编号沿用门户段原始矩阵（部分代码注释引用"用例 3"等，勿重排）；
> OAuth2 段从 17 起编。

## 二、一键测试

```bash
task k8s-test        # 1c 三门户 + 1d OAuth2 九步 + 1e 三方登录 + 1f Device Flow + Day17-23 存量全量
```

## 三、手测全流程（浏览器流的 curl 等价物）

> 三个域名都走 `--resolve`（不改 /etc/hosts）；cookie jar 收
> `Domain=bookstore.local` 需要 URL 主机名就是子域本身。
> zsh 下 `--resolve` 别塞未加引号的变量（zsh 不对未加引号的变量分词），逐条写或用数组。

```bash
R=(--resolve auth.bookstore.local:80:127.0.0.1 --resolve order.bookstore.local:80:127.0.0.1 --resolve admin.bookstore.local:80:127.0.0.1)

# 1. 注册（return_to 白名单内；session hook 注册即登录）
FLOW=$(curl -s "${R[@]}" -c jar.txt -H "Accept: application/json" \
  "http://auth.bookstore.local/self-service/registration/browser?return_to=http://order.bookstore.local/" \
  | python3 -c "import sys,json;print(json.load(sys.stdin)['id'])")
CSRF=$(curl -s "${R[@]}" -c jar.txt -b jar.txt -H "Accept: application/json" \
  "http://auth.bookstore.local/self-service/registration/flows?id=$FLOW" \
  | python3 -c "import sys,json;d=json.load(sys.stdin);print([n['attributes']['value'] for n in d['ui']['nodes'] if n.get('attributes',{}).get('name')=='csrf_token'][0])")
curl -s "${R[@]}" -c jar.txt -b jar.txt -X POST "http://auth.bookstore.local/self-service/registration?flow=$FLOW" \
  -H "Content-Type: application/json" -H "Accept: application/json" -H "Origin: http://auth.bookstore.local" \
  -d "{\"method\":\"password\",\"traits\":{\"email\":\"me@example.com\",\"username\":\"me\"},\"password\":\"password-123\",\"csrf_token\":\"$CSRF\"}" \
  -D h.txt -o /dev/null -w '%{http_code}\n'
grep -i "set-cookie: ory_kratos_session" h.txt          # Domain=bookstore.local 在

# 2. 跨子域三连（whoami / CORS / 订单 API）
curl -s "${R[@]}" -b jar.txt -o /dev/null -w '%{http_code}\n' -H "Accept: application/json" \
  http://auth.bookstore.local/sessions/whoami                                        # 200
curl -s "${R[@]}" -b jar.txt -D - -o /dev/null -H "Origin: http://order.bookstore.local" \
  -H "Accept: application/json" http://auth.bookstore.local/sessions/whoami | grep -i access-control-allow-origin
curl -s "${R[@]}" -b jar.txt -o /dev/null -w '%{http_code}\n' \
  http://order.bookstore.local/api/v1/orders                                         # 200

# 3. 管理端 403 → 提权 → 200（JSON 形式）
ID=$(curl -s "${R[@]}" -b jar.txt -H "Accept: application/json" http://auth.bookstore.local/sessions/whoami \
  | python3 -c "import sys,json;print(json.load(sys.stdin)['identity']['id'])")
curl -s "${R[@]}" -b jar.txt -o /dev/null -w '%{http_code}\n' -X PUT -H "Content-Type: application/json" \
  -d '{"status":"shipped"}' http://admin.bookstore.local/api/v1/admin/orders/<id>/status   # 403

kubectl exec -n bookstore deploy/keto -c keto -- sh -c \
  "printf '{\"namespace\":\"Role\",\"object\":\"admin\",\"relation\":\"members\",\"subject_id\":\"$ID\"}' | \
   keto relation-tuple create -f - --write-remote keto:4467 --insecure-disable-transport-security --format json"
# 同一请求重打 → 200（状态机允许 paid→shipped；挑订单时看 GET /api/v1/orders 的 status）

# 4. 两步登出
LO=$(curl -s "${R[@]}" -b jar.txt -H "Accept: application/json" \
  "http://auth.bookstore.local/self-service/logout/browser?return_to=http://order.bookstore.local/" \
  | python3 -c "import sys,json;print(json.load(sys.stdin)['logout_url'])")
curl -s "${R[@]}" -b jar.txt -c jar.txt -o /dev/null -w '%{http_code}\n' -H "Accept: text/html" "$LO"   # 303
curl -s "${R[@]}" -b jar.txt -o /dev/null -w '%{http_code}\n' -H "Accept: application/json" \
  http://auth.bookstore.local/sessions/whoami                                                    # 401

# 5. OAuth2 授权码流（1d 段的手工版；state ≥8 字符是 hydra 硬校验）
#    完整九步带注释的可执行版本就是 scripts/k8s-deploy.sh test 的 1d 段——
#    读那段当文档，或直接 task k8s-test 看它跑。要点：
#    discovery → 桌面 client_id（4445 port-forward 查）→ 无会话两跳（验 URLS_LOGIN
#    与挑战 cookie）→ 注册会话 → 五跳拿 code → code+verifier 换三张 token
#    → refresh 拿新 AT（旧 AT 此后 401，轮换语义）→ 新 AT 打 userinfo 200
```

真浏览器路径（本地 hosts 指到网关后）：打开 `http://order.bookstore.local/`
→ 登录 → auth 页填表 → 回跳用户端且右上角"已登录" → 去管理端同会话
直接显示已登录 → 管理操作按上面临时 curl 验证。OAuth2 的浏览器版 =
用浏览器直接访问 1d 构造的 `auth./oauth2/auth?...` URL（会看到
登录页 auto=1 免点登录、consent 自动批准、最终跳 `127.0.0.1:8082/callback?code=...`）——
本环境无浏览器，此链挂账（§五）。

## 四、排障表

| 症状 | 原因 → 对策 |
|---|---|
| 登录页表单 POST 打到 `http://<pod>:4433` | 网关改写 Host → `serve.public.base_url` 没配/没生效，看 flow JSON 的 `ui.action` |
| discovery 的 issuer 是 `localhost:4444` | `URLS_SELF_ISSUER` env 覆盖没生效 → 查 values `hydra.config` 四个 `URLS_*` |
| 授权请求 302 到 `hydra-login-consent:3001`（浏览器解析不了） | `URLS_LOGIN/CONSENT` 没覆盖，文件里是 Compose 服务名 |
| `/oauth2-ui/*` 回 Go 默认 `404 page not found` | 网关没剥前缀 → auth-route 该规则缺 `URLRewrite ReplacePrefixMatch` |
| 桥日志 `invalid character 'M'` | accept 用了 POST（405 的响应体）→ 改 PUT |
| refresh 报 `audience 'openid' not whitelisted` | 桥的 `grant_access_token_audience` 塞了 scopes → 删字段重建镜像（重建后**记得 rollout restart**） |
| 改了桥代码没生效 | `latest`+Never 模板不变不滚动 → `kubectl rollout restart deploy/hydra-login-consent` |
| refresh 后旧 token 401 | 轮换语义，不是 bug → 用新 AT |
| `state ... too weak` 回调 error | state <8 字符（hydra 熵强度硬校验） |
| 注册 200 但没 Set-Cookie | 默认防枚举不发 session → `after.password.hooks` 加 `session`（必须最后） |
| 退出按钮点了没反应/会话还在 | 裸链只拿到 logout_url JSON → 必须两步 |
| 已登录发起 login 回 400 `session_already_available` | Accept 通道用错：json 通道报错，浏览器导航才 303——测试别混用 |
| check API 对管理员回 **HTTP 403** | 元组被 CLI 写成 subject_set 空 relation → JSON 重建 |
| 门户 404（`/` 打到 oathkeeper 吃 403/404） | Exact `/` 规则没渲染 → `portal.enabled`？`kubectl get httproute auth-route order-route` |
| 白名单外 return_to 没被拦 | `allowed_return_urls` 丢失 → 查 kratos.yml 两份副本是否同步 |
| whoami 跨域被浏览器拦 | ACAO 缺门户源；带凭证不能用 `*` |
| helm 后门户页没变 | nginx.conf 只在启动读 → 查 `checksum/files` 注解是否触发滚动 |
| `k3d image import` 报 No nodes | 集群名带了 `k3d-` 前缀 → `-c bookstore` |
| device 确认页报 `urls.device.verification is not set` | `hydra.yml` 两份缺 `urls.device.*` 或 values 的 `URLS_DEVICE_*` 没覆盖 → 查 06 篇决策 3 |
| device accept 404 | 测试脚本把 challenge 从 URL 抠出时没 `parse_qs` 解码 → 二次编码（浏览器表单无此问题） |
| 按 name 查 client 出现两行 | `hydra import` 是纯 create、`client_name` 非幂等键 → `clients.json` 必须写死稳定 `client_id`，删副本重建（06 篇决策 2） |

## 五、挂账销账（Day 21 遗留 → 本日）

| Day 21 挂账 | 状态 |
|---|---|
| ② 登录页 ui_url 无实体，浏览器 UX 不通 | **销账**：auth. 统一登录页（通用 flow 渲染器），`ui_url` 全指它 |
| ③ admin 正向用例缺失（charlie 非真实身份） | **销账**：真实注册 → 403 → JSON 提权 → 200（矩阵 9/10） |
| Hydra 不迁（day21/02 范围红线） | **销账**：本日收编，OAuth2 矩阵 17-25 全绿 |
| ①④⑤⑥⑦（Compose 存档 / HPA / Vault / 单点 / metrics） | 不动，继续挂 |

**本日新增挂账**：

1. ~~**keto-init 不幂等**——每次 upgrade 元组 +9（77 条实测）~~
   **销账（2026-12-20）**：keto-init Job 改为 delete→create 两步
   （delete 对空库回 NotFound，`|| true` 容错交给 create）；实测两次
   upgrade 元组数稳定 35 条（170 → 清重 → 35 → 35）；
2. ~~**hydra logout 腿**——v26 上 accept 端点全方法 405/404（疑似废弃），
   Day 11 起从未实测，RP-initiated logout 整链未做~~
   **销账（2026-12-20）**：端点没废弃，是桥留着 `http.Post` 没跟
   login/consent 一起改（405），且当时拿假 challenge 直 curl 把
   handler 的"查无挑战" 404 误读成端点没了；桥改 `putJSON` + GET
   请求信息后三跳全通 + 会话吊销判据过（矩阵 30，1d ⑩ 回归）；
3. **真浏览器 E2E 未跑**——含门户视觉链、OAuth2 的 auto=1 回跳链与
   06 篇 device 确认页，页面 JS 与 curl 走同一端点契约（矩阵 1-35
   全过），视觉链待有浏览器时补；
4. **oauth-client-demo 不迁**——1d 九步是其等价物；
5. **settings/recovery/verification 三个 flow**——渲染器通用且按
   `?flow=` 探测，但只实测了 login + registration；
6. 门户/桥/hydra 单副本、无 HPA/PDB（并入 Day 21 §七认证栈同款）。

## 六、下一步学习建议（路线图）

- **Day 25 候选：认证栈可观测性**——Day 21 挂账④：kratos/oathkeeper/
  keto/**hydra** 的 metrics 端点（4431/4455/4468/…）进 Collector →
  Prometheus（keto-init 幂等已于 2026-12-20 销账，见 §五）；
- 自行扩展：真浏览器走一遍三页交互 + OAuth2 浏览器流 + device 确认页
  （矩阵 1-35 的浏览器版）；给 auth 页补 recovery/verification 实测；门户页显示
  `Role:admin`（whoami 之后再问 Keto——注意这只能做**展示**，
  判决仍在 Oathkeeper）；桌面客户端真身（Go/Python 小工具持有
  refresh_token 调 API）。
