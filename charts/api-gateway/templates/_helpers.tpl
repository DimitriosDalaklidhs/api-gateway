{{/*
The object names are fixed, not built from the release name. config.yaml
reaches Redis and the mock service by their Service names, and the monitoring
stack finds the gateway by its namespace and its app label. So this chart is
installed once per namespace, as the release "gateway" in namespace "gateway".
*/}}

{{/*
helm.sh/chart label value: chart name and version
*/}}
{{- define "api-gateway.chart" -}}
{{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Labels for every object: the standard app.kubernetes.io set, plus, for one
component's objects, the app label each component has always had. The
selectors, the network policies, Prometheus's scrape config and the cluster
test all match on app.
  (dict "context" $ "component" "gateway"), or (dict "context" $) for objects
  that belong to no single component
*/}}
{{- define "api-gateway.labels" -}}
app.kubernetes.io/name: {{ .context.Chart.Name }}
app.kubernetes.io/instance: {{ .context.Release.Name }}
app.kubernetes.io/version: {{ .context.Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .context.Release.Service }}
helm.sh/chart: {{ include "api-gateway.chart" .context }}
{{- with .component }}
app.kubernetes.io/component: {{ . }}
app: {{ . }}
{{- end }}
{{- end }}

{{/*
Labels for a component's pods. Shorter than the full set on purpose: a label
that changes with every chart version would roll every pod on every chart
change.
  (dict "context" $ "component" "gateway")
*/}}
{{- define "api-gateway.podLabels" -}}
app: {{ .component }}
app.kubernetes.io/name: {{ .context.Chart.Name }}
app.kubernetes.io/instance: {{ .context.Release.Name }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{/*
An image reference from a values block with repository and tag
*/}}
{{- define "api-gateway.image" -}}
{{ printf "%s:%s" .repository .tag }}
{{- end }}

{{/*
The security settings every container here runs with: no privilege
escalation, a read-only root filesystem, no capabilities
*/}}
{{- define "api-gateway.containerSecurityContext" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
capabilities:
  drop: ["ALL"]
{{- end }}
