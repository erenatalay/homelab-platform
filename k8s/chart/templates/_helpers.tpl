{{/*
Shared name and label generators. Defined in one place so selector and metadata
labels never drift apart — if they did, the Service couldn't find the pods.
*/}}

{{- define "service.name" -}}
{{- required "values.name is required (e.g. web, backend)" .Values.name -}}
{{- end -}}

{{- define "service.fullname" -}}
{{- include "service.name" . | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Selector labels NEVER CHANGE. Deployment/Service selectors are immutable, so
nothing variable like a version can go here — if it did, every release would
break the deployment.
*/}}
{{- define "service.selectorLabels" -}}
app.kubernetes.io/name: {{ include "service.name" . }}
{{- end -}}

{{- define "service.labels" -}}
{{ include "service.selectorLabels" . }}
app.kubernetes.io/version: {{ .Values.image.tag | default .Chart.AppVersion | quote }}
{{/* States the project — "who owns this workload". Kyverno `require-owner-labels`
     enforces it, and it answers "what is this, who deployed it" at 3 a.m.
     The tenant chart passes the value via the Application; it isn't
     repeated in the env files. */}}
app.kubernetes.io/part-of: {{ .Values.partOf | default "platform-lab" }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end -}}

{{/*
The running image. Falls back to Chart.appVersion if no tag is given.
"latest" is deliberately unsupported: you couldn't say which version is
running, nor roll back.
*/}}
{{- define "service.image" -}}
{{- $repo := required "values.image.repository is required" .Values.image.repository -}}
{{- $tag := .Values.image.tag | default .Chart.AppVersion -}}
{{- if eq $tag "latest" -}}
{{- fail "image.tag cannot be 'latest'. Pin a version (e.g. 1.0.42)." -}}
{{- end -}}
{{- /* With a digest the reference is immutable: what CI built and signed is exactly what runs.
     The tag stays in front for humans (`kubectl get pods`); the runtime uses the digest. It also
     keeps the signature webhook (platform/image-policies) from rewriting the image to a digest
     itself, which ArgoCD would see as drift on every sync. */ -}}
{{- with .Values.image.digest -}}
{{- if not (regexMatch "^sha256:[a-f0-9]{64}$" .) -}}
{{- fail (printf "invalid image.digest: %q (expected: sha256:<64 hex>)" .) -}}
{{- end -}}
{{- printf "%s:%s@%s" $repo $tag . -}}
{{- else -}}
{{- printf "%s:%s" $repo $tag -}}
{{- end -}}
{{- end -}}

{{/*
Database connection names, all derived from the CNPG Cluster name so the
shared chart never carries one project's names. See `database:` in values.yaml.
*/}}
{{- define "service.db.cluster" -}}
{{- required "database.cluster is required when database.enabled (the CNPG Cluster name)" .Values.database.cluster -}}
{{- end -}}

{{- define "service.db.secret" -}}
{{- .Values.database.secretName | default (printf "%s-app" (include "service.db.cluster" .)) -}}
{{- end -}}

{{- define "service.db.host" -}}
{{- .Values.database.host | default (printf "%s-rw" (include "service.db.cluster" .)) -}}
{{- end -}}

{{- define "service.db.directHost" -}}
{{- printf "%s-rw" (include "service.db.cluster" .) -}}
{{- end -}}

{{/*
The database connection environment, shared by the app and its migration init container.

Username and password come from a Secret (the values aren't in Git, only its NAME is): the one you
put in the vault (`make db-password`, copied by External Secrets) or, where none is configured, the
one CloudNativePG generates. They are passed as SEPARATE variables and the app builds the URL itself,
percent-encoding each part — composing `postgres://$(DB_USER):$(DB_PASSWORD)@…` here would break on a
password containing `@ : / ? # %`.
*/}}
{{- define "service.db.env" -}}
- name: DB_USER
  valueFrom:
    secretKeyRef: { name: {{ include "service.db.secret" . }}, key: username }
- name: DB_PASSWORD
  valueFrom:
    secretKeyRef: { name: {{ include "service.db.secret" . }}, key: password }
- name: DB_HOST
  value: {{ include "service.db.host" . | quote }}
- name: DB_PORT
  value: {{ .Values.database.port | quote }}
- name: DB_NAME
  value: {{ include "service.db.name" . | quote }}
{{- if .Values.database.schema }}
- name: PGOPTIONS
  value: "-c search_path={{ .Values.database.schema }}"
{{- end }}
{{- end -}}

{{- define "service.db.name" -}}
{{- .Values.database.name | default (required "database.name or partOf is required" .Values.partOf) -}}
{{- end -}}
