{{- define "yugabyte.drainGuard.name" -}}
{{- printf "%s-drain-guard" (include "yugabyte.fullname" .) -}}
{{- end -}}

{{- define "yugabyte.drainGuard.selectorLabels" -}}
app.kubernetes.io/name: drain-guard
app.kubernetes.io/instance: {{ .Release.Name | quote }}
{{- end -}}

{{/*
YugabyteDB Anywhere counts every pod with the "release" label as a master or tserver, so the
drain-guard pods must not have it.
*/}}
{{- define "yugabyte.drainGuard.podLabels" -}}
{{- $labels := include "yugabyte.labels" . | fromYaml -}}
{{- toYaml (merge (include "yugabyte.drainGuard.selectorLabels" . | fromYaml) (omit $labels "release" "app")) -}}
{{- end -}}

{{- define "yugabyte.drainGuard.labels" -}}
{{- $own := include "yugabyte.drainGuard.selectorLabels" . | fromYaml -}}
{{- $_ := set $own "yugabyte.io/universe-uuid" (required "drainGuard.universeId is required" .Values.drainGuard.universeId) -}}
{{- toYaml (merge $own (include "yugabyte.labels" . | fromYaml)) -}}
{{- end -}}

{{- define "yugabyte.drainGuard.serviceAccountName" -}}
{{- with .Values.drainGuard.serviceAccount -}}
{{- if .create -}}
{{ .name | default (include "yugabyte.drainGuard.name" $) }}
{{- else -}}
{{ required "drainGuard.serviceAccount.name is required when drainGuard.serviceAccount.create is false" .name }}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
The generated and cert-manager Secrets have different names because Helm cannot take over a Secret
that cert-manager created.
*/}}
{{- define "yugabyte.drainGuard.webhookTlsSecret" -}}
{{- $webhook := .Values.drainGuard.webhook -}}
{{- if $webhook.existingTlsSecret -}}
{{ $webhook.existingTlsSecret }}
{{- else if $webhook.certManager.enabled -}}
{{ include "yugabyte.drainGuard.name" . }}-cm-tls
{{- else -}}
{{ include "yugabyte.drainGuard.name" . }}-tls
{{- end -}}
{{- end -}}

{{/*
Changes with the CA and the database password, which drain-guard reads only at startup. Its hash is
public in the pod annotations, so the password is represented by its Secret's version, which is
empty under helm template because that cannot read the cluster.
*/}}
{{- define "yugabyte.drainGuard.startupCredentials" -}}
{{- if .Values.tls.enabled }}
ca: {{ .Values.tls.rootCA.cert }}
{{- end }}
{{- if ne .Values.drainGuard.db.auth "cert" }}
{{- with lookup "v1" "Secret" .Release.Namespace .Values.drainGuard.db.passwordSecret.name }}
password: {{ .metadata.uid }} {{ .metadata.resourceVersion }}
{{- end }}
{{- end }}
{{- end -}}

{{/* The names of this release's master and tserver pods. */}}
{{- define "yugabyte.drainGuard.releasePodNameRegex" -}}
{{- $prefix := .Values.oldNamingStyle | ternary "" (printf "%s-" (include "yugabyte.fullname" .) | regexQuoteMeta) -}}
{{- printf `^%syb-(master|tserver)(-\d+)?-\d+$` $prefix -}}
{{- end -}}

{{- define "yugabyte.drainGuard.masterRpcAddresses" -}}
{{- if .Values.masterAddresses -}}
{{ .Values.masterAddresses }}
{{- else -}}
{{- $vars := include "yugabyte.stsIndexVars" (dict "serviceName" "yb-masters" "root" .) | fromYaml -}}
{{- include "yugabyte.master_addresses" (dict "root" . "vars" $vars) | replace "${NAMESPACE}" .Release.Namespace -}}
{{- end -}}
{{- end -}}

{{- define "yugabyte.drainGuard.masterHttpAddresses" -}}
{{- if .Values.drainGuard.masterHttpAddresses -}}
{{ .Values.drainGuard.masterHttpAddresses }}
{{- else -}}
{{- $port := "" -}}
{{- range .Values.Services }}{{ if eq .name "yb-masters" }}{{ $port = index .ports "http-ui" }}{{ end }}{{ end -}}
{{- regexReplaceAll `:\d+(,|$)` (include "yugabyte.drainGuard.masterRpcAddresses" .) (printf ":%v${1}" $port) -}}
{{- end -}}
{{- end -}}

{{/*
The socket is named after the port YSQL binds to. With connection pooling that is not the port clients
use, so pgsql_proxy_bind_address wins over the Service's port.
*/}}
{{- define "yugabyte.drainGuard.localSocket" -}}
{{- if .Values.drainGuard.db.localSocket -}}
{{ .Values.drainGuard.db.localSocket }}
{{- else -}}
{{- $address := "" -}}
{{- range .Values.Services }}{{ if eq .name "yb-tservers" }}{{ $address = index .ports "tcp-ysql-port" }}{{ end }}{{ end -}}
{{- $port := regexFind `\d+$` (dig "pgsql_proxy_bind_address" $address .Values.gflags.tserver | toString) -}}
{{- printf "/tmp/.yb.*:%s/.s.PGSQL.%s" $port $port -}}
{{- end -}}
{{- end -}}

{{- define "yugabyte.drainGuard.args" -}}
{{- $dg := .Values.drainGuard -}}
{{- $tls := .Values.tls -}}
- start
- --listen=:10250
- --tls-cert=/opt/drain-guard/webhook-tls/tls.crt
- --tls-key=/opt/drain-guard/webhook-tls/tls.key
- {{ printf "--universe-id=%s" (required "drainGuard.universeId is required" $dg.universeId) | quote }}
- {{ printf "--cluster=%s" (required "drainGuard.cluster is required" $dg.cluster) | quote }}
- {{ printf "--guarded-pod-name-regex=%s" ($dg.guardedPodNameRegex | default (include "yugabyte.drainGuard.releasePodNameRegex" .)) | quote }}
{{- with $dg.podAddressTemplate }}
- {{ printf "--pod-address-template=%s" . | quote }}
{{- end }}
- {{ printf "--cluster-domain=%s" .Values.domainName | quote }}
- {{ printf "--master-rpc-addresses=%s" (include "yugabyte.drainGuard.masterRpcAddresses" .) | quote }}
- {{ printf "--master-http-addresses=%s" (include "yugabyte.drainGuard.masterHttpAddresses" .) | quote }}
- --master-min-available={{ $dg.masterMinAvailable | int }}
- --tserver-min-available={{ $dg.tserverMinAvailable | int }}
{{- if and $tls.enabled $tls.nodeToNode }}
- --yb-admin-certs-dir=/opt/drain-guard/universe-ca
{{- end }}
- --db-auth={{ $dg.db.auth }}
{{- if eq $dg.db.auth "local" }}
- {{ printf "--db-local-socket=%s" (include "yugabyte.drainGuard.localSocket" .) | quote }}
- --db-exec-namespace={{ .Release.Namespace }}
{{- else }}
- {{ printf "--db-hosts=%s" (required (printf "drainGuard.db.hosts is required when drainGuard.db.auth is %s" $dg.db.auth) $dg.db.hosts) | quote }}
{{- if and $tls.enabled $tls.clientToServer }}
- --db-sslrootcert=/opt/drain-guard/universe-ca/ca.crt
{{- with $dg.db.sslMode }}
- --db-sslmode={{ . }}
{{- end }}
{{- else }}
- --db-sslmode=disable
{{- end }}
{{- end }}
{{- if eq $dg.db.auth "cert" }}
- --db-sslcert=/opt/drain-guard/db-client/tls.crt
- --db-sslkey=/opt/drain-guard/db-client/tls.key
{{- else }}
- --db-password-file=/opt/drain-guard/db-password/password
{{- end }}
{{- range $flag, $value := $dg.config }}
- {{ printf "--%s=%v" $flag $value | quote }}
{{- end }}
{{- end -}}
