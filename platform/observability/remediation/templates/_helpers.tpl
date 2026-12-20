{{- define "remediation.name" -}}
remediation
{{- end -}}

{{- define "remediation.labels" -}}
app.kubernetes.io/name: {{ include "remediation.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/component: diagnostics
app.kubernetes.io/part-of: observability
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end -}}

{{- define "remediation.selectorLabels" -}}
app.kubernetes.io/name: {{ include "remediation.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- /* registry/remediation:tag, with @digest appended when images.yaml pins one, as deploy/helm/service does. */ -}}
{{- define "remediation.image" -}}
{{- $registry := required "image.registry is required (pass deploy/helm/values/images.yaml)" .Values.image.registry -}}
{{- $tag := required "image.tag is required (pass deploy/helm/values/images.yaml)" .Values.image.tag -}}
{{- $ref := printf "%s/%s:%s" $registry .Values.image.name $tag -}}
{{- $digest := get (.Values.digests | default dict) .Values.image.name -}}
{{- if $digest }}{{ $ref = printf "%s@%s" $ref $digest }}{{ end -}}
{{- $ref -}}
{{- end -}}
