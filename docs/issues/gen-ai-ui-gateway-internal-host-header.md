# Gen AI Playground 404s on LLMInferenceService models — the BFF proxies to the `gateway-internal` status address without a Host header, which no gateway listener matches

**Status:** NOT FILED (draft below) — target **RHOAIENG** (Gen AI Studio / playground BFF), with a mirror on
[github.com/opendatahub-io/odh-dashboard](https://github.com/opendatahub-io/odh-dashboard) (the defect lives in
`packages/gen-ai/bff/`). **Jira: TODO** — search RHOAIENG for an existing filing before creating one (the prior art in
References covers adjacent classes only; this specific defect appears unfiled) and replace this placeholder with the
real key. **Found:** 2026-11-25, cluster `cluster.nightly.rhai-tmm.dev` (OpenShift 5.0.1, RHOAI `rhods-operator.3.6.0`
nightly), Gen AI Playground inference against an LLMInferenceService-backed model. **Workaround in this repo:** carried
(workarounds.md **A14**) — a `gen-ai-aa-custom-model-endpoints` ConfigMap entry short-circuits the broken endpoint
lookup; currently **moot on this rig** because the gateway is in the [rhcl-wasm-fail-closed](rhcl-wasm-fail-closed.md)
fail-closed state (all governed traffic 500s before model routing), but valid whenever enforcement works or on
unenforced clusters.

## Symptom

Gen AI Playground (3.6 nightly) inference requests all fail `Error code: 404` when the backing model is an
LLMInferenceService, while the model itself shows Ready. The gen-ai BFF logs narrate the failure:

```
unable to find InferenceService for model, trying LLMInferenceService
Response failed event received code=server_error message="Error code: 404"
```

## Root cause

The gen-ai BFF (`opendatahub-io/odh-dashboard` `packages/gen-ai/bff/`) reads the LLMInferenceService's
controller-written status address — `extractEndpointFromLLMInferenceService` (`token_k8s_client.go:3135-3194`), which
**prefers the address named `gateway-internal`** — and proxies to it **without setting a Host header**
(`genai_proxy_chat_handler.go:145-156` sets only Content-Type and Authorization). The HTTP client therefore sends the
URL's authority — the gateway Service's internal DNS name — as the Host. Gateway-API listeners match on Host/SNI, so on
any gateway whose listeners pin hostnames (or after the HTTP listener is removed) the internal-service-name Host matches
no listener: 404 over HTTP, TLS handshake failure over HTTPS.

Empirical proof, single-variable (`Host:` is the only difference):

```bash
curl http://openshift-ai-inference-data-science-gateway-class.openshift-ingress.svc.cluster.local/llm/<model>/v1/models
# 404, bare
curl -H 'Host: inference.apps.<domain>' \
  http://openshift-ai-inference-data-science-gateway-class.openshift-ingress.svc.cluster.local/llm/<model>/v1/models
# 200
```

With HTTPS and the internal SNI the request fails the TLS handshake (curl exit 35).

## Detection

```bash
# Single-variable experiment (from a pod with cluster-internal access):
curl -s -o /dev/null -w '%{http_code}\n' \
  http://openshift-ai-inference-data-science-gateway-class.openshift-ingress.svc.cluster.local/llm/<model>/v1/models
# 404 — the internal-service Host matches no pinned listener
curl -s -o /dev/null -w '%{http_code}\n' -H 'Host: inference.apps.<cluster-domain>' \
  http://openshift-ai-inference-data-science-gateway-class.openshift-ingress.svc.cluster.local/llm/<model>/v1/models
# 200 — the pinned listener hostname (on this rig: inference.apps.cluster.nightly.rhai-tmm.dev)

# HTTPS + internal SNI: handshake failure
curl -sk https://openshift-ai-inference-data-science-gateway-class.openshift-ingress.svc.cluster.local/llm/<model>/v1/models
# curl: (35) ... (exit 35)

# BFF logs (gen-ai BFF pod): the ISvc-not-found fallback, then the failure event
oc logs -n <bff-namespace> <gen-ai-bff-pod> | grep "trying LLMInferenceService"
oc logs -n <bff-namespace> <gen-ai-bff-pod> | grep "Response failed event received"
```

## Workaround

Carried (workarounds.md **A14**, imperative on the rig): ConfigMap `gen-ai-aa-custom-model-endpoints` (ns
`<model-namespace>`, key `config.yaml`). The BFF's model resolution priority is MaaS → this ConfigMap → ISvc fallback
(`genai_proxy_chat_handler.go:242-294`), so an entry here short-circuits the broken lookup entirely. Schema (from
`models/external_models.go` + its validator):
`providers.inference[].{provider_id, provider_type: remote::openai, config.base_url}` plus
`registered_resources.models[].{provider_id, model_id, model_type: llm, metadata.display_name}`. Keyless is valid
(`Authorization` is omitted when the provider carries no credentials — `genai_proxy_chat_handler.go:152-154`); a
`/v1` suffix on `base_url` is normalized (`genai_proxy_chat_handler.go:122-126`).

The concrete ConfigMap used on this rig:

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: gen-ai-aa-custom-model-endpoints
  namespace: llm # the model namespace holding the LLMInferenceService
data:
  config.yaml: |
    providers:
      inference:
        - provider_id: gemma-direct
          provider_type: remote::openai
          config:
            base_url: https://inference.apps.cluster.nightly.rhai-tmm.dev/llm/gemma-4-26b-a4b/v1
    registered_resources:
      models:
        - provider_id: gemma-direct
          model_id: gemma-4-26b-a4b
          model_type: llm
          metadata:
            display_name: Gemma 4 26B A4B
```

Verified on the rig: the BFF logs `fetched external models from ConfigMap count=1` and AAModels reports
`externalModels=1`.

**Interaction note:** on this rig the workaround is currently **moot** — the gateway is in the
[rhcl-wasm-fail-closed](rhcl-wasm-fail-closed.md) fail-closed state, so all governed traffic 500s at the wasm shim
before model routing is ever reached. The workaround remains valid for when enforcement works or on unenforced clusters.
REMOVE-WHEN: the BFF sets the upstream request's Host from the LLMInferenceService's advertised external/routable
address, or prefers a `gateway-external` status address when present (mirroring the E2E helpers introduced by #9387) —
i.e. the upstream fix lands.

## References

- [RHOAIENG-85200](https://issues.redhat.com/browse/RHOAIENG-85200) — Closed, 3.5-era: the same 404 class, path-prefix
  variant, fixed by [PR #9387](https://github.com/opendatahub-io/odh-dashboard/pull/9387), the change that introduced
  the `gateway-internal` preference; that PR's own Cypress helpers select `gateway-external`
- [RHOAIENG-65719](https://issues.redhat.com/browse/RHOAIENG-65719) — Closed: wrong URL scheme for LLMInferenceService
- [RHOAIENG-98486](https://issues.redhat.com/browse/RHOAIENG-98486) — New: endpoint-selection UX
- `packages/gen-ai/bff/` — `token_k8s_client.go:3135-3194` (`extractEndpointFromLLMInferenceService`, the
  `gateway-internal` preference), `genai_proxy_chat_handler.go:145-156` (proxied request headers), `:242-294` (MaaS →
  ConfigMap → ISvc resolution priority), `models/external_models.go` + validator (the ConfigMap schema)
- [rhcl-wasm-fail-closed.md](rhcl-wasm-fail-closed.md) — the fail-closed state that currently makes the workaround moot
  on this rig

## Filing draft (RHOAIENG; mirror on odh-dashboard GitHub)

Final paste-ready new-issue text (2026-11-25; house style per RHOAIENG-85200). Canonical copy lives here
— `/tmp/opencode/RHOAIENG-genai-ui-host-header-filing.md` is an exact copy of everything below the rule.

---

**Title:** Gen AI Playground BFF proxies LLMInferenceService traffic to the `gateway-internal` status address without
a Host header — every playground request 404s on gateways with pinned listener hostnames (HTTPS variant: TLS
handshake failure)

**Component:** Gen AI Studio / gen-ai BFF (`packages/gen-ai/bff/` in
[opendatahub-io/odh-dashboard](https://github.com/opendatahub-io/odh-dashboard))

**Environment:** cluster `cluster.nightly.rhai-tmm.dev` — OpenShift 5.0.1, RHOAI `rhods-operator.3.6.0` nightly
(catalog digest `sha256:cb18b636…`), gen-ai BFF image `odh-mod-arch-gen-ai-rhel9@sha256:796d8a0a…`; model backed by
an LLMInferenceService (llm-d) served through the `openshift-ai-inference` Gateway-API gateway, whose listeners pin
hostnames.

**Description of problem**

The gen-ai BFF reads the LLMInferenceService's controller-written status address —
`extractEndpointFromLLMInferenceService` (`token_k8s_client.go:3135-3194`) **prefers the address named
`gateway-internal`** — and proxies chat traffic to it **without setting a Host header**
(`genai_proxy_chat_handler.go:145-156` sets only Content-Type and Authorization). The HTTP client therefore sends the
URL's authority — the gateway Service's internal DNS name — as the Host. Gateway-API listeners match on Host/SNI, so
on any gateway whose listeners pin hostnames (or after the HTTP listener is removed) the internal-service-name Host
matches no listener: HTTP requests return 404 and HTTPS requests fail the TLS handshake.

Every Gen AI Playground inference against an LLMInferenceService-backed model fails with `Error code: 404` while the
model shows Ready. The BFF logs narrate the failure:

```
unable to find InferenceService for model, trying LLMInferenceService
Response failed event received code=server_error message="Error code: 404"
```

**Prerequisites**

- A gateway whose listeners pin hostnames, so the `gateway-internal` status address matches no listener — observed on
  the `openshift-ai-inference` Gateway-API gateway.
- A model backed by an LLMInferenceService (llm-d) served through that gateway, with the Gen AI Playground enabled.
- Environment (verified, not a platform precondition): OpenShift 5.0.1 with RHOAI 3.6 nightly.

**Steps to Reproduce**

1. On OCP 5.x + RHOAI 3.6 nightly, deploy an LLMInferenceService (llm-d) model served via the `openshift-ai-inference`
   gateway whose listeners pin hostnames.
2. Add the model to the Gen AI Playground.
3. Send a message in the Playground → every request 404s.
4. Confirm the mechanism with the single-variable curl pair — `Host:` is the only difference (from any pod with
   cluster-internal access):

```
curl http://openshift-ai-inference-data-science-gateway-class.openshift-ingress.svc.cluster.local/llm/<model>/v1/models
# 404, bare — the internal-service Host matches no pinned listener
curl -H 'Host: <routable-gateway-host>' \
  http://openshift-ai-inference-data-science-gateway-class.openshift-ingress.svc.cluster.local/llm/<model>/v1/models
# 200 — the pinned listener hostname (on the reporting rig: inference.apps.cluster.nightly.rhai-tmm.dev)
```

With HTTPS and the internal SNI the request fails the TLS handshake (curl exit 35).

**Actual results**

- Every playground inference request fails with `Error code: 404`; the model itself shows Ready.
- BFF logs: `unable to find InferenceService for model, trying LLMInferenceService`, then
  `Response failed event received code=server_error message="Error code: 404"`.
- Bare curl to the gateway-internal address → 404; the same URL with `-H 'Host: <routable-gateway-host>'` → 200;
  HTTPS with the internal SNI → TLS handshake failure (curl exit 35).

**Expected results**

Playground inference succeeds: the BFF sets the upstream request's Host from the LLMInferenceService's advertised
external/routable address, or prefers a `gateway-external` status address when present (mirroring the E2E helpers
introduced by PR #9387).

**Additional info**

- Prior art: [RHOAIENG-85200](https://issues.redhat.com/browse/RHOAIENG-85200) (Closed — same 404 class, path-prefix
  variant, fixed by [PR #9387](https://github.com/opendatahub-io/odh-dashboard/pull/9387), the change that introduced
  the `gateway-internal` preference; that PR's own Cypress helpers select `gateway-external`),
  [RHOAIENG-65719](https://issues.redhat.com/browse/RHOAIENG-65719) (Closed — wrong URL scheme for
  LLMInferenceService), [RHOAIENG-98486](https://issues.redhat.com/browse/RHOAIENG-98486) (New — endpoint-selection
  UX). This specific defect appears unfiled.
- Workaround available today: a `gen-ai-aa-custom-model-endpoints` ConfigMap entry (model namespace, key
  `config.yaml`) short-circuits the broken endpoint lookup — the BFF's model resolution priority is MaaS → this
  ConfigMap → ISvc fallback (`genai_proxy_chat_handler.go:242-294`). Currently **masked on the reporting rig** by an
  unrelated fail-closed gateway state (all governed traffic 500s at the wasm shim before routing — see the
  rhcl-wasm-fail-closed entry); the ConfigMap registration itself is verified. Keyless is valid (`Authorization` is
  omitted when the provider carries no credentials, `genai_proxy_chat_handler.go:152-154`); a `/v1` suffix on
  `base_url` is normalized (`genai_proxy_chat_handler.go:122-126`). The exact ConfigMap used on the reporting rig:

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: gen-ai-aa-custom-model-endpoints
  namespace: llm # the model namespace holding the LLMInferenceService
data:
  config.yaml: |
    providers:
      inference:
        - provider_id: gemma-direct
          provider_type: remote::openai
          config:
            base_url: https://inference.apps.cluster.nightly.rhai-tmm.dev/llm/gemma-4-26b-a4b/v1
    registered_resources:
      models:
        - provider_id: gemma-direct
          model_id: gemma-4-26b-a4b
          model_type: llm
          metadata:
            display_name: Gemma 4 26B A4B
```

- Workaround verified on the reporting rig: the BFF logs `fetched external models from ConfigMap count=1` and
  AAModels reports `externalModels=1`.
