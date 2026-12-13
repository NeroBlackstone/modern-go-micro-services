# Day 21 - 实施：chart 结构、脚本改造与全部坑记录

## `charts/bookstore` 新增/改动清单

```
charts/bookstore/
├── files/auth/                          ← 新增：配置文件的 K8s 权威副本（.Files.Get 读取）
│   ├── kratos/        5 文件原样收编（kratos.yml / identity.schema.json / jsonnet×3）
│   ├── keto/          7 文件原样收编（keto.yml / namespaces.keto.ts / relation-tuples×5）
│   └── oathkeeper/
│       ├── oathkeeper.yml               ← 差异：jwks_url、authorizer 迁移（头注释列全）
│       ├── rules.json                   ← 差异：主机名通配 + remote_json（README 列全）
│       └── rules.json.README            ← 同步义务说明
├── templates/
│   ├── auth/                             ← 新增 4 个模板
│   │   ├── kratos.yaml        ConfigMap + Secret + Deployment(migrate initContainer) + Service
│   │   ├── oathkeeper.yaml    ConfigMap + Secret(jwks 派生) + Deployment + Service(4455/4456)
│   │   ├── keto.yaml          ConfigMap(items 映射元组子目录) + Secret + Deployment(migrate
│   │   │                      initContainer) + Service(4466/4467/4468) + hook Job(keto-init)
│   │   └── webhook.yaml       ConfigMap + Deployment + Service(8080)
│   ├── database/
│   │   ├── postgres-kratos.yaml          ← 新增（照 postgres-order 模板）
│   │   └── postgres-keto.yaml            ← 新增（同上）
│   ├── gateway/httproutes.yaml           ← 改：order/admin 的 backendRef → oathkeeper:4456
│   └── network/
│       ├── allow-gateway.yaml            ← 改：CNP 2→1（gateway→oathkeeper:4456）
│       ├── allow-mesh.yaml               ← 改：+7 条认证链 NP（矩阵见头注释）
│       └── allow-debug.yaml              ← 改：+allow-host-to-auth，datastores 补两 PG
├── values.yaml                           ← 追加 6 段：postgresKratos/postgresKeto/
│                                            kratos/oathkeeper/keto/webhook
scripts/k8s-deploy.sh                     ← 改：构建 webhook 镜像 + Ory 镜像导入 +
│                                            等待认证栈 + 认证冒烟(1b) + NP/CNP 断言
scripts/k8s-load.sh                       ← 改：伪造 JWT → port-forward 注册/登录拿真会话
```

渲染核对：`helm lint` 通过，**85 个资源**（Day 20 结束 52）；`task k8s-lint` 输出
`bookstore 渲染通过：85 个资源`。

## 关键实现点

### 1. jwks 由模板派生（单一密钥源）

```yaml
# templates/auth/oathkeeper.yaml → Secret oathkeeper-secret
stringData:
  jwks.json: |
    {"keys":[{"kty":"oct","alg":"HS256","kid":"oathkeeper-hmac",
              "k":"{{ .Values.order.secret.JWT_SECRET | b64enc | replace "=" "" | replace "+" "-" | replace "/" "_" }}"}]}
```

oct 键的 `k` 是 base64url(密钥字节)，与 order 侧 `[]byte(JWT_SECRET)` 验签严格对应。
改 `order.secret.JWT_SECRET` → Secret 变 + checksum 注解变 → Oathkeeper 滚动，两端同变。

### 2. ConfigMap 键名不含 `/`，元组用 items 映射子目录

```yaml
data:
  tuple-admin.json: |-          # 键名不能带斜杠
    ...
volumeMounts/volumes:
  configMap:
    items:
      - key: tuple-admin.json
        path: relation-tuples/admin.json    # 挂载时还原目录结构
```

keto-init 的 workingDir `/etc/config/keto` + `relation-tuple create -f ./relation-tuples`
与 Compose 完全同款。

### 3. 三个一次性动作的落位（对照 02 决策 3）

| 动作 | 落位 | 失败行为 |
|---|---|---|
| kratos-migrate / keto-migrate | 主 Deployment 的 **initContainer**（keto 多带 `-y`） | DB 未就绪 → init 失败 → Pod 重启收敛 |
| keto-init 关系元组导入 | **Helm hook Job**（post-install/post-upgrade，`before-hook-creation`） | keto 未就绪 → Job 重试（backoffLimit 10） |

### 4. 网络策略改动明细

```yaml
# allow-gateway.yaml（重写）：唯一 CNP
gateway(fromEntities:[ingress]) → oathkeeper:4456

# allow-mesh.yaml（+7）
oathkeeper → kratos:4433 / keto:4466
oathkeeper → matchExpressions[order-service,admin-service] 的 8080/8084
kratos → webhook:8080
webhook + keto-init → keto:4467
kratos → postgres-kratos:5432 / keto → postgres-keto:5432

# allow-debug.yaml（+1 条 + selector 扩容）
host → matchExpressions[kratos,oathkeeper,keto,webhook]：4433/4434/4455/4466/8080
datastores selector += postgres-kratos, postgres-keto
```

计数断言同步：`task k8s-test` 的 NP ≥15、CNP ≥1（原 ≥9 / ≥2）。

### 5. `k8s-load.sh` 新流程

```
port-forward svc/kratos:14433 → GET /self-service/registration/api 取 flow
  → POST /self-service/registration?flow=...（ui.action 端点，坑 7）
  → GET /self-service/login/api 取 flow → POST /self-service/login?flow=...
  → session_token → 压测请求带 Authorization: Bearer <token>（坑 7 的另一半）
```

本地伪造 HMAC JWT 的代码删除——改道后过不了 Oathkeeper 会话校验（这正是本日要的行为）。

## 实施顺序与实测记录

| # | 步骤 | 结果 |
|---|---|---|
| 1 | chart 模板 + values + lint | ✅ 一次通过，85 资源 |
| 2 | 首次 deploy | ❌ 三个组件起不来（坑 1/2/3，见下） |
| 3 | 修复三坑 → upgrade | ⚠️ 后台脚本 `--wait` 5m 超时 → release 卡 `pending-upgrade` |
| 4 | `helm rollback bookstore 8` → 重新 upgrade | ✅ 全部 Running，keto-init Completed（9 条元组入库） |
| 5 | `task k8s-test` 冒烟 | ✅ 全绿（含新增 1b 认证冒烟：401/200） |
| 6 | E2E：注册→登录→带会话访问 | ❌ 401（坑 4 → 5 → 6 → 7 连环，见下） |
| 7 | 全部修复 → upgrade（rev 14） | ✅ **E2E 矩阵 7/7 全绿**（见 04 篇） |
| 8 | `k8s-load.sh` 短测 + 全量冒烟 | ✅ 会话获取 + 压测正常；`task k8s-test` 复跑全绿 |

## 坑记录（全部实测）

### 坑 1：Service 同名注入污染了 webhook 的端口变量

```
Failed to start server: listen tcp: address :tcp://10.43.227.67:8080: too many colons
```

K8s 会给 Pod 注入同名 Service 的**服务发现环境变量**（Docker link 风格）——Service 就叫
`webhook`，于是 `WEBHOOK_PORT=tcp://<cluster-ip>:8080` 自动出现，把代码里
`os.Getenv("WEBHOOK_PORT")` 的默认逻辑打穿（Compose 里显式 `WEBHOOK_PORT=8080` 没这问题）。
**修**：values 里显式声明 `WEBHOOK_PORT: "8080"`（容器 spec 显式 env 优先于自动注入）。
教训：Service 命名与业务代码环境变量撞名时，显式声明是唯一可靠解。

### 坑 2：keto migrate 卡交互确认，EOF 即失败

```
Are you sure that you want to apply this migration? ... [y/n]:
Unable to confirm: unable to read from stdin: EOF   → Init:Error 循环
```

新版 `keto migrate up` 会交互确认（kratos 的 `migrate sql up -e --yes` 一直带 `--yes`，keto 的
Compose 命令没带——存档大概率也是坏的）。**修**：args 加 `-y`。

### 坑 3：subPath 单文件叠挂进 ConfigMap 目录起不来

```
OCI runtime create failed: ... volume-subpaths/jwks/... to /etc/config/oathkeeper/jwks.json
... not a directory: unknown   → StartError → CrashLoopBackOff（且无任何应用日志）
```

想把 Secret 里的 `jwks.json` 用 `subPath` 覆盖挂进 ConfigMap 已挂载的目录，containerd 下
目录准备顺序踩坑。**修**：Secret 挂独立目录 `/etc/config/oathkeeper-secrets/`，
`jwks_url` 指过去。教训：同路径嵌套挂载是雷区，宁可多一层目录。

### 坑 4：`preserve_path` 的语义与直觉相反（我读反了一次）

排查 whoami 404 时我先按字面理解把 `preserve_path` 改成 `false`，越改越坏。读 Oathkeeper
源码（`PrepareRequest`）才发现：

```go
if !cf.GetPreservePath() {
    reqURL.Path = r.URL.Path   // false = 用【原始请求路径】覆盖 check URL！
}
```

即 **`true` 才是"保留 check_session_url 自己的路径"**（`/sessions/whoami` 不被污染）——
存档的 `true` 本来就是对的。真正的 404 是坑 5 的授权器。教训：配置项语义以源码为准，
`preserve_*` 系列的否定式行为极易读反。

### 坑 5：`keto_engine_acp_ory` 调的遗留 API 已被现代 Keto 移除

```
POST http://keto:4466/engines/acp/ory/exact/allowed → 404
→ Oathkeeper: expected status code 200 but got 404 → 请求 500
```

Oathkeeper v26 的该授权器**硬编码**遗留路径（源码 `urlx.AppendPaths(baseURL, "/engines/acp/ory", flavor, "/allowed")`），
Keto v26 已删除该 API。实测现代 Check API 状态码语义：**200=放行、403=拒绝**——
与 `remote_json` 授权器（200 放行 / 403 拒绝 / 其他报错）恰好对齐。
**修**：02 决策 7 的迁移——rules 三条受保护规则改 `remote_json` + 逐规则 payload。
（连带结论：Day 10/12 文档里的授权链"预期通过"从未在现存版本组合上成立过。）

### 坑 6：remote_json 全局配置缺必填字段 → 启动 fatal

```
authorizers.remote_json/config ... missing properties: "remote", "payload"
level=fatal msg=Failed to initialize configuration
```

JSON schema 要求**全局**配置就带 `remote`/`payload`（尽管规则级会覆盖）；同时源码对
`c.Retry` 直接解引用，`retry` 也必须有。**修**：全局给默认 remote/payload + retry，
规则级按字段覆盖。

### 坑 7：Kratos v26 的自服务 API 两处不兼容

1. **`/self-service/{login,registration}/api` 只收 GET**，POST 一律 `405 Method Not Allowed`
   （响应头 `allow: GET, HEAD`）——提交要打 flow 响应里 `ui.action` 指的端点：
   `POST /self-service/login?flow=<id>`；
2. **whoami 不再接受"session_token 当 cookie 值"**：`Cookie: ory_kratos_session=ory_st_*` → 401，
   而 `X-Session-Token` / `Authorization: Bearer` 同一 token → 200。

**修**：`k8s-load.sh` 与测试流程统一走 `Authorization: Bearer <session_token>`
（Oathkeeper 的 `bearer_token` 验证器默认取的正是这个头，链路零改动）。

**复测销账（2026-12-13）**：7 组对照实测后确认，坏的不是"Cookie 通道"，而是
"把 API token 塞进 Cookie"——两种凭证各走各的门：

| 凭证 | 格式 | 认它的通道 |
|---|---|---|
| API session token | `ory_st_*` | 仅 Header（`Bearer` / `X-Session-Token`），塞 Cookie → 401 |
| 浏览器 session cookie | Kratos 下发的加密值（`MTc5...` base64） | 仅 Cookie，`cookie_session` 验证器 |

真浏览器 cookie 流已验证通过：浏览器流登录拿 `Set-Cookie: ory_kratos_session=...`
→ whoami 200 → 打 Oathkeeper（proxy 4456）`cookie_session` → 完整五跳 200 + 订单数据
（无凭证 401 / API token 当 cookie 401 / API token 走 Bearer 200，全部符合预期）。
验证方法见 04 篇"浏览器 cookie 流验证"。**遗留**：`ui_url` 指向的登录页无 UI 服务，
"浏览器打开页面点登录"的 UX 路径仍缺节点（凭证机制本身已闭环）。

### 运维坑：`helm upgrade --wait` 超时会把 release 卡在 pending-upgrade

组件 CrashLoop 时 `--wait` 5m 超时 → release 状态 `pending-upgrade`，后续 upgrade 被拒
（`another operation in progress`）。**修**：`helm rollback bookstore <上一个好版本>` 清状态
（本次回到 Day 20 的 rev 8 → rev 10），再带修复 upgrade。教训：先 `helm lint` + 小步 upgrade，
不要在明知组件会崩时直接全量 `--wait`。

## 回滚手册

```bash
# ① 发布级回滚（首选）：回到 Day 20 末态（rev 10 = Day 20 内容的最后一次回滚点）
helm rollback bookstore 10 -n bookstore
#    效果：HTTPRoute 恢复直连 order/admin、认证栈资源删除、网络策略回到 11NP+2CNP
#    PVC（postgres-kratos/keto）因 resource-policy: keep 幸存

# ② 只摘认证（不回滚路由——注意：路由仍指向 oathkeeper:4456，摘了入口就断，仅作应急）
helm upgrade bookstore charts/bookstore -n bookstore \
  --set kratos.enabled=false --set keto.enabled=false --set webhook.enabled=false
#    （oathkeeper.enabled 保留才不断流；authorsizer 会因 keto 不可达而 5xx——不推荐）

# ③ 只关网络策略（调试用，勿久留）
helm upgrade bookstore charts/bookstore -n bookstore --set networkPolicies.enabled=false
#    ⚠️ 02/04 篇多次强调：default-deny 与 allow-* 同生共死，单关=白名单失效

# ④ compose 存档回滚：本日未改 compose.yml 与 configs/，无需回滚
```

## Compose 侧

本日**不动** `compose.yml` 与 `configs/`（存档含同款病灶：RSA/HMAC 不匹配、
keto migrate 缺 `-y`、keto_engine_acp_ory 遗留 API、Kratos v26 端点）——复测时按本篇
坑 2/5/7 + 02 决策 4 一并修，挂账如实记录在 04 篇。
