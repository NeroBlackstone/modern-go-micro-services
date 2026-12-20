// mock-idp：教学用 Mock OIDC 身份提供方（Day 24 三方登录）。
//
// 定位：协议道具，不是身份源——不存密码、不建账号，登录表单任意邮箱
// 都放行。它只把 OAuth2/OIDC 的对端（authorize/token/discovery/jwks）
// 演完整，让 Kratos（RP）和浏览器把三方登录链跑通：
//
//	门户/登录页 ─302─▶ GET /oauth2/authorize（表单或 session 直过）
//	                  ─302─▶ Kratos /self-service/methods/oidc/callback/mock?code&state
//	Kratos ─POST─▶ /oauth2/token（code + client_secret 换 id_token）
//
// issuer 用集群内地址（ISSUER=http://mock-idp:8080）：discovery 和
// id_token 校验都是 Kratos 服务端发起，浏览器永远不见 issuer；
// 浏览器只见 authorization_endpoint（PUBLIC_BASE_URL/idp 域）。
package main

import (
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"html/template"
	"log"
	"math/big"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync"
	"time"
)

var (
	issuer             = env("ISSUER", "http://mock-idp:8080")
	publicBaseURL      = env("PUBLIC_BASE_URL", "http://idp.bookstore.local")
	clientID           = env("CLIENT_ID", "mock-idp-client")
	clientSecret       = env("CLIENT_SECRET", "mock-idp-secret")
	allowedRedirectURI = env("ALLOWED_REDIRECT_URI", "http://auth.bookstore.local/self-service/methods/oidc/callback/mock")
	port               = env("PORT", "8080")

	privKey *rsa.PrivateKey
	keyID   = "mock-key-1"

	mu       sync.Mutex
	sessions = map[string]session{} // mock_idp_session cookie → 身份（IdP 内部 SSO）
	txs      = map[string]tx{}      // 授权事务（authorize ↔ 表单 ↔ 发码）
	codes    = map[string]codeGrant{}
	access   = map[string]claims{} // 不透明 access_token → claims
)

type session struct{ email, name string }

// tx：authorize 收集的全部授权参数，靠它撑过表单往返（不进 URL）
type tx struct {
	clientID      string
	redirectURI   string
	state, nonce  string
	scope         string
	codeChallenge string
}

type codeGrant struct {
	tx
	sub string
}

type claims struct{ Sub, Email, Name string }

func env(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}

func randToken(n int) string {
	b := make([]byte, n)
	rand.Read(b)
	return base64.RawURLEncoding.EncodeToString(b)
}

func main() {
	// RS256 签名密钥：启动时生成，公钥走 JWKS（重启换钥，教学栈可接受）
	var err error
	privKey, err = rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		log.Fatal(err)
	}

	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, "ok")
	})
	mux.HandleFunc("/.well-known/openid-configuration", handleDiscovery)
	mux.HandleFunc("/jwks.json", handleJWKS)
	mux.HandleFunc("/oauth2/authorize", handleAuthorize)
	mux.HandleFunc("/oauth2/login", handleLogin)
	mux.HandleFunc("/oauth2/token", handleToken)
	mux.HandleFunc("/oauth2/userinfo", handleUserinfo)
	mux.HandleFunc("/", handleIndex)

	log.Printf("mock-idp 听 :%s，issuer=%s", port, issuer)
	log.Fatal(http.ListenAndServe(":"+port, mux))
}

func handleIndex(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	fmt.Fprint(w, "<h1>Mock IdP</h1><p>教学用 OIDC 身份提供方，入口是 /oauth2/authorize。</p>")
}

func handleDiscovery(w http.ResponseWriter, r *http.Request) {
	// token/jwks 是 Kratos 服务端拉的 → 集群内地址；
	// authorize 是浏览器跳的 → idp 域地址。两组地址受众不同，故意不一致。
	writeJSON(w, map[string]any{
		"issuer":                                issuer,
		"authorization_endpoint":                publicBaseURL + "/oauth2/authorize",
		"token_endpoint":                        issuer + "/oauth2/token",
		"userinfo_endpoint":                     issuer + "/oauth2/userinfo",
		"jwks_uri":                              issuer + "/jwks.json",
		"response_types_supported":              []string{"code"},
		"subject_types_supported":               []string{"public"},
		"id_token_signing_alg_values_supported": []string{"RS256"},
		"scopes_supported":                      []string{"openid", "email", "profile"},
		"grant_types_supported":                 []string{"authorization_code"},
	})
}

func handleJWKS(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, map[string]any{
		"keys": []map[string]string{{
			"kty": "RSA", "use": "sig", "alg": "RS256", "kid": keyID,
			"n": base64.RawURLEncoding.EncodeToString(privKey.PublicKey.N.Bytes()),
			"e": base64.RawURLEncoding.EncodeToString(big.NewInt(int64(privKey.PublicKey.E)).Bytes()),
		}},
	})
}

func handleAuthorize(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	if q.Get("response_type") != "code" {
		http.Error(w, "unsupported response_type", 400)
		return
	}
	if q.Get("client_id") != clientID {
		http.Error(w, "unknown client_id", 400)
		return
	}
	redirectURI := q.Get("redirect_uri")
	if redirectURI != allowedRedirectURI {
		http.Error(w, "redirect_uri 不在白名单", 400)
		return
	}
	if !strings.Contains(q.Get("scope"), "openid") {
		http.Error(w, "scope 缺 openid", 400)
		return
	}
	if m := q.Get("code_challenge_method"); m != "" && m != "S256" {
		http.Error(w, "只支持 code_challenge_method=S256", 400)
		return
	}

	t := tx{
		clientID:      q.Get("client_id"),
		redirectURI:   redirectURI,
		state:         q.Get("state"),
		nonce:         q.Get("nonce"),
		scope:         q.Get("scope"),
		codeChallenge: q.Get("code_challenge"),
	}

	// 已有 IdP 会话 → 免表单直接发码（三方 SSO 的"已登录直过"）
	if s, ok := sessionFrom(r); ok {
		http.Redirect(w, r, appendCode(redirectURI, codeGrant{tx: t, sub: s.email}), http.StatusFound)
		return
	}

	// 无会话 → 发授权事务，渲染登录表单
	txID := randToken(16)
	mu.Lock()
	txs[txID] = t
	mu.Unlock()
	http.SetCookie(w, &http.Cookie{Name: "mock_idp_tx", Value: txID, Path: "/", HttpOnly: true})

	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	loginTmpl.Execute(w, map[string]string{"Tx": txID})
}

func handleLogin(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST only", 405)
		return
	}
	r.ParseForm()
	txID := r.FormValue("tx")
	mu.Lock()
	t, ok := txs[txID]
	if ok {
		delete(txs, txID) // 一次性
	}
	mu.Unlock()
	if !ok {
		http.Error(w, "事务缺失或已过期", 400)
		return
	}
	email := strings.TrimSpace(r.FormValue("email"))
	if email == "" {
		http.Error(w, "email 必填", 400)
		return
	}

	sid := randToken(16)
	mu.Lock()
	sessions[sid] = session{email: email, name: strings.TrimSpace(r.FormValue("name"))}
	mu.Unlock()
	http.SetCookie(w, &http.Cookie{Name: "mock_idp_session", Value: sid, Path: "/", HttpOnly: true})

	http.Redirect(w, r, appendCode(t.redirectURI, codeGrant{tx: t, sub: email}), http.StatusFound)
}

// appendCode：生成一次性 code 挂到事务上，回跳 redirect_uri?code=&state=
func appendCode(redirectURI string, cg codeGrant) string {
	code := randToken(24)
	mu.Lock()
	codes[code] = cg
	mu.Unlock()
	u, _ := url.Parse(redirectURI)
	q := u.Query()
	q.Set("code", code)
	if cg.state != "" {
		q.Set("state", cg.state)
	}
	u.RawQuery = q.Encode()
	return u.String()
}

func handleToken(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST only", 405)
		return
	}
	r.ParseForm()

	// client 认证：Basic 或表单（go-oauth2 客户端两种都可能用）
	id, secret := r.FormValue("client_id"), r.FormValue("client_secret")
	if u, p, ok := r.BasicAuth(); ok {
		id, secret = u, p
	}
	if id != clientID || secret != clientSecret {
		w.Header().Set("WWW-Authenticate", `Basic realm="mock-idp"`)
		writeJSONErr(w, "invalid_client", "client 认证失败", 401)
		return
	}
	if r.FormValue("grant_type") != "authorization_code" {
		writeJSONErr(w, "unsupported_grant_type", "", 400)
		return
	}

	code := r.FormValue("code")
	mu.Lock()
	cg, ok := codes[code]
	if ok {
		delete(codes, code) // 一次性
	}
	mu.Unlock()
	if !ok {
		writeJSONErr(w, "invalid_grant", "code 无效或已用", 400)
		return
	}
	if r.FormValue("redirect_uri") != cg.redirectURI {
		writeJSONErr(w, "invalid_grant", "redirect_uri 不匹配", 400)
		return
	}
	// PKCE：发码时带了 challenge 就必须校验 verifier
	if cg.codeChallenge != "" {
		sum := sha256.Sum256([]byte(r.FormValue("code_verifier")))
		if base64.RawURLEncoding.EncodeToString(sum[:]) != cg.codeChallenge {
			writeJSONErr(w, "invalid_grant", "PKCE 校验失败", 400)
			return
		}
	}

	ttl := time.Hour
	c := claims{Sub: cg.sub, Email: cg.sub, Name: cg.sub}
	idToken, err := signIDToken(c, cg.nonce, ttl)
	if err != nil {
		writeJSONErr(w, "server_error", err.Error(), 500)
		return
	}
	at := randToken(24)
	mu.Lock()
	access[at] = c
	mu.Unlock()

	writeJSON(w, map[string]any{
		"access_token": at,
		"token_type":   "Bearer",
		"expires_in":   int(ttl.Seconds()),
		"id_token":     idToken,
		"scope":        cg.scope,
	})
}

func handleUserinfo(w http.ResponseWriter, r *http.Request) {
	auth := strings.TrimSpace(strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer "))
	mu.Lock()
	c, ok := access[auth]
	mu.Unlock()
	if !ok {
		w.WriteHeader(401)
		return
	}
	writeJSON(w, map[string]any{
		"sub": c.Sub, "email": c.Email, "email_verified": true, "name": c.Name,
	})
}

func sessionFrom(r *http.Request) (session, bool) {
	ck, err := r.Cookie("mock_idp_session")
	if err != nil {
		return session{}, false
	}
	mu.Lock()
	s, ok := sessions[ck.Value]
	mu.Unlock()
	return s, ok
}

func signIDToken(c claims, nonce string, ttl time.Duration) (string, error) {
	now := time.Now()
	claimsMap := map[string]any{
		"iss":            issuer,
		"sub":            c.Sub,
		"aud":            clientID,
		"exp":            now.Add(ttl).Unix(),
		"iat":            now.Unix(),
		"email":          c.Email,
		"email_verified": true,
		"name":           c.Name,
	}
	if nonce != "" {
		claimsMap["nonce"] = nonce
	}
	hdr, _ := json.Marshal(map[string]string{"alg": "RS256", "typ": "JWT", "kid": keyID})
	pl, _ := json.Marshal(claimsMap)
	unsigned := b64(hdr) + "." + b64(pl)
	sum := sha256.Sum256([]byte(unsigned))
	sig, err := rsa.SignPKCS1v15(rand.Reader, privKey, crypto.SHA256, sum[:])
	if err != nil {
		return "", err
	}
	return unsigned + "." + b64(sig), nil
}

func b64(b []byte) string { return base64.RawURLEncoding.EncodeToString(b) }

func writeJSON(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(v)
}

func writeJSONErr(w http.ResponseWriter, code, desc string, status int) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	m := map[string]string{"error": code}
	if desc != "" {
		m["error_description"] = desc
	}
	json.NewEncoder(w).Encode(m)
}

var loginTmpl = template.Must(template.New("login").Parse(`<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Mock IdP 登录</title>
<style>
body{font-family:system-ui,sans-serif;background:#f6f7f9;display:grid;place-items:center;min-height:100vh;margin:0}
.card{background:#fff;border:1px solid #e3e7ec;border-radius:12px;padding:28px;width:340px}
h1{font-size:18px;margin:0 0 4px}.muted{color:#667085;font-size:13px;line-height:1.6}
label{display:block;font-size:13px;margin:12px 0 4px}
input{width:100%;padding:8px 10px;border:1px solid #d0d5dd;border-radius:8px;font-size:14px;box-sizing:border-box}
button{width:100%;margin-top:16px;padding:9px;border:0;border-radius:8px;background:#1d4ed8;color:#fff;font-size:14px;cursor:pointer}
</style></head><body>
<div class="card">
<h1>三方登录 · Mock IdP</h1>
<p class="muted">教学用身份提供方：任意邮箱都放行，不校验密码、不落库。</p>
<form method="post" action="/oauth2/login">
<input type="hidden" name="tx" value="{{.Tx}}">
<label>邮箱<input name="email" type="email" value="mock-user@example.com" required></label>
<label>显示名<input name="name" value="Mock User"></label>
<button type="submit">授权并继续</button>
</form>
</div></body></html>`))
