{{- define "portal.labels" -}}
app.kubernetes.io/name: portal
app.kubernetes.io/part-of: data-platform
{{- end -}}
{{- /* changes with the content: new stylesheet URL in browsers, new pods */ -}}
{{- define "portal.version" -}}
{{- printf "%s%s%s" (toJson .Values.sections) (.Files.Get "files/style.css.tpl") (.Files.Get "files/index.html.tpl") | sha256sum | trunc 10 -}}
{{- end -}}
