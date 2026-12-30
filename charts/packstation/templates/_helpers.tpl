{{- define "packstation.name" -}}
{{- if contains .Chart.Name .Release.Name }}{{ .Release.Name | trunc 50 | trimSuffix "-" }}{{ else }}{{ printf "%s-%s" .Release.Name .Chart.Name | trunc 50 | trimSuffix "-" }}{{ end }}
{{- end }}

{{- define "packstation.selector" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "packstation.labels" -}}
{{ include "packstation.selector" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
{{- end }}

{{- define "packstation.image" -}}
{{ .Values.image.repository }}{{ if .Values.image.digest }}@{{ .Values.image.digest }}{{ else }}:{{ .Values.image.tag | default .Chart.AppVersion }}{{ end }}
{{- end }}

{{- /* Reads a setting: list $ "auth" "local" "enabled". Empty if a part of the path is missing. */ -}}
{{- define "packstation.config" -}}
{{- $at := (index . 0).Values.config -}}
{{- range rest . -}}
{{- if kindIs "map" $at }}{{ $at = get $at . }}{{ else }}{{ $at = "" }}{{ end -}}
{{- end -}}
{{- if not (kindIs "invalid" $at) }}{{ if kindIs "map" $at }}{{ if $at }}true{{ end }}{{ else }}{{ $at }}{{ end }}{{ end -}}
{{- end }}

{{- define "packstation.securityContext" -}}
readOnlyRootFilesystem: true
allowPrivilegeEscalation: false
capabilities: {drop: [ALL]}
{{- end }}

{{- define "packstation.validate" -}}
{{- $set := dict
  "listen" "The chart sets it."
  "tls.certFile" "Use tls.secret."
  "tls.keyFile" "Use tls.secret."
  "internal" "The chart sets it. Use internal.namespaces or internal.networks to open the port."
  "keysDir" "The chart sets it. Use storage.keys."
  "metrics" "Use metrics.enabled."
  "worker" "Install the chart packstation-worker for each worker."
  "database.url" "Use secrets.database."
  "database.migrationUrl" "Use secrets.database."
  "auth.oidc.clientSecret" "Use secrets.oidcClient."
  "auth.oidc.clientSecretFile" "Use secrets.oidcClient."
  "auth.ldap.searchPasswordFile" "Use secrets.ldapSearch."
  "auth.local.keyFile" "The chart sets it. Use secrets.localKey for a key of your own."
  "storage.quarantine.path" "The chart sets it. Use storage.quarantine."
  "storage.release.path" "The chart sets it. Use storage.release."
  "storage.quarantine.s3.accessKey" "Use secrets.quarantineS3."
  "storage.quarantine.s3.secretKey" "Use secrets.quarantineS3."
  "storage.release.s3.accessKey" "Use secrets.releaseS3."
  "storage.release.s3.secretKey" "Use secrets.releaseS3." -}}
{{- range $setting, $use := $set -}}
{{- $at := $.Values.config -}}
{{- $found := true -}}
{{- range splitList "." $setting -}}
{{- if and $found (kindIs "map" $at) (hasKey $at .) }}{{ $at = get $at . }}{{ else }}{{ $found = false }}{{ end -}}
{{- end -}}
{{- if $found }}{{ fail (printf "config.%s cannot be set. %s" $setting $use) }}{{ end -}}
{{- end -}}
{{- $providers := list -}}
{{- if kindIs "map" .Values.config.auth }}{{ $providers = .Values.config.auth.additionalProviders | default list }}{{ end -}}
{{- $ids := list -}}
{{- range $providers -}}
{{- $ids = append $ids .id -}}
{{- if or .clientSecret .clientSecretFile }}{{ fail (printf "config.auth.additionalProviders: clientSecret and clientSecretFile of %q cannot be set. Use secrets.additionalProviders." .id) }}{{ end -}}
{{- end -}}
{{- range $id, $_ := .Values.secrets.additionalProviders -}}
{{- if not (has $id $ids) }}{{ fail (printf "secrets.additionalProviders: there is no provider %q in config.auth.additionalProviders." $id) }}{{ end -}}
{{- end -}}
{{- $ldap := include "packstation.config" (list . "auth" "ldap") -}}
{{- if and $ldap (not .Values.secrets.ldapSearch) }}{{ fail "secrets.ldapSearch is missing: config.auth.ldap needs a Secret with the key password." }}{{ end -}}
{{- if and .Values.secrets.ldapSearch (not $ldap) }}{{ fail "secrets.ldapSearch is set, but config.auth.ldap is not." }}{{ end -}}
{{- if not .Values.secrets.database }}{{ fail "secrets.database is missing: the name of a Secret with the keys url and migration-url." }}{{ end -}}
{{- range $store := list "quarantine" "release" -}}
{{- $secret := get $.Values.secrets (printf "%sS3" $store) -}}
{{- $s3 := include "packstation.config" (list $ "storage" $store "s3") -}}
{{- if and $s3 (not $secret) }}{{ fail (printf "secrets.%sS3 is missing: config.storage.%s.s3 needs a Secret with the keys access-key and secret-key." $store $store) }}{{ end -}}
{{- if and $secret (not $s3) }}{{ fail (printf "secrets.%sS3 is set, but config.storage.%s.s3 is not." $store $store) }}{{ end -}}
{{- end -}}
{{- if and .Values.tls.issuerRef (not .Values.tls.secret) }}{{ fail "tls.secret is missing: the name for the Secret that cert-manager creates." }}{{ end -}}
{{- if not .Values.tls.secret -}}
{{- if not .Values.config.trustedProxies }}{{ fail "There is no TLS. Set tls.secret, or set config.trustedProxies to the network of your proxy, for example the pods of the Ingress controller." }}{{ end -}}
{{- if and .Values.networkPolicy.enabled (not .Values.networkPolicy.from) }}{{ fail "networkPolicy.from is missing: without TLS in Packstation, only your proxy may reach it. Any other pod in config.trustedProxies could send a wrong client address." }}{{ end -}}
{{- end -}}
{{- if contains "@" .Values.httpsProxy }}{{ fail "httpsProxy cannot contain a password. Use secrets.proxy." }}{{ end -}}
{{- if and .Values.httpsProxy .Values.secrets.proxy }}{{ fail "Set httpsProxy or secrets.proxy, not both." }}{{ end -}}
{{- if and .Values.noProxy (not (or .Values.httpsProxy .Values.secrets.proxy)) }}{{ fail "noProxy is set, but there is no proxy. Set httpsProxy or secrets.proxy." }}{{ end -}}
{{- $cas := list -}}
{{- range .Values.trustedCAs -}}
{{- $ca := .secret | default .configMap -}}
{{- if has $ca $cas }}{{ fail (printf "trustedCAs: the name %q is there twice. Put all certificates into one key, one after the other, or use another name." $ca) }}{{ end -}}
{{- $cas = append $cas $ca -}}
{{- end -}}
{{- if and (or .Values.ingress.enabled .Values.tls.issuerRef) (not (include "packstation.config" (list . "ui" "publicUrl"))) }}{{ fail "config.ui.publicUrl is missing: the host of the Ingress and of the certificate comes from it." }}{{ end -}}
{{- end }}

{{- /* packstation.yaml, with the files for the secrets that have no variable */ -}}
{{- define "packstation.yaml" -}}
{{- $config := deepCopy .Values.config -}}
{{- if .Values.secrets.additionalProviders -}}
{{- range $config.auth.additionalProviders -}}
{{- if hasKey $.Values.secrets.additionalProviders .id }}{{ $_ := set . "clientSecretFile" (printf "/run/secrets/additional-providers/%s/client-secret" .id) }}{{ end -}}
{{- end -}}
{{- end -}}
{{- if and .Values.secrets.ldapSearch (include "packstation.config" (list . "auth" "ldap")) }}{{ $_ := set $config.auth.ldap "searchPasswordFile" "/run/secrets/ldap/password" }}{{ end -}}
{{- toYaml $config -}}
{{- end }}

{{- define "packstation.host" -}}
{{- (urlParse (include "packstation.config" (list . "ui" "publicUrl"))).hostname -}}
{{- end }}

{{- define "packstation.env" -}}
- {name: PACKSTATION_CONFIG, value: /etc/packstation/packstation.yaml}
- {name: PACKSTATION_LISTEN, value: ":8443"}
- {name: PACKSTATION_INTERNAL_LISTEN, value: ":9443"}
- {name: PACKSTATION_KEYS_DIR, value: /var/lib/packstation/keys}
- {name: PACKSTATION_DATABASE_URL_FILE, value: /run/secrets/database/url}
{{- if .Values.tls.secret }}
- {name: PACKSTATION_TLS_CERT_FILE, value: /run/secrets/tls/tls.crt}
- {name: PACKSTATION_TLS_KEY_FILE, value: /run/secrets/tls/tls.key}
{{- end }}
{{- if .Values.metrics.enabled }}
- {name: PACKSTATION_METRICS_LISTEN, value: ":9090"}
{{- end }}
{{- if .Values.secrets.localKey }}
- {name: PACKSTATION_LOCAL_KEY_FILE, value: /run/secrets/local/local-key}
{{- end }}
{{- if .Values.secrets.oidcClient }}
- {name: PACKSTATION_OIDC_CLIENT_SECRET_FILE, value: /run/secrets/oidc/client-secret}
{{- end }}
{{- with .Values.httpsProxy }}
- {name: HTTPS_PROXY, value: {{ . | quote }}}
{{- end }}
{{- if .Values.secrets.proxy }}
- {name: HTTPS_PROXY_FILE, value: /run/secrets/proxy/proxy}
{{- end }}
{{- with .Values.noProxy }}
- {name: NO_PROXY, value: {{ . | quote }}}
{{- end }}
{{- range $store := list "quarantine" "release" }}
{{- if get $.Values.secrets (printf "%sS3" $store) }}
- {name: PACKSTATION_{{ upper $store }}_S3_ACCESS_KEY_FILE, value: /run/secrets/{{ $store }}-s3/access-key}
- {name: PACKSTATION_{{ upper $store }}_S3_SECRET_KEY_FILE, value: /run/secrets/{{ $store }}-s3/secret-key}
{{- else }}
- {name: PACKSTATION_{{ upper $store }}_PATH, value: /var/lib/packstation/{{ $store }}}
{{- end }}
{{- end }}
{{- include "packstation.caEnv" . }}
{{- end }}

{{- /* Go reads these directories in addition to the public CAs of the image. */ -}}
{{- define "packstation.caEnv" -}}
{{- with .Values.trustedCAs }}
{{- $dirs := list }}
{{- range . }}{{ $dirs = append $dirs (printf "/etc/packstation/ca/%s" (.secret | default .configMap)) }}{{ end }}
- {name: SSL_CERT_DIR, value: {{ join ":" $dirs | quote }}}
{{- end }}
{{- end }}

{{- define "packstation.caMounts" -}}
{{- range $i, $ca := .Values.trustedCAs }}
- {name: ca-{{ $i }}, mountPath: /etc/packstation/ca/{{ $ca.secret | default $ca.configMap }}, readOnly: true}
{{- end }}
{{- end }}

{{- define "packstation.mounts" -}}
- {name: config, mountPath: /etc/packstation/packstation.yaml, subPath: packstation.yaml, readOnly: true}
- {name: database, mountPath: /run/secrets/database, readOnly: true}
- {name: keys, mountPath: /var/lib/packstation/keys}
{{- if .Values.tls.secret }}
- {name: tls, mountPath: /run/secrets/tls, readOnly: true} # without subPath, so that a renewed certificate arrives
{{- end }}
{{- if .Values.secrets.localKey }}
- {name: local, mountPath: /run/secrets/local, readOnly: true}
{{- end }}
{{- if .Values.secrets.oidcClient }}
- {name: oidc, mountPath: /run/secrets/oidc, readOnly: true}
{{- end }}
{{- if .Values.secrets.ldapSearch }}
- {name: ldap, mountPath: /run/secrets/ldap, readOnly: true} # without subPath, so that a new password arrives
{{- end }}
{{- if .Values.secrets.proxy }}
- {name: proxy, mountPath: /run/secrets/proxy, readOnly: true}
{{- end }}
{{- range $i, $id := keys .Values.secrets.additionalProviders | sortAlpha }}
- {name: provider-{{ $i }}, mountPath: /run/secrets/additional-providers/{{ $id }}, readOnly: true}
{{- end }}
{{- range $store := list "quarantine" "release" }}
{{- if get $.Values.secrets (printf "%sS3" $store) }}
- {name: {{ $store }}-s3, mountPath: /run/secrets/{{ $store }}-s3, readOnly: true}
{{- else }}
- {name: {{ $store }}, mountPath: /var/lib/packstation/{{ $store }}}
{{- end }}
{{- end }}
{{- include "packstation.caMounts" . }}
{{- end }}

{{- /* What all pods have in common */ -}}
{{- define "packstation.pod" -}}
automountServiceAccountToken: false
enableServiceLinks: false # they would be variables that begin with PACKSTATION_
# OnRootMismatch: otherwise Kubernetes gives the group rights to every file at each start, and Packstation refuses
# its CA and its stores when others can read them.
securityContext:
  runAsNonRoot: true
  runAsUser: 65532
  runAsGroup: 65532
  fsGroup: 65532
  fsGroupChangePolicy: OnRootMismatch
  seccompProfile: {type: RuntimeDefault}
{{- with .Values.imagePullSecrets }}
imagePullSecrets: {{- toYaml . | nindent 8 }}
{{- end }}
{{- with .Values.nodeSelector }}
nodeSelector: {{- toYaml . | nindent 8 }}
{{- end }}
{{- with .Values.tolerations }}
tolerations: {{- toYaml . | nindent 8 }}
{{- end }}
{{- with .Values.affinity }}
affinity: {{- toYaml . | nindent 8 }}
{{- end }}
{{- end }}

{{- /* Of each Secret only the keys that Packstation reads: the one of a CA can also contain its private key. */ -}}
{{- define "packstation.volumes" -}}
{{- $name := include "packstation.name" . -}}
- name: config
  configMap: {name: {{ $name }}}
- name: database
  secret: {secretName: {{ .Values.secrets.database }}, items: [{key: url, path: url}]}
- name: database-owner
  secret: {secretName: {{ .Values.secrets.database }}, items: [{key: migration-url, path: migration-url}]}
- name: keys
  persistentVolumeClaim: {claimName: {{ .Values.storage.keys.existingClaim | default (printf "%s-keys" $name) }}}
{{- with .Values.tls.secret }}
- name: tls
  secret: {secretName: {{ . }}, items: [{key: tls.crt, path: tls.crt}, {key: tls.key, path: tls.key}]}
{{- end }}
{{- with .Values.secrets.localKey }}
- name: local
  secret: {secretName: {{ . }}, items: [{key: local-key, path: local-key}]}
{{- end }}
{{- with .Values.secrets.oidcClient }}
- name: oidc
  secret: {secretName: {{ . }}, items: [{key: client-secret, path: client-secret}]}
{{- end }}
{{- with .Values.secrets.ldapSearch }}
- name: ldap
  secret: {secretName: {{ . }}, items: [{key: password, path: password}]}
{{- end }}
{{- with .Values.secrets.proxy }}
- name: proxy
  secret: {secretName: {{ . }}, items: [{key: proxy, path: proxy}]}
{{- end }}
{{- range $i, $id := keys .Values.secrets.additionalProviders | sortAlpha }}
- name: provider-{{ $i }} # an id can be longer than the name of a volume
  secret: {secretName: {{ get $.Values.secrets.additionalProviders $id }}, items: [{key: client-secret, path: client-secret}]}
{{- end }}
{{- range $store := list "quarantine" "release" }}
{{- with get $.Values.secrets (printf "%sS3" $store) }}
- name: {{ $store }}-s3
  secret: {secretName: {{ . }}, items: [{key: access-key, path: access-key}, {key: secret-key, path: secret-key}]}
{{- else }}
- name: {{ $store }}
  persistentVolumeClaim: {claimName: {{ (get $.Values.storage $store).existingClaim | default (printf "%s-%s" $name $store) }}}
{{- end }}
{{- end }}
{{- range $i, $ca := .Values.trustedCAs }}
- name: ca-{{ $i }}
  {{- if $ca.secret }}
  secret: {secretName: {{ $ca.secret }}, items: [{key: {{ $ca.key | default "ca.crt" }}, path: ca.crt}]}
  {{- else }}
  configMap: {name: {{ $ca.configMap }}, items: [{key: {{ $ca.key | default "ca.crt" }}, path: ca.crt}]}
  {{- end }}
{{- end }}
{{- end }}
