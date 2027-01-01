{{- define "product.image" -}}
{{- if .digest }}{{ .repository }}@{{ .digest }}{{ else }}{{ .repository }}:{{ .tag }}{{ end -}}
{{- end -}}

{{/* The section 1 baseline for a psql or shell container running as UID 999. */}}
{{- define "product.podSecurity" -}}
automountServiceAccountToken: false
securityContext:
  runAsNonRoot: true
  runAsUser: 999
  runAsGroup: 999
  seccompProfile: { type: RuntimeDefault }
{{- end -}}

{{- define "product.containerSecurity" -}}
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities: { drop: ["ALL"] }
resources:
  requests: { cpu: 25m, memory: 32Mi }
  limits: { memory: 64Mi }
volumeMounts:
  - { name: tmp, mountPath: /tmp }
{{- end -}}

{{- define "product.pgEnv" -}}
- name: PGHOST
  value: {{ .Values.bookstore.database.host | quote }}
- name: PGUSER
  valueFrom: { secretKeyRef: { name: db-credentials, key: POSTGRES_USER } }
- name: PGPASSWORD
  valueFrom: { secretKeyRef: { name: db-credentials, key: POSTGRES_PASSWORD } }
- name: PGDATABASE
  valueFrom: { secretKeyRef: { name: db-credentials, key: POSTGRES_DB } }
{{- end -}}
