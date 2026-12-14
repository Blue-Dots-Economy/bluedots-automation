{{- define "sunbird-rc.identityName" -}}
{{- printf "%s-identity-service" .Release.Name -}}
{{- end }}

{{- define "sunbird-rc.dbHost" -}}
{{- required "global.db.host or global.database.host is required" (.Values.global.db.host | default .Values.global.database.host) -}}
{{- end }}

{{- define "sunbird-rc.dbInitEnabled" -}}
{{- if and (index .Values "identity-service" "enabled") (not .Values.global.db.password) }}true{{- end }}
{{- end }}
