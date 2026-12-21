{{- /* The peer that selects pods by namespace and labels. Arguments: namespace, labels (a dict). */ -}}
{{- define "np.peer" -}}
- namespaceSelector:
    matchLabels:
      kubernetes.io/metadata.name: {{ .namespace }}
  podSelector:
    matchLabels:
      {{- toYaml .labels | nindent 6 }}
{{- end -}}

{{- /* Peers for the sample services named in a list. Arguments: root (the chart context), names. */ -}}
{{- define "np.services" -}}
{{- range $name := .names }}
- namespaceSelector:
    matchLabels:
      kubernetes.io/metadata.name: {{ $.root.Values.services.namespace }}
  podSelector:
    matchLabels:
      app.kubernetes.io/name: {{ $name }}
      app.kubernetes.io/part-of: sre-sample
{{- end }}
{{- end -}}

{{- define "np.serviceCidr" -}}
{{- required "serviceCidr must be set: Argo CD passes it from the cluster annotation platform.example/service-cidr" .Values.serviceCidr -}}
{{- end -}}

{{- /* "true" on GKE Dataplane V2, empty on EKS. It is the one switch between the two rule shapes (docs/adr/0032-network-policies-on-dataplane-v2.md). */ -}}
{{- define "np.gke" -}}
{{- if eq .Values.cloud "gcp" -}}
true
{{- else if ne .Values.cloud "aws" -}}
{{- fail (printf "cloud must be aws or gcp, got %q" (toString .Values.cloud)) -}}
{{- end -}}
{{- end -}}

{{- define "np.controlPlaneCidr" -}}
{{- required "controlPlaneCidr must be set with cloud: gcp: Argo CD passes it from the cluster annotation platform.example/control-plane-cidr" .Values.controlPlaneCidr -}}
{{- end -}}
