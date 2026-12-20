# Day 26 · 实现：逐文件改动、坑与测试记录

## 一、改动清单

| 文件 | 改动 |
|---|---|
| `cmd/session-cache/main.go` | **新增**：判决缓存本体（~270 行，头注释含三条语义边界） |
| `Dockerfile` | builder 加 `session-cache-server` 编译行；新增 `session-cache` 运行层（照 mock-idp 模式） |
| `charts/bookstore/templates/auth/session-cache.yaml` | **新增**：Deployment + Service（probes /health、checksum 注解） |
| `charts/bookstore/values.yaml` | 新增 `sessionCache` 段（image=本地构建 Never、`UPSTREAM`/`TTL_SECONDS=30`/`MAX_ENTRIES`） |
| `charts/bookstore/files/auth/oathkeeper/oathkeeper.yml` | `cookie_session`/`bearer_token` 的 `check_session_url` → `session-cache:8080/check`；头注释新增差异条目 5 |
| `configs/oathkeeper/oathkeeper.yml` | **保持直连 whoami**（Compose 分叉），头注释声明分叉理由 |
| `charts/bookstore/templates/network/allow-mesh.yaml` | 头注释矩阵 +1 行；新增 `allow-oathkeeper-to-session-cache`（入站仅 oathkeeper:8080） |
| `charts/bookstore/templates/network/allow-egress.yaml` | 头注释矩阵改写；`allow-dns-egress` label 集表 +session-cache；oathkeeper egress +session-cache:8080、edgeCIDR 注释收窄为 JWKS；新增 `allow-session-cache-egress` |
| `scripts/k8s-deploy.sh` | 构建/导入 `bookstore-session-cache`；helm 后显式 rollout restart；Step 6 等待 +session-cache；NP 断言 23→25；**新增 4f 测试段**（四条断言） |
| `charts/iam/files/auth/kratos/kratos.yml` + `configs/kratos/kratos.yml` | **测试炸出的暗伤修复**（坑 7）：补 `secrets.cookie` 静态密钥，两份逐字节同源 |
| `docs/day26/` | 本三篇 |

**没动的**：rules.json（认证器顺序不变）、jwt 认证器、corp 侧其余全部、
keto/webhook/门户、gateway HTTPRoute、CoreDNS 注入、edge。

## 二、关键实现点

**判决入口 `/check`**：三种凭据（`ory_kratos_session` cookie → `Authorization`
→ `X-Session-Token`）任一命中即缓存 key；三者皆无 = 匿名 → 直接转发、
不查不存。命中返回 `200 + 缓存体`，未命中抢 singleflight leader 回源，
**200 才写缓存**，非 200 原样透传（oathkeeper 视非 200 为认证失败）。

**回源**：只透传三个判决相关头，`Timeout 3s`，响应体 1MB 上限。
传输错误 → 502（同样是"认证失败"语义，不兜底）。

**计数**：`hits / misses / upstream_calls` 三个 atomic 计数暴露在 `/stats`
——`upstream_calls` 就是"热路径代价"的直接度量，4f 的全部断言围着它转。

## 三、坑（按踩的顺序）

1. **curl 不给 localhost 发域 cookie**：测试里用 `-H "Host: order..."` +
   `http://localhost/...` 的老写法**存不下** `Domain=corp.local` 的 session
   cookie（curl 按 URL 主机做域匹配，Host 头骗不了它）——4f 的注册和 burst
   必须用 `--resolve auth/order.域名:80:127.0.0.1` + 真域名 URL（1d 同款）。
   这也顺带解释了为什么 Day 25 测试里 cookie 通道的业务 API 断言一直缺位
   （⑨b 用的是 Bearer）——本日补上了。
2. **kratos 终止宽限期竞态**：韧性断言"缩 0 后 TTL 内仍 200"，若以 pod
   删除为判据，30s 宽限期内 kratos 还活着，200 什么也证明不了；等 pod
   真没了再打，预热条目又可能已过 TTL。**解法：隔离变量换成
   `upstream_calls` 增量**——200 且回源零增量 = 判决来自缓存，与 pod
   状态无关；TTL 等待从预热时刻起算（`TTL+5-elapsed`），确定性。
3. **/stats 给谁看**：入站 NP 只开给 oathkeeper（判决入口唯一来源），
   测试读数就 exec 进 oathkeeper pod 借道——不为测试开第二个入口。
   `allow-dns-egress` 是**写死的 label 集表**，新组件漏加 = 解析不了
   `auth.corp.local`，回源"看起来 NP 挂了"其实是 DNS 被拒（渲染时
   `grep session-cache` 查过）。
4. **oathkeeper 不能撤 edgeCIDR**：jwt 认证器的 JWKS 后台拉取
   （`auth.corp.local/.well-known/jwks.json`）仍走跨集群——"热路径挪走"
   不等于"oathkeeper 不出集群"。4e 的 oathkeeper→whoami 直测也因此保留，
   语义注释收窄为"JWKS + 连通性"。
5. **yaml range 变量名**：模板里 `range $name, $_` 取值用了 `$value` →
   渲染空 env，`helm lint` 不报（语法合法）——渲染体检要看资源内容，
   不能只看退出码。
6. **NP 空规则集的方向语义**：`policyTypes: [Egress]` + 无 egress 段 =
   **全拒**（不是全放）——edgeCIDR 未注入时宁可回源失败也不开口子；
   反过来若误写成"空 = 放行"就是白洞（写模板时对着 K8s 语义核了一遍）。
7. **kratos 没配 `secrets.cookie`（Day 21 暗伤，4f 韧性测试炸出）**：
   Kratos 启动时发现没有 cookie 加密密钥就**随机生成一个**——每个 pod
   只认自己签发的 session cookie，**任何重启/滚动 = 全公司登出**。
   症状极具迷惑性：DB 里会话行 `active=t`、未过期、token 都在，whoami
   照样 401（cookie 是 428 字节的加密块，解密密钥换了就解不开）；
   且"注册→用→重启→401"在重启前一切正常，单跑登录流程永远测不出来。
   修复：两份 kratos.yml 补静态 `secrets.cookie`（逐字节同源义务不变）。
   教训与本日主题同构：**判决链上每一环的"状态"都要问一句能不能跨重启**。
8. **pod ready ≠ 网关路由收敛**：kratos 新 pod 探针通过后，corp 网关
   （pod IP 变了）还要几秒才认新后端——窗口内 whoami 503，oathkeeper
   把它呈现为 401。4f 恢复断言先轮询直打 whoami 到 200 再下断言，
   把传播窗口从"缓存语义"里剥掉——否则测的是网关收敛速度。
   （坑 7 的 401 和坑 8 的 503 症状几乎一样，靠"直打 kratos 跳过网关"
   才分开：直打仍 401 = 密钥问题；直打 503 → 稍后自愈 = 收敛问题。）

## 四、测试记录（2026-12-20，`deploy` + `test` 全量，exit 0）

```
=== 4f. 会话判决缓存冒烟 (Day 26: session-cache · 方案 A) ===
① session-cache → whoami 回源通路 ✓
② 注册拿会话 → 200 ✓
④⑤ burst×10 → 回源 1 次、命中 9 次 ✓（TTL 窗口内判决缓存生效）
⑥ kratos 宕机 → TTL 内缓存独立放行 / TTL 耗尽 401 / 恢复 200 ✓（可用性解耦有界）
```

- 全套测试 0→5 共 14 节全绿（含 Day 25 的 4e 跨集群两正两反、
  Day 26 上半场的 ⑨b 桌面通道 / 1f CLI 通道），0 ERROR；
- NP 断言：shop 25（23→25 抬了下界）、corp 13 不变；
- 首跑（修复前）4f ⑥ 的"恢复后 401"正是坑 7 的现场——修复 + 收敛
  轮询（坑 8）后复跑通过。两轮对照本身就是坑 7/8 的复现步骤：

```bash
# 坑 7 复现：注册会话 → scale deploy/kratos 0 → 1 → whoami 401
# （DB 行 active=t、未过期，仍 401——解密密钥换了）
# 坑 8 复现：whoami 在新 pod ready 后数秒内 503，随后自愈
```
