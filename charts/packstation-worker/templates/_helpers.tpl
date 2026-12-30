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

{{- /* Copies scanner-clamav to a volume, and ends. The official ClamAV image runs it from there. */ -}}
{{- define "worker.scannerClamav" -}}
- name: scanner-clamav
  {{- with .Values.clamav.scannerImage }}
  image: "{{ .repository }}{{ with .tag }}:{{ . }}{{ end }}{{ with .digest }}@{{ . }}{{ end }}"
  imagePullPolicy: {{ .pullPolicy }}
  {{- end }}
  securityContext: {{- include "worker.securityContext" . | nindent 4 }}
  resources:
    requests: {cpu: 10m, memory: 16Mi}
    limits: {memory: 64Mi}
  volumeMounts:
    - {name: scanner, mountPath: /scanner}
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
{{ int (.Values.config.worker.parallel | default 1) }}
{{- end }}

{{- /* The variable in which Kubernetes puts the address of a Service: list $ "gate". The pods that use it need no name server. */ -}}
{{- define "worker.address" -}}
$({{ printf "%s-%s" (include "worker.name" (index . 0)) (index . 1) | upper | replace "-" "_" | replace "." "_" }}_SERVICE_HOST)
{{- end }}

{{- /* The parts that only the worker reaches, with their ports */ -}}
{{- define "worker.ports" -}}
gate: 9443
{{- if .Values.clamav.enabled }}
clamav: 8000
{{- else }}
scanner: 8000
{{- end }}
{{- end }}

{{- define "worker.port" -}}
{{- $host := (urlParse .Values.config.worker.url).host -}}
{{- if regexMatch ":[0-9]+$" $host }}{{ regexFind "[0-9]+$" $host }}{{ else }}443{{ end }}
{{- end }}

{{- define "worker.validate" -}}
{{- $use := dict
  "worker.dir" "The chart sets it."
  "worker.clamav" "This setting was removed. The chart connects the worker with ClamAV."
  "worker.scanners" "Use scanners."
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
{{- if ne (add (ternary 1 0 .Values.clamav.enabled) (len .Values.scanners) | int) 1 }}{{ fail "A worker needs exactly one scanner: use ClamAV, or set clamav.enabled to false and add one entry to scanners. Install the chart once for each scanner." }}{{ end -}}
{{- range .Values.scanners -}}
{{- if eq .name "clamav" }}{{ fail "scanners: the name cannot be clamav." }}{{ end -}}
{{- if not (or .image.tag .image.digest) }}{{ fail (printf "scanners: the image of %s needs a tag or a digest." .name) }}{{ end -}}
{{- end -}}
{{- with .Values.clamav.image }}{{ if not (or .tag .digest) }}{{ fail "clamav.image needs a tag or a digest." }}{{ end }}{{ end -}}
{{- with .Values.clamav.scannerImage }}{{ if not (or .tag .digest) }}{{ fail "clamav.scannerImage needs a tag or a digest." }}{{ end }}{{ end -}}
{{- if contains "@" .Values.httpsProxy }}{{ fail "httpsProxy cannot contain a password. Use secrets.proxy." }}{{ end -}}
{{- if and .Values.httpsProxy .Values.secrets.proxy }}{{ fail "Set httpsProxy or secrets.proxy, not both." }}{{ end -}}
{{- $parallel := include "worker.parallel" . | int -}}
{{- if or (lt $parallel 1) (gt $parallel 8) }}{{ fail "config.worker.parallel must be from 1 to 8." }}{{ end -}}
{{- end }}
