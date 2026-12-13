package main

import (
	"context"
	"fmt"
	"log"
	"log/slog"
	"os"
	"time"

	"modern-micro-services/internal/metrics"
	"modern-micro-services/internal/middleware"
	"modern-micro-services/internal/order/client"
	"modern-micro-services/internal/order/config"
	"modern-micro-services/internal/order/handler"
	"modern-micro-services/internal/order/model"
	rabbitmqpkg "modern-micro-services/internal/order/rabbitmq"
	"modern-micro-services/internal/order/repository"
	"modern-micro-services/internal/order/service"
	"modern-micro-services/internal/resilience"
	"modern-micro-services/internal/serviceauth"
	"modern-micro-services/internal/tracing"
	"modern-micro-services/internal/vaultclient"

	"github.com/gin-gonic/gin"
	"github.com/sony/gobreaker/v2"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	"gorm.io/driver/postgres"
	"gorm.io/gorm"
)

func main() {
	cfg, err := config.Load("configs/order-service.yaml")
	if err != nil {
		log.Fatalf("load config: %v", err)
	}

	var logger *slog.Logger
	if cfg.Server.Mode == "debug" {
		logger = slog.New(slog.NewTextHandler(os.Stdout, &slog.HandlerOptions{Level: slog.LevelDebug}))
	} else {
		logger = slog.New(slog.NewJSONHandler(os.Stdout, &slog.HandlerOptions{Level: slog.LevelInfo}))
	}
	slog.SetDefault(logger)

	// ========== Vault 密钥管理 ==========
	vaultClient := vaultclient.NewClientFromEnv()
	if vaultClient != nil {
		logger.Info("vault client connected, overlaying secrets")
		kvPath := os.Getenv("VAULT_KV_PATH")
		// 从 Vault 覆盖数据库配置
		vaultclient.OverlayDatabaseConfig(
			vaultClient,
			kvPath,
			&cfg.Database.Host,
			&cfg.Database.Port,
			&cfg.Database.User,
			&cfg.Database.Password,
			&cfg.Database.DBName,
			logger,
		)
		// 从 Vault 覆盖 RabbitMQ 配置
		if secrets, err := vaultclient.GetKVSecret(vaultClient, "secret/data/rabbitmq"); err == nil {
			vaultclient.OverlayString(secrets, "host", &cfg.RabbitMQ.Host)
			vaultclient.OverlayString(secrets, "user", &cfg.RabbitMQ.User)
			vaultclient.OverlayString(secrets, "password", &cfg.RabbitMQ.Password)
		}
		// 从 Vault 覆盖 JWT 密钥
		if secrets, err := vaultclient.GetKVSecret(vaultClient, "secret/data/jwt"); err == nil {
			vaultclient.OverlayString(secrets, "secret", &cfg.JWT.Secret)
		}
		// 从 Vault 覆盖服务间认证密钥
		if secrets, err := vaultclient.GetKVSecret(vaultClient, "secret/data/service-auth"); err == nil {
			vaultclient.OverlayString(secrets, "shared_secret", &cfg.ServiceAuth.SharedSecret)
		}
	} else {
		logger.Info("vault not available, using local config")
	}

	// 初始化链路追踪（OTLP → Collector → Tempo + OpenTelemetry）
	_, tracingShutdown := tracing.InitTracing("order-service", cfg.OTLP.Endpoint)
	defer tracingShutdown(context.Background())

	// 初始化 OTel Metrics（OTLP 推送 → Collector → Prometheus）
	metricsShutdown, err := tracing.InitMeterProvider("order-service", cfg.Server.Mode, cfg.OTLP.Endpoint)
	if err != nil {
		logger.Error("failed to init meter provider", "error", err)
		os.Exit(1)
	}
	defer metricsShutdown(context.Background())

	// 初始化 metric instruments
	if err := metrics.InitMetrics(); err != nil {
		logger.Error("failed to init metrics", "error", err)
		os.Exit(1)
	}

	// 连接数据库
	db, err := gorm.Open(postgres.Open(cfg.Database.DSN()), &gorm.Config{})
	if err != nil {
		logger.Error("failed to connect database", "error", err)
		os.Exit(1)
	}

	// 自动迁移
	if err := db.AutoMigrate(
		&model.Order{},
		&model.OrderItem{},
		&model.Review{},
	); err != nil {
		logger.Error("failed to migrate database", "error", err)
		os.Exit(1)
	}
	logger.Info("database migration completed")

	// 初始化 RabbitMQ
	rabbitConn, err := rabbitmqpkg.NewConnection(&cfg.RabbitMQ, logger)
	if err != nil {
		logger.Error("failed to connect to rabbitmq", "error", err)
		os.Exit(1)
	}
	defer rabbitConn.Close()

	producer, err := rabbitmqpkg.NewProducer(rabbitConn, logger)
	if err != nil {
		logger.Error("failed to create rabbitmq producer", "error", err)
		os.Exit(1)
	}
	defer producer.Close()

	// ========== 初始化容错组件 ==========

	// 为 book-service 创建熔断器
	bookCB := resilience.NewCircuitBreaker(
		resilience.CircuitBreakerConfig{
			Name:        "book-service",
			MaxRequests: 3,
			Interval:    30 * time.Second,
			Timeout:     10 * time.Second,
			ReadyToTrip: func(counts gobreaker.Counts) bool {
				return counts.ConsecutiveFailures > 5
			},
		},
		logger,
	)

	// 重试配置
	retryCfg := resilience.DefaultRetryConfig(logger)

	// 为 book-service 创建限流器（每秒 100 请求，突发 50）
	bookLimiter := resilience.NewGRPCRateLimiter(resilience.RateLimiterConfig{Rate: 100, Burst: 50})

	// ========== 初始化服务间认证 ==========
	serviceAuthTTL, err := time.ParseDuration(cfg.ServiceAuth.TTL)
	if err != nil {
		serviceAuthTTL = 5 * time.Minute
	}
	serviceAuthCfg := &serviceauth.Config{
		SharedSecret:  cfg.ServiceAuth.SharedSecret,
		ServiceName:   cfg.ServiceAuth.ServiceName,
		TargetService: cfg.ServiceAuth.TargetService,
		TTL:           serviceAuthTTL,
	}

	// ========== 初始化 gRPC clients，使用 K8s DNS 服务发现 ==========
	// 在 K8s 中，服务名自动解析为 ClusterIP，同命名空间内直接用服务名
	// 拦截器链：Tracing → ServiceAuth → CircuitBreaker → Retry → RateLimiter
	bookConn, err := grpc.NewClient(
		"book-service:9092",
		grpc.WithTransportCredentials(insecure.NewCredentials()),
		grpc.WithDefaultServiceConfig(`{"loadBalancingConfig":[{"round_robin":{}}]}`),
		grpc.WithChainUnaryInterceptor(
			tracing.UnaryClientInterceptor(),
			serviceauth.UnaryClientInterceptor(serviceAuthCfg, logger),
			resilience.CircuitBreakerInterceptor(bookCB),
			resilience.RetryInterceptor(retryCfg),
			resilience.RateLimiterInterceptor(bookLimiter),
		),
	)
	if err != nil {
		logger.Error("failed to connect to book-service", "error", err)
		os.Exit(1)
	}
	bookClient := client.NewBookClientFromConn(bookConn, logger)

	// 初始化各层
	orderRepo := repository.NewOrderRepository(db)
	reviewRepo := repository.NewReviewRepository(db)

	orderSvc := service.NewOrderService(orderRepo, bookClient, producer, logger, db)
	reviewSvc := service.NewReviewService(reviewRepo)

	orderHandler := handler.NewOrderHandler(orderSvc, reviewSvc, &cfg.JWT)

	// 设置路由
	gin.SetMode(cfg.Server.Mode)
	r := gin.New()
	r.Use(gin.Recovery())
	r.Use(middleware.Tracing())
	r.Use(middleware.MetricsMiddleware("order-service"))

	// 健康检查
	r.GET("/health", func(c *gin.Context) {
		c.JSON(200, gin.H{"status": "ok", "service": "order-service"})
	})

	// Day 20: /metrics 端点已删——指标走 OTLP 推送（InitMeterProvider），
	// promhttp default registry 里没有任何 OTel 指标，端点是空壳且无人抓取

	// API v1 路由组
	v1 := r.Group("/api/v1")
	{
		// 订单相关（需要认证）
		// 注意：认证现在由 Traefik + Oathkeeper 在网关层处理
		// 后端服务只需读取 Oathkeeper 注入的 Authorization header
		orders := v1.Group("/orders")
		orders.Use(orderHandler.JWTAuth()) // 使用 Oathkeeper JWT 验证
		{
			orders.POST("", orderHandler.CreateOrder)
			orders.GET("", orderHandler.ListOrders)
			orders.GET("/:id", orderHandler.GetOrder)
		}

		// 评价相关
		reviews := v1.Group("/reviews")
		{
			reviews.GET("/book/:book_id", orderHandler.ListReviews)
			reviews.GET("/book/:book_id/stats", orderHandler.GetReviewStats)
			reviews.POST("", orderHandler.JWTAuth(), orderHandler.CreateReview)
		}
	}

	// 启动 HTTP server
	addr := fmt.Sprintf(":%d", cfg.Server.Port)
	logger.Info("order-service HTTP server starting", "addr", addr)

	if err := r.Run(addr); err != nil {
		logger.Error("failed to start server", "error", err)
		os.Exit(1)
	}
}
