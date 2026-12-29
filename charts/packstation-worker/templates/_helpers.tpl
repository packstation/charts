{{- define "worker.name" -}}
{{- if contains .Chart.Name .Release.Name }}{{ .Release.Name | trunc 50 | trimSuffix "-" }}{{ else }}{{ printf "%s-%s" .Release.Name .Chart.Name | trunc 50 | trimSuffix "-" }}{{ end }}
{{- end }}

{{- /* list $ "gate" */ -}}
{{- define "worker.selector" -}}
app.kubernetes.io/name: {{ (index . 0).Chart.Name }}
app.kubernetes.io/instance: {{ (index . 0).Release.Name }}
app.kubernetes.io/component: {{ index . 1 }}
{{- end }}

{{- define "worker.labels" -}}
{{ include "worker.selector" . }}
{{- with index . 0 }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
{{- end }}
{{- end }}

{{- define "worker.image" -}}
{{ .Values.image.repository }}{{ if .Values.image.digest }}@{{ .Values.image.digest }}{{ else }}:{{ .Values.image.tag | default .Chart.AppVersion }}{{ end }}
{{- end }}

{{- define "worker.clamavImage" -}}
{{- with .Values.clamav.image }}{{ .repository }}{{ with .tag }}:{{ . }}{{ end }}{{ with .digest }}@{{ . }}{{ end }}{{ end }}
{{- end }}

{{- /* clamav.maxScanTime in minutes */ -}}
{{- define "worker.scanMinutes" -}}
{{- $time := .Values.clamav.maxScanTime -}}
{{ mul (regexFind "^[0-9]+" $time | int) (ternary 60 1 (hasSuffix "h" $time)) }}
{{- end }}

{{- define "worker.securityContext" -}}
readOnlyRootFilesystem: true
allowPrivilegeEscalation: false
capabilities: {drop: [ALL]}
{{- end }}

{{- /* What all pods have in common */ -}}
{{- define "worker.pod" -}}
automountServiceAccountToken: false
{{- with .Values.imagePullSecrets }}
imagePullSecrets: {{- toYaml . | nindent 2 }}
{{- end }}
{{- with .Values.nodeSelector }}
nodeSelector: {{- toYaml . | nindent 2 }}
{{- end }}
{{- with .Values.tolerations }}
tolerations: {{- toYaml . | nindent 2 }}
{{- end }}
{{- end }}

{{- define "worker.parallel" -}}
{{ int (.Values.config.worker.parallel | default 2) }}
{{- end }}

{{- /* It must be higher than parallel: a scan goes on when the worker is restarted. */ -}}
{{- define "worker.threads" -}}
{{ max 4 (add 1 (include "worker.parallel" . | int)) }}
{{- end }}

{{- /* Stands for the rules of Packstation. ClamAV waits until exactly these are on the volume, also after an update. */ -}}
{{- define "worker.rules" -}}
{{ print (.Files.Get "files/packstation.ldb") (.Files.Get "files/packstation.yar") | sha256sum }}
{{- end }}

{{- /* The variable in which Kubernetes puts the address of a Service: list $ "gate". The pods that use it need no name server. */ -}}
{{- define "worker.address" -}}
$({{ printf "%s-%s" (include "worker.name" (index . 0)) (index . 1) | upper | replace "-" "_" | replace "." "_" }}_SERVICE_HOST)
{{- end }}

{{- define "worker.port" -}}
{{- $host := (urlParse .Values.config.worker.url).host -}}
{{- if regexMatch ":[0-9]+$" $host }}{{ regexFind "[0-9]+$" $host }}{{ else }}443{{ end }}
{{- end }}

{{- define "worker.validate" -}}
{{- $use := dict
  "worker.dir" "The chart sets it."
  "worker.clamav" "The chart sets it."
  "worker.joinToken" "Use secrets.joinToken."
  "worker.maxScanTime" "Use clamav.maxScanTime."
  "metrics" "Use metrics.enabled." -}}
{{- range $setting, $text := $use -}}
{{- $at := $.Values.config -}}
{{- $found := true -}}
{{- range splitList "." $setting -}}
{{- if and $found (kindIs "map" $at) (hasKey $at .) }}{{ $at = get $at . }}{{ else }}{{ $found = false }}{{ end -}}
{{- end -}}
{{- if $found }}{{ fail (printf "config.%s cannot be set. %s" $setting $text) }}{{ end -}}
{{- end -}}
{{- range $setting, $_ := .Values.config -}}
{{- if not (has $setting (list "worker" "log")) }}{{ fail (printf "config.%s is a setting of Central Packstation. A worker reads only worker and log." $setting) }}{{ end -}}
{{- end -}}
{{- if not .Values.config.worker.url }}{{ fail "config.worker.url is missing: the address of Central Packstation, for example https://packstation-internal.packstation.svc:9443" }}{{ end -}}
{{- if not (regexMatch "^https://[^/]+/?$" .Values.config.worker.url) }}{{ fail "config.worker.url must look like https://packstation-internal.packstation.svc:9443" }}{{ end -}}
{{- if not .Values.secrets.joinToken }}{{ fail "secrets.joinToken is missing: the name of a Secret with the key join-token." }}{{ end -}}
{{- with .Values.clamav.image }}{{ if not (or .tag .digest) }}{{ fail "clamav.image needs a tag or a digest." }}{{ end }}{{ end -}}
{{- $parallel := include "worker.parallel" . | int -}}
{{- if or (lt $parallel 1) (gt $parallel 8) }}{{ fail "config.worker.parallel must be from 1 to 8." }}{{ end -}}
{{- end }}
