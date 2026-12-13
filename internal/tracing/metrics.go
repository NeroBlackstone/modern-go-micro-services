package tracing

import (
	"context"
	"fmt"
	"time"

	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/exporters/otlp/otlpmetric/otlpmetrichttp"
	sdkmetric "go.opentelemetry.io/otel/sdk/metric"
	"go.opentelemetry.io/otel/sdk/resource"
	semconv "go.opentelemetry.io/otel/semconv/v1.41.0"
)

// InitMeterProvider 初始化 OTel MeterProvider，通过 OTLP HTTP 推送指标。
// Day 20 起指标不再走 Prometheus 抓取（原 prometheus exporter + /metrics），
// 而是推给 OTel Collector，由 Collector 统一分发到 Prometheus / Tempo 等后端——
// traces 与 metrics 共用同一个 endpoint（cfg.OTLP.Endpoint）。
// 返回 shutdown 函数用于优雅关闭
func InitMeterProvider(serviceName, environment, endpoint string) (func(context.Context) error, error) {
	// 创建 OTLP HTTP metrics exporter（endpoint 形如 "otelcol:4318"）
	exporter, err := otlpmetrichttp.New(
		context.Background(),
		otlpmetrichttp.WithEndpoint(endpoint),
		otlpmetrichttp.WithInsecure(),
	)
	if err != nil {
		return nil, fmt.Errorf("failed to create otlp metric exporter: %w", err)
	}

	// 创建 resource
	res := resource.NewWithAttributes(
		semconv.SchemaURL,
		semconv.ServiceNameKey.String(serviceName),
		semconv.DeploymentEnvironmentNameKey.String(environment),
	)

	// PeriodicReader 定时推送（15s，对齐原 scrape_interval 的观测粒度）
	mp := sdkmetric.NewMeterProvider(
		sdkmetric.WithReader(sdkmetric.NewPeriodicReader(
			exporter,
			sdkmetric.WithInterval(15*time.Second),
		)),
		sdkmetric.WithResource(res),
	)
	otel.SetMeterProvider(mp)

	return mp.Shutdown, nil
}
