# Day 27 · 架构：gRPC 信任链改前/改后与四层分工

## 一、一次 order→book 调用的改前/改后

```
改前（Day 13–26）：
order 拦截器
  │ 签 JWT {iss:order-service, aud:book-service, caller_user, exp}
  ▼  明文 gRPC（无传输层身份）
book 拦截器：验 HMAC 签名 → aud==book-service? → 注入 caller_user
  └── 身份结论："持共享密钥者声称自己是 order"（荣誉制度）

改后（Day 27）：
order 拦截器
  │ 塞明文 metadata {x-caller-user, x-caller-email}   ← 只剩用户上下文
  ▼  ztunnel HBONE mTLS 信道（证书身份 order-service pod → book-service pod）
book 拦截器：读 metadata → 注入 ctx（缺失也放行，不判决）
  └── 身份结论：信道证书 = 传输层证明；metadata = 替该用户办事的载荷
```

实测证据（ztunnel access 日志）：
`dst.addr=10.42.0.225:9092 dst.workload="book-service-..." direction="inbound"`
——order→book 的 gRPC 连接被 ztunnel 按 workload 记录，信道层身份在线。

## 二、四层分工（改后完整版）

| 层 | 回答的问题 | 判决者 | 失败形态 |
|---|---|---|---|
| L3/L4 NetworkPolicy | **谁允许连**（podSelector 白名单） | Cilium NP | 静默丢包 / L7 403 |
| 传输层 | **连上的是谁**（证书，CA 签发不可自造） | ztunnel mTLS | 握手失败；access 日志按 workload 可观测 |
| 用户上下文 | **替哪个用户办事** | 无判决——`userctx` 明文透传（`x-caller-user`/`x-caller-email`），完整性由信道承担 | 无（头缺失 = 无上下文，照常放行） |
| 入口认证（既有） | **终端用户是谁** | Oathkeeper → session-cache → Kratos | HTTP 401 |

**诚实的残余**：ztunnel 终结 TLS，应用层读不到对端证书——book-service
**不再知道"谁在调我"**（改前它至少能看 aud，虽然那是自称）。信任改为：
"能连到 9092 的只有 order-service 的 pod（NP）+ 信道已双向认证（ztunnel）"
；应用层不做 per-调用方授权（本来也没做，规则判决在入口层）。
`mtls-off` 摘标签后第 2 行退化为空，身份只剩第 1 行 NP——01 篇残余风险的具象。

## 三、载体结构对比

```json
// 改前 Day 13 ServiceClaims（4 个身份相关字段里 3 个是自称，外加 HMAC 签名）
{"iss":"order-service","sub":"order-service","aud":"book-service",
 "caller_user":"<kratos-uuid>","caller_email":"...","iat":...,"exp":...}
// + HS256(SERVICE_AUTH_SECRET)

// 改后 Day 27：不是 JSON，是两条明文 gRPC metadata 头
x-caller-user: <kratos-uuid>
x-caller-email: ...
// 无签名、无有效期——每请求新发，exp 本来就无意义
```

用户上下文的**源头不变**：Oathkeeper `id_token` JWT → order `JWTAuth()`
中间件解出 → context → metadata 逐跳透传——Day 13 的注入链原样保留，
只是最后一棒从"签 JWT"变成"设头"。

## 四、测试设计（4g，三条断言）

| # | 断言 | 证明什么 |
|---|---|---|
| ① | 两集群 ns `io.cilium/mtls-enabled=true` + ztunnel DS 就绪（**error 级**，4c 的 warn 在此升级） | 信任前提成立——未注册 = 拆了自证又没接传输层 |
| ② | order/book pod env **无任何 `SERVICE_AUTH_*`**（服务名与 HMAC 密钥都删干净） | 拆迁落地的直接判据（配置收缩了，密钥供应链整体消失） |
| ③ | 注册拿会话 → `POST /api/v1/orders` → **200** | CreateOrder 内部走 **GetBooks + DeductStock 两次 gRPC**，用户上下文各透传一次；且 POST 才能覆盖"非 GET 方法判决"（坑 1 的回归防线） |

books 表仓库无 seed（空表），4g 内置幂等夹具
`INSERT ... ON CONFLICT (id) DO NOTHING`——让③走完 200 而非停在业务 400。

**为什么 POST 是关键回归点**：4f 全是 GET，抓不出"判决缓存只收 GET"的
方法限制暗伤（03 篇坑 1）——4g③ 是全测试集里**第一个认证 POST**。

## 五、十个决策

1. **拆自证的前提顺序**：先确认传输层身份已在线（ztunnel 实测日志）再拆
   ——反过来是裸奔；
2. **放弃 HMAC 改裸 metadata**（第二步，方向反转）：共享密钥 HMAC 对
   内部威胁防护≈0（一把钥匙全员有，与"服务自证"同病根），信道完整性
   由 ztunnel 承担——留它只值一个"边界兜底"，却要养整条密钥供应链
   （values×2 + Secret + configenv + compose + Vault 键 + 4g 断言）。
   接受的代价：`mtls-off` 后上下文明文（01 篇第三节的交换）；
3. **deploy 自动注册（Step 6c）**：Day 27 后注册是前提，`deploy → test`
   文档流必须自洽；`mtls-on` 保留为 mtls-off 后的手动恢复命令，逻辑共用
   `register_mtls_namespaces`；
4. **Day 22 的"ztunnel 干扰 L4 NP"警告实测未兑现**：注册后 4/4b/4d 全部
   反向断言照常全绿（Cilium 1.20.5 + 当前断言集）——保留警告注释但记录
   实测口径，不删测试不降级；
5. **`CallerServiceKey` 整体删除**：全仓零消费方（grep 实证），服务身份
   拆除后无处安放也无需安放；
6. **HTTP 层 JWT（Oathkeeper id_token）不动**：那是**用户**身份不是服务
   身份，HS256/验签链原样；
7. **books 夹具进测试不进代码**：seed 系统是另一个话题（还顺带暴露
   k8s-load 的 400 盲区，03 篇记录），本日不扩范围；
8. **不改 NP 清单**：ztunnel 注册不新增任何 NetworkPolicy 对象（25 条
   断言基线不动）；
9. **配置整链收缩**：values + 镜像内 `configs/*.yaml` + configenv +
   compose + Vault `service-auth` 键全删（order/book 各减 2 个注入点：
   `SERVICE_AUTH_SECRET` + `SERVICE_AUTH_SERVICE_NAME`，docs/day16 的
   历史账由注释承继）；包本身 `serviceauth` → `userctx` 更名——
   名不副实的包名和名不副实的签名一起拆；
10. **mtls-off 语义更新**：回滚 = 信道退回明文 + 身份只剩 NP，但拆除
    不回滚（代码是单向简化）——回滚恢复的是传输层，不是自证；且此时
    用户上下文 metadata 也无签名可守（明文化的既定代价）。

## 六、范围红线

- **不碰 corp 侧**：kratos/hydra/网关/注册钩子零改动；
- **不碰判决分工**：入口认证（Day 25/26 链）与授权（Keto 本地）原样；
- **不引入新组件/实验性 API**：ztunnel 是 Day 22 存量，注册是 label；
- **不做证书轮换自动化**：ztunnel CA 四件套沿用 Day 22 口径；
- **跨集群段不做**：session-cache→corp 回源等跨集群路径不经 ztunnel，
  留给真正的"跨集群 mTLS"未尽项；
- **测试不弱化**：4c/4/4b/4d 全保留，4g 是新增不是替代。
