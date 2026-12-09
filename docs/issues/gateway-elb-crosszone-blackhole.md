# Gateway-API LoadBalancer ELB black-holes ~50% of external traffic (no cross-zone, empty AZ)

> **2026-12-08** on RHOAI 3.7.0-ea.1 (`rhoai-3.7-ea.1-nightly` @`sha256:ba24f385`, fresh install on cluster-vcb4l, OCP 4.22.22, RHCL 1.4.3): the gateway Service is still a classic ELB (no NLB
> default on OCP 4.22.22). Precondition **absent** on this cluster — 3 ELB IPs
> vs 3 AZs with nodes (2a ×4, 2b ×2, 2c ×1 master); all 3 IPs → 200 with the
> annotation. Kept: the remove-when is an upstream default change.

**Status:** NOT FILED (draft below) — target **OCPBUGS** (cluster-ingress-operator /
Gateway API on AWS), with a secondary note to opendatahub-io/models-as-a-service
(their LoadBalancer pattern docs inherit the same defect).
**Found:** 2026-07-31, fresh RHOAI 3.5.0 nightly install on cluster-tm9xb
(OCP 4.20.30, AWS us-east-2, single-AZ cluster — all 5 nodes in us-east-2c).
**Workaround in this repo:** `components/instances/maas-instance/chart/templates/maas-gateway-options.yaml`
(`service` key adds the cross-zone annotation, workarounds.md **A11**).
**Temporary** — remove only when OpenShift provisions the gateway LB with
cross-zone enabled (or as an NLB) **by default**, not merely when a given
cluster's IPs all answer (see A11 for why the topology-based check is a trap).
**Re-verified 2026-08-05** (cluster-g767p, OCP 4.20.32, single-AZ us-east-2a,
istiod now run by the ingress operator's embedded sail library): the ELB still
enrolls 2 AZs with nodes in only 1 — the precondition was live and the
annotation load-bearing **on g767p specifically**.
**Re-checked 2026-08-14** (cluster-bq4x2, OCP 4.20.32, **multi-AZ**
us-east-2a+2c, nightly `bda8c789`): precondition **ABSENT** — 2 ELB IPs vs 2
AZs containing Ready nodes (equal ⇒ no empty AZ enrolled), and all 6 per-IP
probes (2 IPs × 3 rounds) returned 200 with the cross-zone annotation applied.
This does **not** contradict g767p; it is the topology-dependence the "Remove
when" section warns about, so the workaround is **KEPT** — the remove-when is
an upstream default change, not this measurement. OCPBUGS re-searched
2026-08-14: still nothing upstream (nearest hit, HCMFINOPS-271, is an NLB cost
task — not a match).

## Symptom

External requests to the MaaS gateway hostname hang until client timeout on
roughly half of connection attempts. `curl` shows TCP connect succeeding, then
TLS `Client hello` with no response:

```
* Connected to maas.apps.<domain> (3.131.150.190) port 443
* (304) (OUT), TLS handshake, Client hello (1):
* SSL connection timeout        ← HTTP 000 after --max-time
```

The hostname resolves to two A records (both belonging to the gateway's
classic ELB). One IP serves normally (200 in ~0.12s); the other black-holed
TLS consistently for 30+ minutes. Which one a client gets is DNS round-robin —
so API consumers see intermittent 50% hangs, which is the worst kind of
failure to debug from outside.

## Root cause

The `openshift.io/gateway-controller/v1` GatewayClass controller
(cluster-ingress-operator + OSSM/Istio gateway deployer) creates the
Gateway's Service (`<gateway>-<class>`, `type: LoadBalancer`) with **no AWS
annotations**. The Kubernetes AWS cloud provider therefore builds a **classic
ELB with cross-zone load balancing disabled** (the AWS default). The ELB
enrolled an availability zone that contains **no cluster instances**; with
cross-zone off, that AZ's LB node has no backends and its IP is a TLS black
hole. Single-AZ clusters (common for dev/sandbox) are maximally exposed.

The OpenShift router's LoadBalancer does not exhibit this on the same
cluster — only the Gateway-API-provisioned Service.

## Detection

```bash
H=maas.apps.<cluster-domain>
for IP in $(dig +short $H); do
  curl -sk --connect-timeout 5 --max-time 8 --resolve "$H:443:$IP" \
    "https://$H/maas-api/health" -o /dev/null -w "$IP -> %{http_code}\n"
done
# any IP -> 000 while another -> 200 = this bug
```

## Fix / workaround

Live-verified on tm9xb: annotating the Service flipped the dead IP to
HTTP 200 **immediately** (first probe after the cloud controller applied it):

```bash
oc annotate svc maas-default-gateway-openshift-default -n openshift-ingress \
  "service.beta.kubernetes.io/aws-load-balancer-cross-zone-load-balancing-enabled=true"
```

Durable form (this repo): the Gateway already carries
`spec.infrastructure.parametersRef` → ConfigMap `maas-default-gateway-options`;
the controller merges the ConfigMap's `service` key into the generated
Service. We add `metadata.annotations` only (no `spec.type`), keeping the
LoadBalancer. Upstream models-as-a-service uses the same ConfigMap `service`
mechanism for its service-ca annotation, so this is the supported knob.

## Remove when

OpenShift provisions the gateway LB with cross-zone enabled (or as an NLB, or
with AZ enrollment restricted to AZs holding instances) **by default** — i.e.,
an upstream change, verified in release notes or the cloud-provider code.

Do NOT remove based on the Detection loop alone: every-IP-answers only proves
*today's topology* has no empty AZ (it goes green on any cluster whose node
AZs happen to cover the ELB's enrolled AZs) — the earlier wording here nearly
retired a live workaround that way (see workarounds.md A11, 2026-08-04 note).
Precondition check instead: more distinct `dig +short` IPs than AZs containing
Ready nodes means an empty AZ is enrolled and the annotation is load-bearing.

## Steps to reproduce

1. AWS OCP 4.20 cluster whose nodes all sit in **one** availability zone
   (typical dev/sandbox install).
2. Create a GatewayClass with
   `controllerName: openshift.io/gateway-controller/v1` and a Gateway using it
   with an HTTPS listener (any hostname under `*.apps`).
3. Wait for the Gateway's generated `Service` (`<gateway>-<class>`,
   `type: LoadBalancer`) to get its classic ELB.
4. `dig +short <listener-hostname>` — two A records.
5. Probe each: `curl -sk --resolve "<host>:443:<ip>" https://<host>/ -o
   /dev/null -w "%{http_code}\n" --max-time 8` — one IP answers, the other
   times out in TLS (`000`). Persists indefinitely.
6. Confirm the mechanism: set
   `service.beta.kubernetes.io/aws-load-balancer-cross-zone-load-balancing-enabled: "true"`
   on the Service — the dead IP starts serving within ~1 min.

## Filing draft (OCPBUGS)

> **Title:** Gateway API LoadBalancer Service on AWS provisions classic ELB
> with cross-zone disabled — enrolled AZ without instances black-holes ~50%
> of external traffic
>
> **Component:** Networking / router (Gateway API), cluster-ingress-operator
>
> **Version:** OCP 4.20.30, OSSM 3.4.0 (servicemeshoperator3.v3.4.0)
>
> On a single-AZ AWS cluster (all nodes us-east-2c), creating a Gateway with
> `gatewayClassName: openshift-default` produces a `type: LoadBalancer`
> Service with no cloud annotations. The resulting classic ELB comes up with
> two enrolled AZs and cross-zone load balancing disabled; the AZ with no
> instances yields a DNS A record whose TLS handshakes time out. External
> clients hang on ~50% of connections (DNS round-robin). The default router
> LB on the same cluster is not affected. Reproduced persistently for 30+
> minutes on a fresh install; adding
> `service.beta.kubernetes.io/aws-load-balancer-cross-zone-load-balancing-enabled: "true"`
> to the Service fixed it immediately. Expected: the gateway controller
> provisions LBs that serve from every AZ it enrolls (enable cross-zone,
> restrict AZ enrollment, or default to NLB).
