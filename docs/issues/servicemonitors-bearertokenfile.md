# Two operator ServiceMonitors rejected by UWM (`bearerTokenFile`) — controller metrics silently unscraped

> **Re-confirmed 2026-12-08** on RHOAI 3.7.0-ea.1 (`rhoai-3.7-ea.1-nightly` @`sha256:ba24f385`, fresh install on cluster-vcb4l, OCP 4.22.22, RHCL 1.4.3): `redhat-ai-gateway-infra/maas-api-metrics`
> is still rejected for `bearerTokenFile`, as are the jobset and otel
> monitors. **Scope grows:** the per-project DSPA monitor is rejected too —
> `evalhub-tenant/ds-pipeline-dspa` ("accesses file system via bearer token
> file"), i.e. every `DataSciencePipelinesApplication` in any user project
> ships an unscrapable ServiceMonitor.

> **Re-scoped 2026-10-16** (n56g8, RHOAI 3.6.0 GA): GA labels
> `redhat-ods-applications` `openshift.io/cluster-monitoring=true`, so the
> RHOAI monitors there moved to **platform** Prometheus and UWM no longer
> rejects them (their new failure mode is TLS — see
> [servicemonitors-tls-servername-platform-prometheus.md](servicemonitors-tls-servername-platform-prometheus.md)).
> Still rejected by UWM for `bearerTokenFile`:
> `redhat-ai-gateway-infra/maas-api-metrics` (MaaS's own API metrics) plus the
> non-RHOAI otel and jobset monitors. GA also ships new `bearerTokenFile`
> monitors (aihub, mcp-lifecycle-operator, kubeflow-trainer) that would hit
> this in any UWM-scraped namespace.

**Jira: NOT FILED** for 3.5 (precedent fix pattern: [RHOAIENG-19954](https://redhat.atlassian.net/browse/RHOAIENG-19954), Kueue, rhoai-2.19). Filing draft below.

> **Re-confirmed 2026-08-05** on a fresh 3.5-nightly install (g767p): both
> rejection events present, verbatim.
>
> **Upstream status (2026-08-05):** a partial fix EXISTS —
> opendatahub-operator `6f918568` (#3812, 2026-08-04) removes
> `bearerTokenFile` from the *operator-metrics* ServiceMonitor — but it is on
> upstream `main`/`rhoai` and downstream `rhoai-3.6-ea.1` only, **not
> `rhoai-3.5`**, and it does not cover `odh-model-controller-metrics-monitor`.
> When filing, request a rhoai-3.5 cherry-pick + odh-model-controller
> coverage. Strong precedent for the mechanism across products:
> [OCPBUGS-88022](https://issues.redhat.com/browse/OCPBUGS-88022) (New) is the
> **identical** rejection for NFD's `nfd-controller-manager-metrics-monitor` —
> relevant to this rig since we deploy NFD; also OCPBUGS-87487
> (compliance-operator), OCPBUGS-97868 (MetalLB, Verified).
>
> **Wider footprint (g767p sweep 2026-08-05):** the same rejection fires in
> **five namespaces** on this cluster — beyond RHOAI's two monitors, also
> `opentelemetry-operator-metrics-monitor` (openshift-operators),
> `jobset-controller-manager-metrics-monitor` (openshift-jobset-operator), and
> one in openshift-gitops-operator. Same operator-SDK scaffolding bug across
> products; cite in the filing as evidence the pattern is systemic.
>
> **Re-confirmed 2026-08-14** on a fresh 3.5-nightly install (bq4x2, nightly
> `bda8c789`): both monitors still rejected, and a cluster-wide sweep found the
> same rejection in the same **five** namespaces (redhat-ods-applications ×2,
> `opentelemetry-operator-metrics-monitor` in openshift-operators,
> openshift-jobset-operator, openshift-gitops-operator) — scope unchanged.
> **Jira hunt 2026-08-14:** still unfiled. Only new related item is
> [RHOAIENG-82836](https://issues.redhat.com/browse/RHOAIENG-82836) (New,
> "[Spike] Replace bearerTokenFile with projected SA token in RHOAI operator
> PodMonitors") — forward-looking hardening, link as *related*, **not**
> coverage of this bug. OCPBUGS-88022 still New; OCPBUGS-97868 now Verified.


- **Symptom:** none user-visible — `make diagnose` is green and the Observability
  dashboard loads. But two components' metrics are silently never scraped.
- **Detection:**
  ```bash
  oc get events -n redhat-ods-applications --field-selector type=Warning,reason=InvalidConfiguration \
    -o jsonpath='{range .items[*]}{.involvedObject.name}: {.message}{"\n"}{end}'
  # controller-manager-metrics-monitor / odh-model-controller-metrics-monitor:
  #   rejected due to invalid configuration: endpoints[0]: it accesses file system
  #   via bearer token file which Prometheus specification prohibits
  ```
- **Root cause (3.5.0):** both ServiceMonitors set
  `endpoints[0].bearerTokenFile`. The prometheus-operator backing OpenShift
  user-workload monitoring prohibits filesystem token access for tenant workloads
  and rejects the whole object. The modern equivalent is
  `authorization.credentials` with a Secret reference.
- **Owners (cannot be fixed in-repo):** `DataScienceCluster/default-dsc` and
  `Kserve/default-kserve` — reconciled by the RHOAI operator, so a local patch is
  reverted, and there is no DSC field to override them.
- **Impact:** RHOAI controller-manager and odh-model-controller metrics are
  absent from UWM. MaaS/gateway/vLLM metrics are unaffected (those come from the
  Kuadrant monitors, `istio-gateway-metrics` and `kserve-llm-models`), so the
  Observability dashboard still populates — but panels fed by these two
  controllers stay empty. Easy to misread as "observability is broken".
- **Diagnosis note:** invisible to resource-existence checks — the objects exist
  and look correct; only Prometheus's rejection *event* reveals they are inert.
- **Fix:** none available — upstream must switch to `authorization.credentials`.

---

## Filing draft (RHOAIENG)

## Summary

On RHOAI 3.5.0 with user-workload monitoring, the RHOAI-operator-reconciled
ServiceMonitors `controller-manager-metrics-monitor` and
`odh-model-controller-metrics-monitor` set `endpoints[0].bearerTokenFile`.
The prometheus-operator behind UWM prohibits filesystem token access for
tenant workloads and **rejects the whole object**:

```
oc get events -n redhat-ods-applications --field-selector type=Warning,reason=InvalidConfiguration
# ...rejected due to invalid configuration: endpoints[0]: it accesses file system
# via bearer token file which Prometheus specification prohibits
```

Result: RHOAI controller-manager and odh-model-controller metrics are silently
absent from UWM. Nothing user-visible fails — dashboards load, health checks
pass — so the gap is easy to misread as "observability broken" when those
panels stay empty.

## Not fixable cluster-side

Both objects are owned/reconciled by the RHOAI operator (via
`DataScienceCluster` / `Kserve`), so local patches are reverted, and no DSC
field overrides them.

## Fix

Replace `bearerTokenFile` with the modern `authorization.credentials` Secret
reference, as was done for the identical Kueue case in RHOAIENG-19954
(Closed/Done, rhoai-2.19) — this is the same bug pattern recurring in two more
components.

## Steps to reproduce

1. OCP 4.20 with user-workload monitoring enabled
   (`cluster-monitoring-config` ConfigMap, `enableUserWorkload: true`).
2. Install RHOAI 3.5.0 nightly; create a default DataScienceCluster with
   kserve Managed. Wait for DSC Ready.
3. Run:
   ```bash
   oc get events -n redhat-ods-applications \
     --field-selector type=Warning,reason=InvalidConfiguration
   ```
   Both ServiceMonitors are rejected with the bearer-token-file message,
   recurring on every prometheus-operator sync.

## Detection

The InvalidConfiguration events above; or absence of
`controller_runtime_*` metrics for these controllers in UWM under load.
