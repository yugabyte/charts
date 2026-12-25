{{- define "drainGuard.selectorLabels" -}}
app.kubernetes.io/name: drain-guard
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "drainGuard.labels" -}}
{{ include "drainGuard.selectorLabels" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
yugabyte.io/universe-uuid: {{ required "universeId is required" .Values.universeId | quote }}
{{- end -}}

{{- define "drainGuard.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{ .Values.serviceAccount.name | default .Release.Name }}
{{- else -}}
{{ required "serviceAccount.name is required when serviceAccount.create is false" .Values.serviceAccount.name }}
{{- end -}}
{{- end -}}

{{/*
The generated and cert-manager Secrets have different names because Helm cannot take over a Secret
that cert-manager created.
*/}}
{{- define "drainGuard.webhookTlsSecret" -}}
{{- if .Values.webhook.existingTlsSecret -}}
{{ .Values.webhook.existingTlsSecret }}
{{- else if .Values.webhook.certManager.enabled -}}
{{ .Release.Name }}-cm-tls
{{- else -}}
{{ .Release.Name }}-tls
{{- end -}}
{{- end -}}

{{/*
Changes with the CA and the database password, which drain-guard reads only at startup, so that the
next upgrade restarts the pods. Its hash is public in the pod annotations, so the password is
represented by its Secret's version, which is empty under helm template because that cannot read the
cluster.
*/}}
{{- define "drainGuard.startupCredentials" -}}
{{- with .Values.dbTls.caCert }}
ca: {{ . }}
{{- end }}
{{- if ne .Values.db.auth "cert" }}
{{- with lookup "v1" "Secret" .Release.Namespace .Values.db.passwordSecret.name }}
password: {{ .metadata.uid }} {{ .metadata.resourceVersion }}
{{- end }}
{{- end }}
{{- end -}}

{{- define "drainGuard.args" -}}
{{- $v := .Values -}}
- start
- --listen=:10250
- --tls-cert=/opt/drain-guard/webhook-tls/tls.crt
- --tls-key=/opt/drain-guard/webhook-tls/tls.key
- {{ printf "--universe-id=%s" (required "universeId is required" $v.universeId) | quote }}
- {{ printf "--cluster=%s" (required "cluster is required" $v.cluster) | quote }}
- {{ printf "--guarded-pod-name-regex=%s" (required "guardedPodNameRegex is required" $v.guardedPodNameRegex) | quote }}
{{- with $v.podAddressTemplate }}
- {{ printf "--pod-address-template=%s" . | quote }}
{{- end }}
{{- with $v.clusterDomain }}
- {{ printf "--cluster-domain=%s" . | quote }}
{{- end }}
- {{ printf "--master-rpc-addresses=%s" (required "master.rpcAddresses is required" $v.master.rpcAddresses) | quote }}
- {{ printf "--master-http-addresses=%s" (required "master.httpAddresses is required" $v.master.httpAddresses) | quote }}
- --master-min-available={{ $v.master.minAvailable | int }}
- --tserver-min-available={{ $v.tserver.minAvailable | int }}
{{- if and $v.dbTls.caCert $v.dbTls.nodeToNode }}
- --yb-admin-certs-dir=/opt/drain-guard/universe-ca
{{- end }}
- --db-auth={{ $v.db.auth }}
{{- if eq $v.db.auth "local" }}
- {{ printf "--db-local-socket=%s" (required "db.localSocket is required when db.auth is local" $v.db.localSocket) | quote }}
- --db-exec-namespace={{ .Release.Namespace }}
{{- else }}
- {{ printf "--db-hosts=%s" (required (printf "db.hosts is required when db.auth is %s" $v.db.auth) $v.db.hosts) | quote }}
{{- with $v.db.sslMode }}
- --db-sslmode={{ . }}
{{- end }}
{{- if $v.dbTls.caCert }}
- --db-sslrootcert=/opt/drain-guard/universe-ca/ca.crt
{{- end }}
{{- end }}
{{- if eq $v.db.auth "cert" }}
- --db-sslcert=/opt/drain-guard/db-client/tls.crt
- --db-sslkey=/opt/drain-guard/db-client/tls.key
{{- else }}
- --db-password-file=/opt/drain-guard/db-password/password
{{- end }}
{{- range $flag, $value := $v.config }}
- {{ printf "--%s=%v" $flag $value | quote }}
{{- end }}
{{- end -}}
