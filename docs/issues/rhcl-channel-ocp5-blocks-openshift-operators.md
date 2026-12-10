# RHCL channel `stable` missing on OpenShift 5 blocks all of openshift-operators

**Jira: [RHAI-151181](https://redhat.atlassian.net/browse/RHAI-151181)** (filed 2026-12-10).
Workaround: [A14](../workarounds.md).

Found 2026-12-10 on cluster-xz8kf (OCP 5.0.4, SNO, platform None), RHOAI 3.6.0
from `rhoai-3.6-nightly`.

## Symptom

`make sync`: `connectivity-link` Degraded, `instance-kuadrant` Missing, and
`opentelemetry-operator` Degraded too. Later `external-secrets-operator` goes
Degraded. `make sync` still ends with "0 skipped/warnings".

## Root cause

`redhat-operator-index:v5.0` publishes `rhcl-operator` only on `stable-1.5`
(`rhcl-operator.v1.5.1`). `components/operators/connectivity-link/subscription.yaml`
asks for `stable`:

```
ResolutionFailed=True ConstraintsNotSatisfiable: no operators found in channel stable of package rhcl-operator ...
```

OLM resolves all Subscriptions in a namespace together. RHCL is
AllNamespaces-only, so it sits in `openshift-operators` with otel and
external-secrets, and the one failing Subscription blocks all of them. Their
conditions show the RHCL message, not their own.

## Detection

```bash
oc get packagemanifest rhcl-operator -n openshift-marketplace \
  -o jsonpath='{range .status.channels[*]}{.name} {end}{"\n"}'   # no "stable" = affected
oc get sub -n openshift-operators \
  -o jsonpath='{range .items[*]}{.metadata.name}: {.status.conditions[?(@.type=="ResolutionFailed")].status}{"\n"}{end}'
```

## Workaround

A14: `deploy-apps.sh` patches the `connectivity-link` Application with a
kustomize patch to `stable-1.5` when the cluster is 5.x. Verified on xz8kf:
RHCL 1.5.1, otel 0.158.0 and external-secrets all resolved within a minute,
`instance-kuadrant` Synced/Healthy after one re-sync (its 5 retries were used up
while the CRDs were missing).

Note: RHCL 1.5 is a consolidated operator (no separate Authorino/Limitador
CSVs). MaaS and `make observability` on OCP 5 were not tested with it.
