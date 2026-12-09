# 3.7 OdhDashboardConfig: deprecated-flag CEL rules fail with "no such key" instead of the deprecation message

**Jira: NOT FILED** — filing target: RHOAIENG (Dashboard — OdhDashboardConfig
CRD). Low severity; this file is the ready-to-file draft.

Found 2026-12-08 on cluster-vcb4l, fresh install of RHOAI 3.7.0-ea.1
(`rhoai-3.7-ea.1-nightly` @`sha256:ba24f385`).

## Symptom

Applying a 3.6-era `OdhDashboardConfig` that sets the now-deprecated
`spec.dashboardConfig.externalModels` to a fresh 3.7 cluster fails with:

```
OdhDashboardConfig.opendatahub.io "odh-dashboard-config" is invalid: spec.dashboardConfig:
Invalid value: "object": no such key: externalModels evaluating rule:
DEPRECATED: spec.dashboardConfig.externalModels must be removed or left unchanged.
```

In this repo it blocked the `instance-rhoai` ArgoCD sync on the first 3.7
install (fixed on our side by dropping the flag, commit 219552e). The
rejection itself is intended; the **evaluation error** is not — the user gets
a CEL runtime error (`no such key`) prepended to the message instead of a
clean validation failure.

## Root cause

The CRD's transition rules for several deprecated fields compare against
`oldSelf` without first checking the key exists there:

```
!has(self.externalModels)            || self.externalModels == oldSelf.externalModels
!has(self.disableAcceleratorProfiles)|| self.disableAcceleratorProfiles == oldSelf.disableAcceleratorProfiles
!has(self.disableHardwareProfiles)   || self.disableHardwareProfiles == oldSelf.disableHardwareProfiles
!has(self.disableFineTuning)         || self.disableFineTuning == oldSelf.disableFineTuning
!has(self.maasAuthPolicies)          || self.maasAuthPolicies == oldSelf.maasAuthPolicies
```

When the live object (created by the operator without the key) is updated to
add it, `oldSelf.<field>` raises `no such key`. The `mlflow` rule in the same
CRD is written correctly:

```
!has(self.mlflow) || (has(oldSelf.mlflow) && self.mlflow == oldSelf.mlflow)
```

## Detection

```bash
oc get crd odhdashboardconfigs.opendatahub.io -o json | jq -r '.spec.versions[]
  | select(.served) | .schema.openAPIV3Schema.properties.spec.properties.dashboardConfig
  ["x-kubernetes-validations"][]? | .rule' | grep 'oldSelf' | grep -v 'has(oldSelf'
# Any output = a rule that can raise "no such key"
```

## Expected

Every deprecated-field transition rule guards with `has(oldSelf.<field>)`
(like `mlflow`), so adding a deprecated field fails with only the
`DEPRECATED: ... must be removed` message.

## Workaround

None needed — remove the deprecated fields from the config (done in this
repo for `externalModels`).
