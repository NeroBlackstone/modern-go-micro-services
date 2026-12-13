# Day 21 - 测试与验证指南

## 前置条件

```bash
# 路径 A：全新或存量集群，一步到位（脚本幂等）
bash scripts/k8s-deploy.sh deploy
#   = 集群检查 → CRDs → Cilium → 构镜像(book/order/admin/webhook + Ory 导入)
#     → lint → helm upgrade --wait → 等认证栈 Ready

# 路径 B：镜像/集群已就绪，只走升级（本日实测路径）
helm upgrade --install bookstore charts/bookstore -n bookstore \
  --force-conflicts --wait --timeout 3m
```

渲染体检（不碰集群）：

```bash
task k8s-lint
# 实测：bookstore 渲染通过：85 个资源 / monitoring 渲染通过：25 个资源
```

## 验证检查清单

### 1. 部署与冒烟（`task k8s-test`，实测全绿）

| # | 检查 | 预期 | 实测 |
|---|---|---|---|
| 1 | `Host: order/admin.../health` 经网关 | 200 + JSON | ✅ 两者均 `{"status":"ok"}`（经 Oathkeeper noop 规则转发） |
| 1b | 无凭证 `GET /api/v1/orders` | **401** | ✅ 401（Oathkeeper 拒绝） |
| 1b | 公开 `GET /api/v1/reviews/book/1` | 200 | ✅ 200（noop 规则放行） |
| 2 | Pod 内直连 /health ×3 | 200 | ✅ |
| 3 | HPA 冒烟 | cpu 有读数 | ✅ `0%/70%` |
| 4 | 网络策略计数 | NP ≥15、CNP ≥1 | ✅ **19 NP + 1 CNP** |
| 5 | 监控栈 5 组件 + Grafana 入口 + 指标/日志/链路 | 全过 | ✅（Day 20 断言原样复用） |

### 2. 认证链 E2E（本日核心，实测 7/7）

先拿会话（Kratos v26 端点注意见 03 篇坑 7）：

```bash
kubectl port-forward -n bookstore svc/kratos 14433:4433 &

# 注册：GET 取 flow → POST 提交（ui.action 端点，不带 /api 后缀！）
RFLOW=$(curl -s localhost:14433/self-service/registration/api -H "Accept: application/json" | \
  python3 -c 'import sys,json;print(json.load(sys.stdin)["id"])')
curl -s -X POST "localhost:14433/self-service/registration?flow=$RFLOW" \
  -H "Content-Type: application/json" \
  -d '{"method":"password","traits":{"email":"day21tester@example.com","username":"day21tester"},"password":"day21-password-123"}'

# 登录取 session_token
LFLOW=$(curl -s localhost:14433/self-service/login/api -H "Accept: application/json" | \
  python3 -c 'import sys,json;print(json.load(sys.stdin)["id"])')
TOKEN=$(curl -s -X POST "localhost:14433/self-service/login?flow=$LFLOW" \
  -H "Content-Type: application/json" \
  -d '{"method":"password","identifier":"day21tester@example.com","password":"day21-password-123"}' | \
  python3 -c 'import sys,json;print(json.load(sys.stdin)["session_token"])')
```

逐项验证（**API token 统一用 `Authorization: Bearer`**——v26 的 `ory_st_*` 不认 Cookie 形式，
真浏览器 cookie 才走 Cookie 通道，见 §5）：

| # | 场景 | 预期 | 实测 |
|---|---|---|---|
| 1 | 无凭证 `GET /api/v1/orders` | 401 | ✅ 401 |
| 2 | Bearer 会话 `GET /api/v1/orders` | **200 + 订单数据** | ✅ 200 |
| 3 | 公开 `GET /api/v1/reviews/book/1` | 200 | ✅ 200 |
| 4 | Bearer 会话 `PUT /api/v1/admin/orders/1/status`（非管理员） | **403**（Keto 拒绝） | ✅ 403 |
| 5 | `OPTIONS` 预检（带 Origin + Access-Control-Request-Method） | 200（CORS 短路，不经 Oathkeeper） | ✅ 200 |
| 6 | Bearer 会话 `POST /api/v1/reviews` | 200 | ✅ 200 |
| 7 | Bearer 会话 `POST /api/v1/orders` | 200 + 下单成功 | ✅ 200，`{"code":0,"data":{"id":2915,...,"status":"paid"}}` |

第 2 项一次打穿五跳：**网关转发 → 规则匹配（主机名通配）→ bearer_token 会话校验（Kratos whoami）
→ remote_json 授权（Keto viewers=通过）→ id_token 注入 HS256 JWT → order JWTAuth 验签**。
第 4 项验证授权拒绝路径（Keto managers=403 → remote_json → 客户端 403）。

### 3. 会话与授权数据面

```bash
# 关系元组已入库（keto-init hook Job，9 条）
kubectl get job -n bookstore            # keto-init   Complete 1/1
# webhook 把新注册用户写进 Group:users（坑排查时实测过 check API 返回 {"allowed":true}）
kubectl logs -n bookstore -l app=webhook --tail=5
```

### 4. 压测链路（`k8s-load.sh`，实测通过）

```bash
bash scripts/k8s-load.sh 5 8            # 短测；正式演示 30 60
# 实测输出：[INFO] 会话已获取（loadtester），开始压测 → 正常结束
# 单发验证 loadtester 会话 POST orders → 200（脚本吞错误，改动后务必单发核对一次）
```

### 5. 浏览器 cookie 流验证（`cookie_session` 销账，2026-12-13 实测通过）

> 坑 7 复测的补充：坏的不是"Cookie 通道"，而是"把 API token 塞进 Cookie"。
> `ory_st_*` 只认 Header；浏览器流 `Set-Cookie` 下发的 `ory_kratos_session=MTc5...` 只认 Cookie。

```bash
# 端口转发——注意 oathkeeper **proxy 是 4456**（本 chart 覆盖了默认值，4455 是 api 端口，
# 打错会拿到 HTML 404）：
kubectl port-forward -n bookstore svc/kratos 14433:4433 &
kubectl port-forward -n bookstore svc/oathkeeper 14456:4456 &

# 浏览器流登录拿真 cookie（CSRF 三件套缺一即 403 security_csrf_violation：
# ① -c/-b cookie jar ② 表单 csrf_token 字段 ③ Origin 头）：
rm -f jar.txt
FLOW=$(curl -s -c jar.txt -H "Accept: application/json" \
  http://localhost:14433/self-service/login/browser | python3 -c "import sys,json;print(json.load(sys.stdin)['id'])")
CSRF=$(curl -s -b jar.txt -c jar.txt -H "Accept: application/json" \
  "http://localhost:14433/self-service/login?flow=$FLOW" | python3 -c "
import sys,json; d=json.load(sys.stdin)
print([n['attributes']['value'] for n in d['ui']['nodes'] if n.get('attributes',{}).get('name')=='csrf_token'][0])")
curl -s -b jar.txt -c jar.txt -X POST "http://localhost:14433/self-service/login?flow=$FLOW" \
  -H "Content-Type: application/json" -H "Accept: application/json" -H "Origin: http://localhost:14433" \
  -d "{\"method\":\"password\",\"identifier\":\"day21tester@example.com\",\"password\":\"day21-password-123\",\"csrf_token\":\"$CSRF\"}" \
  -D login-headers.txt -o /dev/null
grep -i "set-cookie: ory_kratos_session" login-headers.txt      # 拿到 Set-Cookie 即成功

COOKIE=$(grep -i "^set-cookie: ory_kratos_session" login-headers.txt | sed 's/^[Ss]et-[Cc]ookie: //;s/;.*//')
# 四组对照（实测全符合）：
curl -s -o /dev/null -w "%{http_code}\n" -H "Cookie: $COOKIE" http://localhost:14433/sessions/whoami   # 200 真cookie
curl -s -o /dev/null -w "%{http_code}\n" -H "Cookie: ory_kratos_session=$TOKEN" http://localhost:14433/sessions/whoami  # 401 API token当cookie
curl -s -o /dev/null -w "%{http_code}\n" -H "Cookie: $COOKIE" "http://localhost:14456/api/v1/orders"   # 200 五跳全通
curl -s -o /dev/null -w "%{http_code}\n" -H "Authorization: Bearer $TOKEN" "http://localhost:14456/api/v1/orders"   # 200 对照
```

实测结论：真浏览器 cookie 走 `cookie_session` → Keto 授权 → id_token → 后端验签，
**完整五跳 200 + 订单数据**；`cookie_session` 验证器由此销账。遗留仅剩 UX 侧：
`ui_url` 指向的登录页无 UI 服务，"浏览器打开页面点登录"仍走不通（凭证机制本身已闭环）。

## 实验 1：摘掉 Oathkeeper，观察 fail-closed（认证组件的爆炸半径）

```bash
kubectl scale deploy oathkeeper -n bookstore --replicas=0
# 网关还在，但 backendRef 指向的服务没了：
curl -s -o /dev/null -w "%{http_code}\n" -H "Host: order.bookstore.local" \
  http://localhost/api/v1/orders          # 预期：503（Envoy 上游不可用）
curl -s -o /dev/null -w "%{http_code}\n" -H "Host: order.bookstore.local" \
  http://localhost/health                 # 预期：503——注意！/health 也断
# 恢复：
kubectl scale deploy oathkeeper -n bookstore --replicas=1
kubectl rollout status deploy/oathkeeper -n bookstore --timeout=60s
# 实测：恢复后仍短暂 503——Envoy 端点缓存回填约 8 秒，之后 200（不要误判成没恢复）
```

**结论**：方案 A 把 Oathkeeper 放进了数据路径，它宕机时**受保护和公开路由一起断**（503 而非
放行）——安全方向上是 fail-closed，可用性上是单点。这正是 02 篇决策 A 与 ExternalAuth
（旁路顾问模式，宕机只影响鉴权不影响已放行请求的转发路径）的取舍所在，实测把抽象取舍变成了具体数字。

## 实验 2：改 rules.json → checksum → 滚动（Day 19 机制在 files 类配置上复验）

```bash
# 把公开评论路由临时改成需要认证（改 charts/bookstore/files/auth/oathkeeper/rules.json：
# public-review-routes 的 authenticators noop → cookie_session/bearer_token，authorizer allow 不动）
helm upgrade bookstore charts/bookstore -n bookstore --wait
curl -s -o /dev/null -w "%{http_code}\n" -H "Host: order.bookstore.local" \
  http://localhost/api/v1/reviews/book/1    # 预期：从 200 变 401
# 改回 → 再 upgrade → 恢复 200
```

验证 `checksum/files` 注解链：files 类配置（不进 values）变更同样触发滚动——
`kubectl get pod -l app=oathkeeper` 看 AGE 与 RESTARTS。

## 实验 3：授权矩阵抽查（Keto 关系即策略）

```bash
# 用会话打 admin 路由 → 403（非管理员无 Order:managers）——清单第 4 项已含
# 想看"谁能干什么"，直接读元组：
kubectl exec -n bookstore deploy/keto -- \
  wget -qO- 'http://localhost:4466/relation-tuples?namespace=Order' 2>/dev/null
# 视图：Order:*#managers←Role:admin、Order:*#viewers←Group:users
# 新注册用户 → webhook 写入 Group:users → viewers 通过（04 清单 2/7 的前提）
```

## 排障手册

| 症状 | 查什么 |
|---|---|
| 带会话仍 401（`Access credentials are invalid`） | ① 凭证和通道配对了吗？API token（`ory_st_*`）只认 Bearer、真浏览器 cookie 才认 Cookie（坑 7 复测）② `kubectl logs -l app=oathkeeper` 看 authenticator 报错 ③ whoami 直测：`kubectl exec deploy/oathkeeper -- wget --header="Authorization: Bearer $TOKEN" http://kratos:4433/sessions/whoami` |
| 浏览器流登录 403 `security_csrf_violation` | CSRF 三件套缺一：cookie jar（`csrf_token_*`）+ 表单 `csrf_token` + `Origin` 头（§5） |
| 带会话 403 | 授权被 Keto 拒——查成员关系：注册用户是否过了 webhook（`kubectl logs -l app=webhook`）、元组是否在（实验 3） |
| 500 `expected status code 200 but got 404` | remote_json 的 remote 指错或 Keto 不可达（03 坑 5/6） |
| Oathkeeper CrashLoop 无日志 | `kubectl describe pod` 看 StartError——多半是挂载问题（坑 3）；有日志则看 `level=fatal`（坑 6 配置 schema） |
| webhook 起不来 `too many colons` | 坑 1：`WEBHOOK_PORT` 被 Service 注入污染 |
| keto 卡在 `[y/n]` | 坑 2：migrate 缺 `-y` |
| 注册/登录 405 | 坑 7：提交端点要用 `?flow=` 的 ui.action，不带 `/api` |
| upgrade 报 `another operation in progress` | 运维坑：上一次 `--wait` 超时卡住，`helm rollback bookstore <好版本>` 清状态 |
| `task k8s-test` NP/CNP 断言失败 | 计数基准已改为 NP ≥15 / CNP ≥1（03 篇网络策略明细） |

## 存量指南的命令变化（Day 16-20 文档引用注意）

- **伪造 JWT 直打网关**（day16-19 04 篇的 token 生成 + POST）→ 现在 **401**，过不了会话校验；
  换用本篇的 Bearer 会话流程，或 `bash scripts/k8s-load.sh`；
- **`Cookie: ory_kratos_session=<session_token>`**（day10 风格，API token 当 cookie）→ v26 下 401，
  换 Bearer；注意真浏览器 cookie（`Set-Cookie` 下发的 `MTc5...` 值）仍走 Cookie 通道（§5）；
- `/health`、公开评论、Grafana 入口等无认证路径命令**不变**。

## 下一步学习建议（路线图）

- **Day 22**：Cilium Service Mesh——L7 授权（CNP 的 fromToRules/HTTP 规则）。本日改道留下
  的新问题正好是它的引子：现在流量分两段（网关→oathkeeper、oathkeeper→order/admin），
  L7 策略挂哪段、怎么用 Day 20 Collector 代抓的 `hubble:9965` 指标观察两段 verdict；
- 自行扩展：ExternalAuth 毕业后的切换演练（02 篇决策 B 的升级路径：backendRef 改回 + 加
  filter，Oathkeeper 部署与 rules 全复用）；给 auth 栈接 metrics（4455/4431/4468 端点 +
  Collector scrape 或改推）；补登录页 UI 节点（`ui_url` 目前无实体，浏览器 UX 路径不通）；
  admin 身份引导（注册管理员 + 写 Role:admin 元组）补上授权正向用例。

> **Day 21 遗留（如实记录）**：
> ① Compose 存档带病未修（RSA/HMAC 不匹配、keto 缺 `-y`、keto_engine_acp_ory 遗留 API、
> Kratos v26 端点）——`configs/` 复测时按 03 篇坑 2/5/7 + 02 决策 4 一并修；
> ② ~~`cookie_session` 验证器未验证~~ **已销账**（2026-12-13 复测：真浏览器 cookie 五跳
> 全通，见 §5；坏的只是"API token 当 cookie"）——遗留改为：登录页 UI 节点缺失，
> 浏览器 UX 路径仍不通；
> ③ admin 授权正向用例缺失（roles.json 的 `charlie` 不是真实身份，非管理员 403 已测，
> 管理员 200 需要先做身份引导）；
> ④ 认证栈单副本、无 HPA/PDB（02 范围红线）；auth 组件 metrics 未进监控栈；
> ⑤ Vault 收 Secret 红线继续挂账（本日只做到 Secret 模板 + 单一派生源，values 仍明文）；
> ⑥ Oathkeeper 单点（实验 1 实测 503 范围）——ExternalAuth 毕业后可退回旁路模式；
> ⑦ 首次 deploy 因 `--wait` 超时卡过一次 pending-upgrade（03 运维坑），大改时建议
> 先 `helm upgrade --dry-run` 再全量。
