#!/bin/bash
# Day 18 · HPA 压测：并发 POST /api/v1/orders 把 order-service CPU 顶到 70% 以上
# 用法: bash scripts/k8s-load.sh [并发数] [持续秒数]   默认 30 并发 × 60 秒
# 宿主机无 hey/ab/wrk → xargs + curl 并发循环，不引入新依赖
set -e

CONCURRENCY=${1:-30}
DURATION=${2:-60}
URL="http://localhost/api/v1/orders"
HOST_HEADER="Host: order.bookstore.local"

# 签发测试 JWT（密钥 = charts/bookstore/values.yaml 里 order.secret.JWT_SECRET，同 Day 16/17）
TOKEN=$(python3 - <<'EOF'
import hmac, hashlib, base64, json, time
def b64(d): return base64.urlsafe_b64encode(d).rstrip(b'=')
h = b64(json.dumps({"alg":"HS256","typ":"JWT"}).encode())
p = b64(json.dumps({
    "sub": "1", "email": "test@example.com", "username": "tester",
    "exp": int(time.time()) + 3600,
}).encode())
s = b64(hmac.new(b"your-secret-key-change-in-production",
                 h + b'.' + p, hashlib.sha256).digest())
print((h + b'.' + p + b'.' + s).decode())
EOF
)

echo "[INFO] 压测: ${CONCURRENCY} 并发 × ${DURATION}s → $URL"
echo "[INFO] 另开终端观察: kubectl get hpa -n bookstore -w"

# 单次请求函数：发一个下单，吞掉输出（失败也继续，压测看的是 CPU 不是成功率）
one() {
  curl -s -o /dev/null -X POST \
    -H "$HOST_HEADER" \
    -H "Authorization: Bearer $TOKEN" \
    -H "Content-Type: application/json" \
    -d '{"items":[{"book_id":1,"quantity":1}]}' \
    --max-time 10 "$URL" || true
}
export -f one
export TOKEN URL HOST_HEADER

END=$((SECONDS + DURATION))
while [ $SECONDS -lt $END ]; do
  # 一轮 = CONCURRENCY 个并发请求，等这一轮结束再发下一轮（避免无脑打爆连接）
  seq "$CONCURRENCY" | xargs -P "$CONCURRENCY" -I{} bash -c 'one'
done

echo "[INFO] 压测结束。缩容有 300s 观察窗口（HPA behavior.scaleDown），约 5 分钟后才回落——是正常的。"
