package main

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"modern-micro-services/internal/book/config"
	"modern-micro-services/internal/book/handler"
	"modern-micro-services/internal/book/model"
	redispkg "modern-micro-services/internal/book/redis"
	"modern-micro-services/internal/book/repository"
	"modern-micro-services/internal/book/server"
	"modern-micro-services/internal/book/service"
	"modern-micro-services/internal/metrics"
	"modern-micro-services/internal/serviceauth"
	"modern-micro-services/internal/tracing"
	"modern-micro-services/internal/vaultclient"

	"gorm.io/driver/postgres"
	"gorm.io/gorm"
)

func main() {
	cfg, err := config.Load("configs/book-service.yaml")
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
		// 从 Vault 覆盖服务间认证密钥
		if secrets, err := vaultclient.GetKVSecret(vaultClient, "secret/data/service-auth"); err == nil {
			vaultclient.OverlayString(secrets, "shared_secret", &cfg.ServiceAuth.SharedSecret)
		}
	} else {
		logger.Info("vault not available, using local config")
	}

	// 初始化链路追踪（OTLP → Collector → Tempo + OpenTelemetry）
	_, tracingShutdown := tracing.InitTracing("book-service", cfg.OTLP.Endpoint)
	defer tracingShutdown(context.Background())

	// 初始化 OTel Metrics（OTLP 推送 → Collector → Prometheus）
	metricsShutdown, err := tracing.InitMeterProvider("book-service", cfg.Server.Mode, cfg.OTLP.Endpoint)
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

	db, err := gorm.Open(postgres.Open(cfg.Database.DSN()), &gorm.Config{})
	if err != nil {
		logger.Error("failed to connect database", "error", err)
		os.Exit(1)
	}

	if err := db.AutoMigrate(&model.Book{}); err != nil {
		logger.Error("failed to migrate database", "error", err)
		os.Exit(1)
	}
	logger.Info("database migration completed")

	redisClient, err := redispkg.NewClient(&cfg.Redis, logger)
	if err != nil {
		logger.Error("failed to connect to redis", "error", err)
		os.Exit(1)
	}
	defer redisClient.Close()

	bookRepo := repository.NewCachedBookRepository(db, redisClient, logger)
	bookSvc := service.NewBookService(bookRepo)
	grpcHandler := handler.NewGRPCHandler(bookSvc)

	// 初始化服务间认证配置
	serviceAuthCfg := &serviceauth.Config{
		SharedSecret: cfg.ServiceAuth.SharedSecret,
		ServiceName:  cfg.ServiceAuth.ServiceName,
	}

	grpcServer, err := server.NewGRPCServer(grpcHandler, cfg.Server.GRPCPort, logger, serviceAuthCfg)
	if err != nil {
		logger.Error("failed to create gRPC server", "error", err)
		os.Exit(1)
	}

	go func() {
		if err := grpcServer.Start(); err != nil {
			logger.Error("gRPC server error", "error", err)
			os.Exit(1)
		}
	}()

	// 启动 HTTP 服务器用于健康检查
	// Day 20: /metrics 端点已删——指标走 OTLP 推送（InitMeterProvider），
	// promhttp default registry 里没有任何 OTel 指标，端点是空壳且无人抓取
	go func() {
		metricsMux := http.NewServeMux()
		metricsMux.HandleFunc("/health", func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(http.StatusOK)
			json.NewEncoder(w).Encode(map[string]string{"status": "ok", "service": "book-service"})
		})

		metricsAddr := fmt.Sprintf(":%d", cfg.Server.MetricsPort)
		logger.Info("book-service metrics server starting", "addr", metricsAddr)
		metricsServer := &http.Server{
			Addr:    metricsAddr,
			Handler: metricsMux,
		}

		// 优雅关闭
		go func() {
			quit := make(chan os.Signal, 1)
			signal.Notify(quit, syscall.SIGINT, syscall.SIGTERM)
			<-quit
			logger.Info("shutting down metrics server...")
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			metricsServer.Shutdown(ctx)
		}()

		if err := metricsServer.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			logger.Error("metrics server error", "error", err)
			os.Exit(1)
		}
	}()

	quit := make(chan os.Signal, 1)
	signal.Notify(quit, syscall.SIGINT, syscall.SIGTERM)
	<-quit

	logger.Info("shutting down book-service...")

	grpcServer.Stop()
}
