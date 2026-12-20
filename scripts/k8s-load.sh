#!/bin/bash
# Day 18 · HPA 压测：并发 POST /api/v1/orders 把 order-service CPU 顶到 70% 以上
# 用法: bash scripts/k8s-load.sh [并发数] [持续秒数]   默认 30 并发 × 60 秒
# 宿主机无 hey/ab/wrk → xargs + curl 并发循环，不引入新依赖
#
# Day 21 更新：网关改道 Oathkeeper 反代后，本地伪造 JWT 过不了
# cookie_session 会话校验（伪造 token 不是 Kratos 签发的 session）——
# 改为 port-forward 到 Kratos 注册/登录拿真实 session_token，
# 再以 Cookie 头压测。链路：网关 → Oathkeeper（验会话 + Keto 授权 +
# id_token 注入 Authorization）→ order（JWTAuth 验签）。
set -e

CONCURRENCY=${1:-30}
DURATION=${2:-60}
URL="http://localhost/api/v1/orders"
HOST_HEADER="Host: order.bookstore.corp.local"
PF_PORT=14433          # 本地映射端口，避开宿主 4433 可能的占用

# ---- 会话获取：port-forward kratos → 注册（容忍已存在）→ 登录 ----
kubectl port-forward -n bookstore svc/kratos "${PF_PORT}:4433" >/dev/null 2>&1 &
PF_PID=$!
trap 'kill "$PF_PID" 2>/dev/null || true' EXIT

for i in $(seq 1 30); do
  curl -sf "http://localhost:${PF_PORT}/health/alive" >/dev/null 2>&1 && break
  sleep 1
  if [ "$i" -eq 30 ]; then echo "[ERROR] kratos port-forward 30s 未就绪"; exit 1; fi
done

EMAIL="loadtester@example.com"
PASSWORD="loadtester-password-123"
BASE="http://localhost:${PF_PORT}"

# 注册（API 流两步：先取 flow id 再提交；已存在则失败无妨，登录兜底）
# Day 21 实测（坑 7）：Kratos v26 的 /self-service/*/api 只接受 GET（POST=405），
# 提交要打 flow 响应里的 ui.action 端点（/self-service/registration?flow=...）
FLOW=$(curl -s "${BASE}/self-service/registration/api" -H "Accept: application/json" | \
  python3 -c 'import sys,json;print(json.load(sys.stdin).get("id",""))' 2>/dev/null || true)
if [ -n "$FLOW" ]; then
  curl -s -X POST "${BASE}/self-service/registration?flow=${FLOW}" \
    -H "Content-Type: application/json" \
    -d "{\"method\":\"password\",\"traits\":{\"email\":\"${EMAIL}\",\"username\":\"loadtester\"},\"password\":\"${PASSWORD}\"}" \
    >/dev/null || true
fi

# 登录取 session_token
FLOW=$(curl -s "${BASE}/self-service/login/api" -H "Accept: application/json" | \
  python3 -c 'import sys,json;print(json.load(sys.stdin).get("id",""))')
SESSION_TOKEN=$(curl -s -X POST "${BASE}/self-service/login?flow=${FLOW}" \
  -H "Content-Type: application/json" \
  -d "{\"method\":\"password\",\"identifier\":\"${EMAIL}\",\"password\":\"${PASSWORD}\"}" | \
  python3 -c 'import sys,json;print(json.load(sys.stdin).get("session_token",""))' 2>/dev/null || true)
if [ -z "$SESSION_TOKEN" ]; then
  echo "[ERROR] 登录失败（无 session_token）——检查 kratos/webhook 日志"
  exit 1
fi
echo "[INFO] 会话已获取（loadtester），开始压测"

echo "[INFO] 压测: ${CONCURRENCY} 并发 × ${DURATION}s → $URL"
echo "[INFO] 另开终端观察: kubectl get hpa -n bookstore -w"

# 单次请求函数：发一个下单，吞掉输出（失败也继续，压测看的是 CPU 不成功率）
# Day 21 实测：Kratos v26 的 whoami 不认 cookie 形式的 session_token，
# 必须走 Authorization: Bearer（Oathkeeper bearer_token 验证器同款路径）
one() {
  curl -s -o /dev/null -X POST \
    -H "$HOST_HEADER" \
    -H "Authorization: Bearer $SESSION_TOKEN" \
    -H "Content-Type: application/json" \
    -d '{"items":[{"book_id":1,"quantity":1}]}' \
    --max-time 10 "$URL" || true
}
export -f one
export SESSION_TOKEN URL HOST_HEADER

END=$((SECONDS + DURATION))
while [ $SECONDS -lt $END ]; do
  # 一轮 = CONCURRENCY 个并发请求，等这一轮结束再发下一轮（避免无脑打爆连接）
  seq "$CONCURRENCY" | xargs -P "$CONCURRENCY" -I{} bash -c 'one'
done

echo "[INFO] 压测结束。缩容有 300s 观察窗口（HPA behavior.scaleDown），约 5 分钟后才回落——是正常的。"
