# OdhDashboardConfig `externalModels` CEL rule rejects the whole config

**Jira: [RHAI-151180](https://redhat.atlassian.net/browse/RHAI-151180)** (filed 2026-12-10).
No workaround carried: the field was removed from
`components/instances/rhoai-instance/base/odh-dashboard-config.yaml` (it is
deprecated in 3.6, so dropping it is the correct config, not a patch).

Found 2026-12-10 on cluster-xz8kf (OCP 5.0.4), `rhods-operator.3.6.0`.

## Symptom

`instance-rhoai` stays OutOfSync. Its last sync operation is Failed after 5
retries and its history is empty. 60 of the 61 flags in our
`odh-dashboard-config.yaml` are absent on the cluster.

## Root cause

3.6.0 CRD `odhdashboardconfigs.opendatahub.io` (v1alpha, storage) has:

```
rule: !has(self.externalModels) || self.externalModels == oldSelf.externalModels
msg:  DEPRECATED: spec.dashboardConfig.externalModels must be removed or left unchanged.
```

It does not check `has(oldSelf.externalModels)`. The dashboard operator creates
the CR first without the key, so the Argo CD patch that adds it fails with a CEL
runtime error and the whole object is rejected:

```
spec.dashboardConfig: Invalid value: "object": no such key: externalModels evaluating rule: ...
```

## Detection

```bash
oc apply --dry-run=server -f components/instances/rhoai-instance/base/odh-dashboard-config.yaml
# "no such key: externalModels" = bug live and field still in the manifest
oc get application.argoproj.io instance-rhoai -n openshift-gitops \
  -o jsonpath='{.status.operationState.message}{"\n"}'
```

Proven on xz8kf: the manifest as-is fails the server dry-run, the same manifest
without `externalModels` is accepted.

## Still open

`connectionTest: true` is also not in the 3.6 schema and is pruned silently, so
`instance-rhoai` stays OutOfSync on `OdhDashboardConfig` even after this fix.
`ConfigMap/model-catalog-sources` is also OutOfSync: model-registry-operator
owns it and rewrites it to `catalogs: []`.
