{{/*
Pod template, kept in its own file so deployment.yaml stays readable. (It was
shared with an Argo Rollouts `Rollout` until canary was removed — ADR-0014.)

Indentation is DELIBERATELY preserved and `nindent` is NOT used at the call
site: there are already `nindent` calls inside, indenting once more from
outside doubles them and labels silently shift to the wrong level.
*/}}
{{- define "service.podTemplate" }}
  template:
    metadata:
      labels:
        {{- include "service.labels" . | nindent 8 }}
      annotations:
        # Restart pods when the ConfigMap changes. Without this, a config
        # change never reaches running pods and you hear "I changed it but
        # nothing happened".
        checksum/config: {{ include (print $.Template.BasePath "/configmap.yaml") . | sha256sum }}
    spec:
      # Its own identity instead of the shared `default` — rationale in serviceaccount.yaml
      serviceAccountName: {{ include "service.fullname" . }}
      automountServiceAccountToken: false
      {{- with .Values.image.pullSecrets }}
      imagePullSecrets:
        {{- range . }}
        - name: {{ . }}
        {{- end }}
      {{- end }}
      {{- with .Values.priorityClassName }}
      priorityClassName: {{ . }}
      {{- end }}
      securityContext:
        runAsNonRoot: true
        # Numeric IDs: with a named USER in the image (e.g. `app`) the kubelet can't
        # verify runAsNonRoot and refuses to start the pod. fsGroup makes the PVC
        # writable for this user.
        runAsUser: {{ .Values.podSecurity.uid }}
        runAsGroup: {{ .Values.podSecurity.gid }}
        fsGroup: {{ .Values.podSecurity.gid }}
        seccompProfile:
          type: RuntimeDefault
      {{- if .Values.scheduling.requiredNodeLabels }}
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
              - matchExpressions:
                {{- range $key, $value := .Values.scheduling.requiredNodeLabels }}
                  - key: {{ $key | quote }}
                    operator: In
                    values: [{{ $value | quote }}]
                {{- end }}
      {{- end }}
      {{- if and .Values.database.enabled .Values.database.migrate.enabled }}
      # Schema migrations (`prisma migrate deploy`) BEFORE the app starts, in their own container:
      # the CLI peaks at ~200 MB for about a second, which would sit on top of the app inside its
      # memory limit. It retries until the database answers (the first CNPG boot takes a minute or
      # two) and is safe with several replicas: Prisma takes an advisory lock.
      initContainers:
        - name: migrate
          image: {{ include "service.image" . }}
          imagePullPolicy: {{ .Values.image.pullPolicy }}
          command:
            - sh
            - -c
            - |
              # An image from before the Postgres change has no Prisma: it keeps its data in a file
              # and ignores DATABASE_URL, so there is nothing to migrate. Without this the pod would
              # sit in Init forever during the window between this chart and the first new image.
              if [ ! -f node_modules/prisma/build/index.js ]; then
                echo "no prisma in the image (old version): migration skipped"
                exit 0
              fi
              prisma="node node_modules/prisma/build/index.js"
              while true; do
                if out=$($prisma migrate deploy 2>&1); then echo "$out"; break; fi
                echo "$out"
                {{- if .Values.database.migrate.baseline }}
                # First adoption of a database that already has the tables (created before Prisma):
                # Prisma refuses a non-empty database it has never migrated (P3005). The baseline
                # migration describes exactly those tables, so mark it applied instead of running it.
                case "$out" in
                  *P3005*)
                    echo "database has data but no Prisma history: marking {{ .Values.database.migrate.baseline }} as applied"
                    $prisma migrate resolve --applied {{ .Values.database.migrate.baseline | quote }} || true
                    continue ;;
                esac
                {{- end }}
                echo "database not ready or migration failed; retrying in 3 s"
                sleep 3
              done
          env:
            {{- include "service.db.env" . | nindent 12 }}
            # The root filesystem is read-only; the CLI wants a home and a cache directory.
            - { name: HOME, value: /tmp }
            - { name: CHECKPOINT_DISABLE, value: "1" }
            - { name: PRISMA_HIDE_UPDATE_MESSAGE, value: "1" }
          resources:
            {{- toYaml .Values.database.migrate.resources | nindent 12 }}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      {{- end }}
      containers:
        - name: app
          image: {{ include "service.image" . }}
          imagePullPolicy: {{ .Values.image.pullPolicy }}
          ports:
            - name: http
              containerPort: {{ .Values.containerPort }}
          resources:
            {{- toYaml .Values.resources | nindent 12 }}

          # startup : keeps liveness from killing a slow-starting pod too early
          # liveness: only "is the process stuck" — does NOT check dependencies
          # readiness: are dependencies ready; on failure it's removed from traffic,
          #            but the pod isn't killed
          startupProbe:
            httpGet: { path: {{ .Values.probes.liveness }}, port: http }
            periodSeconds: 3
            failureThreshold: 20
          livenessProbe:
            httpGet: { path: {{ .Values.probes.liveness }}, port: http }
            periodSeconds: 10
            failureThreshold: 3
          readinessProbe:
            httpGet: { path: {{ .Values.probes.readiness }}, port: http }
            periodSeconds: 5
            failureThreshold: 2

          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]

          env:
            - name: APP_ENV
              valueFrom:
                fieldRef: { fieldPath: metadata.namespace }
            - name: APP_VERSION
              value: {{ .Values.image.tag | default .Chart.AppVersion | quote }}
            {{- range .Values.secretEnv }}
            - name: {{ .name }}
              valueFrom:
                secretKeyRef:
                  name: {{ .secretName }}
                  key: {{ .key }}
                  {{- if .optional }}
                  # The pod starts without it (the feature stays off) instead of CreateContainerConfigError.
                  optional: true
                  {{- end }}
            {{- end }}
            {{- if .Values.database.enabled }}
            {{- include "service.db.env" . | nindent 12 }}
            - name: DB_POOL_MAX
              value: {{ .Values.database.poolMax | quote }}
            {{- end }}
          envFrom:
            - configMapRef:
                name: {{ include "service.fullname" . }}

          # ── preStop: closes the shutdown race ──────────────────────────
          # When a pod is deleted, two things happen AT THE SAME TIME:
          #   1. kubelet sends SIGTERM to the container
          #   2. the endpoint controller removes the pod from the Service
          # It takes a few hundred ms for (2) to propagate cluster-wide
          # (kube-proxy/ingress rules). Requests arriving in that window go to
          # the shutting-down pod and get a 502 — a few lost requests per deploy.
          #
          # preStop delays SIGTERM: it waits until the pod is out of traffic.
          # The app keeps serving requests during this time.
          lifecycle:
            preStop:
              # Native sleep (Kubernetes >= 1.30): distroless images have no sleep binary.
              sleep:
                seconds: {{ .Values.preStopSeconds }}

          volumeMounts:
            - name: tmp
              mountPath: /tmp
            {{- range $i, $p := .Values.writablePaths }}
            - name: writable-{{ $i }}
              mountPath: {{ $p }}
            {{- end }}
            {{- if .Values.persistence.enabled }}
            - name: data
              mountPath: {{ .Values.persistence.mountPath }}
            {{- end }}

      # ── DNS: the ndots trap ────────────────────────────────────────
      # Kubernetes default is `ndots:5`. Meaning: any name with fewer than 5 dots
      # is tried FIRST with the search domains.
      #
      # What happens for `s3.amazonaws.com` (2 dots):
      #   s3.amazonaws.com.<ns>.svc.cluster.local   NXDOMAIN
      #   s3.amazonaws.com.svc.cluster.local        NXDOMAIN
      #   s3.amazonaws.com.cluster.local            NXDOMAIN
      #   s3.amazonaws.com.lab.internal             NXDOMAIN
      #   s3.amazonaws.com                          ← finally
      # 5 queries for a single resolution; 10 with IPv4+IPv6. On every call
      # to an external service. This is the known number one source of CoreDNS
      # load and "it gets slow now and then" complaints.
      #
      # With ndots:2, short in-cluster names (`backend`, 0 dots) still resolve
      # via the search domains; external addresses go straight out.
      dnsConfig:
        options:
          - name: ndots
            value: "2"
          # If a query doesn't return within 1 s, retry; don't wait 5 s.
          - name: timeout
            value: "1"
          - name: attempts
            value: "3"
          # Send A and AAAA queries in parallel: on a cluster without IPv6,
          # waiting for AAAA sequentially adds latency to every resolution.
          - name: single-request-reopen

      # The only writable place while readOnlyRootFilesystem is on.
      volumes:
        - name: tmp
          emptyDir: {}
        {{- range $i, $p := .Values.writablePaths }}
        - name: writable-{{ $i }}
          emptyDir: {}
        {{- end }}
        {{- if .Values.persistence.enabled }}
        - name: data
          persistentVolumeClaim:
            claimName: {{ include "service.fullname" . }}-data
        {{- end }}

      # Don't lose every replica when a single node goes down.
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: ScheduleAnyway
          labelSelector:
            matchLabels:
              {{- include "service.selectorLabels" . | nindent 14 }}

      terminationGracePeriodSeconds: {{ .Values.terminationGracePeriodSeconds }}
{{- end -}}
