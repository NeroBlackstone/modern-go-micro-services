# Day 19 - 实施：chart 结构讲解、脚本改造与坑记录

## Chart 目录结构（25 个文件 → 渲染 51 资源）

```
charts/bookstore/
├── Chart.yaml                 # chart 元数据：name/version 0.19.0
├── .helmignore
├── values.yaml                # 唯一参数源（约 200 行，全带注释）
└── templates/
    ├── _helpers.tpl           # 两个可复用片段：labels / checksums
    ├── NOTES.txt              # helm upgrade 后打印的"下一步提示"
    ├── config/                # 6 个：book/order/admin 的 ConfigMap+Secret
    ├── database/              # 2 个：postgres-book / postgres-order（各含 CM+Secret+PVC+Deploy+Svc）
    ├── cache/redis.yaml       # PVC+Deploy+Svc
    ├── messaging/rabbitmq.yaml# CM+Secret+PVC+Deploy+Svc
    ├── services/              # 3 个：book/order/admin 的 Deploy+Svc
    ├── gateway/               # gateway.yaml + httproutes.yaml
    ├── autoscaling/           # hpa.yaml（2 条）+ pdb.yaml（3 条）
    └── network/               # allow-gateway(CNP×2) / allow-mesh(NP×5)
                               # allow-debug(NP×5) / default-deny(NP×1)
```

### 原文件 → chart 路径映射表（23 行全量）

| 原 `k8s/` 路径（已删除，git 历史可查） | 新 `charts/bookstore/templates/` 路径 |
|---|---|
| namespace.yaml | 不进 chart → `helm --create-namespace` |
| config/book-configmap.yaml | config/book-configmap.yaml |
| config/book-secret.yaml | config/book-secret.yaml |
| config/order-configmap.yaml | config/order-configmap.yaml |
| config/order-secret.yaml | config/order-secret.yaml |
| config/admin-configmap.yaml | config/admin-configmap.yaml |
| config/admin-secret.yaml | config/admin-secret.yaml |
| database/postgres.yaml | database/postgres-book.yaml |
| database/postgres-order.yaml | database/postgres-order.yaml |
| cache/redis.yaml | cache/redis.yaml |
| messaging/rabbitmq.yaml | messaging/rabbitmq.yaml |
| services/book-service.yaml | services/book-service.yaml |
| services/order-service.yaml | services/order-service.yaml |
| services/admin-service.yaml | services/admin-service.yaml |
| gateway/gateway.yaml | gateway/gateway.yaml |
| gateway/httproutes.yaml | gateway/httproutes.yaml |
| autoscaling/hpa.yaml | autoscaling/hpa.yaml |
| autoscaling/pdb.yaml | autoscaling/pdb.yaml |
| network/allow-gateway.yaml | network/allow-gateway.yaml |
| network/allow-mesh.yaml | network/allow-mesh.yaml |
| network/allow-debug.yaml | network/allow-debug.yaml |
| network/default-deny.yaml | network/default-deny.yaml |
| gateway/gateway-api-crds.yaml | **原地保留**（上游 CRD，见 02 决策 4） |

> Day 15-18 文档里的 `kubectl apply -f k8s/...` 命令是当时的记录，路径已由上表取代；回滚类命令一律换成 04 篇的 helm 等价物。

## `values.yaml` 关键块

```yaml
domain: bookstore.local          # HTTPRoute hostname 后缀，模板里拼 order.{{ .Values.domain }}

networkPolicies:
  enabled: true                  # 整组开关（02 决策 3）
  hostCIDRs:                     # allow-debug 的 ipBlock 从这里 range 生成
    - 10.42.0.0/16               #   ← 环境相关值进 values 的典型
    - 172.19.0.0/16

order:
  replicaCount: 2                # 初始值语义（Day 18 坑 3 原样平移）
  image: { repository: bookstore-order-service, tag: latest, pullPolicy: Never }
  resources:                     # requests 兼作 HPA 分母
    requests: { cpu: 150m, memory: 192Mi }
    limits:   { cpu: 500m, memory: 256Mi }
  config:                        # 键名 = 环境变量名（Day 16 约定）
    LOG_LEVEL: "info"            # ← 改这里 = ConfigMap 变 = checksum 变 = 滚动
  secret: { … }                  # 跨服务一致性 Helm 不校验（SERVICE_AUTH_SECRET 等）
  autoscaling: { enabled: true, minReplicas: 2, maxReplicas: 4, targetCPUUtilization: 70, … }
  pdb: { enabled: true, minAvailable: 1 }

admin:
  autoscaling: { enabled: false }        # Day 18：单副本不加 HPA
  pdb: { enabled: true, maxUnavailable: 1 }  # 单副本反例（minAvailable 会锁死 drain）
```

**所有值都加引号**（`"5432"`、`"0"`）：模板用 `| quote` 渲染进 ConfigMap data——不引号的 `0123`/`0` 会被 YAML 解析成数字，ConfigMap 拒收（`data` 要求 string）。

## `_helpers.tpl`：两个片段

```gotemplate
{{/* labels：只加 metadata，绝不动 selector / Pod 模板（02 决策 5 红线） */}}
{{- define "bookstore.labels" -}}
app.kubernetes.io/name: {{ .name }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/managed-by: {{ .root.Release.Service }}   {{/* = Helm，adoption 依赖它 */}}
app.kubernetes.io/part-of: bookstore
{{- end }}

{{/* checksums：Day 16 sed+PLACEHOLDER 方案的 Helm 化 */}}
{{- define "bookstore.checksums" -}}
checksum/config: {{ .config | toYaml | sha256sum | quote }}
checksum/secret: {{ .secret | toYaml | sha256sum | quote }}
{{- end }}
```

调用处（services/*.yaml 的 Pod 模板注解）：

```yaml
      annotations:
        {{- include "bookstore.checksums" (dict "config" .Values.order.config "secret" .Values.order.secret) | nindent 8 }}
```

`toYaml` 对 map 按键排序后序列化 → 同样的 values 永远同样的哈希（渲染纯函数的必然要求）。原 shell 的 `file_hash()`/`render()` 两个函数从 `k8s-deploy.sh` 删除。

## 代表性模板逐段

### `services/order-service.yaml`：env 自动生成

```yaml
          env:
            {{- range $name, $_ := .Values.order.config }}     # ← 双变量！坑 1
            - name: {{ $name }}
              valueFrom:
                configMapKeyRef:
                  name: order-config
                  key: {{ $name }}
            {{- end }}
            {{- range $name, $_ := .Values.order.secret }}
            - name: {{ $name }}
              valueFrom:
                secretKeyRef: { name: order-secret, key: {{ $name }} }
            {{- end }}
            - name: VAULT_ADDR        # K8s 不需要的配置置空（原有逻辑保留）
              value: ""
```

range 遍历的是 map：**双变量拿键值对，单变量拿 value**（坑 1）。config 段在前、secret 段在后，各段内按键名字母序——与原文件的书写顺序不同，这正是 3 个服务迁移时滚动的原因之一。

### `autoscaling/hpa.yaml`：按服务条件渲染

```yaml
{{- if .Values.order.autoscaling.enabled }}
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata: { name: order-service-hpa, namespace: {{ .Release.Namespace }}, … }
spec:
  minReplicas: {{ .Values.order.autoscaling.minReplicas }}
  maxReplicas: {{ .Values.order.autoscaling.maxReplicas }}
  metrics: [{ type: Resource, resource: { name: cpu, target: {
    type: Utilization, averageUtilization: {{ .Values.order.autoscaling.targetCPUUtilization }} } } }]
  behavior: { scaleUp: { stabilizationWindowSeconds: … }, scaleDown: { … } }
{{- end }}
{{- if .Values.book.autoscaling.enabled }} … {{- end }}
# admin 的 enabled: false → 整段不渲染，与 Day 18 "admin 不加 HPA" 等价
```

### `network/allow-debug.yaml`：网段 range 生成

```yaml
  ingress:
    - from:
        {{- range $cidr := .Values.networkPolicies.hostCIDRs }}
        - ipBlock:
            cidr: {{ $cidr }}
        {{- end }}
```

5 条 debug 策略共用同一对网段——原来硬编码 10 处，现在 values 里改 2 行全生效。

### `autoscaling/pdb.yaml`：minAvailable / maxUnavailable 二选一

```yaml
  {{- with .Values.admin.pdb }}
  {{- if .minAvailable }}    minAvailable: {{ .minAvailable }}    {{- end }}
  {{- if .maxUnavailable }}  maxUnavailable: {{ .maxUnavailable }} {{- end }}
  {{- end }}
```

values 里 admin 只写 `maxUnavailable: 1`（键不存在 ≠ 渲染 0），单副本反例得以保真。

### `gateway/httproutes.yaml`：hostname 派生

```yaml
  hostnames:
    - order.{{ .Values.domain }}      # 原来两处硬编码 order.bookstore.local
```

## `scripts/k8s-deploy.sh` 改造

### 删除：`file_hash()` + `render()` 两个函数

Day 16 引入的 sed 渲染流程随 checksum 模板化一起退休。

### 新增：`adopt_helm_ownership()`（迁移三件套之一）

```bash
adopt_helm_ownership() {
  kubectl get namespace bookstore >/dev/null 2>&1 || return 0   # 新集群：无事可做
  local kinds=(configmap secret persistentvolumeclaim deployment service \
               horizontalpodautoscaler poddisruptionbudget networkpolicy \
               ciliumnetworkpolicy gateway httproute)
  for kind in "${kinds[@]}"; do
    while IFS= read -r res; do
      managed=$(kubectl get "$res" -n bookstore -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}')
      [ "$managed" = "Helm" ] && continue        # 幂等：已接管的跳过
      kubectl annotate "$res" -n bookstore \
        meta.helm.sh/release-name=bookstore \
        meta.helm.sh/release-namespace=bookstore --overwrite
      kubectl label "$res" -n bookstore app.kubernetes.io/managed-by=Helm --overwrite
      adopted=$((adopted + 1))
    done < <(kubectl get "$kind" -n bookstore -o name)
  done
}
```

实测：首次接管 **53 个资源** = 51 个 chart 资源 + `kube-root-ca.crt`（K8s 自建）+ `cilium-gateway-bookstore-gateway`（Cilium 自动创建的 Service）。后两者不在 chart 里，注解无害（Helm 只管理自己 manifest 里的资源）。

### Step 5 重写：20+ 条 apply → 3 条命令

```bash
    info "=== Step 5: 部署应用 (Helm chart) ==="
    helm lint charts/bookstore                 # 渲染体检，失败即停（set -e）
    adopt_helm_ownership                       # 存量接管（幂等；新集群空转）
    # --force-conflicts：Helm 4 用 SSA，存量 kubectl 字段归属值一改就 409（坑 2）
    helm upgrade --install bookstore charts/bookstore \
      --namespace bookstore --create-namespace \
      --force-conflicts \
      --wait --timeout 5m
```

### test 子命令：新增第 0 段

```bash
    info "=== 0. Helm release 检查 ==="
    helm status bookstore -n bookstore >/dev/null 2>&1 || \
      error "Helm release 'bookstore' 不存在——先跑 task k8s-deploy"
    # + status 必须是 deployed（failed release 的资源可能是半套）
```

status 子命令追加 `helm list -n bookstore`；新增 `lint` 子命令；usage 同步更新。

### `Taskfile.yml`

```yaml
  k8s-lint:
    desc: "Helm lint + template render check (no cluster)"
    cmd: bash scripts/k8s-deploy.sh lint
```

## 实施顺序与每步实测记录

| # | 步骤 | 实测结果 |
|---|---|---|
| 1 | `helm lint` + `helm template` | 0 error；渲染 **51 个资源**，kind 分布与 02 篇账本一致 ✅ |
| 2 | `kubectl apply --dry-run=server` | 51/51 通过——**当场抓到坑 1**（env 名全渲染成配置值）✅ |
| 3 | `kubectl diff` 预演 | 3 业务服务滚动（checksum+env 排序）、4 数据面零模板变化、其余纯 metadata ✅ |
| 4 | 迁移前记录 Pod 龄期 | 服务 26m / 数据面 5d1h（对照组） |
| 5 | adopt + `helm upgrade`（rev1） | ❌ **坑 2**：HTTPRoute SSA 归属冲突（见下） |
| 6 | 加 `--force-conflicts`（rev2） | ✅ deployed；3 业务服务滚动，数据面 Pod 原封不动（5d1h 龄期不变） |
| 7 | `task k8s-test` 五段 | 全过：release deployed、Gateway 200、Pod 健康、HPA 1%/70%、NP 11+2 ✅ |
| 8 | 下单全链路 + 反向超时 | 订单 2914 `paid`；白名单外 curl `000` 超时 ✅ |
| 9 | 改值演示 + 回滚（rev3-6） | rev3 无 force 再次踩坑 2；rev5 带 force 成功；rev6 回滚复原 ✅ |
| 10 | 删除 22 份原清单 | `k8s/` 只剩 gateway-api-crds.yaml；`task k8s-lint`/`k8s-test` 复跑仍绿 ✅ |

## 坑记录（全部实测）

### 坑 1：`range` 单变量遍历 map 拿到的是 value，不是 key

现象：env 全部渲染成配置**值**——`- name: order_db`、`- name: postgres-order`（应为 `DATABASE_DBNAME` 等）。

```gotemplate
{{- range $name := .Values.order.config }}    # ❌ $name 依次是 order_db、postgres-order…
{{- range $name, $_ := .Values.order.config }} # ✅ $name 是键
```

定位：`kubectl apply --dry-run=server` 的报错把渲染结果原样吐出来（`map[name:order_db …] doesn't match $setElementOrder`），一眼见血。**教训：模板写完先 server dry-run，别直接 upgrade**——纯客户端 `helm template` 这时是看不出语义错误的（渲染本身"成功"）。

### 坑 2：Helm 4 的 SSA 撞上存量 kubectl 字段归属（本日最大坑）

三次 revision 三种命运（`helm history` 原文）：

```
rev1  upgrade（裸跑）     ❌ failed
      conflict … bookstore/order-route … conflicts with "kubectl-client-side-apply":
      - .spec.parentRefs  - .spec.rules
      → adopt 只补了注解/标签，没动字段归属；Helm 4 用 Server-Side Apply，
        存量资源 fieldsV1 里 kubectl 的 Update 归属照样挡路

rev2  upgrade --force-conflicts  ✅ deployed
      → force = 强制改写字段归属，51 资源全部接管

rev3  改 LOG_LEVEL（忘带 force） ❌ failed
      conflict … bookstore/order-config … : .data.LOG_LEVEL
      → 即便 rev2 已经 force 过，kubectl 的归属条目仍残留在 fieldsV1 里，
        凡是"helm 要改值"的字段仍会 409。结论：迁移后的集群每次 upgrade 都带 force
```

对策（已写进 deploy 脚本）：`helm upgrade --install … --force-conflicts`。

**边界**：单写者学习集群，Helm 是唯一业务写者，force 安全。多人协作集群别无脑 force——它会掩盖"两个人同时改一处"的真实冲突，那是该吵清楚而不是强行覆盖的问题。

### 坑 3：原清单自己都不对称——postgres-order 的 startupProbe 多个 `timeoutSeconds`

`kubectl diff` 预演发现：现网 postgres-order 的 startupProbe 有 `timeoutSeconds: 5`，postgres-book 没有（历史遗留的不对称）。照着"两边都写 5"或"两边都不写"都会让一个数据库 Pod 白滚一轮。**对策：迁移期以现网为准照抄，不对称先保真，统一留给以后**（挂账见 02 篇路线图）。

### 坑 4：这个 kubectl 的 `-o json` 默认剥掉 managedFields

排障坑 2 时用 `kubectl get -o json` 查字段归属，输出里 `managedFields` 键直接消失，一度以为"归属已经没了"（实际 rev3 照样冲突）。真相：

```bash
kubectl get cm order-config -o json        # ❌ metadata 里没有 managedFields（被输出层过滤）
kubectl get cm order-config -o jsonpath='{.metadata.managedFields}'   # ✅ 能看到
kubectl get --raw '/api/v1/namespaces/bookstore/configmaps/order-config'  # ✅ 最原始
```

**排障字段归属永远用 `--raw` 或 jsonpath**，别信 `-o json` 的静默过滤。

### 坑 5：`helm upgrade` 与 HPA 抢 replicas——Day 18 坑 3 原样平移

清单（values）里的 `replicaCount: 2` 语义不变：HPA 扩到 3 后执行 upgrade，副本被打回 2，下个周期 HPA 按指标接管。**这不是 Helm 引入的问题，是"声明初始值"与"控制器接管"的固有交互**——Day 18 的结论原样生效：压测演示中途别顺手 upgrade。

### 坑 6（记录，非阻塞）：deploy 脚本 Step 4 在本机失败——环境问题

迁移当天 `docker build` 报 `proxyconnect tcp: dial tcp 127.0.0.1:7890: connect: connection refused`（本地代理未开，registry mirror 不可达），与 Day 19 改动无关；Step 5 路径（lint→adopt→upgrade）单独验证通过。代理恢复后 `task k8s-deploy` 全链路可复跑。

## 回滚手册

```bash
# ① 发布级回滚（首选）：回到上一个 revision；指定版本更精确
helm rollback bookstore -n bookstore
helm history bookstore -n bookstore         # 先看有哪些版
helm rollback bookstore 2 -n bookstore      # 回到 rev2

# ② 单资源级回滚：改错了一个值，改回来再 upgrade
helm upgrade bookstore charts/bookstore -n bookstore \
  --reuse-values --set order.config.LOG_LEVEL=info --force-conflicts --wait

# ③ 彻底拆掉 release（⚠️ 有代价，先读 04 篇实验 3）
helm uninstall bookstore -n bookstore
# PVC 因 resource-policy: keep 幸存；Deployment/NP/HPA 全删 → 集群进入"裸奔"状态
# 恢复：bash scripts/k8s-deploy.sh deploy（adopt 会重新接管存量）

# ④ 回到 Day 18（完全撤销 Day 19）：git 操作 + 删 release
helm uninstall bookstore -n bookstore && git checkout bece4fd -- k8s/ && bash scripts/k8s-deploy.sh deploy
```

下一步：端到端验证、改值/回滚实验、排障手册（04 篇）。
