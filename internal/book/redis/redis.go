package redis

import (
	"context"
	"fmt"
	"log/slog"

	"modern-micro-services/internal/book/config"

	"github.com/redis/go-redis/v9"
)

var ctx = context.Background()

func NewClient(cfg *config.RedisConfig, logger *slog.Logger) (*redis.Client, error) {
	client := redis.NewClient(&redis.Options{
		Addr:     fmt.Sprintf("%s:%d", cfg.Host, cfg.Port),
		Password: cfg.Password,
		DB:       cfg.DB,
	})

	if err := client.Ping(ctx).Err(); err != nil {
		logger.Error("failed to connect to redis", "error", err)
		return nil, fmt.Errorf("connect redis: %w", err)
	}

	logger.Info("redis connected successfully",
		"addr", fmt.Sprintf("%s:%d", cfg.Host, cfg.Port),
		"db", cfg.DB,
	)

	return client, nil
}
