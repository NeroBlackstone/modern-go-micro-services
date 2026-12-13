{{/*
monitoring.labels —— 资源级标准标签（与 charts/bookstore 同款约定）。
只加 metadata.labels，绝不动 spec.selector 和 pod 模板标签（Day 19 决策 5）。
用法：{{ include "monitoring.labels" (dict "root" . "name" "prometheus") | nindent 4 }}
*/}}
{{- define "monitoring.labels" -}}
app.kubernetes.io/name: {{ .name }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/managed-by: {{ .root.Release.Service }}
app.kubernetes.io/part-of: monitoring
{{- end }}
