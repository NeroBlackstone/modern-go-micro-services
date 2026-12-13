# Day 19 - 测试与验证指南

## 前置条件

Day 19 是清单层迁移，**不需要重建集群**。两种入口：

```bash
# 路径 A：一步到位（全新或存量集群都行，脚本幂等）
task k8s-deploy
#   = 集群检查 → CRDs → Cilium → 构镜像 → lint → adopt → helm upgrade --wait

# 路径 B：本日实测路径（镜像已就绪，只走接管+升级）
helm lint charts/bookstore
# adopt 逻辑与脚本内一致；存量集群必须接管后才能 upgrade（03 篇）
helm upgrade --install bookstore charts/bookstore -n bookstore \
  --create-namespace --force-conflicts --wait --timeout 5m
```

> 存量集群（Day 18 及以前 `kubectl apply` 部署的）**必须**有 adopt + `--force-conflicts`，否则分别报 `invalid ownership metadata` 和 `conflicts with "kubectl-client-side-apply"`（03 篇坑 2）。全新集群两者都是空转/无冲突。

## 验证检查清单

### 1. 渲染体检（不碰集群）

```bash
task k8s-lint
```

预期：`linted, 0 failed` + `helm template 渲染通过：51 个资源`。数字对不上 = 有模板被 `enabled` 开关误关，或 values 被改坏。

### 2. Release 状态

```bash
helm list -n bookstore
helm status bookstore -n bookstore | head -8
```

预期：`STATUS deployed`，REVISION 随每次 upgrade 递增。

### 3. 一键冒烟（新增第 0 段）

```bash
task k8s-test
```

五段：**Helm release** → Gateway 入口 → Pod 内健康检查 → HPA 冒烟 → NetworkPolicy 冒烟（11+2 条）。**五段全过才算过。**

### 4. 资源计数与归属

```bash
kubectl get netpol,ciliumnetworkpolicy -n bookstore --no-headers | wc -l   # 13
kubectl get deploy,pdb,hpa,gateway,httproute -n bookstore --no-headers     # 7+3+2+1+2
helm get manifest bookstore -n bookstore | grep -c '^kind:'                # 51
```

### 5. 迁移完整性：数据面 Pod 没被滚动

```bash
kubectl get pods -n bookstore --no-headers
```

预期：`postgres-* / redis / rabbitmq` 四个 Pod 的 AGE 是**天级**（迁移前的龄期）；book/order/admin 是迁移时刻的新 Pod。数据面被滚动 = 03 篇决策 5 的红线被破坏，回头查 `kubectl diff`。

### 6. 业务链路

```bash
# 下单全链路（Day 18 同款）
TOKEN=$(python3 - <<'EOF'
import hmac, hashlib, base64, json, time
def b64(d): return base64.urlsafe_b64encode(d).rstrip(b'=')
h = b64(json.dumps({"alg":"HS256","typ":"JWT"}).encode())
p = b64(json.dumps({"sub":"1","email":"test@example.com","username":"tester",
                    "exp":int(time.time())+3600}).encode())
s = b64(hmac.new(b"your-secret-key-change-in-production",
                 h+b'.'+p, hashlib.sha256).digest())
print((h+b'.'+p+b'.'+s).decode())
EOF
)
curl -s -X POST -H "Host: order.bookstore.local" -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"items":[{"book_id":1,"quantity":1}]}' http://localhost/api/v1/orders
# 预期：{"code":0,"data":{...,"status":"paid",...}}

# 反向：白名单外超时（Day 18 三板斧照旧）
kubectl run zz-np-test --rm -i --restart=Never --image=curlimages/curl:latest \
  -n bookstore -- curl -s -m 5 -o /dev/null -w "%{http_code}" http://postgres-order:5432/
# 预期：000（静默丢包超时）
```

## 实验 1：改 values → 升级 → 滚动（核心实验）

改 `values.yaml` 里的 `order.config.LOG_LEVEL: info → debug`，观察四步连锁：

```bash
# 升级（注意：迁移后的集群永远带 --force-conflicts）
helm upgrade bookstore charts/bookstore -n bookstore \
  --reuse-values --set order.config.LOG_LEVEL=debug \
  --force-conflicts --wait --timeout 3m

# ① ConfigMap 值变了
kubectl get cm order-config -n bookstore -o jsonpath='{.data.LOG_LEVEL}'   # debug

# ② checksum 注解变了（Pod 模板变更的触发器）
kubectl get deploy order-service -n bookstore \
  -o jsonpath='{.spec.template.metadata.annotations.checksum/config}'
# 实测：3cd748ab99726a75…（info 版是 e70aa5ecd70251fc…）

# ③ 滚动了
kubectl rollout status deploy/order-service -n bookstore
# 实测：successfully rolled out；新 Pod 的 LOG_LEVEL=debug
kubectl exec deploy/order-service -n bookstore -- sh -c 'echo $LOG_LEVEL'

# ④ 只滚了该滚的：book/admin 不动，数据面不动
kubectl get pods -n bookstore --no-headers
```

**预期滚动范围**：只有 order-service。如果 book/admin 也滚了 → 说明改的 values 波及了它们的 config/secret 子树；如果数据面滚了 → 立即停手排查（03 篇决策 5 红线）。

## 实验 2：回滚

```bash
helm history bookstore -n bookstore
# 本日实测节选：
#   3  failed   Upgrade … conflict … .data.LOG_LEVEL      ← 坑 2 的现场证据
#   5  superseded  Upgrade complete（LOG_LEVEL=debug）
#   6  deployed    Rollback to 4（LOG_LEVEL 回到 info）

helm rollback bookstore -n bookstore        # 默认回上一版
kubectl get cm order-config -n bookstore -o jsonpath='{.data.LOG_LEVEL}'  # info
kubectl rollout status deploy/order-service -n bookstore                  # 滚回完成
```

要点：

- **rollback 也会滚动**（checksum 回退 = 模板回退），`--wait` 语义与 upgrade 相同
- rollback 产生**新 revision**（rev7…），历史只增不改——想回到历史某版用 `helm rollback bookstore <rev>`
- 实测中 `helm rollback` 默认目标是"上一个 revision"（rev5 的上一版是 rev4，rev4 的内容 = rev2）——值是对的，但看 DESCRIPTION 时别误读

## 实验 3：发布前差异预演（无插件替代方案）

本机没装 `helm diff` 插件，两条等价路径：

```bash
# A. 纯渲染审查（不连集群，改 values 后先过一眼）
helm template bookstore charts/bookstore -n bookstore | less

# B. 与现网真差异（连集群；kubernetes 自带，exit 1 = 有差异是正常的）
helm template bookstore charts/bookstore -n bookstore | kubectl diff -f - | less
# 迁移当天用它提前得出结论：3 服务滚动、4 数据面零变化——把意外消灭在升级前
```

想装正经插件：`helm plugin install https://github.com/databus23/helm-diff`（本日范围外，装完 `helm diff upgrade …` 一条命令看逐字段差异）。

## 实验 4：`helm uninstall` 的代价（只讲不跑）

```bash
# ⚠️ 以下命令会删掉全部工作负载，本日不执行——理解行为即可
helm uninstall bookstore -n bookstore
```

静态分析（chart 结构推导）：

| 资源 | uninstall 后 | 为什么 |
|---|---|---|
| PVC ×4 | **幸存** | `helm.sh/resource-policy: keep` 注解——数据卷不陪葬 |
| Deployment/Service/NP/HPA/PDB/Gateway | 删除 | release 内常规资源 |
| `kube-root-ca.crt`、`cilium-gateway-*` Service | 幸存 | 不归 Helm 管（不在 manifest 里） |
| namespace bookstore | 幸存 | 不在 chart 里（02 决策 4） |

净效果：**集群剩一个空命名空间 + 4 个数据卷**，业务全下线。恢复 = `bash scripts/k8s-deploy.sh deploy`（adopt 重新接管，PVC 原地复用）。真要拆干净：`helm uninstall` 后再 `kubectl delete ns bookstore`（PVC 随命名空间删除，数据真没了——想清楚再删）。

## 常见问题排查

### 1. upgrade 报 `invalid ownership metadata`

存量资源没接管。跑一次 deploy 脚本（内含 adopt），或手工对照 03 篇补注解。全新集群不该出现。

### 2. upgrade 报 `conflicts with "kubectl-client-side-apply"`（坑 2）

缺 `--force-conflicts`。确认命令带了它；本仓库已固化进 deploy 脚本 Step 5。

### 3. release 卡在 failed

```bash
helm history bookstore -n bookstore     # 看哪一版、什么原因
helm rollback bookstore -n bookstore    # 先回到已知好状态
# failed release 上直接 upgrade 也常见失败（rev3→rev5 的路径）——先 rollback 再来
```

### 4. `helm template` 渲染数不是 51

```bash
helm template bookstore charts/bookstore -n bookstore | grep '^kind:' | sort | uniq -c
```

逐 kind 对 02 篇账本；少的那类通常是 `enabled: false` 被 `--set` 过，或改 values 时把整段键删了（YAML 缩进错误 helm lint 会报）。

### 5. upgrade 后副本数"回退"

Day 18 坑 3 平移（03 篇坑 5）：values 的 `replicaCount` 是初始值，HPA 下周期接管。确认 HPA 还在：`kubectl get hpa -n bookstore`。

### 6. `helm template` 渲染出 `namespace: default`

没带 `-n`。helm 模板的 `.Release.Namespace` 来自命令行：`helm template bookstore charts/bookstore -n bookstore`。apply 类命令同理。

### 7. 以为"归属清了"结果又冲突（坑 4）

`kubectl get -o json` 可能静默剥掉 `managedFields`。查归属用：

```bash
kubectl get --raw '/api/v1/namespaces/bookstore/configmaps/order-config' | jq .metadata.managedFields
```

### 8. NOTES.txt 是什么

每次 upgrade 成功后打印的提示（`charts/bookstore/templates/NOTES.txt`），就是开头那些命令速查——别当成报错。

## 清理

```bash
task k8s-delete          # 删整个集群（release 随集群消失）
# 或只拆 release（保留集群，读实验 4 再执行）：
helm uninstall bookstore -n bookstore
```

## 下一步学习建议（路线图）

- **Day 20**：监控栈——book:9093 的 metrics 白名单已预留；Prometheus 的清单正好当"chart 里加一组新模板"的练手（`monitoring.enabled` 开关照抄本日模式）
- **Day 21**：认证体系——Oathkeeper ForwardAuth 挂 Gateway listener；`ReferenceGrant` + ext-auth 的清单进 chart
- **Day 22**：Cilium Service Mesh——L7 授权规则（CNP 的 fromToRules/HTTP）进 chart，`networkPolicies` 组下扩展
- 自行扩展：values 多环境分层（`values-prod.yaml` + `-f` 叠加）、`helm test` 探针、chart 仓库推送

> Day 19 遗留（如实记录）：values 多环境分层未实测；Secret 明文在 values；组件级 `enabled` 开关渲染路径未实测；`helm uninstall` 全链路未实测（静态分析，怕真删）；原清单的两处不对称（postgres startupProbe `timeoutSeconds`）照抄现网未统一；deploy 脚本 Step 4 当天因本机代理未开失败（环境问题，Step 5 单独验证通过）。
