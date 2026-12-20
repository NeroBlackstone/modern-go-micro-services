# Day 25 · 实现：逐文件改动清单

## 一、charts/iam（新建，48 个渲染资源）

| 文件 | 来源 | 改动 |
|---|---|---|
| `Chart.yaml` | 新写 | name: iam, version 0.25.0 |
| `values.yaml` | 新写 | companyDomain / businessPortals / crossCluster.edgeCIDR / portal / pg×2 / kratos / hydra / hydraLoginConsent / mockIdp |
| `templates/_helpers.tpl` | 复制 | define 改名 `iam.labels`/`iam.checksums`，`part-of: iam` |
| `templates/auth/{kratos,hydra,hydra-login-consent,mock-idp}.yaml` | **git mv**（保历史） | 仅 labels 换 iam.* |
| `templates/database/{postgres-kratos,postgres-hydra}.yaml` | **git mv** | 同上 |
| `files/auth/{kratos,hydra}/*` | **git mv** | kratos.yml 内容改动见 §三 |
| `templates/gateway/gateway.yaml` | 新写 | iam-gateway（与 bookstore 网关同构） |
| `templates/gateway/httproutes.yaml` | 自 bookstore 拆出 | auth-route + idp-route，hostname 用 companyDomain |
| `templates/portal/portal.yaml` | 自三合一 portal 拆出 | 只剩 auth 页；**域名从 values 模板化**（Day 24 写死字符串退役） |
| `templates/network/`（5 个） | 自 bookstore 拆出重写 | 见 02 篇矩阵：gateway CNP×5、mesh×5、egress×4、debug×2、default-deny×2 |

## 二、charts/bookstore（修剪，89 个渲染资源）

- **删除**（迁走）：`templates/auth/{kratos,hydra,hydra-login-consent,mock-idp}.yaml`、
  `templates/database/{postgres-kratos,postgres-hydra}.yaml`、`files/auth/{kratos,hydra}/`
- **values.yaml**：`domain` → `companyDomain`+`businessDomain`；删 6 个迁走段；
  新增 `crossCluster.edgeCIDR`（空键 + 语义注释）
- **network/allow-mesh**：删 6 条身份面规则（oathkeeper→kratos、kratos→webhook、
  kratos→pg、桥×2、hydra→pg、mock-idp），剩 9 条纯业务
- **network/allow-egress**：DNS 名单删 3 个身份 Pod；oathkeeper 的 kratos
  podSelector 换成 `ipBlock edgeCIDR:80`；删 kratos/hydra/桥 三条 egress
- **network/allow-gateway**：删身份面 CNP×5，**新增 `allow-gateway-to-webhook`**
  （跨集群注册钩子的入口一跳）
- **network/allow-debug**：datastores/auth 名单剔除已迁 Pod（4433/4434 出局）
- **gateway/httproutes**：删 auth/idp 两路由；域名换 businessDomain；
  **新增 `internal-route`**（internal.bookstore.corp.local → webhook，
  PathPrefix `/webhooks` + Exact `/health`）
- **gateway/grafana-route**：域名换 businessDomain
- **portal/portal.yaml**：删 auth vhost/auth.html/挂载，剩 order/admin 两页，
  域名全部模板化
- **NOTES.txt**：域名两处

## 三、同源/配置文件

| 文件 | 改动 |
|---|---|
| `charts/iam/files/auth/kratos/kratos.yml` + `configs/kratos/kratos.yml` | 域名平移（auth/idp → corp 域、order/admin → bookstore.corp 域）、cookie `domain: corp.local`、**webhook url → internal.bookstore.corp.local**、头注释义务表 Day 25 版；`diff` 确认逐字节一致 |
| `charts/bookstore/files/auth/oathkeeper/oathkeeper.yml` + `configs/oathkeeper/oathkeeper.yml` | `check_session_url` → `http://auth.corp.local/sessions/whoami`（两份同改；两文件本就有注释级差异，非逐字节日） |
| `charts/monitoring/values.yaml` | grafana `rootUrl` → grafana.bookstore.corp.local |
| `cmd/mock-idp/main.go` | env 默认值 idp/auth.corp.local（运行时被 values 覆盖，默认值跟上） |
| `scripts/k8s-load.sh` | HOST_HEADER 一行 |
| `charts/bookstore/files/auth/oathkeeper/rules.json.README` | 示例域名 |

**不动的**：hydra.yml ×2（Compose 形态，K8s 走 env 覆盖）、clients.json
（redirect 是 localhost:8082）、identity.schema、keto 关系元组。

## 四、scripts/k8s-deploy.sh（重写，945 → ~1120 行）

**骨架**：

```bash
kc() { kubectl --context k3d-corp "$@"; }   # 身份面
ks() { kubectl --context k3d-shop "$@"; }   # 业务群
# 每个 kubectl/helm 调用显式选集群——杜绝"忘了切 context 打错地方"
```

**deploy 新流程**：

```
Step 1  create_cluster ×2（先查 k3d cluster list 再建，失败即中止）
        端口：corp 18080+12001 / shop 18081+12000（:80 归 edge）
Step 2  Gateway API CRDs ×2
Step 3  Cilium ×2（各自 NODE_IP、ztunnel 密钥各生成一份）
Step 4  镜像构建一次、两集群各导一份（导入幂等，漏导才是事故）
Step 5  helm：iam→corp（--set edgeCIDR=本网关/32）→ bookstore→monitoring→shop
Step 5b CoreDNS split-horizon ×2（先删同 zone 旧块再追加，防重复 zone）
Step 5c ensure_edge_firewall（ufw 两网段→:80，幂等）→ start_edge（生成
        nginx.conf：两 server_name 组 → 两 serverlb IP，--network host）
Step 6  就绪等待（两集群分列）+ gateway Programmed ×2
Step 6b hydra client 导入（kc port-forward，逻辑同 Day 24）
```

**测试矩阵**：域名全换两级体系；kubectl 全部 kc/ks；NP 计数改双集群断言
（shop ≥23+6、corp ≥13+5）；反向冒烟换 `book→order`（同集群 NP 判决）；
**新增 4e 跨集群边界四用例**（见 04 篇）；监控段归 ks。

**其余动作**：status/lint（三 chart）/logs（按组件自动选集群）/
port-forward（shop）/hubble（12000 shop + 12001 corp）/mtls-on（两集群
各注册）/delete（两集群 + edge + **遗留 bookstore 集群**）。

## 五、实现期踩的坑（全部修入脚本）

| # | 坑 | 修法 |
|---|---|---|
| 1 | 遗留 `k3d bookstore` 集群占宿主 :80/:12000，shop 创建端口冲突回滚 | `delete` 补删 `CLUSTER_LEGACY` |
| 2 | k3d"已存在"与"真失败"同退出码 → 误判继续跑 | `create_cluster` 前置 `jq any()` 查活，失败即 error |
| 3 | `jq '.[].name==$n'` 对每个元素各输出一次，`-e` 取最后被 false 翻盘 | `any(.[]; .name == $n)` |
| 4 | `kubectl rollout restart --timeout` 不存在（那是 status 的标志） | 去掉 restart 的 timeout，status 保留 |
| 5 | `helm lint` 过但 values 切块残留（重复段/孤儿注释） | python 精确切块后 `helm lint` 复验 |
| 6 | 删块时吞掉外层 `{{- end }}` → 模板 if/end 不平衡 | 每次修剪后数 if/end 配平 + lint |
| 7 | 宿主 docker 代理 7890 失联，edge 缺 nginx:alpine | k3d 节点 ctr export → docker load（记忆里的转运法） |
| 8 | CoreDNS 判"块已存在"用行首 grep → IP 变了不更新，且旧块残留撞重复 zone | awk 先删同 zone 块再追加，每次滚动 |

跨集群三层防火墙的排障（Cilium NP → docker 反欺骗 → ufw）是本日最大的
一段，单独成篇：05 篇。
