{{/* Labels used to SELECT pods. Must never change after install, or Kubernetes will refuse the upgrade. */}}
{{- define "minierp.selectorLabels" -}}
app.kubernetes.io/name: minierp
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/* Full label set for metadata. Includes things that change, like version, so never use it in a pod template. */}}
{{- define "minierp.labels" -}}
{{ include "minierp.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
minierp/tenant: {{ required "tenant is required" .Values.tenant }}
{{- end }}

{{/* App settings shared by every pod that runs the app image (api, migrate, period-end). */}}
{{- define "minierp.appEnv" -}}
- name: Tenant__Id
  value: {{ .Values.tenant | quote }}
- name: Documents__Root
  value: /data/documents
- name: SQL_PASSWORD
  valueFrom:
    secretKeyRef:
      name: minierp-sql
      key: MSSQL_SA_PASSWORD
# $(SQL_PASSWORD) is expanded by Kubernetes from the variable above. It must be defined first.
- name: ConnectionStrings__Erp
  value: "Server=sql,1433;Database=MiniErp;User Id=sa;Password=$(SQL_PASSWORD);TrustServerCertificate=True"
{{- end }}

{{/* Every pod that uses the synced secret also mounts the CSI volume, so the secret is created no matter which pod starts first. */}}
{{- define "minierp.kvVolume" -}}
- name: kv
  csi:
    driver: secrets-store.csi.k8s.io
    readOnly: true
    volumeAttributes:
      secretProviderClass: minierp-kv
{{- end }}

{{- define "minierp.image" -}}
{{ required "image.repository is required" .Values.image.repository }}:{{ required "image.tag is required" .Values.image.tag }}
{{- end }}

{{/* Non-root, no privilege escalation, no Linux capabilities. */}}
{{- define "minierp.containerSecurity" -}}
allowPrivilegeEscalation: false
runAsNonRoot: true
capabilities:
  drop: ["ALL"]
seccompProfile:
  type: RuntimeDefault
{{- end }}

{{/* Pin a pod to the tenant node pool: nodeSelector (must go there) + toleration (may go there). */}}
{{- define "minierp.tenantPool" -}}
{{- with .Values.tenantPool.name }}
nodeSelector:
  kubernetes.azure.com/agentpool: {{ . }}
tolerations:
  - key: workload
    operator: Equal
    value: {{ . }}
    effect: NoSchedule
{{- end }}
{{- end }}

{{/* The documents StorageClass: the tenant's own when it has a storage account, else the shared one. */}}
{{- define "minierp.documentsStorageClass" -}}
{{- if .Values.documents.storageAccount -}}
files-{{ .Values.tenant }}
{{- else -}}
{{ .Values.documents.storageClass }}
{{- end -}}
{{- end }}