---
name: audit-rhoai-release
description: Release/upgrade audit for a new RHOAI version or nightly line (e.g. 3.6 -> 3.7). Creates or reuses a release branch, points the catalog + channel at the new build (digest-pinned), does a full install on the connected cluster with everything on (GPU model, MaaS, observability, evalhub), then re-verifies every carried workaround (strip tests) and every docs/issues/ ledger entry against that one build, retires what is fixed, records what is new, and opens a draft PR. Use whenever the repo moves to a new RHOAI minor/EA line or a ledger audit is requested.
argument-hint: "[--version 3.7] [--tag rhoai-3.7-ea.1-nightly] [--branch rhoai-3.7] [--upgrade-from <tag>] [--skip-evalhub]"
---

# Audit an RHOAI release line

This is the repeatable version of the audits run on 3.5 (tm9xb 2026-07-31,
g767p 2026-08-05, bq4x2 2026-08-14) and 3.6 (n56g8 2026-10-16). The output
is a **re-verified ledger**: every workaround in `docs/workarounds.md` and
every entry in `docs/issues/` either re-proven with evidence from one named
build, or retired with evidence. Read the repo mission in CLAUDE.md first —
bugs are the product, workarounds are removed aggressively.

## Ground rules

- **One build per audit.** Digest-pin the catalog on the branch for the whole
  run so every finding maps to exactly one build. Revert to the floating tag
  before merge (and say so in the PR).
- **Install everything.** Base + GPU + MaaS (real GPU model) + observability +
  evalhub. A workaround can only be proven unnecessary on a surface that is
  actually exercised.
- **Evidence or it didn't happen.** Every keep/retire verdict cites a
  command + output (or a measurement) from this cluster and build.
- **Audit the remove-when conditions too**, not just the workarounds. A
  condition that tests today's topology instead of an upstream change (A11's
  old wording) will go green on the wrong cluster and delete a live
  workaround.
- **Repo fixes over cluster patches.** Anything that has to change to make the
  install work lands as a commit on the branch; cluster-only patches are
  temporary and recorded.
- **No outward actions** beyond pushing the audit branch and opening a
  **draft** PR: no Jira filing, no merges, no force-push.
- **Autonomous runs:** keep a background task or Monitor running at all
  times (the session only wakes on a task event), log everything under
  `.tmp/logs/`, and keep `$LOGDIR/AUDIT.md` (below) current so a human can
  read progress at any point.

## Phase A — Pick the build

1. Find candidate tags for the version (the plain `-nightly` tag may not exist
   yet early in a cycle; EA lines are `rhoai-X.Y-ea.N-nightly`):
   ```bash
   for t in rhoai-X.Y-nightly rhoai-X.Y-ea.1-nightly rhoai-X.Y-ea.2-nightly rhoai-X.Y; do
     skopeo inspect --no-tags --override-os linux --override-arch amd64 \
       docker://quay.io/rhoai/rhoai-fbc-fragment:$t 2>/dev/null \
       | jq -r --arg t $t '"\($t) \(.Digest) \(.Created)"'; done
   ```
2. Extract the catalog and read the `rhods-operator` channels
   (`skopeo copy ... dir:` → untar layers → `configs/rhods-operator/catalog.yaml`).
   Note which channel carries the X.Y bundle and its `skipRange`.
   **EA bundles ship only on `beta`**; `stable-3.x` may still top out at an
   older minor (on the 3.7 catalogs it was 3.5.4) — subscribing there would
   silently install the old version.
3. Record: tag, digest, build date, CSV name, channel, skipRange.

## Phase B — Branch + config

1. Branch from current `main`: `rhoai-X.Y` (or the name given).
2. `components/operators/rhoai-operator/base/catalogsource.yaml`: image =
   `rhoai-fbc-fragment@<digest>` with a `TEMP audit pin` comment naming the
   floating tag to revert to; `displayName`.
3. `components/operators/rhoai-operator/base/patch-channel.yaml`: channel.
4. CLAUDE.md "RHOAI Version Configuration": example image, channel sentence,
   catalog-examples list.
5. `oc kustomize components/operators/rhoai-operator` must render. Commit,
   push the branch (ArgoCD syncs from git).

## Phase C — Full install

Run the `install-rhoai` skill with `--branch <branch>` and nothing skipped,
then `make evalhub` (unless `--skip-evalhub`). Follow its logging + problem
tracking. Things that commonly change between minors and must be fixed in
the repo, not on the cluster:

- DSC webhook rejections (fields removed/renamed — e.g. 3.6 made
  `trainingoperator: Managed` invalid and moved MaaS to
  `aigateway.modelsAsAService`). Validate the DSC early:
  `oc apply --dry-run=server -k components/instances/rhoai-instance/overlays/maas`
  as soon as the operator CRDs exist.
- Renamed DSC/component conditions that our settle-gates key on.
- Namespaces/deployments that moved (maas-api moved namespaces in 3.5).
- OCP version drift (sail-library istio on 4.20.32; record the OCP version).

Record install timings per phase — they feed the docs' "Wait Times".

## Phase D — Workaround audit (`docs/workarounds.md`)

For **each** entry in sections A and E (B/C/F are structural/operational —
re-read them for accuracy, no strip test):

1. Run the entry's **Detection** command. Record output.
2. Check upstream: Jira status + whether a fix commit is in this build
   (`make compare ARGS="--fixes ..."`, or the component's git label on the
   image vs the fix commit).
3. **Strip test** when the workaround is a repo artifact that can be removed:
   remove it on the cluster (`make sync-disable` for the owning app first),
   reproduce the original trigger, soak (≥30 min for memory/leak-type
   issues; load test where the symptom is load-driven), record. Restore it
   after the test unless retiring.
4. Verdict: **keep** (with today's evidence), **retire** (delete files,
   move to the "Retired <date>" list with evidence), or **reword** the
   remove-when.

Permanent entries (A5 sizing, A6 OLM behavior) still get their measurement
refreshed (e.g. argocd application-controller memory vs the 2Gi default).

## Phase E — Ledger audit (`docs/issues/`)

For **each** file:

1. Run its Detection command on this cluster/build.
2. Classify: **still live** (update "re-confirmed <date> on <build>"),
   **fixed** (delete the file, add to the retired list in workarounds.md /
   README with evidence), **not verifiable on a fresh install** (upgrade-only
   bugs — say so explicitly; do not mark fixed), or **misdiagnosed** (delete
   with an explanation).
3. Hunt for **new** bugs: run `make diagnose` and the `diagnose-rhoai` skill;
   look at every DSC/DSCI/component condition that is not True, every
   non-Running pod, failing ServiceMonitor targets, operator log errors. Each
   new product bug gets a `docs/issues/<slug>.md` with symptom, root cause,
   detection, expected, and a ready-to-file draft (**NOT FILED**).
4. Update `docs/issues/README.md` (table + filing queue) and
   `docs/known-issues.md` (product-facing rows).

## Phase F — Optional upgrade path

If `--upgrade-from <tag>` (or time allows): on a second cluster, or after the
fresh audit by reinstalling, install the previous line and upgrade in place
to the audited build via OLM. Upgrade-only ledger entries (e.g. 3.6's
`upgrade-36-*`) can only be verified here. Note the customer path
(previous GA → new) is the one that matters.

Concretely:

1. Install the previous line from `main` (`GITOPS_BRANCH=main`, floating GA
   tag) with everything on — MaaS + GPU model, observability, evalhub.
2. Create tenant state the upgrade could break: a Gen AI playground, a
   workbench, a DSPA pipeline run, a MaaS API key + subscription, and open the
   Observability / Usage dashboards once.
3. Upgrade by following the `upgrade-rhoai-nightly` skill's Phase 2 + Step
   5.5 (sync-disable → point `instance-rhoai` / `rhoai-operator` at the
   release branch with `GITOPS_BRANCH=<branch> make deploy` → `make
   restart-catalog` → watch the CSV), with a background health monitor.
4. Run its Step 5.5 sweep, every upgrade-only Detection, and diff the tenant
   state; record results in AUDIT.md and the ledger exactly as in Phase E.
5. Note the elapsed downtime of the dashboard and MaaS gateway (the numbers
   the production upgrade window needs).

## Phase G — Write up

1. `docs/workarounds.md` header: add an audit paragraph (date, cluster, OCP,
   build digest/CSV/operator image, scope, verdict summary, what is still
   carried).
2. Update CLAUDE.md / skills / docs for anything that changed (namespaces,
   fields, timings).
3. `make diagnose` final run attached to the log dir.
4. Commit in focused commits; push; open a **draft** PR against `main` with:
   build identity, install result, workaround verdicts table, ledger changes
   (retired / re-confirmed / new), what was not verifiable, and the reminder
   to revert the digest pin before merge.
5. Update the project memory for this release line.

## Lessons from previous runs

- **3.7 EA1 (vcb4l, 2026-12-08):**
  - Validate config CRDs, not just the DSC: 3.7's `OdhDashboardConfig` CRD
    rejected a deprecated flag and blocked the whole `instance-rhoai` sync.
    After the operator installs, diff our dashboard flags against the CRD
    schema (`.spec.versions[].schema...dashboardConfig.properties`) and
    server-side dry-run the rendered overlay.
  - A failed ArgoCD sync keeps retrying the **old** revision after you push a
    fix — remove `.operation` from the Application to let auto-sync pick up
    the new commit.
  - New OCP minors change `oc get` table columns (4.22 dropped InstallPlan
    PHASE); scripts must read `.status` via jsonpath, not grep tables.
  - Unattended runs: anything that can pop a GUI prompt (git HTTPS credential
    helper → macOS keychain) hangs the run. Probe private repos over SSH with
    `BatchMode=yes` first.
  - `ObservabilityAvailable` lags up to one dashboard-operator resync
    (~5 min) after Perses is up — don't call `Disabled` a regression early.
  - `make diagnose` all-green is not the end of the bug hunt: the CUDA
    workbench `dummy` image, failing ServiceMonitor targets (query platform
    Prometheus `/api/v1/targets`) and per-project `bearerTokenFile` monitors
    were only found by sweeping ImageStream `from.name`, target health and
    `InvalidConfiguration` events by hand.
  - Check a "new" bug against the previous release's bundle before calling it
    a regression (the CUDA image gap was already in 3.6.0).
  - GPU capacity: g6e.2xlarge in one AZ may return
    `InsufficientInstanceCapacity` for a few minutes; the machine controller
    retries on its own.
  - Inference through MaaS uses the catalog contract: POST to the catalog
    entry's `url` (bare gateway base) with the catalog `id` as `model`.

## AUDIT.md (live progress file)

Keep `$LOGDIR/AUDIT.md` updated after every phase:

```
# RHOAI X.Y audit — <cluster> — <build>
## Status: <phase> (<timestamp>)
## Install: phase | result | duration | notes
## Workarounds: id | detection | strip test | verdict | evidence
## Ledger: file | detection result | verdict
## New issues: slug | summary
## Repo changes: commit | summary
## Blockers / needs human:
```
