{{- define "lldap.labels" -}}
app.kubernetes.io/name: lldap
app.kubernetes.io/part-of: data-platform
{{- end -}}
{{- define "lldap.image" -}}{{ .Values.image.repository }}:{{ required "image.tag is required" .Values.image.tag }}{{- end -}}
{{- define "lldap.directory" -}}
{{- dict "groups" .Values.directory.groups "service_accounts" .Values.directory.serviceAccounts | toPrettyJson -}}
{{- end -}}
