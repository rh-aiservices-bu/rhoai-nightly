# RHCL `kuadrant-wasm-shim` fails to load in the OCP5 sail envoy — AuthPolicy enforcement is fail-closed, all `maas.apps` traffic 5xx

**Status:** NOT FILED (draft below) — target: a **comment on
[CONNLINK-1589](https://issues.redhat.com/browse/CONNLINK-1589)** ("The
`openshift-ai-inference-istio` Gateway pod's Envoy proxy fails to load the
`kuadrant-wasm-shim`"; status **Refinement** as of 2026-11-25) — the wedge is
already filed upstream, so this evidence joins the existing issue rather than
opening a new CONNLINK one (MaaS-class issues flow to CONNLINK).
**OCPBUGS only if the sail envoy build is proven at fault** — the initial
trigger is not isolated to a component build; the
persistence mechanism is localized to the sail control plane's cached
translation (Root cause, 2026-11-22 findings) and the 1.5.1 fix content is
confirmed locally (Churn-fix confirmation), pending RHCL 1.5.1 (2026-11-24).
**Found:** 2026-11-19, cluster `nightly.rhai-tmm.dev` (OpenShift 5.0.1, RHOAI
`rhods-operator.3.6.0` nightly, RHCL 1.5.0), immediately after the
workarounds.md §E1 pod-bounce remedy (RHOAIENG-67925) re-enabled AuthPolicy
enforcement on the MaaS gateway.
**Workaround in this repo:** none that restores traffic — enforcement
(fail-closed) is kept as the current honest state (workarounds.md **E1**);
the unenforced rollback is not cleanly reachable and is a security hole. A
recovery sequence for a wedged gateway exists (churn-trigger fix + istiod
bounce — see **Recovery** below); the expected full unblock is RHCL 1.5.1's
paired components on 2026-11-24.
Not a mitigation for this defect: Prevention for the bootstrap race that
triggered the §E1 remedy — `components/operators/connectivity-link/` wave-orders
the `openshift-default` GatewayClass (wave 0) ahead of the RHCL Subscription
(wave 1). The OOM-churn trigger is mitigated for the kuadrant-operator only:
an SSA resource patch in the connectivity-link component plus an imperative
CSV-template patch on the live cluster raise that Deployment's memory limit
(remove-when: RHCL 1.5.1 ships the churn
fix, [kuadrant/kuadrant-operator#2398](https://github.com/Kuadrant/kuadrant-operator/pull/2398),
per RHOAIENG-103592). The rhcl-operator-generated mcp-gateway-controller
carries no workaround: its 256Mi limit is hardcoded in the kuadrant-operator's
embedded chart with no knob, and the chart's ~20s re-render loop outpaces any
declarative re-assert — the occasional idle OOMKill is accepted, and
parameterizing the chart's controller resources is the upstream ask (see the
workarounds.md second-leg Prevention entry). The wasm wedge post-churn is NOT
mitigated by these measures — it is a separate upstream defect, still
fail-closed without a wasm fix.

## Symptom

After the §E1 remedy (deleting the Kuadrant operator pod) restores
`Accepted=True` on the gateway AuthPolicies, every request to the MaaS gateway
hostname returns **5xx** — both MaaS inference (`GET /maas-api/v1/models`,
chat completions) and the consumer-portal API
(`GET /maas-portal/maas/api/v1/whoami`); `GET /maas-api/health` stays 200
except in the 503 phase below. Status-code timeline (2026-11-19 UTC):
RCA window ~22:2x–22:5x — models **500**, health **200**; ~23:1x, after the
envoy pods restarted and the `maas-consumer-portal-extproc-bypass`
EnvoyFilter appeared — **503 on both**; re-probe 23:48 — models **500**,
health **200** again. The AuthPolicies report Accepted/Enforced throughout,
so the failure is invisible from the policy API.

Security exposure in the pre-remedy state: while the §E1 cached dependency
probe left every AuthPolicy unenforced on the gateway, anonymous
`GET /maas-api/v1/models` returned **200** — the MaaS API was fully exposed.
The remedy trades that exposure for the fail-closed 5xx above.

## Root cause

Envoy-internal remote wasm fetch failure. The Kuadrant-generated EnvoyFilter
on the gateway loads `kuadrant-wasm-shim` as a remote wasm plugin —
`vm_config.code.remote` →
`kuadrant-operator-wasm.openshift-operators.svc:8082/plugin.wasm` — with
`failure_policy: FAIL_RELOAD`. The sail envoy (run by the ingress operator;
Gateway API controller `openshift.io/gateway-controller/v1`, no
servicemeshoperator3 on OCP 4.20.32+/OCP5) fails the fetch **inside envoy**:

- the wasm server is verified serving the plugin (HTTP 200, 5.4MB);
- a curl pod carrying the envoy workload's identical labels fetches it fine;
- freshly started envoy pods fail the fetch instantly (~0.5s).

So the network path is good and the failure is envoy-internal — a signature
matching no known issue. `FAIL_RELOAD` makes the failed load fail-closed: the
filter chain rejects everything it governs, which is the 5xx above.

**Persistence mechanism (2026-11-22 testing):** the wedge outlives every
remedy aimed at the envoy side. After a churn episode the module fails to
load on EVERY envoy — fresh or old, any config, any operator version — while
the serving side verifies healthy end-to-end: the envoy wasm-fetch cluster
counters show `rq_success:2 rq_error:0`, an envoy-situ curl pod fetches
200/5.4–5.6MB, `config_dump` confirms the clusters are plaintext (mTLS ruled
out), the endpoints are correct, and the operator pod itself serves the shim
on :8082. A fresh envoy fails its first load in <50ms: `createWasm: failed
to load (in progress)` followed by `(cached)` — the module never
instantiates. An `istiod-openshift-gateway` pod bounce heals the load
immediately (the module's own logging appears); the per-envoy poison lives
in the sail control plane's cached translation, inherited by every fresh
envoy. Consequence: wedged-gateway recovery = fix the churn trigger + bounce
istiod; the §E1 operator pod-bounce alone was never sufficient (see
**Recovery**).

**Not the NetworkPolicy class of
[kuadrant-operator#2234](https://github.com/Kuadrant/kuadrant-operator/issues/2234)**
(deny-all NetworkPolicy in `kuadrant-system` blocking the wasm fetch, fixed by
[#2244](https://github.com/Kuadrant/kuadrant-operator/pull/2244), merged
2026-09-16 on main): that root cause is ruled out by the NetworkPolicy allow
proof in the evidence bundle below.

## Churn-fix confirmation (2026-11-22)

Upstream kuadrant-operator v1.6.0 plus PR
[#2398](https://github.com/Kuadrant/kuadrant-operator/pull/2398)'s four
determinism commits (built locally as
`quay.io/jharmison/kuadrant-operator:v1.6.0-2398`) rendered the gateway's
wasm EnvoyFilter deterministically — 0 rewrites over 90s. RHCL 1.5.1's
planned fix content works as claimed.

Test caveat: the run was an operator-only swap (upstream shim + RHCL
authorino). RHCL 1.5.1 ships wasm-shim 0.15.0 PAIRED with authorino 0.28.0,
and the pair matters: the swapped state showed per-request shim→authorino
gRPC failures (`gRPC status code is not OK`) that the matched pairing does
not show.

### Testing technique — a modified operator image under OLM

OLM continuously enforces the CSV bundle spec on operator Deployments: env,
resource, and image patches revert in seconds (generation churn ~1 per 2.5
minutes; OLM itself is CVO-managed and cannot be paused). The only stable way
to test a modified operator image is to patch the CSV's embedded deployment
template — OLM then enforces the patched spec; revert by patching the CSV
back:

```bash
oc patch csv <csv-name> -n <namespace> --type=json -p='[{"op":"replace",
  "path":"/spec/install/spec/deployments/0/spec/template/spec/containers/0/image",
  "value":"<image>"}]'
```

## Recovery

Wedged-gateway recovery sequence:

1. Remove or fix the churn trigger.
2. Bounce `istiod-openshift-gateway`.
3. Verify the wasm loads — envoy logs `wasm log kuadrant-wasm-shim …`.
4. Verify traffic.

RHCL 1.5.1 (paired wasm-shim 0.15.0 + authorino 0.28.0) + istiod bounce is
the expected full unblock on 2026-11-24; test tracker CONNLINK-2003 was
still New as of 2026-11-22, so the date is at risk.

## Second reproduction (2026-11-25) — new trigger path, same wedge

Reproduced on a second rig, `cluster.nightly.rhai-tmm.dev` (OCP 5.0.1, RHCL
1.5.0 — the same platform versions as the 2026-11-19 observation; the rig
still ran RHCL 1.5.0, so the 1.5.1 unblock expected above was not in place
when this fired). "Second rig" is literal, not a re-observation on the same
cluster: the 2026-11-19 sighting (see **Found**) predates this cluster's
existence — `cluster.nightly.rhai-tmm.dev` was installed 2026-11-24 (nodes
aged <1h at first contact), so the 11-19 observation on `nightly.rhai-tmm.dev`
was necessarily a different (since-retired) rig. The trigger path is new and
involves neither OOM churn nor a prior §E1 remedy: **the kuadrant-operator
pod predated the inference GatewayClass/Gateway by roughly 3 hours** (pod
ages when observed ~21:25Z: operator 4h31m, Gateway ~70m) — a manual install
with no ordering gate, the trigger condition observed on this rig; the repo's
GitOps path closes the same bootstrap race with the wave-ordering documented
in the `components/operators/connectivity-link/gatewayclass.yaml` header
(see workarounds.md §E1, Prevention).

- **Fail-open pre-remedy state:** the operator cached the provider probe, so
  the gateway AuthPolicy reported `Accepted=False reason=MissingDependency`
  ("[Gateway API provider (istio / envoy gateway)] is not installed, please
  restart Kuadrant Operator pod once dependency has been installed" — the
  RHOAIENG-67925 cached-probe class), and the gateway was **silently
  unenforced (fail-open)**: `GET /llm/<model>/v1/models` returned **200
  anonymously from the public internet** — the ELB's port 80 answered 200
  with an arbitrary `Host:` header — while the policy was in place. The same
  exposure the 2026-11-19 incident saw on `maas.apps`, here measured from
  outside the cluster.
- **Remedy applied:** created the `kuadrant-system` namespace plus a barebones
  `Kuadrant` CR (`spec: {}`) → authorino + limitador Running in ~20s. The
  policy still reported MissingDependency (the stale cached probe), so per
  the §E1 remedy the `kuadrant-operator-controller-manager` pod (ns
  `openshift-operators`) was deleted → **Accepted=True within ~45s**.
- **The wasm wedge fired identically:** the Kuadrant EnvoyFilters
  `kuadrant-auth-openshift-ai-inference` and `kuadrant-openshift-ai-inference`
  materialized on the gateway, and envoy logged the same failure signature:
  `critical envoy wasm ... Plugin configured to fail closed failed to load`,
  `createWasm: failed to load (cached) from
  http://kuadrant-operator-wasm.openshift-operators.svc.cluster.local:8082/plugin.wasm`,
  `Plugin kuadrant-wasm-shim failed to load` → **all governed traffic 500**,
  verified both keyless and with a valid Kubernetes SA bearer token.
- **Server side verified healthy again:** the wasm URL returns HTTP 200,
  5,465,709 bytes, fetched from an unrelated pod, and the NetworkPolicies in
  `openshift-operators`/`kuadrant-system` are not blocking — the same "server
  verified serving, still fails envoy-internally" signature as the original
  observation, again ruling out the kuadrant-operator#2234 NetworkPolicy
  class.
- **Bounce remedy for the load race, a new divergence:** a gateway-pod
  bounce alone healed the wasm load here (shim loaded cleanly, no
  failed-load criticals afterward). On the 2026-11-19 rig the §E1 operator
  pod-bounce alone was never sufficient and an `istiod-openshift-gateway`
  bounce was required — the failed-load poison there lived in the sail
  control plane's cached translation. The persistence mechanism may differ
  between the two observations (per-envoy cache vs control-plane cache) and
  is unresolved.
- **State kept:** enforcement (fail-closed — secure, bricked) per the
  honest-state doctrine in the Status block; the measured public-internet
  exposure above makes an ELB security-group lockdown recommended regardless.

What this second reproduction adds: the wedge is not specific to
`maas-default-gateway` (it fires on the platform inference gateway too), it
follows a plain §E1 pod-bounce with no churn episode in between, and the
fail-open pre-remedy state reproduces end-to-end — any RHCL install that
precedes its GatewayClass leaves the gateway wide open until the operator pod
is bounced.

## Detection

```bash
# Envoy logs: wasm fetch failure (wasm.cc:319) and load-task failure ("Task failed")
DEP=$(oc get deploy -n openshift-ingress \
  -l gateway.networking.k8s.io/gateway-name=maas-default-gateway \
  -o jsonpath='{.items[0].metadata.name}')
oc logs -n openshift-ingress deploy/$DEP -c istio-proxy | grep -iE "wasm|Task failed"

# The Kuadrant-generated EnvoyFilter: remote wasm code + fail-closed policy
oc get envoyfilter -n openshift-ingress -o yaml | grep -B2 -A8 "vm_config"

# Traffic: policy-governed paths 5xx, /health 200 (503 on both ~23:1x UTC
# 2026-11-19, after envoy pod restarts)
curl -sk https://maas.apps.<cluster-domain>/maas-api/v1/models \
  -o /dev/null -w "models: %{http_code}\n"    # 5xx (500 in the ~22:2x–22:5x RCA window)
curl -sk https://maas.apps.<cluster-domain>/maas-api/health \
  -o /dev/null -w "health: %{http_code}\n"    # 200

# Policies report Accepted despite the dead shim
oc get authpolicies.kuadrant.io -A
```

## Evidence bundle

- **Envoy logs:** two distinct strings, in different failure phases. During
  the 2026-11-19 22:5x window envoy logged BOTH — the fetch-failure warning
  `wasm.cc:319 Wasm remote code fetch is unstable and may cause a crash`
  (repeating on every fetch attempt) and the load-task error `wasm log
  kuadrant-wasm-shim … : Task failed: "0"` (context.cc:1160); a later tail
  (23:48Z) showed only the remote-fetch warning. Plus fail-closed 5xx;
  fresh envoy pods fail instantly (~0.5s), deterministically.
- **Wasm server verified:** `kuadrant-operator-wasm.openshift-operators.svc:8082/plugin.wasm`
  serves HTTP 200 with the 5.4MB plugin.
- **curl-vs-fresh-envoy side-by-side:** the same URL at the same moment —
  curl 200/5.4MB, fresh envoy fetch failure.
- **Generated EnvoyFilter YAML:** `vm_config.code.remote` pointing at the wasm
  URL with `failure_policy: FAIL_RELOAD` (fail-closed).
- **NetworkPolicy allow proof:** a curl pod with labels identical to the envoy
  workload reaches the wasm server — the network path is good, ruling out the
  #2234 class.
- **Gateway/provider details:** Gateway `maas-default-gateway` (ns
  `openshift-ingress`), Gateway API controller
  `openshift.io/gateway-controller/v1` (ingress-operator embedded sail library;
  no servicemeshoperator3), RHCL 1.5.0, OpenShift 5.0.1, RHOAI
  `rhods-operator.3.6.0` nightly.
- **Triage context — support caveat:** RHCL 1.4/1.5 release notes name OSSM
  3.4 as the only supported Gateway API provider; the ingress-operator sail
  combination is undocumented/unsupported territory, which explains the lack
  of test coverage. RHCL 1.4.0 was deprecated for the same class of
  integration incompatibility.
- **Consumer-side knobs are not a rescue:** `AUTH_SERVICE_FAILURE_MODE`
  (default deny — the fail-closed 5xx) and `AUTH_SERVICE_TIMEOUT` (+ the
  rate-limit twins) are env vars on the kuadrant-operator Deployment,
  operator-wide, and apply only post-load (CONNLINK-1956, support case
  07801313 — itself a RHOAI MaaS + RHCL case). No documented non-wasm
  enforcement path exists (no ambient/extproc alternative found).
- **Upstream fix status:** RHCL 1.5.1 is staged (CONNLINK-2004 + regression
  tickets, 2026-11-11); its fix content is confirmed locally (see Churn-fix
  confirmation, 2026-11-22), pending publication — test tracker
  CONNLINK-2003 was still New as of 2026-11-22.

## Related, unconfirmed — blocked behind this defect

Session-flow tokens carry `azp=maas-consumer-portal` while the gateway's
`maas-gateway-auth` policy demands `azp==maas-api` (the AITenant OIDC
clientId; single-client `azp` enforcement is RHOAIENG-103680), and the
rendered policy's own `TODO(MS-0007)` admits no ID-token pass-through. If
real, even a fixed wasm shim leaves the `maas.apps` portal session flow
rejected at maas-api. **Unverifiable until this defect resolves — treat as
unconfirmed, not a claim.**

## References

- [kuadrant-operator#2234](https://github.com/Kuadrant/kuadrant-operator/issues/2234)
  — same failure signature (wasm pull failure → FAIL_RELOAD → all traffic
  blocked), but NetworkPolicy-caused and fixed by
  [#2244](https://github.com/Kuadrant/kuadrant-operator/pull/2244); **not our
  root cause**
- CONNLINK-1595, CONNLINK-1878, CONNLINK-1956, CONNLINK-595
- CONNLINK-1589 — the already-filed upstream wedge issue this evidence joins as
  a comment (Refinement as of 2026-11-25); CONNLINK-1590 (install order with
  Istio/RHOAI → degraded AuthPolicies); CONNLINK-1913 (headless
  authorino-authorization Service → ext_authz gRPC fails with zero requests)
- CONNLINK-2003 (1.5.1 test tracker; New as of 2026-11-22), CONNLINK-2004
  (1.5.1 staging)
- CONNLINK-2030 (MaaS issues flow to CONNLINK)
- [RHOAIENG-67925](https://redhat.atlassian.net/browse/RHOAIENG-67925) (the §E1
  cached dependency probe) — its pod-bounce remedy is what surfaces this
  state; CONNLINK-595 is its precedent cousin on the RHCL side (same
  cached-probe pattern, fixed in RHCL 1.2)

## Filing draft (CONNLINK; mirror on Kuadrant/kuadrant-operator)

Retargeted 2026-11-25: the wedge is already filed upstream —
[CONNLINK-1589](https://issues.redhat.com/browse/CONNLINK-1589), "The
`openshift-ai-inference-istio` Gateway pod's Envoy proxy fails to load the
`kuadrant-wasm-shim`" — status **Refinement** (not fixed), zero comments as of 2026-11-25. Reported by
CableLabs on a related but distinct platform variant: OCP 4.20, OSSM3 servicemeshoperator3 v3.3.5, RHCL
1.4.2, RHOAI 3.4.2, `openshift-ai-inference` gateway in `openshift-ingress`, wasm-shim failing on
**cold start**, fail_closed → 503 or per-thread inconsistent blocking. Our evidence therefore goes as a
**comment** on that issue, not a new one. What the comment adds beyond 1589: an independent reproduction
on OCP 5.0.1 / RHCL 1.5.0 / sail-via-ingress-operator (no servicemeshoperator3); the
"(in progress)→(cached)" race variant vs the cold-start variant; the full fail-open install-order window
that preceded the wedge (cross-ref CONNLINK-1590, RHOAIENG-67925); the gateway-pod-bounce remedy; the
post-load authz failure consistent with the CONNLINK-1913 topology (headless authorization Service;
authorino-operator 1.4.4 in that report) with our zero-requests + healthy-transport evidence; and the
translation-layer observation (hash-named AuthConfig shards with fingerprint-hash hosts → authorino
answers `Service not found`).

Canonical paste-ready comment text — `/tmp/opencode/CONNLINK-1589-comment.md` is an exact copy of
everything below the rule.

---

**Independent second reproduction — different platform variant, new trigger path, and a post-load follow-on**

Environment: cluster `cluster.nightly.rhai-tmm.dev` — OpenShift **5.0.1**, RHCL **1.5.0** (CSVs cluster-wide,
OLMv1-style), RHOAI `rhods-operator.3.6.0` nightly (catalog digest `sha256:cb18b636…`). Gateway API provider is the
**ingress-operator embedded sail** (no servicemeshoperator3 on this platform), gateway `openshift-ai-inference` in
`openshift-ingress` — the same logical gateway (named `openshift-ai-inference-istio` in this report). The
authorino-operator image is digest-pinned (`registry.redhat.io/rhcl-1/authorino-rhel9-operator@sha256:dd4629ca…`,
version not tagged); its `<name>-authorino-authorization` Service is **headless (ClusterIP: None)** — the
CONNLINK-1913 topology (headless authorization Service; authorino-operator 1.4.4 in that report). First observed
2026-11-19 on a separate rig (same platform versions), same failure signature immediately after an
operator-pod-bounce remedy for the cached dependency probe (RHOAIENG-67925) re-enabled AuthPolicy enforcement; the
OOM-re-render churn trigger appeared a day later (2026-11-20), and an istiod bounce healed the wasm load there. What
follows is the second, independent reproduction, with a different trigger.

**Trigger path — new here: a fail-open window preceding the wasm wedge (cf. CONNLINK-1590).** The kuadrant-operator
pod predated the inference GatewayClass/Gateway by roughly 3 hours (manual install, no ordering gate), so the
operator cached the provider probe: the gateway AuthPolicy sat at `Accepted=False reason=MissingDependency`
("[Gateway API provider (istio / envoy gateway)] is not installed, please restart Kuadrant Operator pod once
dependency has been installed" — the cached-probe class also seen in RHOAIENG-67925) and the gateway was **silently
unenforced (fail-open)** — `GET /llm/<model>/v1/models` returned **200 anonymously from the public internet** (the
gateway ELB's port 80 answered 200 with an arbitrary `Host:` header, verified from outside the cluster). That is the
CONNLINK-1590 install-order failure mode (RHCL before istio → AuthPolicies not accepted) with a worse outcome than
its "degraded" state: the policy exists and nothing enforces it.

**Remedy sequence:** created the `kuadrant-system` namespace plus a barebones `Kuadrant` CR (`spec: {}`) → authorino +
limitador Running in ~20s → policy still MissingDependency (stale cached probe) → deleted
`kuadrant-operator-controller-manager` → `Accepted=True` within ~45s.

**The wedge then fired as in this issue — in a new variant.** The Kuadrant EnvoyFilters
(`kuadrant-auth-openshift-ai-inference`, `kuadrant-openshift-ai-inference`) materialized on the gateway and envoy
logged:

```
createWasm: failed to load (in progress) from http://kuadrant-operator-wasm.openshift-operators.svc.cluster.local:8082/plugin.wasm
createWasm: failed to load (cached) from http://kuadrant-operator-wasm.openshift-operators.svc.cluster.local:8082/plugin.wasm
Plugin kuadrant-wasm-shim failed to load
critical envoy wasm ... Plugin configured to fail closed failed to load
```

→ all governed traffic **500**, keyless and valid-SA-token requests alike. Where this issue's report is a
**cold-start** failure (OSSM3 via servicemeshoperator3 v3.3.5, RHCL 1.4.2), ours is the **"(in progress) → (cached)"
race** variant on RHCL 1.5.0 / OCP 5.0.1 / sail-via-ingress-operator: the failed first load poisons the cache and
every subsequent attempt fails instantly from it.

Server side verified healthy — envoy-internal again, ruling out the
[kuadrant-operator#2234](https://github.com/Kuadrant/kuadrant-operator/issues/2234) NetworkPolicy class: the wasm URL
returns **HTTP 200 / 5,465,709 bytes** from an unrelated pod, and the NetworkPolicies are non-blocking (gateway pods
carry an explicit allow-all egress NetworkPolicy; the authorino NetworkPolicy allows `openshift-ingress → :50051`).

**Bounce remedy for the load race — a new, load-bearing divergence for the owning team:** on the 2026-11-19 rig the
operator pod-bounce alone was never sufficient and an `istiod-openshift-gateway` bounce was required (the failed-load
poison lived in the sail control plane's cached translation); on this rig, bouncing the gateway pods alone (with the
wasm URL verified serving) sufficed — the shim loaded cleanly, no failed-load criticals in the envoy logs. The
persistence mechanism may therefore differ between the two observations: the control-plane translation cache appears
to behave per-envoy here, or the race window differs. Governance proceeds to the authz call, where the follow-on
below bites.

**Follow-on (post-load; distinct from the load race): even with the shim loaded, every authz CheckRequest fails.**
`wasm log kuadrant-wasm-shim …: gRPC status code is not OK` → 500 for keyless and valid-SA-token requests alike, and
**authorino receives zero authz requests** (0 log lines). Not RBAC (the authorino SA can create
tokenreviews/subjectaccessreviews); not latency (failures are instant, 70–100ms, vs the 200ms plugin timeout).
Transport verified end-to-end: an additively-created Envoy cluster `kuadrant-auth-service` (STRICT_DNS) resolves the
authorino pod IP with `health_flags::healthy`. The headless `<name>-authorino-authorization` Service matches the
CONNLINK-1913 mechanism exactly (headless → compiled ORIGINAL_DST with no endpoints → gRPC fails without any
connection attempt; authorino-operator 1.4.4 per that issue). Our variant adds: even a **statically-defined healthy
cluster** does not fix it, suggesting the wasm-shim's `type: dynamic` service resolution also breaks against
headless/authorino topologies.

**Translation-layer observation** (for this issue or a CONNLINK-1913 follow-up): the gateway AuthPolicy translates
into **12 hash-named authorino AuthConfig shards whose `spec.hosts` are the policy-fingerprint hash** (verified on a
from-scratch AuthPolicy delete/recreate), while the wasm-shim's CheckRequest carries the real request host —
authorino's host-based lookup then answers `Service not found`. Verified via authorino's HTTP auth interface on port
5001: `POST /<hash>/check` → 404; `POST /check` → 404 `X-Ext-Auth-Reason: Service not found`.
