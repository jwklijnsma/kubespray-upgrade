{{- define "kubespray-upgrade.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 40 | trimSuffix "-" }}
{{- end }}

{{- define "kubespray-upgrade.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 40 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 40 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 40 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{- define "kubespray-upgrade.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | quote }}
app.kubernetes.io/name: {{ include "kubespray-upgrade.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{- define "kubespray-upgrade.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "kubespray-upgrade.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{- define "kubespray-upgrade.inventorySecret" -}}
{{- default (printf "%s-inventory" (include "kubespray-upgrade.fullname" .)) .Values.inventory.existingSecret }}
{{- end }}

{{/* Jobs are immutable: a hash of the values in the name gives every change a fresh Job. */}}
{{- define "kubespray-upgrade.jobName" -}}
{{- printf "%s-%s" (include "kubespray-upgrade.fullname" .) (toJson .Values | sha256sum | trunc 8) }}
{{- end }}
