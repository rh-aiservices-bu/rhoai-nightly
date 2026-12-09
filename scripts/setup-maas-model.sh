#!/usr/bin/env bash
#
# setup-maas-model.sh - Deploy a sample model with MaaS access and rate limits
#
# Each model includes:
#   - LLMInferenceService (the model workload)
#   - MaaSModelRef (registers model in MaaS catalog)
#   - MaaSAuthPolicy (grants access to specified groups)
#   - MaaSSubscription (free + premium tiers with token rate limits)
#
# Prerequisites:
#   - MaaS installed (run make maas first)
#   - oc logged into cluster
#
# Usage:
#   ./setup-maas-model.sh [OPTIONS] [MODEL]
#
# Models:
#   auto              (default) Inspect cluster and pick the best-fit model:
#                       no GPU nodes             -> simulator
#                       GPU VRAM >= 40 GiB       -> gpt-oss-20b
#                       otherwise                -> granite-tiny-gpu
#                     VRAM is read from the `nvidia.com/gpu.memory` label set by
#                     the NVIDIA GPU operator's node feature discovery (~3-5 min
#                     after a GPU node becomes Ready). If labels aren't present
#                     yet, falls back to granite-tiny-gpu with a warning.
#   simulator         CPU-only mock (~256Mi RAM, no real LLM)
#   granite-tiny-gpu  RedHatAI Granite 4.0-h-tiny FP8 on vLLM GPU
#   gpt-oss-20b       OpenAI gpt-oss-20b on vLLM GPU
#   all               Deploy all models
#
# Options:
#   --delete        Delete the model instead of deploying
#   --status        Show status of deployed models
#   -h, --help      Show this help message
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
MODELS_DIR="$REPO_ROOT/components/instances/maas-models"

# Colors
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
RED='\033[0;31m'
NC='\033[0m'

log_info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_step()  { echo -e "${BLUE}[STEP]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*"; }

# Default: CLI positional arg > MAAS_MODELS env > autodetect ('auto' resolves at runtime).
# Positional args are collected by the case loop below; do NOT seed MODEL from $1
# here, because $1 can be a flag like --delete or --status.
MODEL="${MAAS_MODELS:-auto}"
DELETE=false
STATUS_ONLY=false

while [[ $# -gt 0 ]]; do
    case $1 in
        --delete) DELETE=true; shift ;;
        --status) STATUS_ONLY=true; shift ;;
        -h|--help)
            cat <<'EOF'
Usage: setup-maas-model.sh [OPTIONS] [MODEL...]

Deploy sample models with MaaS access and rate limits.
Each model gets free tier (100 tokens/min) and premium tier (10000 tokens/min).

Models:
  auto              (default) Pick a model based on cluster GPU capacity.
                      no GPU           -> simulator
                      GPU VRAM >= 40Gi -> gpt-oss-20b
                      otherwise        -> granite-tiny-gpu
  simulator         CPU-only mock (~256Mi RAM, no real LLM)
  granite-tiny-gpu  RedHatAI Granite 4.0-h-tiny FP8 on vLLM GPU
  gpt-oss-20b       OpenAI gpt-oss-20b on vLLM GPU
  all               Deploy all models

Config:
  Set MAAS_MODELS in .env to override the autodetect default:
    MAAS_MODELS=gpt-oss-20b granite-tiny-gpu

Options:
  --delete        Delete the model(s) instead of deploying
  --status        Show status of deployed models
  -h, --help      Show this help message

Examples:
  ./setup-maas-model.sh                            # Autodetect (or MAAS_MODELS)
  ./setup-maas-model.sh auto                       # Same; explicit
  ./setup-maas-model.sh simulator gpt-oss-20b      # Deploy specific models
  ./setup-maas-model.sh all                        # Deploy all models
  ./setup-maas-model.sh --delete gpt-oss-20b       # Remove one model
  ./setup-maas-model.sh --delete all               # Remove all models
  ./setup-maas-model.sh --status                   # Show deployed model status
EOF
            exit 0
            ;;
        -*) log_error "Unknown option: $1"; exit 1 ;;
        *)
            # Collect all positional args as models (supports: simulator gpt-oss-20b)
            if [ "$MODEL" = "${MAAS_MODELS:-auto}" ] && [ -z "${POSITIONAL_SET:-}" ]; then
                MODEL="$1"
                POSITIONAL_SET=true
            else
                MODEL="$MODEL $1"
            fi
            shift
            ;;
    esac
done

# =============================================================================
# Autodetect: inspect the cluster and pick a model
# =============================================================================
# Requires: oc logged in. Returns ONE model name on stdout.
autodetect_model() {
    local gpu_count
    gpu_count=$(oc get nodes -l nvidia.com/gpu.present=true --no-headers 2>/dev/null | wc -l | tr -d ' ')
    if [[ "${gpu_count:-0}" == "0" ]]; then
        log_info "Autodetect: no GPU nodes found -> simulator" >&2
        echo simulator
        return
    fi

    # Largest per-GPU VRAM advertised by any GPU node, in MiB. The label is set
    # by the NVIDIA GPU operator's node feature discovery and may lag ~3-5 min
    # after a GPU node becomes Ready.
    local max_mib
    max_mib=$(oc get nodes -l nvidia.com/gpu.present=true \
        -o jsonpath='{range .items[*]}{.metadata.labels.nvidia\.com/gpu\.memory}{"\n"}{end}' 2>/dev/null \
        | grep -E '^[0-9]+$' | sort -n | tail -1)

    if [[ -z "$max_mib" ]]; then
        log_warn "Autodetect: $gpu_count GPU node(s) present but nvidia.com/gpu.memory label not found yet" >&2
        log_warn "           (GPU operator feature discovery may still be catching up)" >&2
        log_warn "           Falling back to granite-tiny-gpu — override with MAAS_MODELS=gpt-oss-20b if your GPUs are >=40 GiB" >&2
        echo granite-tiny-gpu
        return
    fi

    local max_gib=$(( max_mib / 1024 ))
    local gpu_product
    gpu_product=$(oc get nodes -l nvidia.com/gpu.present=true \
        -o jsonpath='{.items[0].metadata.labels.nvidia\.com/gpu\.product}' 2>/dev/null || echo "unknown")

    if (( max_mib >= 40960 )); then
        log_info "Autodetect: largest GPU ${gpu_product} @ ${max_gib} GiB VRAM (>=40 GiB) -> gpt-oss-20b" >&2
        echo gpt-oss-20b
    else
        log_info "Autodetect: largest GPU ${gpu_product} @ ${max_gib} GiB VRAM (<40 GiB) -> granite-tiny-gpu" >&2
        echo granite-tiny-gpu
    fi
}

# =============================================================================
# Resolve model paths
# =============================================================================
resolve_single_model() {
    local model="$1"
    case "$model" in
        simulator)
            echo "$MODELS_DIR/simulator"
            ;;
        gpt-oss-20b|gpt-oss)
            echo "$MODELS_DIR/gpt-oss-20b"
            ;;
        granite-tiny-gpu|granite-tiny|granite)
            echo "$MODELS_DIR/granite-tiny-gpu"
            ;;
        all)
            for d in "$MODELS_DIR"/*/; do
                [ -f "$d/kustomization.yaml" ] && echo "$d"
            done
            ;;
        *)
            if [ -d "$MODELS_DIR/$model" ]; then
                echo "$MODELS_DIR/$model"
            else
                log_error "Unknown model: $model"
                log_error "Available: $(ls "$MODELS_DIR" | tr '\n' ', ' | sed 's/,$//')"
                return 1
            fi
            ;;
    esac
}

resolve_model_paths() {
    local models="$1"
    for m in $models; do
        resolve_single_model "$m" || return 1
    done
}

# =============================================================================
# Status
# =============================================================================
if [ "$STATUS_ONLY" = true ]; then
    log_step "MaaS Model Status"

    echo ""
    echo "LLMInferenceServices:"
    oc get llminferenceservice -A 2>/dev/null || echo "  (none)"

    echo ""
    echo "MaaSModelRefs:"
    oc get maasmodelref -A -o custom-columns='NAMESPACE:.metadata.namespace,NAME:.metadata.name,PHASE:.status.phase,ENDPOINT:.status.endpoint' 2>/dev/null || echo "  (none)"

    echo ""
    echo "MaaSSubscriptions:"
    oc get maassubscription -A 2>/dev/null || echo "  (none)"

    echo ""
    echo "MaaSAuthPolicies:"
    oc get maasauthpolicy -A 2>/dev/null || echo "  (none)"

    echo ""
    echo "Model Pods:"
    oc get pods -n llm 2>/dev/null || echo "  (none in llm namespace)"

    exit 0
fi

# =============================================================================
# Preflight
# =============================================================================
log_step "Preflight checks"

if ! oc whoami &>/dev/null; then
    log_error "Not logged into OpenShift cluster"
    exit 1
fi
log_info "Connected to: $(oc whoami --show-server)"

# Resolve 'auto' to a concrete model name now that we can talk to the cluster.
# Handled here (not in arg parsing) because autodetect needs oc to be usable.
# Use bash parameter expansion (not sed \b) for portability — BSD sed on macOS
# doesn't understand \b word boundaries and would silently no-op the rewrite.
# Safe: 'auto' is not a substring of any other valid model name (simulator,
# granite-tiny-gpu, gpt-oss-20b, all).
if [[ " $MODEL " == *" auto "* ]]; then
    RESOLVED=$(autodetect_model)
    MODEL="${MODEL//auto/$RESOLVED}"
    log_info "Resolved model list: $MODEL"
fi

MODEL_PATHS=$(resolve_model_paths "$MODEL") || exit 1

# Check for GPU requirement
for path in $MODEL_PATHS; do
    model_name=$(basename "$path")
    if [[ "$model_name" == *gpu* ]]; then
        GPU_NODES=$(oc get nodes -l nvidia.com/gpu.present=true --no-headers 2>/dev/null | wc -l | tr -d ' ')
        if [ "$GPU_NODES" = "0" ]; then
            log_warn "$model_name requires GPU nodes but none found with nvidia.com/gpu.present=true"
            log_warn "The model may get stuck in Pending state"
        else
            log_info "Found $GPU_NODES GPU node(s) for $model_name"
        fi
    fi
done

# =============================================================================
# Delete mode
# =============================================================================
if [ "$DELETE" = true ]; then
    for path in $MODEL_PATHS; do
        model_name=$(basename "$path")
        log_step "Deleting model: $model_name"
        oc kustomize "$path" | oc delete -f - 2>/dev/null || true
        log_info "Deleted $model_name resources"
    done

    # Clean up empty namespaces
    for ns in llm models-as-a-service; do
        if oc get namespace "$ns" &>/dev/null; then
            REMAINING=$(oc get all,maasmodelref,maasauthpolicy,maassubscription,llminferenceservice -n "$ns" --no-headers 2>/dev/null | wc -l | tr -d ' ')
            if [ "$REMAINING" = "0" ]; then
                oc delete namespace "$ns" 2>/dev/null || true
                log_info "Deleted empty namespace $ns"
            fi
        fi
    done
    exit 0
fi

# =============================================================================
# Deploy
# =============================================================================

# Ensure namespaces exist
oc create namespace llm --dry-run=client -o yaml | oc apply -f - 2>/dev/null
oc label namespace llm opendatahub.io/dashboard=true --overwrite >/dev/null 2>&1 || true
oc create namespace models-as-a-service --dry-run=client -o yaml | oc apply -f - 2>/dev/null

for path in $MODEL_PATHS; do
    model_name=$(basename "$path")
    log_step "Deploying model: $model_name"

    log_info "Applying kustomize manifests..."
    oc kustomize "$path" | oc apply --server-side=true -f -
done

# =============================================================================
# Wait for readiness
# =============================================================================
log_step "Waiting for models to be ready"

# Wait for pods
log_info "Waiting for model pods..."
TIMEOUT=300
# GPU models need more time: cold image pull (~8GB modelcar + vLLM) plus engine
# init measured 22-23 min on g767p/bq4x2/vcb4l (workarounds.md §E2), so 900s
# used to expire while the pod was still 1/2.
# Check by nvidia.com/gpu resource request, not directory name
for path in $MODEL_PATHS; do
    if grep -rq "nvidia.com/gpu" "$path" 2>/dev/null; then
        TIMEOUT=1800
        log_info "GPU model detected, extending timeout to ${TIMEOUT}s"
        break
    fi
done

# First wait for at least one pod to appear (controller needs time to create deployment)
ELAPSED=0
while [ $ELAPSED -lt 60 ]; do
    TOTAL_PODS=$(oc get pods -n llm --no-headers 2>/dev/null | wc -l | tr -d ' ')
    if [ "$TOTAL_PODS" -ge 1 ]; then
        break
    fi
    sleep 5
    ELAPSED=$((ELAPSED + 5))
done

# Then wait for every container in every pod to be Ready. STATUS=Running is not
# enough: the vLLM container is Running at 1/2 for minutes while it loads
# weights, and treating that as done made the script report success early.
ELAPSED=0
while [ $ELAPSED -lt $TIMEOUT ]; do
    TOTAL_PODS=$(oc get pods -n llm --no-headers 2>/dev/null | wc -l | tr -d ' ')
    # awk instead of grep -v: under `set -o pipefail` grep exits 1 when it
    # filters every line (i.e., the moment all pods are Running), killing the
    # script mid-loop via `set -e`. awk always exits 0. `|| true` guards a
    # transient oc/API failure the same way. (Bit us on cluster-fzgjg 2026-07-30.)
    NOT_RUNNING=$(oc get pods -n llm --no-headers 2>/dev/null | awk '$3 != "Completed" { split($2, r, "/"); if ($3 != "Running" || r[1] != r[2]) n++ } END { print n+0 }' || true)
    NOT_RUNNING=$(echo "$NOT_RUNNING" | tr -d '[:space:]')
    READY_PODS=$((TOTAL_PODS - NOT_RUNNING))

    if [ "$TOTAL_PODS" -ge 1 ] && [ "$NOT_RUNNING" = "0" ]; then
        log_info "All model pods ready ($READY_PODS/$TOTAL_PODS)"
        break
    fi
    sleep 15
    ELAPSED=$((ELAPSED + 15))
    if [ $((ELAPSED % 30)) -eq 0 ]; then
        log_info "Waiting for model pods... (${ELAPSED}s, ready: $READY_PODS/$TOTAL_PODS)"
    fi
done

MODELS_FAILED=false
if [ $ELAPSED -ge $TIMEOUT ]; then
    log_error "Model pods not ready after ${TIMEOUT}s"
    oc get pods -n llm
    MODELS_FAILED=true
fi

# Wait for MaaSModelRef
log_info "Waiting for MaaSModelRef(s) to be Ready..."
TIMEOUT=300
ELAPSED=0
while [ $ELAPSED -lt $TIMEOUT ]; do
    TOTAL_REFS=$(oc get maasmodelref -n llm --no-headers 2>/dev/null | wc -l | tr -d ' ')
    # grep -c prints "0" AND exits 1 on no-match, so `|| echo 0` used to append
    # a second zero ("0\n0") — awk sidesteps both that and the pipefail hazard.
    READY_REFS=$(oc get maasmodelref -n llm --no-headers 2>/dev/null | awk '/Ready/{n++} END{print n+0}' || true)
    READY_REFS=$(echo "$READY_REFS" | tr -d '[:space:]')

    if [ "$TOTAL_REFS" -ge 1 ] && [ "$READY_REFS" = "$TOTAL_REFS" ]; then
        log_info "All MaaSModelRefs ready ($READY_REFS/$TOTAL_REFS)"
        break
    fi
    sleep 10
    ELAPSED=$((ELAPSED + 10))
done

if [ $ELAPSED -ge $TIMEOUT ]; then
    log_error "MaaSModelRefs not Ready after ${TIMEOUT}s ($READY_REFS/$TOTAL_REFS)"
    MODELS_FAILED=true
fi

# =============================================================================
# Summary
# =============================================================================
log_step "Model deployment summary"

echo ""
echo "LLMInferenceServices:"
oc get llminferenceservice -n llm 2>/dev/null || echo "  (none)"

echo ""
echo "MaaSModelRefs:"
oc get maasmodelref -n llm -o custom-columns='NAME:.metadata.name,PHASE:.status.phase,ENDPOINT:.status.endpoint' 2>/dev/null || echo "  (none)"

echo ""
echo "MaaSSubscriptions:"
oc get maassubscription -n models-as-a-service 2>/dev/null || echo "  (none)"

echo ""
echo "Model Pods:"
oc get pods -n llm 2>/dev/null || echo "  (none)"

CLUSTER_DOMAIN=$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}' 2>/dev/null || echo "")
if [ -n "$CLUSTER_DOMAIN" ]; then
    echo ""
    log_info "MaaS API: https://maas.${CLUSTER_DOMAIN}/maas-api/v1/models"
    log_info "Run 'make maas-verify' to test end-to-end"
fi

if [ "$MODELS_FAILED" = true ]; then
    log_error "Model deployment did not become ready — see the pod / MaaSModelRef status above"
    exit 1
fi
