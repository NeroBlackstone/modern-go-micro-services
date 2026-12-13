# Day 22 - 实现：chart 三文件改动 + deploy 脚本四段增量

## 一、chart 改动（`charts/bookstore`）

### 1. 新增 `templates/network/l7-authorization.yaml`（本日主角）

三条 CiliumNetworkPolicy，全部在 `networkPolicies.enabled` 开关下：

```yaml
# 段2a: l7-oathkeeper-to-order —— endpointSelector=order-service, from=oathkeeper, :8080
#   rules.http: GET/POST/PUT/DELETE /api/v1/orders.* + GET /api/v1/reviews.* +
#               POST /api/v1/reviews$ + GET /health$
# 段2b: l7-oathkeeper-to-admin  —— :8084, rules.http: PUT /api/v1/admin/orders.* + GET /health$
# 段3:  l7-order-to-book-grpc    —— :9092, rules.http: POST /bookstore.book.v1.BookService/
#                                    {GetBook,GetBooks,DeductStock,RestoreStock}
```

写法规则（都能在官方 L7 文档找到依据）：

- `path` 是**扩展 POSIX 正则**，官方示例混用裸路径与 `$` 锚——这里统一写成
  **两种语义下都成立**的形式：`/health$`（防误伤 `/xxx/health`）、
  `/api/v1/orders.*`（裸前缀 + `.*` 全覆盖子路径）
- gRPC 的 `:path` 就是 `/包名.服务名/方法名`（HTTP POST 映射），plaintext h2c
  可被 cilium-envoy 解析——官方 Securing gRPC 页同款写法
- 方法与路径是**与**关系，条目之间是**或**关系；任一命中即放行

### 2. 修改 `templates/network/allow-gateway.yaml`（段1 原地升级）

`allow-gateway-to-oathkeeper` CNP 的 `toPorts` 里内嵌 `rules.http`——
路径集合 = `rules.json` 六条规则 match 的并集（health/orders 四方法/
reviews 读写/admin PUT）。`fromEntities: [ingress]` 不动（Day 18 定案）。

> 预检 OPTIONS 在网关 CORS filter 短路（Day 17 设计），不会打到这段 L7。

### 3. 修改 `templates/network/allow-mesh.yaml`（两处搬家）

- **删除** `allow-oathkeeper-to-apps`（L4-only，8080+8084）——留着它，
  段2a/2b 形同虚设（02 篇"叠加语义的坑"）
- **收窄** `allow-order-to-book`：9092 挪进段3 CNP，NP 只留 9093
- 文件头矩阵注释同步更新（标注"Day 22 起走 L7"）

渲染终态：**18 条标准 NP + 4 条 CNP**（Day 21 是 19+1）。

## 二、脚本改动（`scripts/k8s-deploy.sh`）

### 1. 新增函数 `ensure_ztunnel_secrets()`

官方 "Generating secrets for authentication" 的 openssl 脚本照抄：

- bootstrap 密钥对（CA:FALSE + serverAuth/clientAuth + SAN localhost）——
  保护 ztunnel ↔ Cilium xDS/证书服务的连接
- CA 密钥对（CA:TRUE critical）——ztunnel 按需签发临时工作负载证书的信任根
- 幂等：`kubectl get secret cilium-ztunnel-secrets` 已存在即跳过
- **密钥不进 git**：mktemp 生成 → 建 Secret → 目录即删；集群 Secret 是唯一
  副本，删集群重建时重新生成（无状态迁移负担）

### 2. Step 3 的 cilium helm 增量

```bash
ensure_ztunnel_secrets          # 前置：官方要求 Secret 先于开关存在
--set encryption.enabled=true \
--set encryption.type=ztunnel \
```

其余 `--set` 原样（kubeProxyReplacement/gatewayAPI/hubble/prometheus…）。

### 3. 新增子命令 `mtls-on` / `mtls-off`

```bash
mtls-on:   检查 release + enable-ztunnel + 确保 Secret → kubectl label ns bookstore io.cilium/mtls-enabled=true
mtls-off:  摘标签（reconciler 清理 Pod 内 iptables 规则，分钟级回滚）
```

**注册故意不进 deploy 默认路径**：官方 Limitations 与实测的差异没结论之前，
让"开开关"和"注册"是两个独立动作——deploy 后集群处于"已启用、未注册"
的零影响态，注册与否由 `mtls-on` 显式决定（本日实测流程即此顺序）。

### 4. `test)` 段三处增量

| 段 | 内容 | 断言 |
|---|---|---|
| 4 | **反向冒烟升级为真打**：`kratos → order:8080` wget | 必须失败（L3 矩阵实测；Day 18 只数数量不真打） |
| 4b | **L7 双段冒烟**：网关垃圾路径 + oathkeeper 直打垃圾路径 | 两边都必须 **403**（404 都算失败——404 说明漏过了 Cilium 打到应用） |
| 4c | **ztunnel 状态**：enable-ztunnel + ds 就绪 + 注册与否 | 启用后 DS 必须就绪；未注册只 warn 不 error |

CNP 计数断言 `≥1` → `≥4`（gateway + 段2a + 段2b + gRPC）。

## 三、坑记录（实测踩过的）

### 坑 1：wget 收到 403 的退出码不是 8

`wget -q -O /dev/null <403 URL>` 退出码是 **1** 不是文档说的 8（busybox
wget 与 GNU wget 行为差异）。反向断言别写死退出码——用 `wget -S` 抓
`HTTP/1.1 403` 文本（k8s-test 4b 段就是这么写的）。

### 坑 2：Hubble relay 服务端口是 80，不是 4245

文档示例/直觉都是 `hubble observe` 连 4245，但本集群 `svc/hubble-relay`
只暴露 **80/TCP**（4245 是集群内默认，Service 改过）。正确姿势：

```bash
kubectl -n kube-system port-forward svc/hubble-relay 4245:80 &
hubble observe --server 127.0.0.1:4245 ...
```

Hubble CLI 本机没装——从 [cilium/hubble releases](https://github.com/cilium/hubble/releases)
下 `hubble-linux-amd64.tar.gz`（v1.20.5 对齐集群版本），解压即用。

### 坑 3：`hubble observe` 的事件流会漏抓（毛刺）

同一命令多次跑，SYN/L7 事件时有时无（relay 流建立时机 + 事件缓冲）。
对策：**别把单次 observe 当断言**——k8s-test 的硬断言走 HTTP 状态码（403
本身就是 L7 判决的铁证），observe 只做展示；指标（坑 4）做趋势确认。

另：`--to-port 8080 --to-port 4456` 是 **AND 不是 OR**（同名 flag 叠加），
要分别抓就跑两次。

### 坑 4：403 在指标里长什么样

`hubble_http_responses_total{status="403"}`——注意**没有 namespace/path
标签**（默认 hubble.metrics 配置只带 method/status/reporter），它是全局
计数：`task k8s-test` 跑几次 4b 段，Prometheus 里就多几个 403 样本。
要按路径下钻得开 label 配置（挂账）。

### 坑 5：kubectl debug 抓包依赖镜像拉取

验证 HBONE 加密的官方姿势是 pod 内 `tcpdump port 15008`，但 netshoot/
busybox 都要从 Docker Hub 拉——本环境代理不稳（见宿主 docker 代理
失联的转运法记忆）。**替代证据链**（本日实际用的）：

1. ztunnel 访问日志带 `src.workload/dst.workload` 归因 = 流量确实在代理
2. 宿主 `/proc/net/tcp` 见 `127.0.0.1:15008 LISTEN` = ztunnel 在位
3. order pod `/proc/net/tcp` 见注册后新出现的 `10.42.0.175 → 自己:8080`
   ESTABLISHED = 投递连接源被改写（走了 ztunnel 折返，非直连）
4. 官方矩阵明示同节点 enrolled↔enrolled 加密

tcpdump 命令留档（镜像可拉时直接用）：

```bash
kubectl debug -n bookstore <pod> -it --image=nicolaka/netshoot -- \
  tcpdump -i any -n port 15008
# 同时另开终端打流量：kubectl exec deploy/oathkeeper -- wget http://order-service:8080/health
```

### 坑 6：helm upgrade 会重跑 hook Job

升级后 `keto-init` Job 重建（`keto-init-m7rrt` 接替 `5h62l`）——正常行为
（Day 19 机制），`kubectl get job` 看到 `Complete 1/1` 即可；若 `Failed`
才需要查日志（migrate 缺 `-y` 那个老坑，Day 21 坑 2）。

## 四、回滚手册（按需逐级）

```bash
# ① 只摘 mTLS 注册（秒级，L7/NP 不受影响）
bash scripts/k8s-deploy.sh mtls-off

# ② 关掉 ztunnel 开关（分钟级，cilium 滚动重启，短暂网络抖动）
helm upgrade cilium cilium/cilium --version 1.20.5 -n kube-system \
  --set encryption.enabled=false ...（其余值见 scripts/k8s-deploy.sh Step 3）
# 或直接回滚到上一版：helm history cilium -n kube-system → helm rollback cilium <rev>

# ③ 撤 L7（回 L4-only 白名单）
helm rollback bookstore -n bookstore     # 或 git revert 后 helm upgrade

# ④ 全拆：task k8s-delete
```

注册/摘注册不影响 helm release 历史（namespace 标签不归 Helm 管，
Day 19 决策 4：namespace 不进 chart）。

## 五、验证顺序（复现本日流程）

```bash
task k8s-lint                          # 渲染体检
helm upgrade --install bookstore ...   # 或 task k8s-deploy（含 L7 chart）
bash scripts/k8s-deploy.sh test        # 基线（含 4b L7 冒烟）——注册前
bash scripts/k8s-deploy.sh mtls-on     # 注册
bash scripts/k8s-deploy.sh test        # 对比——应与基线完全一致（本日实测一致）
```

下一步：完整测试矩阵、观测命令与遗留清单（04 篇）。
