{{- /* The peer that selects pods by namespace and labels. Arguments: namespace, labels (a dict). */ -}}
{{- define "np.peer" -}}
- namespaceSelector:
    matchLabels:
      kubernetes.io/metadata.name: {{ .namespace }}
  podSelector:
    matchLabels:
      {{- toYaml .labels | nindent 6 }}
{{- end -}}

{{- define "np.serviceCidr" -}}
{{- required "serviceCidr must be set: Argo CD passes it from the cluster annotation platform.example/service-cidr" .Values.serviceCidr -}}
{{- end -}}

{{- define "np.vpcCidr" -}}
{{- required "vpcCidr must be set: Argo CD passes it from the cluster annotation platform.example/vpc-cidr" .Values.vpcCidr -}}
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
