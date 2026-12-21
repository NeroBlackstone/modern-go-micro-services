package config

import (
	"fmt"

	"modern-micro-services/internal/configenv"

	"github.com/spf13/viper"
)

type Config struct {
	Server   ServerConfig   `mapstructure:"server"`
	Database DatabaseConfig `mapstructure:"database"`
	Redis    RedisConfig    `mapstructure:"redis"`
	Vault    VaultConfig    `mapstructure:"vault"`
	OTLP     OTLPConfig     `mapstructure:"otlp"`
	Log      LogConfig      `mapstructure:"log"`
}

// OTLPConfig 是 traces 与 metrics 共用的 OTLP 出口（Day 20 起直连 Collector，
// 由 Collector 统一分发到 Tempo / Prometheus；K8s 用环境变量 OTLP_ENDPOINT 覆盖）
type OTLPConfig struct {
	Endpoint string `mapstructure:"endpoint"`
}

type ServerConfig struct {
	GRPCPort    int    `mapstructure:"grpc_port"`
	MetricsPort int    `mapstructure:"metrics_port"`
	Mode        string `mapstructure:"mode"`
}

type DatabaseConfig struct {
	Host         string `mapstructure:"host"`
	Port         int    `mapstructure:"port"`
	User         string `mapstructure:"user"`
	Password     string `mapstructure:"password"`
	DBName       string `mapstructure:"dbname"`
	SSLMode      string `mapstructure:"sslmode"`
	MaxIdleConns int    `mapstructure:"max_idle_conns"`
	MaxOpenConns int    `mapstructure:"max_open_conns"`
}

type RedisConfig struct {
	Host     string `mapstructure:"host"`
	Port     int    `mapstructure:"port"`
	Password string `mapstructure:"password"`
	DB       int    `mapstructure:"db"`
}

type LogConfig struct {
	Level string `mapstructure:"level"`
}

// Day 27: ServiceAuthConfig 整体删除——service_name 先拆（服务自证），
// shared_secret 后拆（HMAC 信封降级为明文 metadata，见 docs/day27）。
// 用户上下文透传不走配置：internal/userctx 直读 gRPC metadata。

type VaultConfig struct {
	Addr     string `mapstructure:"addr"`
	KVPath   string `mapstructure:"kv_path"`
	Enabled  bool   `mapstructure:"enabled"`
}

func (d *DatabaseConfig) DSN() string {
	return fmt.Sprintf("host=%s user=%s password=%s dbname=%s port=%d sslmode=%s",
		d.Host, d.User, d.Password, d.DBName, d.Port, d.SSLMode)
}

func Load(path string) (*Config, error) {
	viper.SetConfigFile(path)
	viper.SetConfigType("yaml")

	if err := viper.ReadInConfig(); err != nil {
		return nil, fmt.Errorf("read config: %w", err)
	}

	var cfg Config
	if err := viper.Unmarshal(&cfg); err != nil {
		return nil, fmt.Errorf("unmarshal config: %w", err)
	}

	// 环境变量覆盖（K8s ConfigMap/Secret 注入优先）
	configenv.Str("DATABASE_HOST", &cfg.Database.Host)
	configenv.Int("DATABASE_PORT", &cfg.Database.Port)
	configenv.Str("DATABASE_USER", &cfg.Database.User)
	configenv.Str("DATABASE_PASSWORD", &cfg.Database.Password)
	configenv.Str("DATABASE_DBNAME", &cfg.Database.DBName)
	configenv.Str("DATABASE_SSLMODE", &cfg.Database.SSLMode)
	configenv.Str("REDIS_HOST", &cfg.Redis.Host)
	configenv.Int("REDIS_PORT", &cfg.Redis.Port)
	configenv.Int("REDIS_DB", &cfg.Redis.DB)
	// Day 27: SERVICE_AUTH_SECRET / SERVICE_AUTH_SERVICE_NAME 注入点已删
	// （HMAC 信封 + 服务自证整体拆除，见 docs/day27）
	configenv.Str("LOG_LEVEL", &cfg.Log.Level)
	configenv.Str("GIN_MODE", &cfg.Server.Mode)
	configenv.Str("OTLP_ENDPOINT", &cfg.OTLP.Endpoint)

	return &cfg, nil
}
