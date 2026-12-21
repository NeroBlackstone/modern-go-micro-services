// Package userctx 用户上下文跨 gRPC 逐跳透传（Day 27 明文化）。
//
// 演进：Day 13 的 serviceauth（HMAC JWT 信封，服务自证 + 用户上下文）
// → Day 27 第一步删 iss/sub/aud 自证 → Day 27 第二步删 HMAC 与共享密钥，
// 降级为明文 metadata。理由：共享密钥 HMAC 对持有同一密钥的内部服务
// 防护力≈0（一把钥匙全员有），信道的完整性/机密性由 ztunnel mTLS 承接
// （信任前提，见 docs/day27）。本层只回答一个问题：
// "这次调用替哪个用户办事"——这是应用层语义，mTLS 证书说不了。
package userctx

import (
	"context"

	"google.golang.org/grpc"
	"google.golang.org/grpc/metadata"
)

type contextKey string

const (
	// CallerUserKey context key：原始用户 ID（Kratos identity，源头是
	// Oathkeeper id_token，order 入口中间件解出后逐跳透传）
	CallerUserKey contextKey = "caller_user"
	// CallerEmailKey context key：原始用户邮箱（同上）
	CallerEmailKey contextKey = "caller_email"
)

// gRPC metadata 键（明文；小写是 gRPC metadata 的硬性惯例）
const (
	mdUserKey  = "x-caller-user"
	mdEmailKey = "x-caller-email"
)

// UnaryClientInterceptor 返回 gRPC 客户端一元拦截器。
// 把 ctx 里的用户上下文写入 gRPC metadata（明文，Day 27）。
// 调用方服务身份不经过应用层——由 ztunnel mTLS 在传输层证明。
func UnaryClientInterceptor() grpc.UnaryClientInterceptor {
	return func(
		ctx context.Context,
		method string,
		req, reply any,
		cc *grpc.ClientConn,
		invoker grpc.UnaryInvoker,
		opts ...grpc.CallOption,
	) error {
		var callerUser, callerEmail string
		if v := ctx.Value(CallerUserKey); v != nil {
			callerUser, _ = v.(string)
		}
		if v := ctx.Value(CallerEmailKey); v != nil {
			callerEmail, _ = v.(string)
		}
		// 无用户上下文（如非用户触发的调用）就不带空头，直接放行
		if callerUser == "" && callerEmail == "" {
			return invoker(ctx, method, req, reply, cc, opts...)
		}

		md, ok := metadata.FromOutgoingContext(ctx)
		if !ok {
			md = metadata.New(nil)
		}
		newMD := md.Copy()
		if callerUser != "" {
			newMD.Set(mdUserKey, callerUser)
		}
		if callerEmail != "" {
			newMD.Set(mdEmailKey, callerEmail)
		}
		return invoker(metadata.NewOutgoingContext(ctx, newMD), method, req, reply, cc, opts...)
	}
}

// UnaryServerInterceptor 返回 gRPC 服务端一元拦截器。
// 读 metadata 注入 ctx——明文透传无验证可言，也永不拒绝：
// 头缺失 = 无用户上下文，照常放行（改前缺 authorization 是 401）。
// "谁在调我"由 ztunnel mTLS + NetworkPolicy 白名单在传输层/网络层判决
// （Day 27 分工，见 docs/day27/02 篇）。
func UnaryServerInterceptor() grpc.UnaryServerInterceptor {
	return func(
		ctx context.Context,
		req any,
		info *grpc.UnaryServerInfo,
		handler grpc.UnaryHandler,
	) (any, error) {
		if md, ok := metadata.FromIncomingContext(ctx); ok {
			if v := md.Get(mdUserKey); len(v) > 0 && v[0] != "" {
				ctx = context.WithValue(ctx, CallerUserKey, v[0])
			}
			if v := md.Get(mdEmailKey); len(v) > 0 && v[0] != "" {
				ctx = context.WithValue(ctx, CallerEmailKey, v[0])
			}
		}
		return handler(ctx, req)
	}
}
