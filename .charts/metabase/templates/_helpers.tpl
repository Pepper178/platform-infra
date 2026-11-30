{{- define "metabase.labels" -}}
app.kubernetes.io/name: metabase
app.kubernetes.io/part-of: data-platform
{{- end -}}
{{- define "metabase.image" -}}{{ .Values.image.repository }}:{{ required "image.tag is required" .Values.image.tag }}{{- end -}}
{{- define "metabase.groupsDn" -}}ou=groups,{{ .Values.ldap.baseDn }}{{- end -}}
{{- /* Only members of the mapped LDAP groups may log in */ -}}
{{- define "metabase.userFilter" -}}
{{- $dn := include "metabase.groupsDn" . -}}
(&(objectClass=person)(uid={login})(|{{ range $g, $_ := .Values.ldap.groups }}(memberOf=cn={{ $g }},{{ $dn }}){{ end }}))
{{- end -}}
