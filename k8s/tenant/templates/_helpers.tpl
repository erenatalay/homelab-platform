{{/*
Namespace name: <project>-<env>.

This pattern is used across the whole platform layer: Kyverno, SLO alerts and
RBAC look at this pattern and the namespace labels instead of listing namespace
names ONE BY ONE. If you change it, review those three places too.
*/}}
{{- define "tenant.namespace" -}}
{{- printf "%s-%s" .project .env -}}
{{- end -}}

{{- define "tenant.labels" -}}
app.kubernetes.io/part-of: {{ .Values.project }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
platform-lab.io/tenant: {{ .Values.project }}
{{- end -}}
