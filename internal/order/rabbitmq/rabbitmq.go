package rabbitmq

import (
	"fmt"
	"log/slog"

	"modern-micro-services/internal/order/config"

	amqp "github.com/rabbitmq/amqp091-go"
)

func NewConnection(cfg *config.RabbitMQConfig, logger *slog.Logger) (*amqp.Connection, error) {
	conn, err := amqp.Dial(cfg.AmqpURL())
	if err != nil {
		logger.Error("failed to connect to rabbitmq", "error", err)
		return nil, fmt.Errorf("connect rabbitmq: %w", err)
	}

	logger.Info("rabbitmq connected successfully",
		"host", cfg.Host,
		"port", cfg.Port,
	)

	return conn, nil
}
