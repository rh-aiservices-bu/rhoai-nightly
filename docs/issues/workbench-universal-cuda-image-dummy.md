# "Jupyter | CUDA | Python 3.12" workbench + universal-cuda pipeline runtime point at `dummy`

**Jira: NOT FILED** — filing target: RHOAIENG (Workbenches / notebooks
release packaging). This file is the ready-to-file draft.

Found 2026-12-08 on cluster-vcb4l, fresh install of RHOAI 3.7.0-ea.1
(`rhoai-3.7-ea.1-nightly` @`sha256:ba24f385`, built 2026-12-04;
workbenches-operator `odh-workbenches-operator-rhel9@sha256:17e08561…`).
**Not new in 3.7**: the `rhods-operator.3.6.0` bundle in the 2026-12-07
`rhoai-3.6-nightly` catalog has the same gap (only the universal **CPU**
image in its `relatedImages`), so 3.6 GA is presumably affected too —
confirm on a 3.6 cluster before filing.

## Symptom

DSC `WorkbenchesReady=True` but with the message
`Warning: 2 ImageStream tag(s) failed to import: jupyter-universal-gpu-notebook…`.
Two ImageStream tags in `redhat-ods-applications` reference the literal image
`dummy` (resolved to `docker.io/library/dummy:latest`), so import fails with
`Unauthorized`:

```
jupyter-universal-gpu-notebook:3.7   from=dummy   ("Jupyter | CUDA | Python 3.12", recommended for nvidia.com/gpu)
runtime-universal-gpu:universal-cuda from=dummy   (pipeline runtime image)
```

The GPU universal workbench is offered in the dashboard's image picker but a
workbench created from it can never pull its image; the CUDA pipeline runtime
is likewise unusable.

## Root cause

`workbenches-operator` renders the notebook ImageStreams from
`/opt/manifests/workbenches/notebooks/rhoai/base/params-latest.env`, which
ships the placeholder

```
odh-workbench-jupyter-universal-cuda-py312-ubi9-n=dummy
```

(the ODH variant has a real image:
`quay.io/opendatahub/odh-workbench-jupyter-universal-cuda-py312-ubi9:3.7.ea1-v1.51`).
In RHOAI builds the placeholder is supposed to be replaced from a
`RELATED_IMAGE_*` env var, but the `rhods-operator` CSV `relatedImages` — and
therefore the workbenches-operator env — contain only
`RELATED_IMAGE_ODH_WORKBENCH_JUPYTER_UNIVERSAL_CPU_PY312_IMAGE`. The CUDA
universal image is missing from the bundle, so `dummy` is rendered verbatim.

## Detection

```bash
oc get is -n redhat-ods-applications -o json | jq -r '.items[] | .metadata.name as $n
  | .spec.tags[]? | select(.from.name=="dummy") | "\($n):\(.name)"'
# Any output = bug live
oc get csv -n redhat-ods-operator -l operators.coreos.com/rhods-operator.redhat-ods-operator \
  -o json | jq -r '.items[0].spec.relatedImages[].name' | grep -i universal
# Only the cpu entry = bundle still missing the CUDA image
```

## Expected

The RHOAI bundle ships `odh-workbench-jupyter-universal-cuda-py312` as a
related image and the ImageStreams resolve to it — or, if the CUDA universal
image is intentionally not shipped in this release, the ImageStreams are not
rendered at all (no dead entry in the image picker).

## Workaround

None carried (feature-level breakage; nothing in the rig depends on it).
