package main

import (
	"context"
	"fmt"
	"log"
	"log/slog"
	"os"

	"modern-micro-services/internal/admin/handler"
	"modern-micro-services/internal/metrics"
	"modern-micro-services/internal/middleware"
	"modern-micro-services/internal/order/config"
	"modern-micro-services/internal/order/model"
	"modern-micro-services/internal/order/repository"
	"modern-micro-services/internal/tracing"
	"modern-micro-services/internal/vaultclient"

	"github.com/gin-gonic/gin"
	"gorm.io/driver/postgres"
	"gorm.io/gorm"
)

func main() {
	cfg, err := config.Load("configs/admin-service.yaml")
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
		// 从 Vault 覆盖 JWT 密钥
		if secrets, err := vaultclient.GetKVSecret(vaultClient, "secret/data/jwt"); err == nil {
			vaultclient.OverlayString(secrets, "secret", &cfg.JWT.Secret)
		}
	} else {
		logger.Info("vault not available, using local config")
	}

	// 初始化链路追踪（OTLP → Collector → Tempo + OpenTelemetry）
	_, tracingShutdown := tracing.InitTracing("admin-service", cfg.OTLP.Endpoint)
	defer tracingShutdown(context.Background())

	// 初始化 OTel Metrics（OTLP 推送 → Collector → Prometheus）
	metricsShutdown, err := tracing.InitMeterProvider("admin-service", cfg.Server.Mode, cfg.OTLP.Endpoint)
	if err != nil {
		logger.Error("failed to init meter provider", "error", err)
		os.Exit(1)
	}
	defer metricsShutdown(context.Background())

	if err := metrics.InitMetrics(); err != nil {
		logger.Error("failed to init metrics", "error", err)
		os.Exit(1)
	}

	// 连接数据库（与 order-service 共享 order_db）
	db, err := gorm.Open(postgres.Open(cfg.Database.DSN()), &gorm.Config{})
	if err != nil {
		logger.Error("failed to connect database", "error", err)
		os.Exit(1)
	}

	if err := db.AutoMigrate(
		&model.Order{},
		&model.OrderItem{},
		&model.Review{},
	); err != nil {
		logger.Error("failed to migrate database", "error", err)
		os.Exit(1)
	}
	logger.Info("database migration completed")

	// 初始化各层
	orderRepo := repository.NewOrderRepository(db)
	adminHandler := handler.NewAdminHandler(orderRepo, &cfg.JWT, logger)

	// 设置路由
	gin.SetMode(cfg.Server.Mode)
	r := gin.New()
	r.Use(gin.Recovery())
	r.Use(middleware.Tracing())
	r.Use(middleware.MetricsMiddleware("admin-service"))

	// 健康检查
	r.GET("/health", func(c *gin.Context) {
		c.JSON(200, gin.H{"status": "ok", "service": "admin-service"})
	})

	// Day 20: /metrics 端点已删——指标走 OTLP 推送（InitMeterProvider），
	// promhttp default registry 里没有任何 OTel 指标，端点是空壳且无人抓取

	// 管理 API
	v1 := r.Group("/api/v1/admin")
	v1.Use(adminHandler.JWTAuth())
	{
		orders := v1.Group("/orders")
		{
			orders.PUT("/:id/status", adminHandler.UpdateOrderStatus)
		}
	}

	// 启动 HTTP server
	addr := fmt.Sprintf(":%d", cfg.Server.Port)
	logger.Info("admin-service HTTP server starting", "addr", addr)

	if err := r.Run(addr); err != nil {
		logger.Error("failed to start server", "error", err)
		os.Exit(1)
	}
}
