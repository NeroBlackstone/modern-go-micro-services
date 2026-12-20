# Day 24 - 实现：逐文件改动与依赖核对

## 一、逐文件改动

### 门户侧（原 Day 24 上半场）

| 文件 | 动了什么 |
|---|---|
| `templates/portal/portal.yaml`（新） | 一个文件四件东西：ConfigMap（nginx.conf 三 vhost + 三页 HTML）、Deployment（4 个 subPath 挂载 + `checksum/files` 注解）、Service（三条网关路由共用）、`portal.files` define（必须在 `if` 外）。auth 页通用 flow 渲染器 + 本日新增 `auto=1` 免点登录（挑战回跳用） |
| `templates/gateway/httproutes.yaml` | order/admin 各加 `Exact /` → portal；新增 auth-route（`/self-service`+`/sessions`→kratos、`/.well-known`+`/oauth2`+`/userinfo`+`/jwks.json`→hydra、`/oauth2-ui`→桥带 URLRewrite、`Exact /`→portal） |
| `templates/network/allow-gateway.yaml` | 追加 CNP：网关→portal:80、网关→kratos:4433、网关→hydra:4444、网关→桥:3001（均 `fromEntities: [ingress]`，L4） |
| `files/auth/kratos/kratos.yml` + `configs/kratos/kratos.yml` | 六处改动（02 篇 §四），两份逐字节同步；头注释写明改 domain 的三处同源义务 |
| `values.yaml` | `domain` 注释补 auth 主机名；`portal:` 段（nginx:alpine IfNotPresent + 小资源）；`postgresHydra`/`hydra`/`hydraLoginConsent` 三段 |
| `scripts/k8s-deploy.sh` | 镜像清单 + `nginx:alpine`/`oryd/hydra:v26.2.0`；本地 build 清单 + `hydra-login-consent` target；wait 三件套；Step 6b 导入 OAuth2 client（06 篇改为按稳定 `client_id` 查缺）；test 新段 1c（三门户冒烟）+ 1d（OAuth2 九步）；断言 NP ≥33 / CNP ≥9（含 05 篇追加）；test 新段 1e；**镜像滚动通病的显式 `rollout restart`**；test 新段 1f（Device Flow，06 篇） |

### OAuth2 侧（下半场：收编 Day 11 的 Hydra 资产）

| 文件 | 动了什么 |
|---|---|
| `files/auth/hydra/hydra.yml`（新） | = `configs/hydra/hydra.yml` **逐字节拷贝**，内容一个字不改（URL 差异全走 env，决策 10） |
| `files/auth/hydra/clients.json`（新） | = `configs/hydra/clients.json` 拷贝 + 新增 `bookstore-desktop-client`（public + PKCE，`token_endpoint_auth_method: none`，redirect `http://127.0.0.1:8082/callback`） |
| `templates/database/postgres-hydra.yaml`（新） | postgres-kratos 换名：ConfigMap/Secret/PVC(keep)/Deployment/Service，建库靠镜像 env（`POSTGRES_DB/USER=hydra`） |
| `templates/auth/hydra.yaml`（新） | kratos.yaml 同款四段式：ConfigMap（`.Files.Get` hydra.yml + clients.json + `URLS_*` env）→ Secret(DSN) → Deployment（**initContainer `migrate sql -e --yes`**，照 compose hydra-migrate；`serve all -c ... --dev`；探针 4444 `/health/ready`/`alive`）→ Service(4444/4445)。`checksum/files` 滚动注解 |
| `templates/auth/hydra-login-consent.yaml`（新） | webhook.yaml 同款最简形态：ConfigMap(env) → Deployment(3001, `/health` 探针) → Service。env：`HYDRA_ADMIN_URL`/`KRATOS_PUBLIC_URL`/`SERVER_PORT`/`LOGIN_CONSENT_PUBLIC_URL`/`KRATOS_UI_URL` |
| `templates/network/allow-egress.yaml` | DNS 集中条 `app` 列表 + `hydra`/`hydra-login-consent`；新增 `allow-hydra-egress`（→pg:5432）、`allow-hydra-login-consent-egress`（→hydra:4445 + kratos:4433）；头矩阵注释同步（postgres×5 零出站） |
| `templates/network/allow-mesh.yaml` | 新增三条入站：桥→kratos:4433、桥→hydra:4445、hydra→postgres-hydra:5432；头矩阵 + Day 24 OAuth2 链三行 |
| `cmd/hydra-login-consent/main.go` | 修复：① accept 系 POST→**PUT**（`putJSON` helper）；② `grant_access_token_audience` 删除（原样塞 scopes）；③ `redirectToLogin` 重写——挑战存 cookie、回跳改 env 拼的静态 URL；④ `/session/whoami`→`/sessions/whoami`；⑤ 新 env `LOGIN_CONSENT_PUBLIC_URL`/`KRATOS_UI_URL` |
| `templates/portal/portal.yaml`（auth 页） | `start()` 加 `auto=1` 分支：存完 return_to 直接 `go("login")` |
| `configs/hydra/clients.json` + `configs/kratos/kratos.yml` | 同源义务同步（desktop client 条目、白名单第 4 条） |

### 三方登录追加（mock-idp，详述见 05 篇）

| 文件 | 动了什么 |
|---|---|
| `cmd/mock-idp/main.go`（新） | 教学用 OIDC OP：discovery/JWKS/authorize 表单/token，RS256 自签，纯标准库 |
| `Dockerfile` + `templates/auth/mock-idp.yaml`（新）+ `values.yaml` | target/Deployment/`mockIdp:` 段（Never + 本地导入） |
| `httproutes.yaml` / `allow-gateway.yaml` / `allow-mesh.yaml` / `allow-egress.yaml` | idp 域路由 + CNP 网关→mock + NP kratos→mock（入站）+ kratos egress 规则 |
| 两份 `kratos.yml` | ⑦⑧ 两处（02 篇 §四）；google/github 占位与 jsonnet 删除，换 `oidc.mock.jsonnet` |
| `templates/portal/portal.yaml`（auth 页） | provider 节点渲染成独立表单**原生提交**（fetch 跟不了跨域 302） |
| `scripts/k8s-deploy.sh` | build/import/rollout/wait + 断言 NP ≥33、CNP ≥9 + test 新段 1e（26-29） |
| `docs/day24/05-third-party-login.md`（新） | 本追加的完整篇目（心智模型/设计/改动/测试/挂账） |

镜像与导入：`Dockerfile` 的 `hydra-login-consent` target（Day 11 就有）
首次真正投入使用——`k8s-deploy.sh` build + `k3d image import` +
values `pullPolicy: Never`，与 webhook 同一套本地镜像模式。

### Device Flow 追加（RFC 8628，详述见 06 篇）

| 文件 | 动了什么 |
|---|---|
| 两份 `clients.json` | ① 三个 client 写死稳定 `client_id`（修 `hydra import` 纯 create、按 name 不幂等 → 重复 client 的坑）；② 新增 `bookstore-cli-client`（`device_code`+`refresh_token`，public，无 redirect_uris） |
| 两份 `hydra.yml` | `urls.device.verification/success` 两键（Compose 服务名形态，逐字节同步） |
| `values.yaml` | `URLS_DEVICE_VERIFICATION/SUCCESS` env 覆盖成 `auth./oauth2-ui/...` |
| `cmd/hydra-login-consent/main.go` | `/device` 确认页（`html/template` 防反射 XSS；approve → admin accept → 302；deny 静态提示）+ `/device/done` 成功页 |
| `scripts/k8s-deploy.sh` | Step 6b 查缺改按 `client_id=bookstore-cli-client`；test 新段 1f（矩阵 31-35） |

不改：HTTPRoute（`/oauth2` 已盖住 device 端点）、网络策略（零新增）、
Dockerfile、kratos.yml。

## 二、依赖核对（动手前 grep/读源码/实测的部分）

| 疑点 | 核对方式 | 结论 |
|---|---|---|
| 网关会透传 Host 吗？ | 实测 flow JSON 的 `ui.action` | **不会**——Host 被改写成 Pod DNS，X-Forwarded-Host 才是原 Host → kratos 必须 `base_url`；hydra 同理必须 `URLS_SELF_ISSUER` |
| CSRF Origin 校验拿什么比对？ | 读 `x/nosurf.go` | 纯 token 对，不比对 Origin 与 base_url → 设 base_url 不打断 Day 21 §5 port-forward 流 |
| 注册会发 session 吗？ | Ory 文档 "Successful registration" | 默认不发（防枚举），加 `session` hook 且必须最后 |
| 登出一个链接够吗？ | 实测 `logout/browser` 响应 | 只回 JSON，两步才销会话 |
| Keto CLI 怎么写元组？ | `--help` + 实测 | 位置参数会写出畸形元组，JSON `-f -` 才对 |
| 密码登录的 identifier 是啥？ | identity.schema.json | 是 **email** 不是 username |
| Exact `/` 会破坏既有测试吗？ | 对照 k8s-test 断言路径 | health/api/junk 全在 PathPrefix 侧，`/` 此前是 Cilium 403——变 200 是纯增益 |
| 门户要不要 DNS 出站？ | 页面里域名谁解析 | 浏览器解析，Pod 零出站 |
| **hydra accept 端点什么方法？** | port-forward 直接探 | **POST/GET/PATCH/DELETE/OPTIONS 全 405，PUT 才通** |
| **refresh 为什么会报 audience？** | 读桥源码 + 复现 | `grant_access_token_audience` 只能传 audience 白名单内的值——塞 scopes 会被 hydra 存成 token audience，刷新时对表 client 白名单必炸 |
| **URLRewrite 是不是实验字段？** | `kubectl explain` + CRD enum | standard channel CRD 的 `type` enum 含 `URLRewrite`，`ReplacePrefixMatch` 同属标准——符合"不碰实验 API"红线 |
| **`state` 要多长？** | hydra 熵强度实测 | hydra 硬校验 state ≥8 字符，太短直接 `invalid_state` 回调 |
| **hydra migrate 语法？** | 镜像内 `hydra migrate sql --help` | `migrate sql` 已弃用但可用（提示改用 `sql up`）；照 compose 原样 `migrate sql -e --yes`，学习栈数据可弃不纠结 |
| **k3d 集群名带不带前缀？** | `k3d image import -c` 实测 | `-c bookstore`（不带 `k3d-`，那是容器名前缀），带了就 "No nodes found" |
| 桥的 Go mux 路径和网关路径对得上吗？ | 手打 `/oauth2-ui/health` | 不对——网关不剥前缀则 Go 默认 404，URLRewrite 解决 |

## 三、验证与回滚

```bash
helm lint charts/bookstore                    # 渲染体检（0 修改碰集群）
bash scripts/k8s-deploy.sh lint               # 121 个资源（Day 23 是 96）
helm upgrade bookstore … --force-conflicts --wait
task k8s-test                                 # 全量：1c+1d 新段 + Day17-23 存量，EXIT=0
```

最终状态：`task k8s-test` 全绿（rev22 起 EXIT=0；三方登录追加后
rev28 再验仍全绿，见 05 篇）。

回滚路径（由轻到重）：

```bash
# ① 只关门户（auth-route/CNP/门户页随之消失，API 面不动）
helm upgrade … --set portal.enabled=false
# ② 只关 OAuth2（hydra/桥/CNP/路由消失，双门户与 API 面不动）
helm upgrade … --set hydra.enabled=false --set hydraLoginConsent.enabled=false
# ③ 整个 chart 回滚
helm rollback bookstore -n bookstore          # 回到 rev16（Day 23 状态）
# ④ kratos/hydra 配置单独回退：git checkout 两份副本再 upgrade（同源义务，成对改）
```

下一步：测试矩阵与实测结果（04 篇）。
