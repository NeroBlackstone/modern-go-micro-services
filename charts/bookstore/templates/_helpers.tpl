{{/*
bookstore.labels —— 资源级标准标签。
只加 metadata.labels，绝不动 spec.selector 和 pod 模板标签：
  · selector 不可变，改了 apply/upgrade 直接报错
  · pod 模板标签变了会触发无谓的滚动重启（Day 19 决策 5，见 02 篇）
用法：{{ include "bookstore.labels" (dict "root" . "name" "book-service") | nindent 4 }}
*/}}
{{- define "bookstore.labels" -}}
app.kubernetes.io/name: {{ .name }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/managed-by: {{ .root.Release.Service }}
app.kubernetes.io/part-of: bookstore
{{- end }}

{{/*
bookstore.checksums —— 配置哈希注解。
values 里的 config/secret 一变 → 注解值变 → Pod 模板变 → 自动滚动更新。
这是 Day 16 "sed 替换 PLACEHOLDER" 方案的 Helm 化替代：
不再需要 shell 里 file_hash + render 的手工流程（见 03 篇）。
用法：{{ include "bookstore.checksums" (dict "config" .Values.book.config "secret" .Values.book.secret) | nindent 8 }}
*/}}
{{- define "bookstore.checksums" -}}
checksum/config: {{ .config | toYaml | sha256sum | quote }}
checksum/secret: {{ .secret | toYaml | sha256sum | quote }}
{{- end }}
