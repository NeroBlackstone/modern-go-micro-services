// session-cache：会话判决缓存（Day 26 热路径优化 · 方案 A）。
//
// 背景（docs/day25/02 决策 2/4、docs/day26/）：
// Day 25 拆分后，oathkeeper 的每个业务请求都要跨集群打
// auth.corp.local/sessions/whoami——延迟之外更伤的是可用性耦合：
// corp 集群一挂，shop 全部 API 的认证判决跟着 401。本组件把这条判决
// 缓存在业务群本地，热路径从"每请求跨集群"变成"每 TTL 一次"：
//
//	oathkeeper (cookie_session / bearer_token)
//	  ─ check_session_url ─▶ session-cache:8080/check
//	                          ├─ hit : 返回缓存的 whoami JSON（零跨集群）
//	                          └─ miss: 回源 UPSTREAM（跨集群 whoami），200 才缓存
//
// 三条语义边界（对应 docs/day26/02 的决策表）：
//  1. 只缓存 200——401 不缓存。负缓存对匿名探测流量毫无收益，还白占容量；
//  2. 吊销/登出传播延迟 ≤ TTL——方案 A 的固有代价，不是 bug。
//     corp 侧 logout 后会话已死，本侧最多还放行 TTL 秒；
//  3. 缓存的是**判决结果**（whoami 响应体原样透传），不是会话本体——
//     oathkeeper 的 subject_from / extra_from 模板照常工作，它感知不到
//     中间多了这一层。上游 Set-Cookie 不透传（whoami 的会话续期默认关闭，
//     kratos session.refresh 未开；若将来开启，这里要跟着补透传）。
//
// 认证器契约：oathkeeper cookie_session/bearer_token 只认"200 + identity
// JSON"，非 200 即 NotResponsible 继续下探——所以本组件对上游错误一律
// 回 502（= 认证失败），绝不"兜底放行"。
package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"log"
	"math/rand"
	"net/http"
	"os"
	"strconv"
	"sync"
	"sync/atomic"
	"time"
)

var (
	addr     = env("ADDR", ":8080")
	upstream = env("UPSTREAM", "http://auth.corp.local/sessions/whoami")
	ttl      = time.Duration(envInt("TTL_SECONDS", 30)) * time.Second
	maxEntry = envInt("MAX_ENTRIES", 10000)
	client   = &http.Client{Timeout: 3 * time.Second}
)

// ---- 统计（/stats 给部署脚本的缓存生效断言用）----
var (
	hits         atomic.Uint64 // 缓存命中（= 免掉的跨集群判决）
	misses       atomic.Uint64 // 缓存未命中（含匿名转发）
	upstreamCall atomic.Uint64 // 实际打到 corp whoami 的次数（热路径代价的直接度量）
)

// ---- 缓存本体 ----
type entry struct {
	body    []byte
	ctype   string
	expires time.Time
}

type sessionCache struct {
	mu    sync.Mutex
	items map[string]entry
}

var cache = &sessionCache{items: map[string]entry{}}

func (c *sessionCache) get(key string) (entry, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	e, ok := c.items[key]
	if !ok {
		return entry{}, false
	}
	if time.Now().After(e.expires) {
		delete(c.items, key) // 惰性过期
		return entry{}, false
	}
	return e, true
}

func (c *sessionCache) put(key string, e entry) {
	c.mu.Lock()
	defer c.mu.Unlock()
	// 超容量：先清过期的，还不够就按 map 迭代序丢条目。教学场景够用，
	// 不值得为此引入 LRU 链表——这点命中率损失远小于跨集群本身
	if len(c.items) >= maxEntry {
		now := time.Now()
		for k, v := range c.items {
			if now.After(v.expires) {
				delete(c.items, k)
			}
		}
		for k := range c.items {
			if len(c.items) < maxEntry {
				break
			}
			delete(c.items, k)
		}
	}
	c.items[key] = e
}

// ---- singleflight：同 key 的并发 miss 合并成一次回源 ----
// 不引 golang.org/x/sync（go.mod 里还是 indirect），20 行手写够用：
// miss 高峰（TTL 到期瞬间的并发请求）不把回源打成风暴。
type flight struct {
	done   chan struct{}
	status int
	body   []byte
	ctype  string
}

var (
	flightMu sync.Mutex
	flights  = map[string]*flight{}
)

// credentialKey 从请求里提取判决凭据 → 缓存 key。
// 返回 ok=false 表示"无可缓存凭据"（匿名请求）：直接转发、不查不存——
// 匿名请求每次都要回源拿 401，缓存它没有意义（见头注释 1）。
func credentialKey(r *http.Request) (string, bool) {
	if c, err := r.Cookie("ory_kratos_session"); err == nil && c.Value != "" {
		return hashKey("cookie:" + c.Value), true
	}
	if a := r.Header.Get("Authorization"); a != "" {
		return hashKey("auth:" + a), true
	}
	if t := r.Header.Get("X-Session-Token"); t != "" {
		return hashKey("token:" + t), true
	}
	return "", false
}

// hashKey 定长化：session token / JWT 可达 KB 级，直接当 map key 浪费内存
func hashKey(s string) string {
	sum := sha256.Sum256([]byte(s))
	return hex.EncodeToString(sum[:])
}

// forward 带原请求的凭据头回源 whoami（跨集群：CoreDNS → edge → corp 网关）
func forward(r *http.Request) (status int, body []byte, ctype string, err error) {
	req, err := http.NewRequestWithContext(r.Context(), http.MethodGet, upstream, nil)
	if err != nil {
		return 0, nil, "", err
	}
	// 只透传判决相关头；Cookie 整体转发（Kratos 只认 session cookie，
	// 多带的 csrf 等无害），保持与"oathkeeper 直连 whoami"行为一致
	for _, h := range []string{"Cookie", "Authorization", "X-Session-Token"} {
		if v := r.Header.Get(h); v != "" {
			req.Header.Set(h, v)
		}
	}
	upstreamCall.Add(1)
	resp, err := client.Do(req)
	if err != nil {
		return 0, nil, "", err
	}
	defer resp.Body.Close()
	body, err = io.ReadAll(io.LimitReader(resp.Body, 1<<20)) // 1MB 上限，防异常大响应撑爆缓存
	if err != nil {
		return 0, nil, "", err
	}
	return resp.StatusCode, body, resp.Header.Get("Content-Type"), nil
}

func writeResp(w http.ResponseWriter, status int, body []byte, ctype string) {
	if ctype != "" {
		w.Header().Set("Content-Type", ctype)
	}
	w.WriteHeader(status)
	w.Write(body)
}

func handleCheck(w http.ResponseWriter, r *http.Request) {
	// Day 27 坑 1（4g 测试炸出，Day 26 暗伤）：Oathkeeper 的
	// cookie_session/bearer_token 会把**原始请求的方法**转发到
	// check_session_url——POST/PUT/DELETE 业务请求到这里曾被上面的
	// GET-only 限制 405 拒掉（405 在 handler 之前，stats/日志全无，
	// 非 GET 认证请求全断；Hubble 观察到连接存在但计数零变化）。
	// 直连 Kratos whoami 时代无此问题（whoami 全方法 200，实测）。
	// 判决语义与方法无关：一律按读处理（回源也恒为 GET，见 forward）。
	// 不再限制 r.Method。

	key, cacheable := credentialKey(r)
	if !cacheable {
		misses.Add(1)
		status, body, ctype, err := forward(r)
		if err != nil {
			log.Printf("upstream error (anonymous): %v", err)
			http.Error(w, "upstream unavailable", http.StatusBadGateway)
			return
		}
		writeResp(w, status, body, ctype)
		return
	}

	if e, ok := cache.get(key); ok {
		hits.Add(1)
		writeResp(w, http.StatusOK, e.body, e.ctype)
		return
	}

	// miss：抢 leader 执行回源，同 key 的后来者等结果
	flightMu.Lock()
	if f, ok := flights[key]; ok {
		flightMu.Unlock()
		<-f.done
		writeResp(w, f.status, f.body, f.ctype)
		return
	}
	f := &flight{done: make(chan struct{})}
	flights[key] = f
	flightMu.Unlock()

	misses.Add(1)
	status, body, ctype, err := forward(r)
	if err != nil {
		log.Printf("upstream error: %v", err)
		f.status, f.body, f.ctype = http.StatusBadGateway, []byte("upstream unavailable"), "text/plain"
	} else {
		f.status, f.body, f.ctype = status, body, ctype
		if status == http.StatusOK {
			// TTL 加 0~10% 抖动：避免同批写入的条目同时过期、
			// 下一个瞬间集体回源（缓存雪崩的最小防线）
			jitter := time.Duration(rand.Int63n(int64(ttl/10) + 1))
			cache.put(key, entry{
				body:    body,
				ctype:   ctype,
				expires: time.Now().Add(ttl + jitter),
			})
			log.Printf("miss → upstream 200, cached for %s", ttl)
		}
	}
	flightMu.Lock()
	delete(flights, key)
	flightMu.Unlock()
	close(f.done)

	writeResp(w, f.status, f.body, f.ctype)
}

func handleStats(w http.ResponseWriter, _ *http.Request) {
	cache.mu.Lock()
	entries := len(cache.items)
	cache.mu.Unlock()
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]any{
		"hits":           hits.Load(),
		"misses":         misses.Load(),
		"upstream_calls": upstreamCall.Load(),
		"entries":        entries,
		"ttl_seconds":    int(ttl / time.Second),
	})
}

// janitor 周期清扫过期条目，防止"大量只来一次的会话"把 map 撑到容量上限
func janitor() {
	interval := ttl / 2
	if interval < time.Second {
		interval = time.Second
	}
	t := time.NewTicker(interval)
	for range t.C {
		now := time.Now()
		cache.mu.Lock()
		for k, v := range cache.items {
			if now.After(v.expires) {
				delete(cache.items, k)
			}
		}
		cache.mu.Unlock()
	}
}

func main() {
	go janitor()

	mux := http.NewServeMux()
	mux.HandleFunc("/check", handleCheck)
	mux.HandleFunc("/stats", handleStats)
	mux.HandleFunc("/health", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		w.Write([]byte(`{"status":"ok"}`))
	})

	log.Printf("session-cache listening on %s, upstream=%s ttl=%s max=%d",
		addr, upstream, ttl, maxEntry)
	log.Fatal(http.ListenAndServe(addr, mux))
}

func env(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}

func envInt(k string, def int) int {
	if v := os.Getenv(k); v != "" {
		if n, err := strconv.Atoi(v); err == nil && n > 0 {
			return n
		}
	}
	return def
}
