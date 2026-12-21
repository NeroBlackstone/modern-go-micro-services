# Day 27 · 概念：服务身份下移——从"自证"到"信道证明"

Day 26 拆的是热路径（判决缓存），Day 27 拆的是信任链里最名不副实的一环：
**服务间 JWT**——先删 `iss/sub/aud` 服务自证，再删 HMAC 签名与共享密钥，
整包从 `serviceauth` 退役为 `userctx`（明文 metadata 透传）。结论先行：
服务身份改由传输层（ztunnel mTLS，Day 22 已装机制）承接，应用层只留
mTLS 说不了的东西——**替哪个用户办事**，且降级为裸 metadata：
`x-caller-user` / `x-caller-email`。

## 一、共享密钥自证的真相

Day 13 引入的服务间 JWT 是这么工作的：order-service 签一个
`iss=order-service, aud=book-service` 的 JWT，book-service 验签 + 对
`aud==自己`。看着像身份证明，拆开看：

| 字段 | 声称 | 实际 |
|---|---|---|
| `iss`/`sub`=服务名 | "我是 order-service" | **自我声明**——`SERVICE_AUTH_SECRET` 两服务同一把值（values 同一行），持钥者想签什么名字都行 |
| `aud`=目标名 | "这票是发给 book 的" | 同样是签发方自己写的——防的是**打错目标**，不是冒充 |
| 验签 | "签名合法" | 只证明"有持钥者签发"，一把钥匙全员有 ≈ 谁都能签 |

**从来的真正承重是 NetworkPolicy podSelector**（只有 order-service 的 pod
能连 book:9092）——应用层这层"自证"实际是荣誉制度。对照 TLS 证书：
身份由 CA 私钥签发，伪造需要 CA 密钥——这才是"证明"，不是"声称"。

## 二、传输层早有身份：ztunnel mTLS（Day 22 机制，本日扶正）

- Cilium ztunnel（Day 22 安装，`enable-ztunnel: "true"`），命名空间级注册
  （官方唯一粒度）：`kubectl label ns bookstore io.cilium/mtls-enabled=true`；
- 注册后 pod 间流量走 HBONE mTLS 信道，ztunnel access 日志**按 workload
  记录**（实测：`dst.workload="book-service-..." direction="inbound"` 对
  :9092 的连接）；
- Day 22 起它一直挂着但只是"可选增强"（测试 4c 仅 warn）；**Day 27 把它
  扶正为信任前提**——自证与 HMAC 都拆了，这层不接上就是身份层真空。

Day 26 红线里挂账的"跨集群 mTLS（C 方案）"，本日以**既有 ztunnel** 落地
同集群服务间段，零新组件、零实验性 API；corp↔shop 跨集群段（session-cache
回源等）不经 ztunnel，仍是未尽项。

## 三、拆什么留什么（两步走完的终态）

| | 改前（Day 13 版 ServiceClaims + HMAC） | 改后（Day 27 终态，`userctx`） |
|---|---|---|
| `iss`/`sub` 服务名 | ✅ 自我声明 | ❌ **删**（ztunnel 证书承担） |
| `aud` 目标名 | ✅ 防打错目标 | ❌ **删**（打错目标 = NP/连接层就到不了） |
| `caller_user`/`caller_email` | ✅ JWT claims | ✅ **留**——"替哪个用户办事"是应用层语义，mTLS 证书说不了；载体从 JWT 降为明文 metadata `x-caller-user`/`x-caller-email` |
| HMAC 签名 + `iat`/`exp` | ✅ | ❌ **删**（第二步）——见下 |
| 配置 `service_name`/`target_service`/`shared_secret`/`ttl` + env + Vault 键 | ✅ | ❌ **全删**（values、镜像内 YAML、configenv、compose、`vault-init.sh` 链路收缩） |
| 服务端"缺头即 401"判决 | ✅ | ❌ **删**——头缺失 = 无用户上下文，照常放行（永不拒绝） |

**为什么连 HMAC 也拆**（第二步的方向判断）：

- **共享密钥模式下 HMAC 防不了任何"内部"威胁**：`SERVICE_AUTH_SECRET`
  两服务同一把值（values 同一行），持钥者想伪造谁的上下文都行——
  和 01 篇第一张表里"服务自证"是同一个病根，签名只是把"自称"换成了
  "持钥者的自称"；
- **信道完整性已有人管**：ztunnel mTLS 保证两点间没第三方能改包；
- **留下的唯一价值是边界兜底**（mesh 外注入），但为此养一整条密钥
  供应链（values ×2 + Secret 模板 + configenv + compose + Vault 键 +
  4g 断言）不划算——收益/成本不成比例。

代价要记明：`mtls-off` 摘标签后，用户上下文是**真·裸奔**（信道明文 +
metadata 明文），残余风险从"退化为 NP 白名单"进一步变成"NP 白名单 +
上下文可被链路上任何一跳改写"——这是决策 2 接受的交换（02 篇）。

## 四、信任链：改前 vs 改后

```
改前：NP（谁能连）＋ JWT 自证（声称是谁——人人可冒名）＋ aud（没打错）
改后：NP（谁能连）＋ ztunnel mTLS（连上的是谁——CA 签的）＋ 明文 metadata（替谁办事）
```

**举证责任上移**：应用层不再"自报家门"，身份由信道出示；应用层只保留
网络层无法表达的载荷（用户上下文）。这与经典分层一致——正如浏览器不
在每个请求里"声称"自己的 TCP 身份，TLS 握手替它说。

## 五、为什么这不算"引入 mTLS"

选型口径（规避实验性能力、推标准等价实现）逐条对：

- ztunnel 是 **Day 22 已装**的标准 Cilium 能力，本日只做"注册 + 拆冗余"；
- 注册是命名空间 label（标准 K8s 对象），`register_mtls_namespaces` 幂等；
- 没有新组件、没有新 CRD、没有应用侧证书管理——证书是 ztunnel CA 四件套
  （Day 22 口径，重建集群才轮换）。
