// Package configenv 用环境变量覆盖配置文件中的值。
// 用于 K8s ConfigMap/Secret 注入：环境变量存在且非空时覆盖 YAML 值，
// 否则保留配置文件中的值（本地开发不受影响）。
package configenv

import (
	"os"
	"strconv"
)

// Str 用非空环境变量覆盖 *dst
func Str(key string, dst *string) {
	if v := os.Getenv(key); v != "" {
		*dst = v
	}
}

// Int 用可解析的非空环境变量覆盖 *dst（无法解析时保留 YAML 值）
func Int(key string, dst *int) {
	v := os.Getenv(key)
	if v == "" {
		return
	}
	if n, err := strconv.Atoi(v); err == nil {
		*dst = n
	}
}
