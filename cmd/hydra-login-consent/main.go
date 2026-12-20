package main

import (
	"encoding/json"
	"fmt"
	"html/template"
	"io"
	"log"
	"net/http"
	"net/url"
	"os"
	"strings"
)

// Hydra 管理 API 地址
var hydraAdminURL string

// Kratos 公共 API 地址
var kratosPublicURL string

// 浏览器可达的公开地址（K8s 里是 auth 域网关地址，Compose 里是 localhost）
// LOGIN_CONSENT_PUBLIC_URL: 登录挑战存 cookie 后的回跳落点（/login）
// KRATOS_UI_URL: 送用户去登录的统一登录页（auth 域门户）
var loginConsentPublicURL string
var kratosUIURL string

// 挑战不能塞进 return_to（Kratos allowed_return_urls 是静态白名单）——
// 重定向去登录页前存 cookie，登录完回到 /login 时取出来续上流程
const loginChallengeCookie = "hydra_login_challenge"

func main() {
	hydraAdminURL = getEnv("HYDRA_ADMIN_URL", "http://localhost:4445")
	kratosPublicURL = getEnv("KRATOS_PUBLIC_URL", "http://localhost:4433")
	loginConsentPublicURL = getEnv("LOGIN_CONSENT_PUBLIC_URL", "http://localhost:3001")
	kratosUIURL = getEnv("KRATOS_UI_URL", "http://localhost:4455")
	port := getEnv("SERVER_PORT", "3001")

	mux := http.NewServeMux()

	// OAuth2 登录挑战处理
	mux.HandleFunc("/login", handleLogin)
	// OAuth2 授权同意挑战处理
	mux.HandleFunc("/consent", handleConsent)
	// OAuth2 登出挑战处理
	mux.HandleFunc("/logout", handleLogout)
	// RFC 8628 Device Flow 用户码确认页（urls.device.verification 指到这里）
	mux.HandleFunc("/device", handleDevice)
	// Device Flow 成功落地页（urls.device.success）
	mux.HandleFunc("/device/done", handleDeviceDone)

	// 健康检查
	mux.HandleFunc("/health", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		fmt.Fprintln(w, `{"status":"ok"}`)
	})

	log.Printf("Hydra Login/Consent 服务启动在 :%s", port)
	log.Printf("  Hydra Admin API: %s", hydraAdminURL)
	log.Printf("  Kratos Public API: %s", kratosPublicURL)
	log.Fatal(http.ListenAndServe(":"+port, mux))
}

// handleLogin 处理 Hydra 的登录挑战
// 流程：
// 1. Hydra 重定向到此端点，携带 login_challenge
// 2. 调用 Hydra Admin API 获取登录请求信息
// 3. 检查用户是否有有效的 Kratos Session
// 4. 如果有 session，接受登录请求；如果没有，要求用户登录
func handleLogin(w http.ResponseWriter, r *http.Request) {
	// challenge 两个来源：Hydra 首次重定向带 query；登录完成后回跳本页
	// 走 cookie（return_to 白名单是静态的，塞不进动态 query）
	challenge := r.URL.Query().Get("login_challenge")
	fromCookie := false
	if challenge == "" {
		if c, err := r.Cookie(loginChallengeCookie); err == nil && c.Value != "" {
			challenge = c.Value
			fromCookie = true
		}
	}
	if challenge == "" {
		http.Error(w, "missing login_challenge", http.StatusBadRequest)
		return
	}
	if fromCookie {
		// 用完即清（600s 过期兜底），防挑战值残留
		http.SetCookie(w, &http.Cookie{Name: loginChallengeCookie, Value: "", Path: "/", MaxAge: -1})
	}

	log.Printf("[Login] 收到登录挑战: %s", challenge)

	// 1. 获取 Hydra 登录请求信息
	loginRequest, err := getLoginRequest(challenge)
	if err != nil {
		log.Printf("[Login] 获取登录请求失败: %v", err)
		http.Error(w, "failed to get login request", http.StatusInternalServerError)
		return
	}

	log.Printf("[Login] 请求信息: subject=%s, skip=%v, client_id=%s",
		loginRequest.Subject, loginRequest.Skip, loginRequest.ClientID)

	// 2. 如果 Hydra 已经有 subject（已登录用户），直接接受
	if loginRequest.Skip && loginRequest.Subject != "" {
		log.Printf("[Login] 跳过登录，用户已认证: %s", loginRequest.Subject)
		acceptLogin(w, r, challenge, loginRequest.Subject)
		return
	}

	// 3. 检查用户是否有有效的 Kratos Session
	kratosSession, err := checkKratosSession(r)
	if err != nil {
		// 没有有效 session，重定向到登录页面
		log.Printf("[Login] 无有效 Kratos Session，需要登录")
		redirectToLogin(w, r, challenge)
		return
	}

	// 4. 有有效 session，接受登录请求
	log.Printf("[Login] Kratos Session 有效，用户: %s", kratosSession.Identity.ID)
	acceptLogin(w, r, challenge, kratosSession.Identity.ID)
}

// handleConsent 处理 Hydra 的授权同意挑战
// 流程：
// 1. Hydra 重定向到此端点，携带 consent_challenge
// 2. 获取 consent 请求信息（scope、client 等）
// 3. 自动批准（开发环境）或要求用户确认
// 4. 接受 consent 请求，Hydra 重定向回客户端并携带 authorization_code
func handleConsent(w http.ResponseWriter, r *http.Request) {
	challenge := r.URL.Query().Get("consent_challenge")
	if challenge == "" {
		http.Error(w, "missing consent_challenge", http.StatusBadRequest)
		return
	}

	log.Printf("[Consent] 收到授权同意挑战: %s", challenge)

	// 1. 获取 Hydra consent 请求信息
	consentRequest, err := getConsentRequest(challenge)
	if err != nil {
		log.Printf("[Consent] 获取 consent 请求失败: %v", err)
		http.Error(w, "failed to get consent request", http.StatusInternalServerError)
		return
	}

	log.Printf("[Consent] 请求信息: subject=%s, client_id=%s, scope=%v",
		consentRequest.Subject, consentRequest.ClientID, consentRequest.RequestedScope)

	// 2. 如果已经给出过 consent，直接接受
	if consentRequest.Skip {
		log.Printf("[Consent] 跳过同意，已有历史授权")
		acceptConsent(w, r, challenge, consentRequest.Subject, consentRequest.RequestedScope)
		return
	}

	// 3. 开发环境自动批准 consent
	// 生产环境应该展示同意页面让用户手动确认
	log.Printf("[Consent] 自动批准授权（开发模式）")
	acceptConsent(w, r, challenge, consentRequest.Subject, consentRequest.RequestedScope)
}

// handleLogout 处理 Hydra 的登出挑战
// 流程（与 login/consent 同款三步）：
// 1. Hydra 重定向到此端点，携带 logout_challenge
// 2. 调 Admin API 取请求信息（顺带验证 challenge 真实存在）
// 3. 接受 → 拿 logout_verifier 回跳 URL → 浏览器回 Hydra 删会话
func handleLogout(w http.ResponseWriter, r *http.Request) {
	challenge := r.URL.Query().Get("logout_challenge")
	if challenge == "" {
		http.Error(w, "missing logout_challenge", http.StatusBadRequest)
		return
	}

	log.Printf("[Logout] 收到登出挑战: %s", challenge)

	// 1. 取登出请求信息（challenge 不存在/已处理时这里先报错，
	//    不会走到 accept 才撞 404）
	logoutRequest, err := getLogoutRequest(challenge)
	if err != nil {
		log.Printf("[Logout] 获取登出请求失败: %v", err)
		http.Error(w, "failed to get logout request", http.StatusInternalServerError)
		return
	}
	log.Printf("[Logout] 请求信息: subject=%s, client_id=%s, rp_initiated=%v",
		logoutRequest.Subject, logoutRequest.Client.ClientID, logoutRequest.RPInitiated)

	// 2. 接受登出请求
	acceptLogout(w, r, challenge)
}

// handleDevice 处理 RFC 8628 用户码确认页（urls.device.verification）
// 流程：
// 1. hydra 把浏览器重定向到此页，带 device_challenge + user_code
// 2. GET  渲染确认表单（挑战是不可猜的加密 blob，等价于 CSRF token，
//    所以表单不需要额外 CSRF——与 login/consent 挑战同款信任模型）
// 3. POST → PUT admin .../device/accept（body 带 user_code，与挑战对表）
//    → 拿 redirect_to（= /oauth2/device/verify?device_verifier=...）
//    → 浏览器续走 login → consent → 落 /device/done
// 为什么这页必须在桥上（不能是静态页）：accept 要调 hydra admin API，
// 而 4445 永不出网关（Day 24 路由红线）——只有集群内的桥够得着。
// hydra v26 没有 device reject 端点：拒绝 = 不点批准，device_code 到期
// 自然作废（599s）。
func handleDevice(w http.ResponseWriter, r *http.Request) {
	challenge := r.URL.Query().Get("device_challenge")
	userCode := r.URL.Query().Get("user_code")
	if r.Method == http.MethodPost {
		if err := r.ParseForm(); err != nil {
			http.Error(w, "bad form", http.StatusBadRequest)
			return
		}
		challenge = r.PostForm.Get("device_challenge")
		userCode = r.PostForm.Get("user_code")
		if r.PostForm.Get("action") == "deny" {
			log.Printf("[Device] 用户拒绝 user_code=%s", userCode)
			http.Error(w, "已拒绝该设备的登录请求——设备侧将在码过期后失败", http.StatusOK)
			return
		}
	}
	if challenge == "" || userCode == "" {
		http.Error(w, "missing device_challenge or user_code", http.StatusBadRequest)
		return
	}

	if r.Method == http.MethodGet {
		log.Printf("[Device] 确认页 user_code=%s", userCode)
		// html/template 转义：device_challenge/user_code 来自 query，
		// 裸 Fprintf 进 HTML = auth 域上的反射 XSS
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		if err := devicePageTmpl.Execute(w, map[string]string{
			"UserCode":  userCode,
			"Challenge": challenge,
		}); err != nil {
			log.Printf("[Device] 渲染失败: %v", err)
		}
		return
	}

	// POST：批准 → admin accept
	log.Printf("[Device] 批准 user_code=%s", userCode)
	data, _ := json.Marshal(map[string]any{"user_code": userCode})
	resp, err := putJSON(
		fmt.Sprintf("%s/admin/oauth2/auth/requests/device/accept?device_challenge=%s", hydraAdminURL, url.QueryEscape(challenge)),
		data,
	)
	if err != nil {
		log.Printf("[Device] accept 失败: %v", err)
		http.Error(w, "failed to accept device request", http.StatusInternalServerError)
		return
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(resp.Body)
		log.Printf("[Device] accept 返回 %d: %s", resp.StatusCode, string(body))
		http.Error(w, "failed to accept device request", http.StatusInternalServerError)
		return
	}
	var result map[string]any
	if err := json.NewDecoder(resp.Body).Decode(&result); err != nil {
		http.Error(w, "failed to parse response", http.StatusInternalServerError)
		return
	}
	redirectTo, ok := result["redirect_to"].(string)
	if !ok {
		http.Error(w, "no redirect_to in response", http.StatusInternalServerError)
		return
	}
	log.Printf("[Device] 已批准，续走流程: %s", redirectTo)
	http.Redirect(w, r, redirectTo, http.StatusFound)
}

// handleDeviceDone: urls.device.success 落地页（设备授权完成，浏览器可关）
func handleDeviceDone(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	fmt.Fprint(w, `<!doctype html><html><head><meta charset="utf-8"><title>设备登录完成</title></head>
<body style="font-family:sans-serif;text-align:center;margin-top:80px">
<h1>✅ 设备登录已确认</h1>
<p>可以回到设备查看结果，此页面可以关闭。</p>
</body></html>`)
}

// devicePageTmpl: 确认表单。相对 action（不写 action 属性）——
// 网关 URLRewrite 只改请求路径，浏览器地址仍是 /oauth2-ui/device，
// 表单必须贴着浏览器可见路径提交（写 /device 会打出 auth 域无路由的 404）。
var devicePageTmpl = template.Must(template.New("device").Parse(`<!doctype html><html><head><meta charset="utf-8"><title>设备登录确认</title></head>
<body style="font-family:sans-serif;max-width:420px;margin:80px auto">
<h2>设备登录确认</h2>
<p>有设备请求使用你的账号完成登录：</p>
<p style="font-size:1.6em;letter-spacing:.2em"><b>{{.UserCode}}</b></p>
<p class="muted">请核对设备上显示的代码一致后再批准。</p>
<form method="post">
  <input type="hidden" name="device_challenge" value="{{.Challenge}}">
  <input type="hidden" name="user_code" value="{{.UserCode}}">
  <button name="action" value="approve">批准</button>
  <button name="action" value="deny">拒绝</button>
</form>
</body></html>`))

// ==================== Hydra Admin API 调用 ====================

type LoginRequest struct {
	Request        string         `json:"request"`
	SessionID      string         `json:"session_id"`
	Subject        string         `json:"subject"`
	Requester      string         `json:"requester"`
	ClientID       string         `json:"client_id"`
	ClientName     string         `json:"client_name"`
	RequestedAt    string         `json:"requested_at"`
	RequestedScope []string       `json:"requested_scope"`
	OIDCContext    map[string]any `json:"oidc_context"`
	Skip           bool           `json:"skip"`
	ChallengeID    string         `json:"challenge_id"`
}

type ConsentRequest struct {
	Request            string         `json:"request"`
	SessionID          string         `json:"session_id"`
	Subject            string         `json:"subject"`
	Requester          string         `json:"requester"`
	ClientID           string         `json:"client_id"`
	ClientName         string         `json:"client_name"`
	RequestedAt        string         `json:"requested_at"`
	RequestedScope     []string       `json:"requested_scope"`
	GrantedScope       []string       `json:"granted_scope"`
	OIDCContext        map[string]any `json:"oidc_context"`
	Skip               bool           `json:"skip"`
	ChallengeID        string         `json:"challenge_id"`
	SessionIDToken     map[string]any `json:"oidc_session_id_token"`
	SessionAccessToken map[string]any `json:"oidc_session_access_token"`
}

type LogoutRequest struct {
	Challenge   string `json:"challenge"`
	Subject     string `json:"subject"`
	SID         string `json:"sid"`
	RPInitiated bool   `json:"rp_initiated"`
	RequestURL  string `json:"request_url"`
	// hydra 的 oAuth2LogoutRequest 里 client 是对象不是 client_id 标量
	Client struct {
		ClientID string `json:"client_id"`
	} `json:"client"`
}

type KratosSession struct {
	ID       string `json:"id"`
	Active   bool   `json:"active"`
	Identity struct {
		ID     string         `json:"id"`
		Traits map[string]any `json:"traits"`
	} `json:"identity"`
	ExpiresAt string `json:"expires_at"`
	IssuedAt  string `json:"issued_at"`
}

func getLoginRequest(challenge string) (*LoginRequest, error) {
	resp, err := http.Get(fmt.Sprintf("%s/admin/oauth2/auth/requests/login?login_challenge=%s", hydraAdminURL, challenge))
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(resp.Body)
		return nil, fmt.Errorf("status %d: %s", resp.StatusCode, string(body))
	}

	var req LoginRequest
	if err := json.NewDecoder(resp.Body).Decode(&req); err != nil {
		return nil, err
	}
	return &req, nil
}

func getConsentRequest(challenge string) (*ConsentRequest, error) {
	resp, err := http.Get(fmt.Sprintf("%s/admin/oauth2/auth/requests/consent?consent_challenge=%s", hydraAdminURL, challenge))
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(resp.Body)
		return nil, fmt.Errorf("status %d: %s", resp.StatusCode, string(body))
	}

	var req ConsentRequest
	if err := json.NewDecoder(resp.Body).Decode(&req); err != nil {
		return nil, err
	}
	return &req, nil
}

func getLogoutRequest(challenge string) (*LogoutRequest, error) {
	resp, err := http.Get(fmt.Sprintf("%s/admin/oauth2/auth/requests/logout?logout_challenge=%s", hydraAdminURL, challenge))
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(resp.Body)
		return nil, fmt.Errorf("status %d: %s", resp.StatusCode, string(body))
	}

	var req LogoutRequest
	if err := json.NewDecoder(resp.Body).Decode(&req); err != nil {
		return nil, err
	}
	return &req, nil
}

func acceptLogin(w http.ResponseWriter, r *http.Request, challenge, subject string) {
	body := map[string]any{
		"subject":      subject,
		"remember":     true,
		"remember_for": 3600, // 1 小时
		"acmr": map[string]any{
			"force_subject_identifier": subject,
		},
	}

	data, _ := json.Marshal(body)
	// hydra v26 实测：accept 系端点只收 PUT（POST 回 405，Day 11 的 POST
	// 从没真跑通过——当时测试矩阵只到 discovery/introspect）
	resp, err := putJSON(
		fmt.Sprintf("%s/admin/oauth2/auth/requests/login/accept?login_challenge=%s", hydraAdminURL, challenge),
		data,
	)
	if err != nil {
		log.Printf("[Login] 接受登录请求失败: %v", err)
		http.Error(w, "failed to accept login", http.StatusInternalServerError)
		return
	}
	defer resp.Body.Close()

	var result map[string]any
	if err := json.NewDecoder(resp.Body).Decode(&result); err != nil {
		log.Printf("[Login] 解析响应失败: %v", err)
		http.Error(w, "failed to parse response", http.StatusInternalServerError)
		return
	}

	redirectTo, ok := result["redirect_to"].(string)
	if !ok {
		log.Printf("[Login] 响应中无 redirect_to")
		http.Error(w, "no redirect_to in response", http.StatusInternalServerError)
		return
	}

	log.Printf("[Login] 登录成功，重定向到: %s", redirectTo)
	http.Redirect(w, r, redirectTo, http.StatusFound)
}

func acceptConsent(w http.ResponseWriter, r *http.Request, challenge, subject string, requestedScope []string) {
	body := map[string]any{
		"grant_scope": requestedScope,
		// 不传 grant_access_token_audience：Day 11 曾把 scopes 塞进来，
		// hydra 存成 token audience → refresh 时对表 client 白名单
		// （["bookstore-api"]）直接 invalid_request（"audience 'openid' not
		// whitelisted"，Day 24 实测）。省略 = hydra 默认（client_id），与
		// id_token 实际 aud 一致。
		"remember":     true,
		"remember_for": 3600,
		"session": map[string]any{
			"id_token": map[string]any{
				"email": getTrait(subject, "email"),
				"name":  getTrait(subject, "username"),
			},
			"access_token": map[string]any{
				"email":    getTrait(subject, "email"),
				"username": getTrait(subject, "username"),
			},
		},
	}

	data, _ := json.Marshal(body)
	// hydra v26 实测：accept 只收 PUT（POST 405），与 login accept 同款
	resp, err := putJSON(
		fmt.Sprintf("%s/admin/oauth2/auth/requests/consent/accept?consent_challenge=%s", hydraAdminURL, challenge),
		data,
	)
	if err != nil {
		log.Printf("[Consent] 接受 consent 请求失败: %v", err)
		http.Error(w, "failed to accept consent", http.StatusInternalServerError)
		return
	}
	defer resp.Body.Close()

	var result map[string]any
	if err := json.NewDecoder(resp.Body).Decode(&result); err != nil {
		log.Printf("[Consent] 解析响应失败: %v", err)
		http.Error(w, "failed to parse response", http.StatusInternalServerError)
		return
	}

	redirectTo, ok := result["redirect_to"].(string)
	if !ok {
		log.Printf("[Consent] 响应中无 redirect_to")
		http.Error(w, "no redirect_to in response", http.StatusInternalServerError)
		return
	}

	log.Printf("[Consent] 同意成功，重定向到: %s", redirectTo)
	http.Redirect(w, r, redirectTo, http.StatusFound)
}

// putJSON: hydra admin accept 系端点的 PUT 调用（POST 实测 405）
func putJSON(url string, body []byte) (*http.Response, error) {
	req, err := http.NewRequest(http.MethodPut, url, strings.NewReader(string(body)))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	return http.DefaultClient.Do(req)
}

func acceptLogout(w http.ResponseWriter, r *http.Request, challenge string) {
	// hydra v26 文档/SDK 实测：logout accept 与 login/consent 同款，只收 PUT。
	// 早期注释"PUT 404 疑似废弃"是误判——404 是 handler 查无 challenge 的
	// 业务响应（拿着假 challenge 直 curl 必然如此），405 才是方法不对；
	// 当时这里留着 http.Post 没跟 login/consent 一起改，真跑第一步就 405。
	body := map[string]any{}

	data, _ := json.Marshal(body)
	resp, err := putJSON(
		fmt.Sprintf("%s/admin/oauth2/auth/requests/logout/accept?logout_challenge=%s", hydraAdminURL, challenge),
		data,
	)
	if err != nil {
		log.Printf("[Logout] 接受登出请求失败: %v", err)
		http.Error(w, "failed to accept logout", http.StatusInternalServerError)
		return
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(resp.Body)
		log.Printf("[Logout] accept 返回 %d: %s", resp.StatusCode, string(body))
		http.Error(w, "failed to accept logout", http.StatusInternalServerError)
		return
	}

	var result map[string]any
	if err := json.NewDecoder(resp.Body).Decode(&result); err != nil {
		log.Printf("[Logout] 解析响应失败: %v", err)
		http.Error(w, "failed to parse response", http.StatusInternalServerError)
		return
	}

	redirectTo, ok := result["redirect_to"].(string)
	if !ok {
		log.Printf("[Logout] 响应中无 redirect_to")
		http.Error(w, "no redirect_to in response", http.StatusInternalServerError)
		return
	}

	log.Printf("[Logout] 登出成功，重定向到: %s", redirectTo)
	http.Redirect(w, r, redirectTo, http.StatusFound)
}

// ==================== Kratos Session 验证 ====================

func checkKratosSession(r *http.Request) (*KratosSession, error) {
	// 从 cookie 中获取 session token
	cookie, err := r.Cookie("ory_kratos_session")
	if err != nil {
		return nil, fmt.Errorf("no kratos session cookie")
	}

	// 调用 Kratos /session/whoami 验证 session
	req, err := http.NewRequest("GET", fmt.Sprintf("%s/sessions/whoami", kratosPublicURL), nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Cookie", fmt.Sprintf("ory_kratos_session=%s", cookie.Value))

	client := &http.Client{}
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("kratos session invalid, status: %d", resp.StatusCode)
	}

	var session KratosSession
	if err := json.NewDecoder(resp.Body).Decode(&session); err != nil {
		return nil, err
	}

	return &session, nil
}

func redirectToLogin(w http.ResponseWriter, r *http.Request, challenge string) {
	// 挑战存 cookie（静态 return_to 白名单塞不下动态 challenge），
	// 浏览器先去 auth 统一登录页——页面把 return_to 记进 sessionStorage，
	// auto=1 让它免点直接发起 login flow；登录成功后 JS 回跳
	// LOGIN_CONSENT_PUBLIC_URL/login，届时 cookie 把挑战接回来。
	http.SetCookie(w, &http.Cookie{
		Name:     loginChallengeCookie,
		Value:    challenge,
		Path:     "/",
		MaxAge:   600,
		HttpOnly: true,
	})
	loginURL := fmt.Sprintf("%s/?return_to=%s&auto=1",
		kratosUIURL, url.QueryEscape(loginConsentPublicURL+"/login"))
	http.Redirect(w, r, loginURL, http.StatusFound)
}

// ==================== 工具函数 ====================

// getTrait 从 Kratos identity traits 中提取字段
// 注意：这是一个简化实现，实际应该通过 Kratos session 获取
func getTrait(subject, key string) string {
	// 在生产环境中，应该调用 Kratos Admin API 获取 identity traits
	// 这里返回占位值，实际值由 Hydra 的 session 配置决定
	return ""
}

func getEnv(key, fallback string) string {
	if value, ok := os.LookupEnv(key); ok {
		return value
	}
	return fallback
}

// init 创建一个示例 OAuth2 Client（如果不存在）
func init() {
	// 这个函数在服务启动时执行
	// 实际的 client 创建应该通过 hydra create client 命令完成
	log.Println("[Init] Hydra Login/Consent 服务初始化完成")
	log.Println("[Init] 提示: 使用以下命令创建 OAuth2 Client:")
	log.Println("[Init]   hydra create client \\")
	log.Println("[Init]     --endpoint http://localhost:4445 \\")
	log.Println("[Init]     --grant-type authorization_code,refresh_token \\")
	log.Println("[Init]     --response-type code \\")
	log.Println("[Init]     --token-endpoint-auth-method client_secret_basic \\")
	log.Println("[Init]     --name bookstore-web-client \\")
	log.Println("[Init]     --redirect-uri http://localhost:8082/callback")
}
