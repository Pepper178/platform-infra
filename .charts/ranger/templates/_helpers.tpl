{{- define "ranger.labels" -}}
app.kubernetes.io/name: ranger-admin
app.kubernetes.io/part-of: data-platform
{{- end -}}
{{- define "ranger.url" -}}http://ranger-admin.{{ .Release.Namespace }}.svc.cluster.local:6080{{ .Values.contextPath }}{{- end -}}
{{- define "ranger.image" -}}{{ .Values.image.repository }}:{{ required "image.tag is required" .Values.image.tag }}{{- end -}}
{{- define "ranger.peopleDn" -}}ou=people,{{ required "ldap.baseDn is required" .Values.ldap.baseDn }}{{- end -}}
{{- define "ranger.groupsDn" -}}ou=groups,{{ .Values.ldap.baseDn }}{{- end -}}
