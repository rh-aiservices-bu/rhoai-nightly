---
name: upgrade-rhoai-nightly
description: Upgrade RHOAI nightly on the rhoaibu-cluster-nightly cluster. Updates catalog image, subscription channel, console banner, commits, pushes, and executes the safe upgrade procedure with monitoring.
argument-hint: "<image-with-digest> (e.g. quay.io/rhoai/rhoai-fbc-fragment:rhoai-3.4-ea.2@sha256:abc123...)"
allowed-tools: Bash(make *), Bash(oc *), Bash(git *), Bash(mkdir *), Bash(tail *), Bash(echo *), Bash(ls *), Bash(sleep *), Bash(LOGDIR=*), Bash(for *), Bash(STATUS=*), Bash(date *), Bash(GIT_EDITOR=*), Read, Edit, Write, AskUserQuestion, Agent, Monitor
---

# Upgrade RHOAI Nightly on rhoaibu-cluster-nightly

Upgrade the RHOAI nightly build on the production cluster by updating git-managed configuration files and executing the safe upgrade procedure from CLUSTERS.md.

## Arguments

`$ARGUMENTS` must contain the full image reference with digest. Example:
```
quay.io/rhoai/rhoai-fbc-fragment:rhoai-3.4-ea.2@sha256:c0177f06608f4d2244c4998d5d4aaa5e377843226360b476f48a1f17fba06247
```

Parse the image reference to extract:
- **Tag**: e.g., `rhoai-3.4-ea.2` (the part between `:` and `@`)
- **Digest**: e.g., `sha256:c0177f06...` (the part after `@`)
- **Version**: e.g., `3.4` (extracted from tag pattern `rhoai-X.Y-*`)
- **Qualifier**: e.g., `ea.2` (the part after `rhoai-X.Y-`)
- **Display name**: e.g., `RHOAI 3.4 EA2 Nightly` (human-readable)
- **Banner text**: e.g., `RHOAI 3.4 EA2 Nightly Build - Mar 10, 2026` (with today's date)

**Channel logic:**
- Do NOT compute the channel from the qualifier. After the rebase step in Phase 0, read the channel value from `components/operators/rhoai-operator/base/patch-channel.yaml` — that file already contains the correct channel as maintained on main.
- Only update the channel if the user explicitly requests a channel change. In that case, verify the target channel exists in the catalog: `oc get packagemanifest rhods-operator -n openshift-marketplace -o jsonpath='{range .status.channels[*]}{.name}{"\n"}{end}'`

If the image reference is missing or cannot be parsed, ask the user for it. Do NOT guess.

## Execution Model

Follow the same background execution and log capture pattern as the uninstall-rhoai skill.

### Log Directory

```
LOGDIR=.tmp/logs/upgrade-$(date +%Y%m%d-%H%M%S)
mkdir -p $LOGDIR
```

## Instructions

Run from the repository root. Execute phases in order.

### Phase 0: Preflight

Run ALL of these checks in parallel:

```
oc whoami --show-server
oc get clusterversion -o jsonpath='{.items[0].status.desired.version}'
git branch --show-current
git fetch origin
git rev-list --count HEAD..origin/main
oc get csv -n redhat-ods-operator --no-headers 2>/dev/null
oc get applications.argoproj.io -n openshift-gitops -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status --no-headers
oc get pod -n openshift-marketplace -l olm.catalogSource=rhoai-catalog-nightly -o jsonpath='{.items[0].spec.containers[0].image}' 2>/dev/null
```

**Branch check:** Confirm we are on the `clusters` branch. If not, stop and tell the user.

**Squash + rebase check:** Before rebasing, check if there are multiple commits on `clusters` ahead of `main` that should be squashed:

1. Count commits ahead: `git rev-list --count origin/main..HEAD`
2. If more than 1 commit ahead, show them: `git log --oneline origin/main..HEAD`
3. Ask the user: "clusters has N commits ahead of main. Squash into one before rebasing? (Recommended for clean history)"
4. If yes: `git reset --soft origin/main && git commit -m "<squash message summarizing all changes>"`

Then check if `clusters` is behind `origin/main` (rev-list count > 0):
- Show how many commits behind
- Show what's on main that's not on clusters: `git log --oneline HEAD..origin/main`
- Ask the user: "clusters is N commits behind main. Want to rebase before upgrading? (Recommended to pick up latest fixes)"
- If yes: `git rebase origin/main` then `git push --force-with-lease`
- If no: proceed without rebasing

**Upgrade path check:** Determine if OLM has a direct upgrade edge from the installed CSV to the target.

1. Get the installed CSV version: `oc get subscription rhods-operator -n redhat-ods-operator -o jsonpath='{.status.installedCSV}'`
2. Read the target channel from `components/operators/rhoai-operator/base/patch-channel.yaml` (the channel value after rebase)
3. Query the catalog for available versions on the target channel:
   ```
   oc get packagemanifest rhods-operator -n openshift-marketplace -o jsonpath='{range .status.channels[*]}{.name}: {.currentCSV}{"\n"}{end}'
   ```
4. **Same-name rule (post-GA nightlies — the common case since 3.5.0 GA):** if
   the target catalog's channel head has the SAME CSV name as the installed CSV
   (e.g. both `rhods-operator.3.5.0`), OLM has **no upgrade edge at all** —
   CSV names are the identity OLM upgrades between, and every post-GA nightly
   reuses the GA name (see `docs/issues/nightly-csv-name-static.md`). The
   Subscription will sit `AtLatestKnown` on the old build forever. The ONLY
   path is the clean reinstall: delete Subscription AND installed CSV, let
   ArgoCD recreate the Subscription, OLM installs fresh from the new catalog
   (DSC and application resources are preserved). Compare builds by operator
   image, not name:
   ```
   # installed
   oc get csv <installed-csv> -n redhat-ods-operator -o jsonpath='{.metadata.annotations.containerImage}'
   # catalog head
   oc get packagemanifest -n openshift-marketplace -l catalog=rhoai-catalog-nightly \
     -o jsonpath="{.items[?(@.metadata.name=='rhods-operator')].status.channels[?(@.name=='<channel>')].currentCSVDesc.annotations.containerImage}"
   ```
   `scripts/restart-catalog.sh` implements this decision (image-aware guard,
   deletes the CSV together with the Subscription when names collide) — prefer
   running it over hand-rolling the deletes.
5. If the installed CSV was from a different channel than the target, or if there's a version gap (e.g., skipping ea.1 to go to ea.2), warn the user:
   - "Installed CSV `rhods-operator.X.Y.Z` was on channel `<old>`. Target `rhods-operator.A.B.C` is on channel `<new>`. OLM may not have a direct upgrade path."
   - "Recommend: delete the old subscription/CSV and let ArgoCD recreate it on the new channel (clean install of operator only — DSC and application resources are preserved)."
   - Ask user: "Delete old subscription/CSV for a clean install? (Recommended when skipping versions or switching channels)"
   - Store the user's answer for use in Phase 2

**Release-line check (minor or EA→GA jumps, e.g. 3.6 → 3.7):** compare the
installed CSV's `X.Y` with the target tag's `X.Y`, and the installed
qualifier (`ea.N` vs none) with the target's. If either differs, this is a
**line change**, not a nightly bump:

1. **Audit first.** The new line must already have been through the
   `audit-rhoai-release` skill on a scratch cluster, and its release branch
   (e.g. `rhoai-3.7`, carrying the config changes the new CRDs require) must
   be merged to `main` and rebased into `clusters`. If not, stop and tell the
   user — upgrading production onto an unaudited line is how the 3.7
   `OdhDashboardConfig` CEL rejection (`docs/issues/odhdashboardconfig-deprecated-flag-cel-no-such-key.md`)
   would block the whole `instance-rhoai` sync mid-upgrade.
2. **Channel may change** — this is the one case the "do not change the
   channel" rule bends. EA builds ship only on `beta`; GA nightlies on
   `stable-3.x`. Verify which channel actually carries the target head in the
   **new** catalog (a newer catalog's `stable-3.x` can still top out at an
   older minor — the 3.7 EA catalogs' `stable-3.x` head was 3.5.4):
   ```
   oc get packagemanifest -n openshift-marketplace -l catalog=rhoai-catalog-nightly \
     -o jsonpath='{range .items[?(@.metadata.name=="rhods-operator")].status.channels[*]}{.name}: {.currentCSV}{"\n"}{end}'
   ```
   (This lists the catalog the cluster runs *now*; for the target catalog use
   the audit's FBC extract or the release branch's `patch-channel.yaml`.)
3. **Check the skipRange** of the target bundle covers the installed version
   (e.g. `>=3.6.0 <3.7.0`); if not, OLM has no edge and only the clean
   reinstall works.
4. **Snapshot tenant state** before the upgrade so Phase 3 can prove it
   survived: `oc get notebooks,llminferenceservices,dspa,maasmodelref -A`,
   playground ConfigMaps, and the dashboard's PersesDashboard names
   (`oc get persesdashboards.perses.dev -A -o name`).

**Report to user:**
- Cluster URL and OCP version
- Line change: yes/no (and whether the release audit + branch merge is done)
- Current RHOAI CSV version
- Current catalog image (from pod)
- Target image (from arguments)
- Upgrade path status (direct upgrade or clean install needed)
- ArgoCD app health summary
- Any apps that are not Synced/Healthy (flag as warnings)

Ask user to confirm before proceeding.

### Phase 1: Git Changes

Read each file before editing. Update these 4 files:

**1. `components/operators/rhoai-operator/base/catalogsource.yaml`**
- Update `spec.image` tag (e.g., `rhoai-3.4-ea.2-nightly`)
- Update `spec.displayName` (e.g., `RHOAI 3.4 EA2 Nightly`)

**2. `components/operators/rhoai-operator/base/patch-channel.yaml`**
- Do NOT change the channel unless the user explicitly requests it. The channel from main (after rebase) is already correct.
- If the user requests a channel change, update the `value` for the channel op and verify the channel exists in the catalog first.

**3. `components/operators/rhoai-operator/overlays/pinned/kustomization.yaml`**
- Update the `value` with full image reference including digest: `quay.io/rhoai/rhoai-fbc-fragment:rhoai-X.Y@sha256:...`
- Update the comment above with build identifier and date

**4. `clusters/overlays/rhoaibu-cluster-nightly/console-notification/base/console-notification.yaml`**
- Update `spec.text` with new banner text (e.g., `RHOAI 3.4 EA2 Nightly Build - Mar 10, 2026`)

After editing, show the full diff to the user: `git diff`

Commit and push:
```
git add components/operators/rhoai-operator/ clusters/overlays/rhoaibu-cluster-nightly/
git commit -m "Upgrade RHOAI to <version> <qualifier> nightly build"
git push
```

### Phase 2: Cluster Upgrade

Follow the safe upgrade procedure from CLUSTERS.md exactly. Run each step sequentially.

**Continuous Health Monitoring:** At the start of Phase 2, launch a background Monitor that polls cluster health every 30 seconds throughout the entire upgrade process. This runs concurrently with all other Phase 2 steps and provides real-time visibility into cluster state. Use the Monitor tool with a script like:

```
while true; do
  echo "$(date +%H:%M:%S) CSV: $(oc get csv -n redhat-ods-operator --no-headers 2>/dev/null | grep rhods || echo 'none')"
  echo "$(date +%H:%M:%S) App: $(oc get application.argoproj.io/rhoai-operator -n openshift-gitops -o custom-columns=SYNC:.status.sync.status,HEALTH:.status.health.status --no-headers 2>/dev/null)"
  echo "$(date +%H:%M:%S) DSC: $(oc get datascienceclusters default-dsc -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}' 2>/dev/null)"
  problem_pods=$(oc get pods -n redhat-ods-applications --no-headers 2>/dev/null | grep -vE 'Running|Completed' | head -5)
  [ -n "$problem_pods" ] && echo "$(date +%H:%M:%S) PROBLEM PODS: $problem_pods"
  bad_nodes=$(oc get nodes --no-headers 2>/dev/null | grep -v ' Ready')
  [ -n "$bad_nodes" ] && echo "$(date +%H:%M:%S) BAD NODES: $bad_nodes"
  echo "---"
  sleep 30
done
```

Set `persistent: true` and stop the monitor after Phase 3 final verification is complete.

**Step 1: Disable auto-sync**
```
make sync-disable
```
This prevents race conditions during the upgrade.

**Step 2: Clean install (if user chose this in preflight) or standard sync**

**If clean install was chosen:**
```
# Delete old subscription and CSVs — DSC and app resources are preserved
oc delete subscription rhods-operator -n redhat-ods-operator --ignore-not-found
oc get csv -n redhat-ods-operator --no-headers -o name | grep rhods | xargs -I {} oc delete {} -n redhat-ods-operator --ignore-not-found
```

**Then sync all apps (both paths):**
```
make sync
```
Run in the background with log capture. This syncs rhoai-operator, which applies the new CatalogSource and Subscription. If old subscription was deleted, ArgoCD recreates it on the new channel. Monitor progress with:
```
tail -20 $LOGDIR/phase2-sync.log
```

**Step 3: Restart catalog pod**
After sync completes:
```
make restart-catalog
```
This forces the catalog pod to pull the new image, then restarts the operator.

**Step 4: Monitor the operator upgrade**

Wait for the new CSV to appear and reach `Succeeded`. Poll every 30 seconds:
```
oc get csv -n redhat-ods-operator --no-headers
```

Also monitor pods:
```
oc get pods -n redhat-ods-operator --no-headers
oc get pods -n redhat-ods-applications --no-headers | head -20
```

**What to watch for:**
- Old CSV transitioning from `Succeeded` to `Replacing` (standard upgrade)
- New CSV appearing with `Installing` then `Succeeded`
- Operator pod restarting with new image
- Application pods rolling out
- If pods are stuck in ContainerCreating on a single node for >5 minutes, delete them to allow rescheduling to a different node

If the CSV stays in `Installing` for more than 10 minutes:
- Check operator logs: `oc logs -n redhat-ods-operator -l name=rhods-operator --tail=50`
- Report to user and ask how to proceed

**Step 5: Verify RHOAI deployment**
```
oc get datascienceclusters
oc get csv -n redhat-ods-operator --no-headers
oc get pods -n redhat-ods-applications --no-headers
```

Wait until DataScienceCluster shows Ready and pods are Running.

**Step 5.5: Known upgrade-path breakages (verified 2026-08-04, see CLUSTERS.md)**

Check for and remediate each of these — pods "Running" is NOT sufficient:

1. **Immutable-selector outage.** The operator may be
   unable to patch `spec.selector` on pre-existing Deployments while it HAS
   updated the matching Service selectors → empty endpoints → 503 despite
   Running pods. Sweep:
   ```
   # Every selector-backed Service must have at least one READY endpoint.
   # Two precision requirements, because the remedy below deletes Deployments:
   #  - filter on conditions.ready==true. A Service whose pods are Running but
   #    not Ready still lists addresses, which is exactly the 503 case we are
   #    hunting — an addresses-only check reports it healthy.
   #  - skip Services with no selector (headless/ExternalName/manually managed);
   #    they legitimately have no endpointslices and are not upgrade damage.
   for ns in redhat-ods-applications redhat-ai-gateway-infra; do
     for s in $(oc get svc -n $ns -o name); do
       name=${s#service/}
       sel=$(oc get svc "$name" -n "$ns" -o jsonpath='{.spec.selector}' 2>/dev/null)
       [ -z "$sel" ] || [ "$sel" = "{}" ] && continue        # not selector-backed
       READY=$(oc get endpointslices -n "$ns" -l kubernetes.io/service-name="$name" \
         -o jsonpath='{.items[*].endpoints[?(@.conditions.ready==true)].addresses[0]}' 2>/dev/null)
       [ -z "$READY" ] && echo "$ns/$name — NO READY ENDPOINTS"
     done
   done
   # Cross-check before deleting anything: a component intentionally scaled to
   # zero also reports NO READY ENDPOINTS and must NOT be deleted.
   oc get deploy -n redhat-ods-applications -o custom-columns=NAME:.metadata.name,DESIRED:.spec.replicas,READY:.status.readyReplicas
   # and check operator logs for the signature
   oc logs -n redhat-ods-applications deploy/dashboard-operator --since=30m | grep "field is immutable"
   ```
   Remedy for each hit: `oc delete deployment <name> -n <ns>` — the owning
   operator recreates it with the new selector (verified: rhods-dashboard,
   <1 min recovery). Known candidates: rhods-dashboard (3.4→3.5, fixed in
   3.5 GA), maas-controller (78140), workbenches (79547).
2. **EnvoyFilter scoping (RHOAIENG-80043).**
   `oc get envoyfilter payload-processing -n openshift-ingress -o jsonpath='{.spec.workloadSelector}'`
   must be non-empty on builds ≥ maas `58e59dec`; if empty, dashboard POSTs
   will 401 (leaked ext_proc). Since RHCL 1.4.3 the `kuadrant-*` filters carry
   a `workloadSelector` too; `make diagnose` FAILs "Kuadrant Wasm Leak" if any
   selector-less EnvoyFilter inserts wasm (a CONNLINK-1510 regression — the
   dashboard gateway would OOM).
3. **Dashboard write probe** (catches both of the above end-to-end):
   ```
   TOKEN=$(oc whoami -t); BASE=https://rh-ai.<apps-domain>
   curl -sk -m 15 -o /dev/null -w "%{http_code}\n" -X POST -H "Authorization: Bearer $TOKEN" \
     -H "Content-Type: application/json" \
     -d '{"apiVersion":"authorization.k8s.io/v1","kind":"SelfSubjectAccessReview","spec":{"resourceAttributes":{"verb":"create","resource":"projectrequests","group":"project.openshift.io"}}}' \
     "$BASE/api/k8s/apis/authorization.k8s.io/v1/selfsubjectaccessreviews"
   # must be 200 — 401 = EnvoyFilter leak, 503 = empty endpoints
   ```
4. **H2 close** (regression check for the 3.5.0-ea.2 END_STREAM hang, fixed by
   ai-gateway-payload-processing#419): an HTTP/2 chat completion through the
   MaaS gateway must return in <1s, not hang to the client's --max-time.
5. **Tenant impact:** existing playgrounds break (ogx upgrade issue) — comms
   before the window; MaaS API keys survive.
6. **Upgrade-only ledger entries.** Run the `## Detection` block of every
   `docs/issues/` entry that can only reproduce on an in-place upgrade — at
   minimum (grep the README for "upgrade" to catch newer ones):
   - `upgrade-36-deployment-selector-immutable.md` (kuberay / trustyai selector)
   - `upgrade-36-aipipelines-servicemonitor-owner.md` (DSP ServiceMonitor owner)
   - `duplicate-usage-tab-after-upgrade.md` (duplicate / orphaned
     PersesDashboards — 3.7 renamed the MaaS usage dashboards, so an upgrade
     from 3.6 is exactly the case that can leave the old ones behind)
   - `ogx-upgrade-breaks-playgrounds.md` (full symptom, not just the RBAC half)
   Fresh-install audits mark these "not verifiable"; this upgrade is the only
   evidence we get, so record every result.
7. **Stuck ArgoCD sync after a config fix.** If `instance-rhoai` (or any app)
   failed to sync against the new CRDs and you push a fix, ArgoCD keeps
   retrying the **old** revision. Clear it:
   `oc patch application.argoproj.io/<app> -n openshift-gitops --type=json -p '[{"op":"remove","path":"/operation"}]'`
8. **OLM state:** read InstallPlan phases with jsonpath — OCP 4.22 dropped the
   PHASE column from the default table:
   `oc get installplan -n redhat-ods-operator -o jsonpath='{range .items[*]}{.metadata.name} {.status.phase}{"\n"}{end}'`

**Step 6: Re-enable auto-sync**
```
make sync-enable
```

### Phase 3: Final Verification

Run ALL of these in parallel:

```
# CSV status
oc get csv -n redhat-ods-operator --no-headers

# DSC conditions (Ready, ComponentsReady, individual components)
oc get datascienceclusters default-dsc -o jsonpath='{range .status.conditions[*]}{.type}: {.status} ({.reason}){"\n"}{end}'

# ArgoCD apps
oc get applications.argoproj.io -n openshift-gitops -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status --no-headers

# Problem pods (not Running or Completed)
oc get pods -n redhat-ods-applications --no-headers | grep -vE 'Running|Completed' || echo "All pods Running or Completed"

# Catalog pod image — verify the SHA matches the target digest
oc get pod -n openshift-marketplace -l olm.catalogSource=rhoai-catalog-nightly -o jsonpath='{.items[0].spec.containers[0].image}'

# Console banner
oc get consolenotification banner-nightly -o jsonpath='{.spec.text}'

# Routes
oc get routes -n redhat-ods-applications --no-headers

# Operator pods
oc get pods -n redhat-ods-operator --no-headers
```

**Catalog image verification:** Confirm the catalog pod image digest matches the target digest from the arguments. If they don't match, flag as an error — the catalog pod may not have pulled the new image.

**DSC conditions to check:**
- `Ready` must be `True`
- `ComponentsReady` must be `True`
- Individual component conditions with status `False` and reason `Removed` are expected (disabled components)
- Any component with status `False` and reason other than `Removed` is a warning

**Tenant survival (line changes):** re-run the Phase 0 snapshot and diff it.
Anything missing, NotReady, or duplicated is an upgrade bug, not noise.

### Phase 4: Record findings (the bug is the deliverable)

Every upgrade surfaces product bugs; an upgrade without ledger updates is
unfinished. For each problem hit in Steps 4–5.5 or Phase 3:

1. **Known entry:** add a dated "Re-confirmed <date> on <from> → <to>
   (<cluster>)" note under the title of its `docs/issues/` file, or mark it
   fixed with evidence (and retire it per the README).
2. **New bug:** root-cause it, then create `docs/issues/<slug>.md` (symptom,
   root cause, detection, expected, ready-to-file draft marked **NOT FILED**),
   add a row to `docs/issues/README.md` + the filing queue, and a
   product-facing row in `docs/known-issues.md`. Check the previous release's
   bundle before calling it a regression.
3. **Hand remediation** (e.g. deleting a Deployment for the selector bug) is
   recorded in the issue file as the workaround that was needed — never turned
   into repo automation unless the rig cannot keep testing without it
   (`docs/workarounds.md` rules apply: Temporary, Jira, remove-when).
4. Commit the ledger changes on `clusters` (or a branch for `main`) and tell
   the user which drafts are ready to file. Do not file them yourself.

### Final Report

Summarize the upgrade result:
- Cluster URL and OCP version
- Previous RHOAI version → New RHOAI version
- CSV status (Succeeded / other)
- Catalog image SHA matches target: yes/no
- DataScienceCluster status (Ready + component summary)
- ArgoCD apps summary (how many Synced/Healthy)
- Routes available
- Console banner text
- Any warnings or issues encountered
- Ledger changes: entries re-confirmed / fixed / new drafts ready to file
- Tenant state diff (line changes)

### Rollback (if needed)

If the upgrade fails and user wants to rollback:
```
git revert HEAD
git push
make sync
make restart-catalog
oc get csv -n redhat-ods-operator -w
```
