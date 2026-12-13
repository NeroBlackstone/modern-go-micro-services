# Day 22 - 服务网格的两块拼图：L7 授权与传输层认证（ztunnel）

## 从 Day 21 的引子问题说起

Day 21 认证改道（网关 → Oathkeeper 反代）在路线图里给今天留了一道题：

> **"L7 策略现在要挂在哪一跳？网关→oathkeeper 与 oathkeeper→order 是两段独立流量。"**

要回答它，先得补齐两个概念缺口——它们正好是"标准服务网格"里你还没有的两层：

```
Day 18 收口的：  L3/L4 准入（NetworkPolicy 白名单——"谁能连哪个端口"）
今天要收口的：  L7 授权（"连上之后，允许什么方法/路径"）        ← 拼图一
               传输层认证（"对端工作负载到底是谁——密码学证明"）  ← 拼图二
```

## 一、为什么 L4 白名单不够：授权粒度问题

回看 Day 21 的流量矩阵，`allow-oathkeeper-to-apps` 这条 NP 表达的是：

```
oathkeeper ──8080──▶ order-service     ✅ 放行
```

它回答不了的问题：

| 请求 | L4 判决 | 合理的 L7 判决 |
|---|---|---|
| `POST /api/v1/orders`（Oathkeeper 规则转发） | ✅ | ✅ |
| `GET /health`（探针/冒烟） | ✅ | ✅ |
| `DELETE /whatever`（被攻陷的 oathkeeper 乱打） | ✅ **也放行** | ❌ 应拒 |
| `GET /api/v1/admin/secret` | ✅ **也放行** | ❌ 应拒 |

L4 策略的原子是"端口"，而 HTTP 的语义在**方法和路径**上。Cilium 的 L7 规则把
判决下沉到这一层：`rules.http` 内嵌在 `toPorts` 里，按 `method`（正则）+
`path`（扩展 POSIX 正则）+ `headers` 逐请求判决。

**L7 deny 与 L3/L4 deny 的语义差异**（官方文档原文）：

> "Unlike layer 3 and layer 4 policies, violation of layer 7 rules does not
> result in packet drops. Instead… an **HTTP 403 access denied** is sent back."

L4 拒绝是静默丢包（表现为超时，排障靠 Hubble）；L7 拒绝是应用层可读的
403（客户端立刻知道"被策略拒了"而不是"网络坏了"）——这也是它适合做
"授权演示"的原因。

## 二、服务间认证的三条路（本项目的选型史）

回答拼图二之前，回顾这个仓库已经走过的路：

### 路线 1：应用层 Shared Secret JWT（Day 13，现状）

`internal/serviceauth` 客户端拦截器签发 HMAC JWT → gRPC metadata → 服务端验签。

- ✅ 有服务身份、有用户传播、零基础设施依赖
- ❌ **不加密**（`insecure.NewCredentials()` 明文跑）；密钥手工分发（values 明文，Vault 挂账）；只有 order→book 这一条链有

### 路线 2：Cilium Mutual Authentication（SPIRE 版）——已死亡，只作对照

你可能在官网捞到过这页（Beta 横幅），但它的生命周期已经结束：

| 时间 | 事件 |
|---|---|
| 2023 | CFP #22215 引入，Beta，带外握手证明身份 |
| 2026-02 (v1.19) | 社区反馈"握手不加密也好意思叫 mTLS" → **默认关闭** |
| 2026-07 | [Issue #47132](https://github.com/cilium/cilium/issues/47132)：maintainer 宣布弃用，推荐 ztunnel 接班 |
| 2026-09 | [PR #48647](https://github.com/cilium/cilium/pull/48647)：main 分支物理删除（-9091 行） |
| 1.20 | 最后一版（deprecated，升级指南明示）；1.21 彻底移除 |

它的设计缺陷写在自己的 roadmap 里：**加密要另开 WireGuard/IPsec**（"Use auth
secret for network encryption: TODO"）、渗透测试 TODO、安全模型文档 TODO。
选型教训：**Beta 且无人维护的安全特性，等它等来的只会是删除**。

### 路线 3：ztunnel 透明 mTLS（今天的落地项，Beta 但现役）

ztunnel 不是 Cilium 自研——它是 **Istio ambient mesh 的每节点 L4 代理**，
Cilium 把它借来当"encryption infrastructure"（官方 flag 描述原话）：

```
ztunnel = Istio ambient 的 L4 mTLS 组件
        ↘ Cilium 用法：encryption.type=ztunnel，命名空间级注册
          认证 + 加密一体（补上 Mutual Auth 死后留下的空洞）
```

在 Cilium service mesh 版图里的位置（只有它是 Beta）：

| 能力 | 数据面 | 状态 |
|---|---|---|
| Gateway API 入口 / L7 策略 / Hubble | eBPF + 常驻 cilium-envoy | 稳定 |
| **ztunnel mTLS（认证+加密）** | **每节点 ztunnel 代理** | **Beta ← 今天** |
| Mutual Authentication（SPIRE） | 带外握手 | **1.20 弃用 / 1.21 已删** |

## 三、四层模型对照（本仓库的进度条）

| 层 | 标准实践 | Day 22 之前 | Day 22 之后 |
|---|---|---|---|
| L3/L4 准入 | default-deny + 依赖矩阵 | ✅ 19 NP + 1 CNP | ✅ 18 NP + 4 CNP |
| 传输层认证+加密 | mesh mTLS / SPIFFE | ❌（应用层 JWT 半套） | ✅ ztunnel（Beta，单节点实测） |
| L7 授权 | AuthorizationPolicy / CNP `rules.http` | ❌ 空白 | ✅ 三段规则（两段 HTTP + 一段 gRPC） |
| 用户身份传播 | 网关签 JWT，下游验签 | ✅ Day 13/21 | ✅ 不变 |

## 四、ztunnel 一分钟原理

```
注册前：  pod ──── 原始五元组 ────▶ pod          （eBPF 直通，策略照常判）
注册后：  pod ─iptables重定向─▶ 本机 ztunnel ─HBONE mTLS(:15008)─▶ 对端 ztunnel ─▶ pod
                                    │
                                    ├─ 双方都注册才加密（官方加密矩阵）
                                    ├─ 同节点也加密（WireGuard 做不到这点）
                                    └─ hostNetwork/节点流量不注册、不加密、照常通
```

- **注册粒度只有命名空间**：`kubectl label ns bookstore io.cilium/mtls-enabled=true`，摘标签即回滚
- **UDP 不重定向**：DNS（CoreDNS UDP 53）天然不受影响
- **内置 CA（`ztunnel-ca-type: internal`）官方标注 testing only**——教学集群适用，生产要接 SPIRE（1.21 起 helm values 已迁到 `encryption.ztunnel.spire.*`）

## 五、Day 22 要回答的三个问题

1. **L7 挂哪一跳？**（Day 21 引子）→ 架构篇：两段都挂，外加 order→book 的 gRPC 方法级白名单
2. **ztunnel 注册后，Day 18/19 的 NP 矩阵和今天的 L7 还守得住吗？**（官方 Limitations 警告"L4 策略会失效"）→ 实测篇给出了与文档不一致的结论，如实记录
3. **怎么观察 L7 判决？** → Day 20 的 `hubble:9965` 指标 + Hubble observe，观测闭环今天兑现

下一步：两段 L7 的具体设计与"叠加语义"的坑（02 篇）。
