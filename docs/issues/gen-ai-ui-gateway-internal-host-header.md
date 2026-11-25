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

> **Title:** Gen AI Playground BFF proxies LLMInferenceService traffic to the `gateway-internal` status address without
> a Host header — every request 404s (HTTP) or fails the TLS handshake (HTTPS) on gateways with pinned listener
> hostnames
>
> **Component:** odh-dashboard `packages/gen-ai/bff/`; environment: RHOAI `rhods-operator.3.6.0` nightly, OpenShift
> 5.0.1, model backed by an LLMInferenceService served through a Gateway-API inference gateway whose listeners pin
> hostnames
>
> `extractEndpointFromLLMInferenceService` (`token_k8s_client.go:3135-3194`) prefers the controller-written
> `gateway-internal` status address, and the proxy handler (`genai_proxy_chat_handler.go:145-156`) forwards the request
> with only Content-Type and Authorization set — no Host header. The client therefore addresses the upstream by the
> gateway Service's internal DNS name, which matches no pinned listener: HTTP requests return 404 and HTTPS requests
> fail the TLS handshake. Every playground inference against an LLMInferenceService-backed model fails with
> `Error code: 404` while the model shows Ready, and the BFF logs
> `unable to find InferenceService for model, trying LLMInferenceService` /
> `Response failed event received code=server_error message="Error code: 404"`. Single-variable proof:
> `curl http://<gateway-service>.<ns>.svc.cluster.local/llm/<model>/v1/models` → 404 bare; the same URL with
> `-H 'Host: <routable-gateway-host>'` → 200; HTTPS with the internal SNI → handshake failure (curl exit 35). Prior art:
> RHOAIENG-85200 (Closed — same 404 class, path-prefix variant, fixed by #9387, which introduced the `gateway-internal`
> preference; that PR's own Cypress helpers select `gateway-external`), RHOAIENG-65719 (Closed — wrong URL scheme for
> LLMInferenceService), RHOAIENG-98486 (New — endpoint-selection UX). Expected: set the upstream request's Host from the
> LLMInferenceService's advertised external/routable address, or prefer a `gateway-external` status address when present
> (mirroring the #9387 E2E helpers). Users can bridge the gap today with the `gen-ai-aa-custom-model-endpoints`
> ConfigMap (model namespace, key `config.yaml`; resolution priority MaaS → ConfigMap → ISvc fallback,
> `genai_proxy_chat_handler.go:242-294`).
