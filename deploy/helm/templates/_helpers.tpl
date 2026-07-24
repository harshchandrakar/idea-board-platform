{{- define "idea.labels" -}}
app.kubernetes.io/name: idea-board
app.kubernetes.io/managed-by: {{ .Release.Service }}
env: {{ .Release.Namespace }}
{{- end -}}

{{/* DATABASE_URL env, sourced from a Secret (never inline plaintext). Empty when
     there's no DB configured, so the backend falls back to SQLite. */}}
{{- define "idea.dbEnv" -}}
{{- if .Values.postgres.enabled -}}
- name: DATABASE_URL
  valueFrom:
    secretKeyRef:
      name: idea-db
      key: DATABASE_URL
{{- else if .Values.externalDatabaseSecret -}}
- name: DATABASE_URL
  valueFrom:
    secretKeyRef:
      name: {{ .Values.externalDatabaseSecret | quote }}
      key: DATABASE_URL
{{- end -}}
{{- end -}}
