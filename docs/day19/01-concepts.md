# Day 19 - Helm Charts：为什么 23 份手写清单管不住了？

## 从 Day 15-18 的清单膨胀说起

回看过去四天在 `k8s/` 目录里攒下的东西：

```
Day 15  5 份清单（book + postgres + redis 的最小闭环）
Day 16  +6 份（order/admin 迁移、配置与密钥）
Day 17  +3 份（Gateway + HTTPRoute；Cilium 用 helm 装，自己的清单还是 kubectl apply）
Day 18  +9 份（HPA + PDB + 13 条网络策略）
────────────────────────────────────────────
Day 18 结束：23 份 YAML = 51 个资源对象，部署脚本里 20+ 条 kubectl apply
```

清单能跑，但三个结构性问题已经躲不掉了：

```
① 重复与漂移                     ② 环境差异无处表达
   order/book/admin 三份结构        "开发环境副本降为 1、
   几乎相同的 Deployment            资源砍半、日志调 debug"
   23 份文件手改一遍 = 23 个出错点    → 只能复制整个目录改？
   手改集群之后 apply 还会打架        （Day 18 已实测过 apply 与
   （Day 18 坑 3：副本被打回）        HPA 抢 replicas）

③ Day 20-22 还要继续加
   监控栈（Prometheus 清单）、ForwardAuth、mesh L7 规则……
   每天 +N 份 YAML，按这个斜率到 Day 30 就是 60+ 份
```

Day 19 的答案是 **Helm**：把 23 份清单收编成**一个 Chart**，用一份 `values.yaml` 表达所有可调参数，用 `helm upgrade` 一条命令替代 20+ 条 `kubectl apply`。

## 一、Helm 的三个对象

```
  Chart                Values                 Release
（模板包）            （参数文件）             （一次部署实例）
┌──────────────┐    ┌──────────────┐       ┌──────────────────┐
│ templates/   │    │ values.yaml  │       │ name: bookstore  │
│  *.yaml      │──┐ │  replicas: 2 │──┐    │ ns: bookstore    │
│  _helpers    │  │ │  LOG_LEVEL.. │  │    │ revision: 1,2,3… │
│ values.yaml  │  │ └──────────────┘  │    │ status: deployed │
│ (默认值)     │  │                   │    └──────────────────┘
└──────────────┘  │   helm template / upgrade
                  ▼
            渲染（render）—— 纯函数：Chart + Values → 51 份 YAML
                  │
                  ▼
            写入集群（K8s 只见到普通清单，它不认识 Helm）
```

三个必须钉死的心智模型：

1. **渲染是纯函数**。`helm template` 不连集群——同样的 Chart + Values 永远得到逐字节相同的输出。这让你能在 apply 之前回答"这次发布会改什么"。
2. **K8s 不认识 Helm**。Helm 渲染出的就是普通清单；它在每个资源上留了归属注解（`meta.helm.sh/release-name` 等）来记住"这个资源归我管"。这就是为什么从 `kubectl apply` 迁移过来要先"接管"（见第三节）。
3. **Release 有历史**。每次 `helm upgrade` 产生一个 revision，`helm rollback` 秒级回到任意一版——Day 18 出问题只能 `git checkout` 再 apply，Day 19 起有真正的发布历史。

## 二、模板函数：本日用到的五个

```gotemplate
{{ .Values.book.replicaCount }}            # 取 values（点号路径）
{{- if .Values.book.enabled }} ... {{- end }}          # 条件渲染
{{- range $name, $_ := .Values.book.config }} ... {{- end }}  # 遍历 map
{{ include "bookstore.checksums" (...) }}   # 引用 _helpers.tpl 里定义的片段
{{ .Values.book.config | toYaml | sha256sum }}          # 管道：YAML 序列化 → 哈希
```

本日的两个"结构性"用法值得单独记：

- **`range` 遍历 config 生成 env**：Day 16 定下"配置键名 = 环境变量名"的约定后，Deployment 里 11+4 行手写 env 引用可以全部删掉，改成 `range` 键名自动生成（加一个配置键 = 自动多注入一个环境变量）。这是把**约定**变**机制**的典型收益。
- **`toYaml | sha256sum` 生成 checksum 注解**：Day 16 用 shell `sha256sum` + `sed` 替换 `PLACEHOLDER` 的手工流程，被两行模板函数替代——`file_hash()` 和 `render()` 两个 shell 函数 Day 19 正式退休。

## 三、Ownership：Helm 怎么"认领"资源

`kubectl apply` 和 `helm upgrade` 会对同一个资源留下不同的归属记录（`managedFields`）：

```
kubectl apply  →  manager: kubectl-client-side-apply (operation: Update)
helm upgrade   →  manager: helm (operation: Apply)
```

由此推出三条实战规则：

1. **存量资源必须先"接管"**。裸奔的 `helm upgrade --install` 遇到已存在但没有 Helm 归属注解的资源会直接拒绝：`invalid ownership metadata`。对策是给存量资源补上注解/标签（本仓库叫 adopt，03 篇有脚本）。
2. **接管注解 ≠ 接管字段**。Helm 4 用 Server-Side Apply 写入，存量资源的 `fieldsV1` 里还残留着 kubectl 的字段归属——值一改就 409 冲突。对策是 `--force-conflicts`（本日最大坑，rev1/rev3 实测，03 篇坑 2）。
3. **接管之后，Helm 是唯一写者**。日常改配置只走 `helm upgrade -f values.yaml`，别再对同一批资源 `kubectl apply`——两套写入路径并存就是漂移的开始。

## 四、values 收录原则：什么进、什么留

| 进 values.yaml | 留在模板里 |
|---|---|
| 环境间会不同的（网段、域名、镜像 registry） | 探针定义（稳定的实现细节） |
| 调参频繁的（副本数、资源、HPA 阈值） | 端口契约（9092/8080 是服务接口） |
| 会变的配置值（LOG_LEVEL、DB 名） | CORS 头、env 注入的机制本身 |
| 功能开关（`enabled`、`networkPolicies`） | 依赖矩阵本身（白名单蓝本） |

判据一句话：**改它是因为"环境不同/今天要调"，还是因为"这块逻辑变了"？** 前者进 values，后者改模板。values 不是越全越好——把探针超时都搬进 values，只会得到一个没人看得懂的参数表。

## 本日交付物对应

| 概念 | 交付物 | 验证方式 |
|---|---|---|
| Chart / templates | `charts/bookstore/`（25 个文件，渲染 51 资源） | `task k8s-lint` |
| Values | `charts/bookstore/values.yaml` | 改值 → upgrade → 滚动 |
| Release / rollback | `scripts/k8s-deploy.sh` Step 5 | `helm history` / `helm rollback` |
| ownership 接管 | `adopt_helm_ownership()` | 首次 upgrade 无 `invalid ownership` 报错 |
| checksum 模板化 | `templates/_helpers.tpl` | 改 LOG_LEVEL → 注解变 → 滚动 |

下一步：单 chart 还是拆 chart、开关怎么设计、哪些东西刻意不进 chart（02 篇）。
