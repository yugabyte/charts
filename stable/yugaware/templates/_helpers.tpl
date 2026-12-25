{{/* vim: set filetype=mustache: */}}
{{/*
Expand the name of the chart.
*/}}
{{- define "yugaware.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "yugaware.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "yugaware.chart" -}}
{{- printf "%s" .Chart.Name | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Implements customization for the registry for component images.

The preference is to use the image.commonRegistry field first if it is set.
Otherwise the local registry override for each image is used if set, for ex: image.postgres.registry

In both cases, the image name and tag can be customized by using the overrides for each image, for ex: image.postgres.name
*/}}
{{- define "full_image" -}}
  {{- $specific_registry := (get (get .root.Values.image .containerName) "registry") -}}
  {{- if not (empty .root.Values.image.commonRegistry) -}}
    {{- $specific_registry = .root.Values.image.commonRegistry -}}
  {{- end -}}
 {{- if not (empty $specific_registry) -}}
    {{- $specific_registry = printf "%s/" $specific_registry -}}
  {{- end -}}
  {{- $specific_name := (toString (get (get .root.Values.image .containerName) "name")) -}}
  {{- $specific_tag := (toString (get (get .root.Values.image .containerName) "tag")) -}}
  {{- printf "%s%s:%s" $specific_registry $specific_name $specific_tag  -}}
{{- end -}}

{{/*
Implements customization for the registry for the yugaware docker image.

The preference is to use the image.commonRegistry field first if it is set.
Otherwise the image.repository field is used.

In both cases, image.tag can be used to customize the tag of the yugaware image.
*/}}
{{- define "full_yugaware_image" -}}
  {{- $specific_registry := .Values.image.repository -}}
  {{- if not (empty .Values.image.commonRegistry) -}}
    {{- $specific_registry = printf "%s/%s" .Values.image.commonRegistry "yugabyte/yugaware" -}}
  {{- end -}}
  {{- $specific_tag := (toString .Values.image.tag) -}}
  {{- printf "%s:%s" $specific_registry $specific_tag  -}}
{{- end -}}

{{/*
Get or generate PG password
Source - https://github.com/helm/charts/issues/5167#issuecomment-843962731
*/}}
{{- define "getOrGeneratePassword" }}
{{- $len := (default 8 .Length) | int -}}
{{- $existing := index ((lookup "v1" .Kind .Namespace .Name).data | default dict) .Key -}}
{{- if $existing }}
{{- $existing -}}
{{- else if (eq (lower .Kind) "secret") -}}
{{- randAlphaNum $len | b64enc -}}
{{- else -}}
{{- randAlphaNum $len -}}
{{- end -}}
{{- end -}}

{{/*
Similar to getOrGeneratePassword but written for migration from
ConfigMap to Secret. Secret is given precedence, and then the upgrade
case of ConfigMap to Secret is handled.
TODO: remove this after few releases i.e. once all old platform
installations are upgraded, and use getOrGeneratePassword.
*/}}
{{- define "getOrGeneratePasswordConfigMapToSecret" }}
{{- $len := (default 8 .Length) | int -}}
{{- /* Keyed on the entry, not the object: a key added in a later chart version (keystore_password
when TLS is turned on by upgrade) is missing from an existing Secret and must still be generated. */ -}}
{{- $existing := index ((lookup "v1" "Secret" .Namespace .Name).data | default dict) .Key -}}
{{- if $existing }}
{{- $existing -}}
{{- else -}}
{{- $existing = index ((lookup "v1" "ConfigMap" .Namespace .Name).data | default dict) .Key -}}
{{- if $existing }}
{{- $existing | b64enc -}}
{{- else -}}
{{- randAlphaNum $len | b64enc -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
The bundled PostgreSQL password, base64-encoded, for the global-config Secret and the pre-upgrade
hooks. Generated once and kept, except on a FIPS upgrade of one shorter than 14 bytes - the
8-character password charts before 2.31 generated: the PostgreSQL driver derives its SCRAM key
through the FIPS module, which rejects it. Such a password is replaced, and the pg-password-update
hook sets the new one in the database before the Secret is applied. Memoized in .Values so that
every template of a render gets the same value.
*/}}
{{- define "yugaware.postgresPassword" -}}
{{- if not (hasKey .Values "_postgresPassword") }}
  {{- $current := include "getOrGeneratePasswordConfigMapToSecret" (dict "Namespace" .Release.Namespace "Name" (printf "%s-yugaware-global-config" .Release.Name) "Key" "postgres_password" "Length" 16) }}
  {{- $rotate := and .Values.yugaware.fips.enabled .Release.IsUpgrade (not .Values.useYugabyteDB) (not .Values.postgres.external.host) (lt (len (b64dec $current)) 14) }}
  {{- $_ := set .Values "_postgresPassword" (dict "value" ($rotate | ternary (randAlphaNum 16 | b64enc) $current) "rotated" $rotate) }}
{{- end }}
{{- .Values._postgresPassword.value -}}
{{- end -}}

{{/*
"true" when this render replaces the bundled PostgreSQL password (see yugaware.postgresPassword).
*/}}
{{- define "yugaware.postgresPasswordRotated" -}}
{{- $_ := include "yugaware.postgresPassword" . -}}
{{- if .Values._postgresPassword.rotated }}true{{ end -}}
{{- end -}}

{{/*
Secret the pre-upgrade hooks read the database password from: hooks run before the global-config
Secret is updated, so a replaced password reaches them through a hook Secret of its own.
*/}}
{{- define "yugaware.hookPostgresPasswordSecret" -}}
{{- if include "yugaware.postgresPasswordRotated" . -}}
{{ .Release.Name }}-yugaware-pg-password-rotation
{{- else -}}
{{ .Release.Name }}-yugaware-global-config
{{- end -}}
{{- end -}}

{{/*
Make list of allowed CORS origins
*/}}
{{- define "allowedCorsOrigins" -}}
[
{{- range .Values.yugaware.additionAllowedCorsOrigins -}}
{{- . | quote }},
{{- end -}}
{{- if .Values.tls.enabled -}}
"https://{{ .Values.tls.hostname }}"
{{- else -}}
"http://{{ .Values.tls.hostname }}"
{{- end -}}
]
{{- end -}}

{{/*
Get or generate server cert and key
*/}}
{{- define "getOrCreateServerCert" -}}
{{- $root := .Root -}}
{{- if and $root.Values.tls.certificate $root.Values.tls.key -}}
server.key: {{ $root.Values.tls.key }}
server.crt: {{ $root.Values.tls.certificate }}
  {{- if $root.Values.tls.ca_certificate -}}
ca.crt: {{ $root.Values.tls.ca_certificate }}
  {{- end -}}
{{- else -}}
  {{- $result := (lookup "v1" "Secret" .Namespace .Name).data -}}
  {{- if and $result (index $result "server.pem") (index $result "ca.pem") -}}
server.key: {{ index $result "server.key" }}
server.crt: {{ index $result "server.crt" }}
ca.crt: {{ index $result "ca.crt" }}
  {{- else -}}
    {{- $caCert := genCA $root.Values.tls.hostname 3650 -}}
    {{- $cert := genSignedCert $root.Values.tls.hostname nil nil 3650 $caCert -}}
server.key: {{ $cert.Key | b64enc }}
server.crt: {{ $cert.Cert | b64enc }}
ca.crt: {{ $caCert.Cert | b64enc }}
  {{- end -}}
{{- end -}}
{{- end -}}

{{/*
Get or generate server key cert in pem format
*/}}
{{- define "getOrCreateServerPem" -}}
{{- $root := .Root -}}
{{- if and $root.Values.tls.certificate $root.Values.tls.key -}}
{{- $decodedKey := $root.Values.tls.key | b64dec -}}
{{- $decodedCert := $root.Values.tls.certificate | b64dec -}}
{{- $serverPemContentTemp := ( printf "%s\n%s" $decodedKey $decodedCert ) -}}
{{- $serverPemContent := $serverPemContentTemp | b64enc -}}
  {{- if $root.Values.tls.ca_certificate -}}
    {{- $caPemContent := $root.Values.tls.ca_certificate -}}
ca.pem: {{ $caPemContent }}
  {{- end}}
server.pem: {{ $serverPemContent }}
{{- else -}}
  {{- $result := (lookup "v1" "Secret" .Namespace .Name).data -}}
    {{- if and $result (index $result "server.pem") (index $result "ca.pem") -}}
    {{- $serverPemContent := ( index $result "server.pem" ) -}}
    {{- $caPemContent := ( index $result "ca.pem" ) -}}
ca.pem: {{ $caPemContent }}
server.pem: {{ $serverPemContent }}
  {{- else -}}
    {{- $caCert := genCA $root.Values.tls.hostname 3650 -}}
    {{- $cert := genSignedCert $root.Values.tls.hostname nil nil 3650 $caCert -}}
    {{- $serverPemContentTemp := ( printf "%s\n%s" $cert.Key $cert.Cert ) -}}
    {{- $serverPemContent := $serverPemContentTemp | b64enc -}}
    {{- $caPemContentTemp := ( printf "%s" $caCert.Cert ) -}}
    {{- $caPemContent := $caPemContentTemp | b64enc -}}
server.pem: {{ $serverPemContent }}
ca.pem: {{ $caPemContent }}
  {{- end -}}
{{- end -}}
{{- end -}}

{{/*
Check export of nss_wrapper environment variables required
*/}}
{{- define "checkNssWrapperExportRequired" -}}
  {{- if .Values.securityContext.enabled -}}
    {{- if and (ne (int .Values.securityContext.runAsUser) 0) (ne (int .Values.securityContext.runAsUser) 10001) -}}
      {{- printf "true" -}}
    {{- end -}}
  {{- else -}}
      {{- printf "false" -}}
  {{- end -}}
{{- end -}}

{{/*
Check if the init-permissions init container should run.
It must run for every non-root case: either the pod-level securityContext is
enabled (general non-root), or we are on OpenShift where securityContext is
disabled but an arbitrary non-root UID is assigned by the platform (OCP).
It is independent of Prometheus.
*/}}
{{- define "checkInitPermissionsRequired" -}}
  {{- if or .Values.securityContext.enabled .Values.ocpCompatibility.enabled -}}
    {{- printf "true" -}}
  {{- else -}}
    {{- printf "false" -}}
  {{- end -}}
{{- end -}}

{{/*
Whether the containers that write to the volume run as root: with securityContext and
containerSecurityContext both disabled, outside OpenShift (where the SCC picks the UID).
The volume, and data written by releases from before the non-root images, belong to
root, so these containers run as root as they did then; Postgres and the major-version
migration still drop to the data owner. Other containers, and user sidecars, keep their
image's user. There is no fsGroup, so enabling securityContext later still gets the
kubelet's one-time regroup of the volume. When containerSecurityContext is enabled, its
user wins: these containers take getSecurityContext instead, never root.
*/}}
{{- define "yugaware.runAsRoot" -}}
  {{- if and (not .Values.securityContext.enabled) (not .Values.containerSecurityContext.enabled) (not .Values.ocpCompatibility.enabled) -}}
    {{- printf "true" -}}
  {{- else -}}
    {{- printf "false" -}}
  {{- end -}}
{{- end -}}


{{/*
  Verify the extraVolumes and extraVolumeMounts mappings.
  Every extraVolumes should have extraVolumeMounts
*/}}
{{- define "yugaware.isExtraVolumesMappingExists" -}}
  {{- $lenExtraVolumes := len .extraVolumes -}}
  {{- $lenExtraVolumeMounts := len .extraVolumeMounts -}}

  {{- if and (eq $lenExtraVolumeMounts 0) (gt $lenExtraVolumes 0) -}}
    {{- fail "You have not provided the extraVolumeMounts for extraVolumes." -}}
  {{- else if and (eq $lenExtraVolumes 0) (gt $lenExtraVolumeMounts 0) -}}
    {{- fail "You have not provided the extraVolumes for extraVolumeMounts." -}}
  {{- else if and (gt $lenExtraVolumes 0) (gt $lenExtraVolumeMounts 0) -}}
      {{- $volumeMountsList := list -}}
      {{- range .extraVolumeMounts -}}
        {{- $volumeMountsList = append $volumeMountsList .name -}}
      {{- end -}}

      {{- $volumesList := list -}}
      {{- range .extraVolumes -}}
        {{- $volumesList = append $volumesList .name -}}
      {{- end -}}

      {{- range $volumesList -}}
        {{- if not (has . $volumeMountsList) -}}
          {{- fail (printf "You have not provided the extraVolumeMounts for extraVolume %s" .) -}}
        {{- end -}}
      {{- end -}}

      {{- range $volumeMountsList -}}
        {{- if not (has . $volumesList) -}}
          {{- fail (printf "You have not provided the extraVolumes for extraVolumeMounts %s" .) -}}
        {{- end -}}
      {{- end -}}
  {{- end -}}
{{- end -}}

{{/*
  Get Security Context.
*/}}
{{- define "getSecurityContext" }}
securityContext:
  runAsUser: {{ required "runAsUser cannot be empty" .Values.containerSecurityContext.runAsUser }}
  {{- if ne .Values.containerSecurityContext.runAsGroup nil }}
  runAsGroup: {{ .Values.containerSecurityContext.runAsGroup }}
  {{- else }}
  runAsGroup: {{ .Values.containerSecurityContext.runAsUser }}
  {{- end }}
  runAsNonRoot: {{ .Values.containerSecurityContext.runAsNonRoot }}
  {{- if .Values.containerSecurityContext.additionalSettings }}
{{ toYaml .Values.containerSecurityContext.additionalSettings | indent 2}}
  {{- end }}
{{- end -}}

{{/*
  Get TServer/Master flags to start yugabyted.
*/}}
{{- define "getYbdbFlags" -}}
  {{- $flagsList := "" -}}
  {{- if .flags -}}
  {{- range $key, $value := .flags -}}
  {{- if not $flagsList -}}
  {{- $flagsList = printf "%s=%v" $key $value -}}
  {{- else -}}
  {{- $flagsList = printf "%s,%s=%v" $flagsList $key $value -}}
  {{- end -}}
  {{- end -}}
  {{- end -}}
  {{- printf $flagsList -}}

{{- end -}}

{{/*
Make list of custom http headers
*/}}
{{- define "customHeaders" -}}
[
{{- $headers := .Values.yugaware.custom_headers -}}
{{- range $index, $element := $headers -}}
  {{- if ne $index (sub (len $headers) 1) -}}
    {{- . | quote }},
  {{- else -}}
    {{- . | quote }}
  {{- end -}}
{{- end -}}
]
{{- end -}}

{{/*
Common labels to be applied to all objects
*/}}
{{- define "yugaware.commonLabels" -}}
{{- $commonLabels := .Values.commonLabels | default dict -}}
{{- if $commonLabels -}}
{{- toYaml $commonLabels -}}
{{- end -}}
{{- end -}}

{{/*
Compare a version string to stable and preview versions. Versions must not include build numbers
Usage: {{ include "yb_version_compare" (list $version $stable $preview) }}
Returns: 1 if version > target, 0 if equal, -1 if version < target. Target is stable if version matches stable pattern, else preview.
*/}}
{{- define "yb_version_compare" -}}
  {{- $args := . -}}
  {{- $ver := index $args 0 -}}
  {{- $stable := index $args 1 -}}
  {{- $preview := index $args 2 -}}
  {{- $stablePattern := "^[0-9]{4}\\.[0-9]+\\.[0-9]+\\.[0-9]+$" -}}
  {{- $target := "" -}}
  {{- if regexMatch $stablePattern $ver -}}
    {{- $target = $stable -}}
  {{- else -}}
    {{- $target = $preview -}}
  {{- end -}}
  {{- $verParts := splitList "." $ver -}}
  {{- $targetParts := splitList "." $target -}}
  {{- $maxParts := (int (max (len $verParts) (len $targetParts))) -}}
  {{- $result := 0 -}}
  {{- range $i, $v := until $maxParts -}}
    {{- $verNum := (int (default "0" (index $verParts (int $i)))) -}}
    {{- $targetNum := (int (default "0" (index $targetParts (int $i)))) -}}
    {{- if gt $verNum $targetNum -}}
      {{- $result = 1 -}}
      {{- break -}}
    {{- else if lt $verNum $targetNum -}}
      {{- $result = -1 -}}
      {{- break -}}
    {{- end -}}
  {{- end -}}
  {{- if eq $result 1 -}}1{{- else if eq $result 0 -}}0{{- else -}}-1{{- end -}}
{{- end -}}

{{/*
Get the "platform url" for yba <-> pa integration. Leverage the yugaware-ui service for the hostname
Arg1: .Values.tls.enabled
Arg2: .Release.Name
*/}}
{{- define "yugaware.getPlatformUrl" -}}
  {{- $args := . -}}
  {{- $tlsEnabled := index $args 0 -}}
  {{- $releaseName := index $args 1 -}}
  {{- if $tlsEnabled -}}
https://{{ $releaseName }}-yugaware-ui:443
  {{- else -}}
http://{{ $releaseName }}-yugaware-ui:80
  {{- end -}}
{{- end -}}
{{/*
Get the helm.sh/hook-delete-policy for hook resources.
By default, hooks are deleted after they succeed and before a new hook is created.
If yugaware.hooks.keepSucceedHooks is true, succeeded hooks are kept until the next
hook of the same name is created.
*/}}
{{- define "yugaware.hookDeletePolicy" -}}
  {{- if .Values.yugaware.hooks.keepSucceedHooks -}}
before-hook-creation
  {{- else -}}
hook-succeeded,before-hook-creation
  {{- end -}}
{{- end -}}

{{/*
Fail the render when YugabyteDB Anywhere would reject the yugaware.defaultUser registration,
listing every problem at once. Without this the post-install Job gets a 400 and the release
installs with no user.

The other fields mirror CustomerRegisterFormData: every field is @Required, code is
@MaxLength(15), username (sent as "name") is @MinLength(3), and email must fully match Play's
@Email pattern. Lengths are counted in UTF-16 code units, as Java's String.length() does, so a
character outside the Basic Multilingual Plane (an emoji, say) counts as 2.

The password mirrors PasswordPolicyService.checkPasswordPolicy: /api/register creates the
customer and validates the password in the same call, so no customer-level policy can exist yet
and the defaults under yb.pwdpolicy in reference.conf are what apply - 8 characters (14 in FIPS
mode), at least one upper case letter, lower case letter, digit and special character, and no
"`". Its messages are YugabyteDB Anywhere's own.
*/}}
{{/*
Length of a string in UTF-16 code units, which is what Java's String.length() returns.
*/}}
{{- define "yugaware.utf16Length" -}}
  {{- add (len (regexFindAll "(?s)." . -1)) (len (regexFindAll "[\\x{10000}-\\x{10FFFF}]" . -1)) -}}
{{- end -}}

{{- define "yugaware.validateDefaultUser" -}}
  {{- $user := .Values.yugaware.defaultUser -}}
  {{- $errors := list -}}
  {{- $values := dict -}}
  {{- range $field := list "email" "username" "code" "password" -}}
    {{- $value := toString (index $user $field | default "") -}}
    {{- $_ := set $values $field $value -}}
    {{- if not $value -}}
      {{- $errors = append $errors (printf "yugaware.defaultUser.%s must be set" $field) -}}
    {{- end -}}
  {{- end -}}

  {{- $code := include "yugaware.utf16Length" $values.code | atoi -}}
  {{- if gt $code 15 -}}
    {{- $errors = append $errors (printf "yugaware.defaultUser.code is %d characters, at most 15 are allowed" $code) -}}
  {{- end -}}
  {{- $name := include "yugaware.utf16Length" $values.username | atoi -}}
  {{- if and $values.username (lt $name 3) -}}
    {{- $errors = append $errors (printf "yugaware.defaultUser.username is %d characters, at least 3 are required" $name) -}}
  {{- end -}}
  {{- $emailPattern := "^[a-zA-Z0-9.!#$%&'*+/=?^_`{|}~-]+@[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*$" -}}
  {{- if and $values.email (not (regexMatch $emailPattern $values.email)) -}}
    {{- $errors = append $errors (printf "yugaware.defaultUser.email %q is not a valid email address" $values.email) -}}
  {{- end -}}

  {{- $password := $values.password -}}
  {{- if $password -}}
    {{- $minLength := ternary 14 8 (.Values.yugaware.fips.enabled | default false) -}}
    {{- $policy := list -}}
    {{- if lt (include "yugaware.utf16Length" $password | atoi) $minLength -}}
      {{- $policy = append $policy (printf "Password should contain at least %d characters" $minLength) -}}
    {{- end -}}
    {{- /*
      Java tests each UTF-16 char with Character.isUpperCase / isLowerCase / isDigit, so half
      of a surrogate pair never counts; drop characters outside the BMP to match. The special
      characters are YBA's SPECIAL_CHARACTERS, which is exactly [[:punct:]] - backtick
      included, so a backtick counts as special and is then rejected as disallowed.
    */ -}}
    {{- $bmp := regexReplaceAll "[\\x{10000}-\\x{10FFFF}]" $password "" -}}
    {{- $checks := list
          (list 1 "\\p{Lu}" "upper case letters")
          (list 1 "\\p{Ll}" "lower case letters")
          (list 1 "\\p{Nd}" "digits")
          (list 1 "[[:punct:]]" "special characters") -}}
    {{- range $checks -}}
      {{- $required := index . 0 -}}
      {{- if lt (len (regexFindAll (index . 1) $bmp -1)) $required -}}
        {{- $policy = append $policy (printf "Password should contain at least %d %s" $required (index . 2)) -}}
      {{- end -}}
    {{- end -}}
    {{- if contains "`" $password -}}
      {{- $policy = append $policy "Password should not contain `" -}}
    {{- end -}}
    {{- if $policy -}}
      {{- $errors = append $errors (printf "yugaware.defaultUser.password does not meet the YugabyteDB Anywhere password policy: %s" (join "; " $policy)) -}}
    {{- end -}}
  {{- end -}}

  {{- if $errors -}}
    {{- fail (printf "yugaware.defaultUser cannot be registered with YugabyteDB Anywhere: %s" (join "; " $errors)) -}}
  {{- end -}}
{{- end -}}

{{/*
Postgres major version of the bundled postgres image: image.postgres.majorVersion
when set, otherwise the leading number of image.postgres.tag ("18.6" -> "18").
Names the data directory and is the migration target. When both are set they must
agree, which catches a stale override after a tag bump. Only a tag that reads as a
version counts ("18", "18.6", "18-alpine"): a build number such as the Red Hat
image's "1-1791892090" says nothing about the major version.
*/}}
{{- define "yugaware.pgMajor" -}}
  {{- $tag := toString .Values.image.postgres.tag -}}
  {{- $explicit := toString (.Values.image.postgres.majorVersion | default "") -}}
  {{- $fromTag := regexFind "^[0-9]+" (regexFind "^[0-9]+([.]|-[A-Za-z]|$)" $tag) -}}
  {{- if and $explicit (not (regexMatch "^[0-9]+$" $explicit)) -}}
    {{- fail (printf "image.postgres.majorVersion must be a Postgres major version such as 18 (got %q)" $explicit) -}}
  {{- end -}}
  {{- if and $explicit $fromTag (ne $explicit $fromTag) -}}
    {{- fail (printf "image.postgres.tag %q is Postgres %s but image.postgres.majorVersion is %s. Set them to the same major version, or leave majorVersion empty." $tag $fromTag $explicit) -}}
  {{- end -}}
  {{- $major := $explicit | default $fromTag -}}
  {{- if not $major -}}
    {{- fail (printf "Cannot tell the Postgres major version: image.postgres.tag %q is not a version (e.g. a build number or a retagged mirror). Set image.postgres.majorVersion, e.g. 18." $tag) -}}
  {{- end -}}
  {{- $major -}}
{{- end -}}

{{/*
image.postgres.dataDir, checked. postgres_data_<major> is mounted at /var/lib/postgresql/data
for the migration's state, so the data directory may sit there only as its pgdata/ (the
default); any other path below it would add a stray mount point to the volume.
*/}}
{{- define "yugaware.pgDataDir" -}}
  {{- $dir := clean (toString (.Values.image.postgres.dataDir | default "/var/lib/postgresql/data/pgdata")) -}}
  {{- if not (isAbs $dir) -}}
    {{- fail (printf "image.postgres.dataDir must be an absolute path (got %q)" $dir) -}}
  {{- end -}}
  {{- if and (or (eq $dir "/var/lib/postgresql/data") (hasPrefix "/var/lib/postgresql/data/" $dir)) (ne $dir "/var/lib/postgresql/data/pgdata") -}}
    {{- fail (printf "image.postgres.dataDir %q is inside /var/lib/postgresql/data, where the chart keeps the migration state; use /var/lib/postgresql/data/pgdata or a path outside it" $dir) -}}
  {{- end -}}
  {{- $dir -}}
{{- end -}}

{{/*
Renders a container's resources, giving every CPU or memory request that has no limit a limit equal
to it. values.yaml sets only requests for the containers rendered through this, so by default each
gets requests equal to limits, which a Guaranteed pod needs. Helm merges an override into those
defaults, so default limits would turn an override that raises only a request into a request above
its limit, which the API server rejects; filling the limit in here keeps such an override valid. A
limit that is set is kept as it is. Takes the resources map, or nil; renders nothing for an empty one.
*/}}
{{- define "yugaware.containerResources" -}}
  {{- $resources := deepCopy (. | default dict) -}}
  {{- $requests := get $resources "requests" | default dict -}}
  {{- $limits := deepCopy (get $resources "limits" | default dict) -}}
  {{- range $name := list "cpu" "memory" -}}
    {{- if and (hasKey $requests $name) (not (hasKey $limits $name)) -}}
      {{- $_ := set $limits $name (get $requests $name) -}}
    {{- end -}}
  {{- end -}}
  {{- if $limits -}}
    {{- $_ := set $resources "limits" $limits -}}
  {{- end -}}
  {{- if $resources -}}
    {{- toYaml $resources -}}
  {{- end -}}
{{- end -}}

{{/*
Lets YBA register drain-guard's webhook. Webhooks exist only at cluster scope, so this goes in a
ClusterRole even with namespaced RBAC.
*/}}
{{- define "yugaware.drainGuardWebhookRule" -}}
- apiGroups:
  - "admissionregistration.k8s.io"
  resources:
  - "validatingwebhookconfigurations"
  verbs:
  - "get"
  - "create"
  - "delete"
  - "patch"
{{- end -}}
