# Go-Task 任务运行器教程

## 什么是 Go-Task？

Go-Task（简称 Task）是一个用 Go 编写的跨平台任务运行器，类似于 Make，但使用 YAML 语法，更现代、更易维护。

**项目地址：** https://github.com/go-task/task

## 安装

```bash
# 方式一：使用 Go 安装
go install github.com/go-task/task/v3/cmd/task@latest

# 方式二：macOS
brew install go-task

# 方式三：Linux (Debian/Ubuntu)
sh -c "$(curl --location https://taskfile.dev/install.sh)" -- -d -b /usr/local/bin

# 方式四：Windows ( scoop )
scoop install task
```

验证安装：
```bash
task --version
```

## 基础概念

### Taskfile.yml 结构

```yaml
version: '3'  # Taskfile 版本

vars:         # 全局变量
  VAR1: "value1"

env:          # 全局环境变量
  ENV_VAR: "value"

tasks:        # 任务定义
  task-name:
    desc: "任务描述"
    cmd: "要执行的命令"
```

### 最小示例

```yaml
version: '3'

tasks:
  hello:
    cmd: echo "Hello, World!"
```

运行：`task hello`

## 常用字段

### 1. 基本字段

```yaml
tasks:
  build:
    desc: "构建项目"           # 任务描述
    cmd: go build -o app .     # 单条命令
    silent: false              # 是否显示命令本身
    
  clean:
    desc: "清理构建产物"
    cmds:                      # 多条命令
      - rm -rf bin/
      - rm -rf dist/
      - echo "Cleaned!"
```

### 2. 依赖管理

```yaml
tasks:
  build:
    deps:
      - clean
      - lint
    cmd: go build -o app .
    
  clean:
    cmd: rm -rf bin/
    
  lint:
    cmd: golangci-lint run
```

运行 `task build` 会自动先执行 `clean` 和 `lint`。

### 3. 增量构建（sources/generates）

```yaml
tasks:
  build:
    cmd: go build -o bin/app .
    sources:                   # 源文件列表
      - cmd/**/*.go
      - internal/**/*.go
      - go.mod
      - go.sum
    generates:                 # 生成的文件
      - bin/app
```

Task 会检查源文件是否比生成的文件新，如果是才执行命令。

### 4. 变量使用

```yaml
version: '3'

vars:
  APP_NAME: myapp
  VERSION: 1.0.0

tasks:
  build:
    cmd: go build -o {{.APP_NAME}}-{{.VERSION}} .
    
  greet:
    cmd: echo "Hello, {{.NAME}}!"
    requires:
      vars:
        - NAME
```

运行：`task greet NAME=World`

### 5. 环境变量

```yaml
tasks:
  build:
    cmd: go build -o app .
    env:
      CGO_ENABLED: "0"
      GOOS: linux
      GOARCH: amd64
```

### 6. 工作目录

```yaml
tasks:
  test:
    cmd: go test ./...
    dir: ./cmd/app           # 指定工作目录
```

### 7. 交互式命令

```yaml
tasks:
  shell:
    cmd: bash
    interactive: true         # 允许交互式输入
```

### 8. 前置/后置条件

```yaml
tasks:
  deploy:
    cmd: ./deploy.sh
    preconditions:            # 前置条件检查
      - test -f config.yaml
      - test -x ./deploy.sh
      - sh: "[ -n \"$API_KEY\" ]"
        msg: "API_KEY is not set"
```

### 9. 忽略错误

```yaml
tasks:
  deploy:
    cmds:
      - ./risky-command || true   # 忽略错误
      - echo "继续执行"
```

### 10. 设置/任务特定变量

```yaml
tasks:
  build:
    vars:
      GIT_COMMIT:
        sh: git rev-parse --short HEAD
    cmd: go build -ldflags "-X main.version={{.GIT_COMMIT}}" -o app .
```

## 内置变量

Task 提供了一些内置变量：

```yaml
tasks:
  info:
    cmds:
      - echo "任务目录: {{.TASK}}"
      - echo "工作目录: {{.ROOT}}"
      - echo "CLI参数: {{.CLI_ARGS}}"
```

## 任务目录与工作目录

```yaml
tasks:
  # 在当前目录执行
  task1:
    cmd: ls -la
    
  # 在指定目录执行
  task2:
    cmd: ls -la
    dir: ./cmd               # 相对于 Taskfile 所在目录
    
  # 使用 ROOT 变量
  task3:
    cmd: ls -la {{.ROOT}}
```

## 并行执行

```yaml
version: '3'

tasks:
  default:
    cmds:
      - task: task1
      - task: task2
      - task: task3
    concurrent: true          # 并行执行
    
  task1:
    cmd: sleep 1 && echo "Task 1"
  task2:
    cmd: sleep 1 && echo "Task 2"
  task3:
    cmd: sleep 1 && echo "Task 2"
```

## 子任务（命令行参数）

```yaml
version: '3'

tasks:
  docker:
    desc: "Docker 相关命令"
    cmds:
      - task: docker:{{.CLI_ARGS}}
    requires:
      vars:
        - CLI_ARGS
        
  docker:up:
    cmd: docker compose up -d
    
  docker:down:
    cmd: docker compose down
    
  docker:logs:
    cmd: docker compose logs -f
```

运行：
```bash
task docker up
task docker down
task docker logs
```

## Taskfile.yml 完整示例

以下是本项目的 Taskfile.yml：

```yaml
version: '3'

vars:
  BIN_DIR: bin

tasks:
  default:
    desc: Show available commands
    cmd: task --list

  # ==================== Proto ====================
  proto:
    desc: Generate protobuf Go code
    cmds:
      - mkdir -p gen/bookstore/user/v1 gen/bookstore/book/v1
      - |
        protoc --go_out=. --go_opt=Mproto/bookstore/user/v1/user.proto=modern-micro-services/gen/bookstore/user/v1 \
          --go_opt=Mproto/bookstore/book/v1/book.proto=modern-micro-services/gen/bookstore/book/v1 \
          --go-grpc_out=. --go-grpc_opt=Mproto/bookstore/user/v1/user.proto=modern-micro-services/gen/bookstore/user/v1 \
          --go-grpc_opt=Mproto/bookstore/book/v1/book.proto=modern-micro-services/gen/bookstore/book/v1 \
          proto/bookstore/user/v1/user.proto \
          proto/bookstore/book/v1/book.proto
    silent: false

  # ==================== Build ====================
  build:
    desc: Build all services
    deps:
      - build-admin
      - build-book
      - build-order

  build-admin:
    desc: Build admin-service
    cmd: go build -o {{.BIN_DIR}}/admin-service ./cmd/admin-service
    sources:
      - cmd/admin-service/**/*.go
      - internal/**/*.go
    generates:
      - '{{.BIN_DIR}}/admin-service'

  build-book:
    desc: Build book-service
    cmd: go build -o {{.BIN_DIR}}/book-service ./cmd/book-service
    sources:
      - cmd/book-service/**/*.go
      - internal/**/*.go
    generates:
      - '{{.BIN_DIR}}/book-service'

  build-order:
    desc: Build order-service
    cmd: go build -o {{.BIN_DIR}}/order-service ./cmd/order-service
    sources:
      - cmd/order-service/**/*.go
      - internal/**/*.go
    generates:
      - '{{.BIN_DIR}}/order-service'

  # ==================== Docker ====================
  docker-up:
    desc: Start all services with Docker
    cmd: docker compose up --build -d
    silent: false

  docker-down:
    desc: Stop all services
    cmd: docker compose down

  docker-logs:
    desc: View service logs
    cmd: docker compose logs -f

  # ==================== Test ====================
  test:
    desc: Run all tests
    cmd: go test ./...

  # ==================== Kubernetes ====================
  k8s-deploy:
    desc: Create cluster and deploy to k3d
    cmd: bash scripts/k8s-deploy.sh deploy

  k8s-status:
    desc: View K8s deployment status
    cmd: bash scripts/k8s-deploy.sh status

  k8s-logs:
    desc: "View K8s logs - usage: task k8s-logs SERVICE_NAME"
    cmd: bash scripts/k8s-deploy.sh logs {{.CLI_ARGS}}

  k8s-test:
    desc: Test K8s deployment
    cmd: bash scripts/k8s-deploy.sh test

  k8s-delete:
    desc: Delete K8s cluster
    cmd: bash scripts/k8s-deploy.sh delete

  # ==================== Clean ====================
  clean:
    desc: Remove build artifacts
    cmd: rm -rf {{.BIN_DIR}}/
    silent: false
```

## Task vs Make 对比

| 特性 | Make | Task |
|------|------|------|
| 语法 | Tab 缩进 | YAML 格式 |
| 跨平台 | Windows 需额外工具 | 原生支持 |
| 增量构建 | 手动实现 | 内置支持 |
| 依赖管理 | 简单支持 | 内置支持 |
| 并行执行 | 需要额外配置 | 内置支持 |
| 输出 | 较简陋 | 彩色输出 |
| 安装 | 通常预装 | 需要安装 |

## 常用命令

```bash
# 列出所有任务
task --list

# 运行任务
task <task-name>

# 显示任务帮助
task --help

# 干跑（显示要执行的命令）
task --dry build

# 详细模式
task -v build

# 强制执行（忽略增量构建）
task --force build

# 只显示错误
task --quiet build
```

## 最佳实践

1. **使用有意义的命名**：`build-api` 而不是 `b1`
2. **添加描述**：方便团队成员理解
3. **利用增量构建**：提高构建效率
4. **组织任务结构**：使用冒号分隔的子任务
5. **错误处理**：使用 `|| true` 或 `preconditions`
6. **文档化**：在 README 中说明如何使用 Task
