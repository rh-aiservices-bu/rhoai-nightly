# Community keycloak-operator 26.8.2 SSA PATCH loop 409s on OCP 5.0.1 — Keycloak CR never Ready; instance healthy

**Status:** NOT FILED (draft below) — target [keycloak/keycloak](https://github.com/keycloak/keycloak) GitHub issues
(operator area; this repo's subscription notes the community operator is the upstream of RHBK 26, which is a repack of
it). **Jira: TODO** — no Red Hat Jira key known; search for an existing filing before creating one and replace this
placeholder with the real key. **Found:** 2026-11-24, cluster `cluster.nightly.rhai-tmm.dev` (OpenShift 5.0.1, k8s
1.36.5), community keycloak-operator **v26.8.2** (channel `fast`, from community-operators; installed via
[components/operators/keycloak-stack/](../../components/operators/keycloak-stack/), with the filtered catalog
`quay.io/jharmison/keycloak-stack-catalog:v4.22.0` supplying CNPG 1.30.2). **Keycloak instance deployed out-of-band on
this rig:** the OCI Helm chart `oci://ghcr.io/jharmison-redhat/helm-charts/keycloak` **v0.5.0** (release
`instance-keycloak`) applied imperatively —
`helm upgrade --install instance-keycloak … --server-side=false -n keycloak -f <values>` — during a manual, no-ArgoCD
bootstrap; the repo's `make keycloak` path (ArgoCD; [scripts/install-keycloak.sh](../../scripts/install-keycloak.sh))
was **not** used on this cluster. A reader reproducing via `make keycloak` will not hit the Helm 4 failure (that path
syncs client-side — no ServerSideApply sync option; see the Helm 4 note) but **will** still hit the operator's 409 loop,
which is independent of how the chart is applied. **Workaround in this repo:** none — none is needed for the current
wiring: the IdP works end-to-end via the API/route and only the CR status is wrong. If a future consumer gates on
Keycloak CR `Ready=True`, that becomes a real blocker. Deliberately **not** indexed in
[../workarounds.md](../workarounds.md) — no workaround was built; per the repo [mission](../../CLAUDE.md) this file
documents the bug and carries the filing draft.

## Symptom

The Keycloak CR reports **not-ready forever while the instance is completely healthy**:

- `.status.conditions[Ready]` stays `False` ("Waiting for more replicas");
- `.status.phase` stays `null`;
- `.status.observedGeneration` is stuck at 1.

The operator log shows the same failing Service patch on every reconcile:

```text
org.keycloak.operator.controllers.KeycloakServiceDependentResource ->
io.fabric8.kubernetes.client.KubernetesClientException: Failure executing:
PATCH at .../services/keycloak-service?fieldManager=keycloakcontroller&force=true
... 409 ... "the object has been modified; please apply your changes to the
latest version and try again"
```

Meanwhile the workload itself is fully healthy: the `keycloak-0` pod is 1/1 Running, `KeycloakRealmImport/sso` reports
`Done=True`, the CNPG postgres cluster is healthy, and the issuer endpoint
`https://keycloak.<cluster-domain>/realms/sso/.well-known/openid-configuration` returns 200. Only the CR status lies.

## Root cause

The operator's server-side-apply PATCH loop fails persistently with 409 on this OpenShift 5.0.1 API server, and the CR
status only becomes Ready once that patch succeeds. SSA is not broken on this API server in general — apply-style SSA
without a `resourceVersion` succeeds on the very same object (evidence 2); what fails is the operator's specific patch
shape, a fabric8/java-operator-sdk SSA that by inference carries the cached object's `resourceVersion` (evidence 3).
Evidence, all captured 2026-11-24 on the cluster above:

1. **`managedFields` is null on 16 sampled objects across 11 namespaces — sampled, not exhaustive.** Checked 2026-11-24:
   `svc/kubernetes` (default); the Services in `openshift-dns`; every object checked in `keycloak`;
   `catsrc/redhat-operators` (openshift-marketplace); `svc/router-default` (openshift-ingress); `deploy/oauth-openshift`
   (openshift-authentication); `svc/prometheus-k8s` (openshift-monitoring); `deploy/ingress-operator`
   (openshift-ingress-operator); `deploy/olm-operator` (openshift-operator-lifecycle-manager);
   `machineset/cluster-z9wzn-gpu-2a` (openshift-machine-api); `clusterpolicy/gpu-cluster-policy` (nvidia-gpu-operator) —
   consistent with cluster-wide disabled managedFields on OCP 5.0.
2. **Apply-style patches without a `resourceVersion` succeed.** A manual `oc apply --server-side --force-conflicts`
   against the same `keycloak-service` exits 0 with "serverside-applied" — the API accepts apply patches; it is the
   operator's specific patch shape that fails.
3. **The 409 is deterministic with zero concurrent writers; the stale-`resourceVersion` mechanism is inferred, not
   captured.** Observed: the same patch 409s on every reconcile and across operator pod restarts, and nothing is
   actually racing the operator (the Service's `resourceVersion` was stable over sampling). The operator stack is
   java-operator-sdk 5.5.0 on fabric8 kubernetes-client 7.8.0 — read from the keycloak-operator pod startup log
   (`Operator SDK 5.5.0 (commit: 7fcafcb)`, `Client version: 7.8.0`). Inferred, no request body captured: the patch
   carries the cached object's `resourceVersion`, already stale on arrival, so it can never succeed — the probable
   mechanism, not an observed fact.
4. **The Service is intentionally portless, so the operator must patch it.** The chart deploys `keycloak-service` with
   no `spec.ports` (chart comment: "the RHBK operator co-owns this Service and fills its spec") and expects the operator
   to fill the ports on reconcile — a healthy CR status depends on that patch succeeding. On the previous OCP 4.x rig
   the same chart + operator combination filled the ports with no such loop. **Hypothesis (unverified) for why:** the
   repo's `make keycloak` path deploys the chart as an ArgoCD Application with a Helm source and **no** ServerSideApply
   sync option (`scripts/install-keycloak.sh`, `instance-keycloak` Application — `syncPolicy` sets automated
   prune/selfHeal only), so ArgoCD applied client-side there; how the old rig avoided the operator-side 409 is
   unverified. With the Service Helm-managed on OpenShift 5.0.1, the operator's persistent-409 loop is what remains.

### Helm 4 note (secondary, same incident)

`helm install` with Helm 4 defaults to server-side apply and **fails outright on the portless Service create**
(`spec.ports: Required value`). `--server-side=false` (client-side 3-way merge) deploys cleanly and preserves the
operator's ports — this rig's out-of-band install runs that way (see Status), and the repo's `make keycloak` path dodges
it too (ArgoCD syncs the chart client-side) — but neither can fix the operator's own 409 loop above. The
portless-Service pattern is a footgun for any Helm 4 default-SSA consumer of the chart.

## Detection

```bash
# CR never Ready despite healthy pods:
oc get keycloak keycloak -n keycloak \
  -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'   # False

# The 409 PATCH loop (count grows on every reconcile):
oc logs deploy/keycloak-operator -n keycloak --since=5m 2>&1 \
  | grep -c "KeycloakServiceDependentResource.*409"

# The OCP 5.0 signature — no managedFields on the sampled objects (16 objects
# across 11 namespaces on 2026-11-24; see Root cause for the sample list):
oc get svc kubernetes -n default -o json | jq '.metadata.managedFields'  # null
```

## No workaround carried

The Keycloak wiring works end-to-end via the API/route — console login, the OIDC issuer and realm imports all function;
only the CR status is wrong. Per the repo [mission](../../CLAUDE.md) this degrades UX, not function, so it is documented
here and filed upstream rather than worked around. Revisit only if something starts gating on Keycloak CR `Ready=True` —
that consumer would be the real blocker.

## References

- The keycloak-operator pod startup log (after operator restart) — the version evidence:
  `Operator SDK 5.5.0 (commit: 7fcafcb)` (java-operator-sdk 5.5.0) and `Client version: 7.8.0` (fabric8
  kubernetes-client 7.8.0)
- `oci://ghcr.io/jharmison-redhat/helm-charts/keycloak` v0.5.0, `templates/service.yaml` — the co-ownership comment
  ("the RHBK operator co-owns this Service and fills its spec") documenting the portless-Service contract
- [scripts/install-keycloak.sh](../../scripts/install-keycloak.sh) — the `instance-keycloak` ArgoCD Application (lines
  232–518): Helm source with no ServerSideApply sync option (`syncPolicy` at lines 508–517 sets automated prune/selfHeal
  only)

## Filing draft (github.com/keycloak/keycloak — operator area)

> **Title:** keycloak-operator 26.8.2: server-side-apply PATCH loop fails with persistent 409 "the object has been
> modified" on OpenShift 5.0.1 (no managedFields on any sampled object) — Keycloak CR status never Ready
>
> **Environment:** OpenShift 5.0.1 (kubernetes 1.36.5); community keycloak-operator v26.8.2 (channel `fast`, from
> community-operators); java-operator-sdk 5.5.0, fabric8 kubernetes-client 7.8.0 — both read from the keycloak-operator
> pod startup log (`Operator SDK 5.5.0 (commit: 7fcafcb)`, `Client version: 7.8.0`). Keycloak CR deployed from a Helm
> chart that ships the `keycloak-service` Service portless by design (the operator is expected to fill `spec.ports` on
> reconcile); CNPG postgres healthy.
>
> On every reconcile the operator logs a failing Service patch:
>
> ```
> org.keycloak.operator.controllers.KeycloakServiceDependentResource ->
> io.fabric8.kubernetes.client.KubernetesClientException: Failure executing:
> PATCH at .../services/keycloak-service?fieldManager=keycloakcontroller&force=true
> ... 409 ... "the object has been modified; please apply your changes to the
> latest version and try again"
> ```
>
> The Keycloak CR consequently never becomes Ready: `.status.conditions[Ready]` stays False ("Waiting for more
> replicas"), `.status.phase` is null, and `observedGeneration` is stuck at 1 — while the workload is healthy (pod 1/1
> Running, realm import Done, issuer endpoint 200).
>
> Evidence:
>
> 1. `metadata.managedFields` is null on **all 16 objects sampled across 11 namespaces** (2026-11-24) — sampled, not
>    exhaustive: `svc/kubernetes` (default); the Services in `openshift-dns`; every object checked in the keycloak
>    namespace; `catsrc/redhat-operators` (openshift-marketplace); `svc/router-default` (openshift-ingress);
>    `deploy/oauth-openshift` (openshift-authentication); `svc/prometheus-k8s` (openshift-monitoring);
>    `deploy/ingress-operator` (openshift-ingress-operator); `deploy/olm-operator`
>    (openshift-operator-lifecycle-manager); `machineset/cluster-z9wzn-gpu-2a` (openshift-machine-api);
>    `clusterpolicy/gpu-cluster-policy` (nvidia-gpu-operator) — consistent with cluster-wide disabled managedFields on
>    OpenShift 5.0.
> 2. Manual `oc apply --server-side --force-conflicts` against the same Service **succeeds** — the API accepts
>    apply-style patches that carry no `resourceVersion`.
> 3. The 409 is deterministic across operator pod restarts, with zero concurrent writers (the Service's
>    `resourceVersion` is stable over sampling). **Probable mechanism, not captured** — no request body was recorded:
>    the operator's patch sends the cached object **including its `resourceVersion`**, already stale on arrival, so the
>    patch can never succeed.
>
> Repro: on OCP 5.0.1, install keycloak-operator 26.8.2 and create any Keycloak CR; observe the
> `KeycloakServiceDependentResource` PATCH 409 loop in the operator logs and the CR status stuck not-Ready while the
> pods run healthy.
>
> Expected: the operator reconciles its managed objects on OpenShift 5.0.1 the way it does on 4.x — e.g. by retrying the
> patch from a fresh GET (dropping the stale `resourceVersion`) or by using apply-style patches — so the Keycloak CR
> reaches Ready.
