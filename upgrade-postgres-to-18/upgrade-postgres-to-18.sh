#!/usr/bin/env bash
#
# Upgrades the internal postgres of a CircleCI Server install from PG 12 or 14
# to PG 18 via a one-shot pg_upgrade Job. See README.md and --help for usage.
#
set -euo pipefail

SCRIPT_NAME=$(basename "$0")

# ============================================================================
# Defaults (override via flags)
# ============================================================================
NAMESPACE=""
PVC_NAME=""
SECRET_NAME=""
SECRET_KEY="postgres-password"
PG18_TAG="18.6.6754-69d0e1b"

ACR_PATH="cciserver.azurecr.io/server-postgres"
DOCKERHUB_PATH="circleci/server-postgres"
USE_DOCKERHUB=false

# Upgrade Job image. Contains the PG 12, 14 and 18 binaries; the Job picks the
# old binaries at runtime from the data directory's PG_VERSION.
ACR_UPGRADE_IMAGE="cciserver.azurecr.io/server-postgres-upgrade:18"
DOCKERHUB_UPGRADE_IMAGE="circleci/server-postgres-upgrade:18"

INITDB_ENCODING=""
INITDB_LC_COLLATE=""
INITDB_LC_CTYPE=""
SOURCE_MAJOR=""

REINDEX_MODE="text"
JOB_TIMEOUT="120m"

UPGRADE_JOB_IMAGE=""
JOB_NAME="postgres-upgrade-to-18"

IMAGE_PULL_SECRET="regcred"

SKIP_VERSION_CHECK=false
ASSUME_YES=false
DRY_RUN=false

MIN_SERVER_MAJOR=4
MIN_SERVER_MINOR=9

if [ -t 2 ]; then
  C_RED='\033[1;31m'; C_YEL='\033[1;33m'; C_CYA='\033[1;36m'; C_GRN='\033[1;32m'; C_OFF='\033[0m'
else
  C_RED=''; C_YEL=''; C_CYA=''; C_GRN=''; C_OFF=''
fi

log()  { printf "${C_CYA}[%s]${C_OFF} %s\n" "$SCRIPT_NAME" "$*" >&2; }
ok()   { printf "${C_GRN}[%s]${C_OFF} %s\n" "$SCRIPT_NAME" "$*" >&2; }
warn() { printf "${C_YEL}[%s] WARN:${C_OFF} %s\n" "$SCRIPT_NAME" "$*" >&2; }
err()  { printf "${C_RED}[%s] ERROR:${C_OFF} %s\n" "$SCRIPT_NAME" "$*" >&2; }
die()  { err "$@"; exit 1; }

validate() {
  local label="$1" value="$2" regex="$3"
  [[ "$value" =~ $regex ]] || die "Invalid $label value '$value' (must match $regex)"
}

confirm() {
  $ASSUME_YES && return 0
  local prompt="$1"
  local reply
  read -r -p "$prompt [y/N] " reply
  [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}

command -v kubectl >/dev/null 2>&1 \
  || die "kubectl is required and must be in PATH"

usage() {
  cat <<EOF
Usage: $SCRIPT_NAME --namespace NS [options]

Upgrades the internal postgres of a CircleCI Server install from PG 12 or
PG 14 to PG 18 in one pg_upgrade step. Renders the upgrade Job manifest with
auto-discovered cluster values, applies it, streams logs, and prints the
helm values block to update on success.

Requires CircleCI Server 4.9 or later.

REQUIRED:
  -n, --namespace NS            Namespace where the postgres StatefulSet runs

OPTIONAL:
  -t, --pg18-tag TAG            PG 18 server-postgres image tag
                                (default: $PG18_TAG)
      --reindex-mode MODE       Index rebuild after pg_upgrade: text | full
                                text: only indexes that depend on a non-C
                                      collation (default)
                                full: every index (slower, most thorough)
      --job-timeout DURATION    How long to wait for the Job to complete
                                (default: $JOB_TIMEOUT)

OPTIONAL — auto-discovered from a standard install if omitted:
      --pvc-name NAME           Source PVC (default: discovered via labels)
      --secret-name NAME        K8s secret with postgres password (default: discovered)
      --secret-key KEY          Key within the secret (default: $SECRET_KEY)
      --initdb-encoding ENC     New cluster encoding (default: discovered)
      --initdb-lc-collate LOC   New cluster LC_COLLATE (default: discovered)
      --initdb-lc-ctype LOC     New cluster LC_CTYPE (default: discovered)

IMAGE SOURCE:
      --dockerhub               Pull server-postgres from Docker Hub instead of ACR
      --acr-path PATH           ACR repo path (default: $ACR_PATH)
      --upgrade-job-image IMG   Image for the upgrade Job
                                (default: $ACR_UPGRADE_IMAGE;
                                 $DOCKERHUB_UPGRADE_IMAGE with --dockerhub)
      --image-pull-secret NAME  imagePullSecret for the upgrade Job (default: $IMAGE_PULL_SECRET)
                                Pass an empty string to omit imagePullSecrets entirely

EXECUTION:
      --skip-version-check      Don't refuse to run when the Server version
                                can't be determined from the release labels
  -y, --yes                     Skip confirmation prompts
      --dry-run                 Print the rendered Job YAML and exit
  -h, --help                    Show this help

EXAMPLES:
  $SCRIPT_NAME -n circleci-server
  $SCRIPT_NAME -n circleci-server -t 18.6.5000-newsha
  $SCRIPT_NAME -n circleci-server --dockerhub
  $SCRIPT_NAME -n circleci-server --reindex-mode full
  $SCRIPT_NAME -n circleci-server --dry-run
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--namespace)          NAMESPACE="$2"; shift 2 ;;
    -t|--pg18-tag)           PG18_TAG="$2"; shift 2 ;;
        --reindex-mode)      REINDEX_MODE="$2"; shift 2 ;;
        --job-timeout)       JOB_TIMEOUT="$2"; shift 2 ;;
        --pvc-name)          PVC_NAME="$2"; shift 2 ;;
        --secret-name)       SECRET_NAME="$2"; shift 2 ;;
        --secret-key)        SECRET_KEY="$2"; shift 2 ;;
        --initdb-encoding)   INITDB_ENCODING="$2"; shift 2 ;;
        --initdb-lc-collate) INITDB_LC_COLLATE="$2"; shift 2 ;;
        --initdb-lc-ctype)   INITDB_LC_CTYPE="$2"; shift 2 ;;
        --dockerhub)         USE_DOCKERHUB=true; shift ;;
        --acr-path)          ACR_PATH="$2"; shift 2 ;;
        --upgrade-job-image) UPGRADE_JOB_IMAGE="$2"; shift 2 ;;
        --image-pull-secret) IMAGE_PULL_SECRET="$2"; shift 2 ;;
        --skip-version-check) SKIP_VERSION_CHECK=true; shift ;;
    -y|--yes)                ASSUME_YES=true; shift ;;
        --dry-run)           DRY_RUN=true; shift ;;
    -h|--help)               usage; exit 0 ;;
    *) err "Unknown option: $1"; usage; exit 1 ;;
  esac
done

[[ -z "$NAMESPACE" ]] && { usage; die "--namespace is required"; }
[[ -z "$PG18_TAG"  ]] && die "--pg18-tag must not be empty"

# Validate user-supplied values before they reach kubectl invocations or the
# rendered YAML. The --initdb-* values are validated after discovery so the
# discovered values are checked too.
validate "--namespace"    "$NAMESPACE"    '^[a-z0-9][a-z0-9.-]*$'
validate "--secret-key"   "$SECRET_KEY"   '^[A-Za-z0-9._-]+$'
validate "--pg18-tag"     "$PG18_TAG"     '^[A-Za-z0-9._-]+$'
validate "--reindex-mode" "$REINDEX_MODE" '^(text|full)$'
validate "--job-timeout"  "$JOB_TIMEOUT"  '^[0-9]+[smh]$'
[[ -n "$PVC_NAME"          ]] && validate "--pvc-name"          "$PVC_NAME"          '^[a-z0-9][a-z0-9.-]*$'
[[ -n "$SECRET_NAME"       ]] && validate "--secret-name"       "$SECRET_NAME"       '^[a-z0-9][a-z0-9.-]*$'
[[ -n "$IMAGE_PULL_SECRET" ]] && validate "--image-pull-secret" "$IMAGE_PULL_SECRET" '^[a-z0-9][a-z0-9.-]*$'
[[ -n "$UPGRADE_JOB_IMAGE" ]] && validate "--upgrade-job-image" "$UPGRADE_JOB_IMAGE" '^[A-Za-z0-9./:@_-]+$'
validate "--acr-path" "$ACR_PATH" '^[A-Za-z0-9./:_-]+$'

validate_locale() {
  [[ -n "$INITDB_ENCODING"   ]] && validate "initdb encoding"   "$INITDB_ENCODING"   '^[A-Za-z0-9._@-]+$'
  [[ -n "$INITDB_LC_COLLATE" ]] && validate "initdb lc_collate" "$INITDB_LC_COLLATE" '^[A-Za-z0-9._@-]+$'
  [[ -n "$INITDB_LC_CTYPE"   ]] && validate "initdb lc_ctype"   "$INITDB_LC_CTYPE"   '^[A-Za-z0-9._@-]+$'
  return 0
}
validate_locale

# ============================================================================
# Resolve image source
# ============================================================================
if $USE_DOCKERHUB; then
  POSTGRES_IMAGE_REPO="$DOCKERHUB_PATH"
  UPGRADE_JOB_IMAGE="${UPGRADE_JOB_IMAGE:-$DOCKERHUB_UPGRADE_IMAGE}"
  IMAGE_SOURCE_LABEL="Docker Hub"
else
  POSTGRES_IMAGE_REPO="$ACR_PATH"
  UPGRADE_JOB_IMAGE="${UPGRADE_JOB_IMAGE:-$ACR_UPGRADE_IMAGE}"
  IMAGE_SOURCE_LABEL="ACR ($ACR_PATH)"
fi
FULL_POSTGRES_IMAGE="$POSTGRES_IMAGE_REPO:$PG18_TAG"

# Split image repo into registry/repository for the helm values snippet.
# Docker image-reference rules: the first segment is treated as a registry
# hostname only if it contains a `.`, a `:`, or is exactly `localhost`.
# Otherwise it's a Docker Hub username and the whole string is the repository
# under docker.io.
FIRST_SEGMENT="${POSTGRES_IMAGE_REPO%%/*}"
if [[ "$POSTGRES_IMAGE_REPO" == */* ]] \
   && [[ "$FIRST_SEGMENT" == *.* || "$FIRST_SEGMENT" == *:* || "$FIRST_SEGMENT" == "localhost" ]]; then
  POSTGRES_IMAGE_REGISTRY="$FIRST_SEGMENT"
  POSTGRES_IMAGE_REPOSITORY="${POSTGRES_IMAGE_REPO#*/}"
else
  POSTGRES_IMAGE_REGISTRY="docker.io"
  POSTGRES_IMAGE_REPOSITORY="$POSTGRES_IMAGE_REPO"
fi

# ============================================================================
# Auto-discovery
# ============================================================================
discover_single() {
  local kind="$1" selector="$2"
  local names
  names=$(kubectl -n "$NAMESPACE" get "$kind" -l "$selector" \
    -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)
  local count
  count=$(echo "$names" | wc -w | tr -d ' ')
  case "$count" in
    0) return 1 ;;
    1) echo "$names" ;;
    *) err "Multiple $kind match '$selector' in '$NAMESPACE': $names"
       err "Specify explicitly via the appropriate flag."
       return 2 ;;
  esac
}

discover_cluster() {
  # Reads the source major version plus template1 encoding/locale in one query.
  local pgp info ver
  pgp=$(kubectl -n "$NAMESPACE" get secret "$SECRET_NAME" \
    -o jsonpath="{.data.$SECRET_KEY}" 2>/dev/null | base64 -d 2>/dev/null) || return 1
  [[ -z "$pgp" ]] && return 1
  info=$(kubectl -n "$NAMESPACE" exec postgresql-0 -- \
    env PGPASSWORD="$pgp" psql -U postgres -tAc \
    "SELECT current_setting('server_version_num') || '|' || pg_encoding_to_char(encoding) || '|' || datcollate || '|' || datctype FROM pg_database WHERE datname='template1'" \
    2>/dev/null) || return 1
  [[ "$info" =~ ^[0-9]+\|[^|]+\|[^|]+\|[^|]+$ ]] || return 1
  IFS='|' read -r ver d_enc d_collate d_ctype <<<"$info"
  SOURCE_MAJOR=$(( ver / 10000 ))
  INITDB_ENCODING="${INITDB_ENCODING:-$d_enc}"
  INITDB_LC_COLLATE="${INITDB_LC_COLLATE:-$d_collate}"
  INITDB_LC_CTYPE="${INITDB_LC_CTYPE:-$d_ctype}"
}

check_source_major() {
  case "$SOURCE_MAJOR" in
    12|14) log "  source postgres major version: $SOURCE_MAJOR (supported)" ;;
    18)    die "postgres is already on PG 18 — nothing to do" ;;
    *)     die "source postgres major version '$SOURCE_MAJOR' is not supported (expected 12 or 14)" ;;
  esac
}

log "Discovering defaults from namespace '$NAMESPACE'..."

if [[ -z "$PVC_NAME" ]]; then
  rc=0; PVC_NAME=$(discover_single pvc 'app.kubernetes.io/name=postgresql') || rc=$?
  case "$rc" in
    0) log "  PVC:    $PVC_NAME (discovered)" ;;
    1) die "Could not auto-discover PVC; pass --pvc-name" ;;
    *) exit 1 ;;
  esac
else
  log "  PVC:    $PVC_NAME"
fi

if [[ -z "$SECRET_NAME" ]]; then
  rc=0; SECRET_NAME=$(discover_single secret 'app.kubernetes.io/name=postgresql') || rc=$?
  case "$rc" in
    0) log "  Secret: $SECRET_NAME (discovered)" ;;
    1) die "Could not auto-discover secret; pass --secret-name" ;;
    *) exit 1 ;;
  esac
else
  log "  Secret: $SECRET_NAME"
fi
log "  Secret key: $SECRET_KEY"

# ============================================================================
# Pre-checks
# ============================================================================
log ""
log "Pre-checks:"

CURRENT_CTX=$(kubectl config current-context)
log "  kubectl context: $CURRENT_CTX"

kubectl get ns "$NAMESPACE" >/dev/null 2>&1 \
  || die "Namespace '$NAMESPACE' does not exist in context '$CURRENT_CTX'"

# Server version gate. The chart stamps `helm.sh/chart: circleci-server-<ver>`
# on its workloads.
CHART_LABEL=$(kubectl -n "$NAMESPACE" get deploy,sts -l layer=application \
  -o jsonpath='{.items[0].metadata.labels.helm\.sh/chart}' 2>/dev/null || true)
SERVER_VERSION=""
if [[ "$CHART_LABEL" =~ ^circleci-server-([0-9]+)\.([0-9]+)\. ]]; then
  SERVER_VERSION="${CHART_LABEL#circleci-server-}"
  s_major="${BASH_REMATCH[1]}"; s_minor="${BASH_REMATCH[2]}"
  if (( s_major < MIN_SERVER_MAJOR || (s_major == MIN_SERVER_MAJOR && s_minor < MIN_SERVER_MINOR) )); then
    err "CircleCI Server $SERVER_VERSION detected. PG 18 requires Server ${MIN_SERVER_MAJOR}.${MIN_SERVER_MINOR} or later."
    die "Upgrade CircleCI Server first, then re-run this script."
  fi
  log "  CircleCI Server version: $SERVER_VERSION (supported)"
elif $SKIP_VERSION_CHECK; then
  warn "  Could not determine the CircleCI Server version (label: '${CHART_LABEL:-<none>}'); continuing because of --skip-version-check"
else
  err "Could not determine the CircleCI Server version from the 'helm.sh/chart' label (got '${CHART_LABEL:-<none>}')."
  err "PG 18 requires Server ${MIN_SERVER_MAJOR}.${MIN_SERVER_MINOR} or later. If you are sure you are on a supported version, re-run with --skip-version-check."
  die "Server version check failed"
fi

PSS_ENFORCE=$(kubectl get ns "$NAMESPACE" \
  -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}' 2>/dev/null)
if [[ "$PSS_ENFORCE" == "restricted" ]]; then
  err "Namespace '$NAMESPACE' enforces Pod Security 'restricted' admission."
  err "The upgrade Job needs to run as root (UID 0) for a chown step that"
  err "bridges the upgrade image's UID 999 and the chart's UID 1001."
  err "Remediation: temporarily relax the label before re-running, e.g.:"
  err "  kubectl label ns $NAMESPACE pod-security.kubernetes.io/enforce=baseline --overwrite"
  err "Restore the original label after the upgrade completes."
  die "Pod Security 'restricted' enforcement blocks this Job"
fi
log "  Pod Security enforce label: ${PSS_ENFORCE:-<unset>}"

kubectl -n "$NAMESPACE" get pvc "$PVC_NAME" >/dev/null 2>&1 \
  || die "PVC '$PVC_NAME' not found in namespace '$NAMESPACE'"

kubectl -n "$NAMESPACE" get secret "$SECRET_NAME" >/dev/null 2>&1 \
  || die "Secret '$SECRET_NAME' not found in namespace '$NAMESPACE'"

SECRET_HAS_KEY=$(kubectl -n "$NAMESPACE" get secret "$SECRET_NAME" \
  -o jsonpath="{.data.$SECRET_KEY}" 2>/dev/null)
[[ -z "$SECRET_HAS_KEY" ]] && die "Secret '$SECRET_NAME' has no key '$SECRET_KEY'"

kubectl -n "$NAMESPACE" get sts postgresql >/dev/null 2>&1 \
  || die "StatefulSet 'postgresql' not found in namespace '$NAMESPACE' (this script targets the standard CircleCI Server install)"

# Application layer must already be scaled to 0 — they hold the postgres
# connections that would block shutdown.
APP_DEPLOY_RUNNING=$(kubectl -n "$NAMESPACE" get deploy -l layer=application \
  -o jsonpath='{range .items[?(@.spec.replicas>0)]}{.metadata.name}({.spec.replicas}) {end}' \
  2>/dev/null)
APP_STS_RUNNING=$(kubectl -n "$NAMESPACE" get sts -l layer=application \
  -o jsonpath='{range .items[?(@.spec.replicas>0)]}{.metadata.name}({.spec.replicas}) {end}' \
  2>/dev/null)
APP_RUNNING=$(echo "$APP_DEPLOY_RUNNING $APP_STS_RUNNING" | tr -s ' ' | sed 's/^ //;s/ $//')
if [[ -n "$APP_RUNNING" ]]; then
  if $DRY_RUN; then
    log "  application workloads: still running ($APP_RUNNING) (would need to be 0 for a real run; dry-run continues)"
  else
    err "Application workloads (layer=application) are still running:"
    err "  $APP_RUNNING"
    err "Scale them down first:"
    err "  kubectl -n $NAMESPACE scale deploy -l layer=application --replicas=0"
    err "  kubectl -n $NAMESPACE scale sts -l layer=application --replicas=0"
    die "Application layer must be at replicas=0 before running this script"
  fi
else
  log "  application workloads (layer=application): all at replicas=0 (good)"
fi

# Application-layer CronJobs connect to postgres. Suspend the ones that aren't already suspended so they
# don't fire mid-upgrade; NEXT STEPS prints the matching resume command.
# `helm upgrade` does not reliably clear `suspend`, so the resume is manual.
CRONJOBS_TO_SUSPEND=$(kubectl -n "$NAMESPACE" get cronjob -l layer=application \
  -o jsonpath='{range .items[?(@.spec.suspend!=true)]}{.metadata.name} {end}' \
  2>/dev/null | sed 's/ $//' || true)
HAS_PARTMAN_CRONJOB=false
kubectl -n "$NAMESPACE" get cronjob partman-maintenance >/dev/null 2>&1 && HAS_PARTMAN_CRONJOB=true
if [[ -n "$CRONJOBS_TO_SUSPEND" ]]; then
  log "  application CronJobs to suspend during the upgrade: $CRONJOBS_TO_SUSPEND"
else
  log "  application CronJobs: none active"
fi

# If postgres is already at 0 we bounce it to 1 even when every --initdb-*
# flag was passed: the source version is always needed so unsupported
# versions are refused before any data is touched.
SS_REPLICAS=$(kubectl -n "$NAMESPACE" get sts postgresql \
  -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "")
POSTGRES_NEEDS_SCALE=false
POSTGRES_BOUNCED=false
# Until the planned scale-down below, any exit (error, declined prompt, Ctrl-C)
# returns a bounced postgres to 0 so the script leaves it as it found it.
# shellcheck disable=SC2329  # invoked via trap
restore_bounced_postgres() {
  warn "Scaling postgres back to 0 (it was scaled up only to read the version and locale)"
  kubectl -n "$NAMESPACE" scale sts postgresql --replicas=0 >/dev/null || true
}
if [[ "$SS_REPLICAS" == "0" ]]; then
  log "  postgres StatefulSet replicas: 0 (already quiesced)"
  log "  temporarily scaling postgres back to 1 to read the version and locale"
  if $DRY_RUN; then
    warn "  dry-run: would scale postgres up, query version/locale, then scale it back down"
  else
    POSTGRES_NEEDS_SCALE=true
    POSTGRES_BOUNCED=true
    trap restore_bounced_postgres EXIT
    kubectl -n "$NAMESPACE" scale sts postgresql --replicas=1 >/dev/null
    log "  waiting for postgresql-0 to be Ready..."
    kubectl -n "$NAMESPACE" rollout status sts/postgresql --timeout=5m >/dev/null \
      || die "postgres did not become Ready within 5m after scale-up. Troubleshoot postgres, or scale it up yourself and wait until Ready, then re-run."
    discover_cluster \
      || die "postgres came up but the version/locale query failed (auth or psql issue). Check --secret-name / --secret-key."
  fi
else
  log "  postgres StatefulSet replicas: $SS_REPLICAS — script will capture version/locale, then scale it to 0"
  POSTGRES_NEEDS_SCALE=true
  discover_cluster \
    || die "Could not query postgresql-0 for its version and locale. Check that it is Ready and that --secret-name / --secret-key are correct."
fi

if [[ -n "$SOURCE_MAJOR" ]]; then
  check_source_major
  validate_locale
  log "  initdb locale: encoding=$INITDB_ENCODING lc_collate=$INITDB_LC_COLLATE lc_ctype=$INITDB_LC_CTYPE"
fi

# Existing Job? — only relevant when we're actually going to apply.
if ! $DRY_RUN; then
  if kubectl -n "$NAMESPACE" get job "$JOB_NAME" >/dev/null 2>&1; then
    warn "Job '$JOB_NAME' already exists in '$NAMESPACE'."
    confirm "Delete it before proceeding?" || die "Aborted"
    log "  Deleting existing Job..."
    kubectl -n "$NAMESPACE" delete job "$JOB_NAME" --wait=true
  fi
fi

# ============================================================================
# Consolidated confirmation — one prompt covers every planned action below
# ============================================================================
if ! $DRY_RUN; then
  log ""
  log "═══════════════════════════════════════════════════════════════════"
  log "Planned actions (no further prompts after this one):"
  if [[ -n "$CRONJOBS_TO_SUSPEND" ]]; then
    log "  • Suspend CronJobs: $CRONJOBS_TO_SUSPEND"
  fi
  if $POSTGRES_NEEDS_SCALE; then
    if $POSTGRES_BOUNCED; then
      log "  • Scale StatefulSet 'postgresql' back to 0 (was scaled up briefly to read version/locale)"
    else
      log "  • Scale StatefulSet 'postgresql' to 0 (takes the database offline)"
    fi
    log "  • Wait for the underlying volume to detach"
  fi
  log "  • Apply upgrade Job '$JOB_NAME' against PVC '$PVC_NAME' (PG $SOURCE_MAJOR → 18, reindex mode: $REINDEX_MODE)"
  log "  • Stream Job logs and wait up to $JOB_TIMEOUT for completion"
  log "═══════════════════════════════════════════════════════════════════"
  log ""
  confirm "Proceed with all of the above?" || die "Aborted"
fi

# ============================================================================
# Suspend CronJobs, scale postgres to 0
# ============================================================================
# The planned scale-down below takes over from restore_bounced_postgres.
trap - EXIT

if [[ -n "$CRONJOBS_TO_SUSPEND" ]] && ! $DRY_RUN; then
  log ""
  log "Suspending application CronJobs..."
  for cj in $CRONJOBS_TO_SUSPEND; do
    kubectl -n "$NAMESPACE" patch cronjob "$cj" -p '{"spec":{"suspend":true}}' >/dev/null
    log "  suspended $cj"
  done
fi

if $POSTGRES_NEEDS_SCALE && ! $DRY_RUN; then
  log ""
  log "Scaling postgres StatefulSet to 0..."
  kubectl -n "$NAMESPACE" scale sts postgresql --replicas=0
  log "  waiting for postgresql-0 pod to terminate..."
  kubectl -n "$NAMESPACE" wait --for=delete pod/postgresql-0 --timeout=5m

  log "  waiting for volume to detach (cloud-side detach round-trip)..."
  PV_FOR_SCALE=$(kubectl -n "$NAMESPACE" get pvc "$PVC_NAME" \
    -o jsonpath='{.spec.volumeName}')
  VA_FOR_SCALE=$(kubectl get volumeattachment \
    -o jsonpath='{range .items[?(@.spec.source.persistentVolumeName=="'"$PV_FOR_SCALE"'")]}{.metadata.name}{end}' \
    2>/dev/null || true)
  if [[ -n "$VA_FOR_SCALE" ]]; then
    kubectl wait --for=delete "volumeattachment/$VA_FOR_SCALE" --timeout=10m
    log "  volume fully detached"
  else
    log "  no VolumeAttachment found; volume already detached"
  fi
fi

# ============================================================================
# Render YAML
# ============================================================================
render_yaml() {
  cat <<HEADER
# Rendered by $SCRIPT_NAME on $(date -u +%Y-%m-%dT%H:%M:%SZ)
# Namespace:         $NAMESPACE
# Source PVC:        $PVC_NAME
# Secret:            $SECRET_NAME (key: $SECRET_KEY)
# Source major:      ${SOURCE_MAJOR:-<detected by the Job>}
# Target image:      $FULL_POSTGRES_IMAGE  [from $IMAGE_SOURCE_LABEL]
# Upgrade image:     $UPGRADE_JOB_IMAGE
# initdb locale:     encoding=${INITDB_ENCODING:-<unset>} lc_collate=${INITDB_LC_COLLATE:-<unset>} lc_ctype=${INITDB_LC_CTYPE:-<unset>}
# Reindex mode:      $REINDEX_MODE
---
apiVersion: batch/v1
kind: Job
metadata:
  name: $JOB_NAME
  namespace: $NAMESPACE
  labels:
    purpose: pg-major-upgrade
    source-major: "${SOURCE_MAJOR:-unknown}"
    target-major: "18"
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 86400
  template:
    metadata:
      labels:
        app.kubernetes.io/name: postgres-upgrade
    spec:
      restartPolicy: Never
      securityContext:
        runAsUser: 0
        runAsGroup: 0
HEADER

  if [[ -n "$IMAGE_PULL_SECRET" ]]; then
    cat <<PULL_SECRET
      imagePullSecrets:
        - name: $IMAGE_PULL_SECRET
PULL_SECRET
  fi

  cat <<CONTAINERS
      containers:
        - name: pg-upgrade
          image: $UPGRADE_JOB_IMAGE
          imagePullPolicy: Always
          env:
            - name: REINDEX_MODE
              value: "$REINDEX_MODE"
            - name: EXPECTED_SOURCE_MAJOR
              value: "${SOURCE_MAJOR}"
            - name: INITDB_ENCODING
              value: "$INITDB_ENCODING"
            - name: INITDB_LC_COLLATE
              value: "$INITDB_LC_COLLATE"
            - name: INITDB_LC_CTYPE
              value: "$INITDB_LC_CTYPE"
CONTAINERS

  # Quoted heredoc — $VARs inside stay literal so the in-container bash
  # sees them properly. Values from outside MUST be passed via env above.
  cat <<'BASH_BODY'
          command: ["/bin/bash", "-c"]
          args:
            - |
              set -euo pipefail
              PGROOT=/bitnami/postgresql
              CUR=$PGROOT/data
              LOGS=$PGROOT/upgrade-logs-18
              UPGRADE_UID=999
              UPGRADE_GID=999
              CHART_UID=1001
              CHART_GID=1001
              PGBINNEW=/usr/lib/postgresql/18/bin
              stage() { echo "==> [$1/8] $2 ($(date -u +%H:%M:%S))"; }
              T_START=$SECONDS

              stage 1 "Verifying source cluster at $CUR"
              if [[ ! -f "$CUR/PG_VERSION" ]]; then
                echo "FATAL: $CUR/PG_VERSION not found."; exit 1
              fi
              V=$(cat "$CUR/PG_VERSION")
              case "$V" in
                12|14) ;;
                *) echo "FATAL: PG_VERSION is '$V'; only 12 and 14 can be upgraded by this Job."; exit 1 ;;
              esac
              if [[ -n "${EXPECTED_SOURCE_MAJOR:-}" && "$V" != "$EXPECTED_SOURCE_MAJOR" ]]; then
                echo "FATAL: PG_VERSION on disk is $V but the live cluster reported $EXPECTED_SOURCE_MAJOR."; exit 1
              fi
              echo "SOURCE_MAJOR=$V"
              OLD=$PGROOT/data-$V
              NEW=$PGROOT/data-18
              ARCHIVED=$PGROOT/data-$V.preupgrade
              PGBINOLD=/usr/lib/postgresql/$V/bin
              for d in "$OLD" "$NEW" "$ARCHIVED" "$LOGS"; do
                if [[ -e "$d" ]]; then
                  echo "FATAL: leftover $d from a prior run found."
                  ls -la "$PGROOT" || true
                  exit 1
                fi
              done
              if [[ -d "$PGROOT/data-12.preupgrade" ]]; then
                echo "WARN: $PGROOT/data-12.preupgrade is left over from an earlier 12 → 14 upgrade."
                echo "WARN: it is not needed by this upgrade; remove it after the upgrade to free disk space."
              fi

              stage 2 "Staging directories and configs"
              mv "$CUR" "$OLD"
              mkdir -p "$NEW" "$LOGS"
              chmod 0700 "$OLD" "$NEW"
              if [[ ! -f "$OLD/postgresql.conf" ]]; then
                echo "    injecting minimal postgresql.conf"
                printf '%s\n' \
                  '# Minimal postgresql.conf written by the pg_upgrade Job.' \
                  > "$OLD/postgresql.conf"
              fi
              if [[ ! -f "$OLD/pg_hba.conf" ]]; then
                echo "    injecting minimal pg_hba.conf"
                printf '%s\n' \
                  'local all all trust' \
                  'host  all all 127.0.0.1/32 trust' \
                  'host  all all ::1/128      trust' \
                  > "$OLD/pg_hba.conf"
              fi
              chown -R ${UPGRADE_UID}:${UPGRADE_GID} "$OLD" "$NEW" "$LOGS"

              stage 3 "initdb new PG 18 cluster"
              # PG 18 initdb enables data checksums by default; pg_upgrade
              # requires the new cluster to match the old one.
              CHECKSUM_VER=$("$PGBINOLD/pg_controldata" "$OLD" | awk -F: '/Data page checksum version/ {gsub(/ /, "", $2); print $2}')
              if [[ "$CHECKSUM_VER" == "0" ]]; then
                CHECKSUM_ARG=--no-data-checksums
              else
                CHECKSUM_ARG=--data-checksums
              fi
              echo "    encoding=$INITDB_ENCODING lc_collate=$INITDB_LC_COLLATE lc_ctype=$INITDB_LC_CTYPE checksums=$CHECKSUM_ARG"
              gosu postgres "$PGBINNEW/initdb" \
                -D "$NEW" \
                --encoding="$INITDB_ENCODING" \
                --lc-collate="$INITDB_LC_COLLATE" \
                --lc-ctype="$INITDB_LC_CTYPE" \
                "$CHECKSUM_ARG"

              stage 4 "Running pg_upgrade --link (jobs=4) from PG $V"
              cd "$LOGS"
              gosu postgres "$PGBINNEW/pg_upgrade" \
                --old-bindir="$PGBINOLD" \
                --new-bindir="$PGBINNEW" \
                --old-datadir="$OLD" \
                --new-datadir="$NEW" \
                --link \
                --jobs=4
              NEWVER=$(cat "$NEW/PG_VERSION")
              if [[ "$NEWVER" != "18" ]]; then
                echo "FATAL: new cluster PG_VERSION='$NEWVER', expected 18."; exit 1
              fi

              stage 5 "Starting a temporary PG 18 server (unix socket only)"
              gosu postgres "$PGBINNEW/pg_ctl" -D "$NEW" -w -t 600 -l "$LOGS/temp-server.log" \
                -o "-p 54329 -c listen_addresses='' -c unix_socket_directories=/tmp -c maintenance_work_mem=256MB" start
              export PGHOST=/tmp PGPORT=54329 PGUSER=postgres
              psql_q() { gosu postgres "$PGBINNEW/psql" -X -v ON_ERROR_STOP=1 "$@"; }
              DBS=$(psql_q -d postgres -Atc "SELECT datname FROM pg_database WHERE datallowconn AND datname <> 'template0' ORDER BY 1")

              stage 6 "Reindexing (mode=$REINDEX_MODE)"
              # The PG 18 image ships a newer glibc than the PG $V image, and
              # text sort order can change between glibc versions. Postgres
              # won't warn after pg_upgrade, so rebuild every index whose
              # ordering depends on a libc collation.
              T0=$SECONDS
              if [[ "$REINDEX_MODE" == "full" ]]; then
                gosu postgres "$PGBINNEW/reindexdb" --all --jobs 4
              else
                for db in $DBS; do
                  psql_q -d "$db" -At -c "
                    SELECT format('REINDEX INDEX %I.%I', n.nspname, c.relname)
                    FROM pg_index i
                    JOIN pg_class c ON c.oid = i.indexrelid
                    JOIN pg_namespace n ON n.oid = c.relnamespace
                    WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
                      AND n.nspname NOT LIKE 'pg_toast%'
                      AND c.relkind = 'i'  -- partitioned parents would rebuild every child again
                      AND i.indisvalid
                      AND EXISTS (
                        SELECT 1
                        FROM unnest(i.indcollation::oid[], i.indclass::oid[]) u(coll, opc)
                        JOIN pg_opclass o ON o.oid = u.opc
                        WHERE u.coll <> 0
                          AND o.opcname NOT LIKE '%pattern_ops'
                          AND coalesce((SELECT collname FROM pg_collation WHERE oid = u.coll), '') NOT IN ('C', 'POSIX'))
                  " > "$LOGS/reindex-$db.sql"
                  echo "    $db: $(wc -l < "$LOGS/reindex-$db.sql") collation-dependent indexes"
                  # reindexdb --jobs can't be combined with --index, so run
                  # one psql per index, 4 at a time.
                  if [[ -s "$LOGS/reindex-$db.sql" ]]; then
                    xargs -a "$LOGS/reindex-$db.sql" -d '\n' -P 4 -I{} \
                      gosu postgres "$PGBINNEW/psql" -X -v ON_ERROR_STOP=1 -d "$db" -q -c "{}"
                  fi
                done
              fi
              echo "REINDEX_SECONDS=$((SECONDS - T0)) mode=$REINDEX_MODE"

              stage 7 "Updating extensions"
              # pg_upgrade's update_extensions.sql misses pg_partman, so
              # update every extension that has a newer version available.
              for db in $DBS; do
                psql_q -d "$db" -At -c "
                  SELECT format('ALTER EXTENSION %I UPDATE', e.extname) || ' -- ' || e.extversion || ' -> ' || a.default_version
                  FROM pg_extension e
                  JOIN pg_available_extensions a ON a.name = e.extname
                  WHERE a.default_version IS DISTINCT FROM e.extversion
                " > "$LOGS/extensions-$db.sql"
                while IFS= read -r stmt; do
                  [[ -z "$stmt" ]] && continue
                  echo "    $db: $stmt"
                  psql_q -d "$db" -q -c "${stmt%% -- *}"
                done < "$LOGS/extensions-$db.sql"
                echo "    $db: $(psql_q -d "$db" -Atc "SELECT string_agg(extname || ' ' || extversion, ', ' ORDER BY extname) FROM pg_extension")"
              done
              gosu postgres "$PGBINNEW/pg_ctl" -D "$NEW" -w -t 600 stop

              stage 8 "Swapping data dirs into place"
              mv "$OLD" "$ARCHIVED"
              mv "$NEW" "$CUR"
              chown -R ${CHART_UID}:${CHART_GID} "$CUR"

              echo "==> Done in $((SECONDS - T_START))s. PG 18 cluster is at $CUR; PG $V data kept at $ARCHIVED."
              ls -la "$PGROOT"
BASH_BODY

  cat <<FOOTER
          resources:
            requests:
              cpu: 500m
              memory: 1Gi
            limits:
              cpu: "4"
              memory: 4Gi
          volumeMounts:
            - name: postgres-data
              mountPath: /bitnami/postgresql
      volumes:
        - name: postgres-data
          persistentVolumeClaim:
            claimName: $PVC_NAME
FOOTER
}

YAML=$(render_yaml)

# ============================================================================
# Show + confirm + apply
# ============================================================================
log ""
log "Rendered Job manifest:"
echo "" >&2
printf '%s\n' "$YAML" | sed 's/^/  /' >&2
echo "" >&2

if $DRY_RUN; then
  log "Dry-run mode — exiting without applying."
  exit 0
fi

RESUME_CMDS=""
for cj in $CRONJOBS_TO_SUSPEND; do
  RESUME_CMDS+="  kubectl -n $NAMESPACE patch cronjob $cj -p '{\"spec\":{\"suspend\":false}}'"$'\n'
done

# Exits before the Job's container ran: the data on the PVC is untouched.
die_before_job_started() {
  err "$1"
  err "The upgrade did not start, so the data on the PVC is untouched. After fixing the cause:"
  err "  kubectl -n $NAMESPACE delete job $JOB_NAME"
  err "then re-run this script."
  if [[ -n "$RESUME_CMDS" ]]; then
    err "To bring Server back instead, run helm upgrade and resume the CronJobs this script suspended:"
    printf '%s' "$RESUME_CMDS" >&2
  fi
  exit 1
}

log ""
log "Applying Job..."
printf '%s\n' "$YAML" | kubectl -n "$NAMESPACE" apply -f -

# Wait for the pod to start (or finish). Stop early if the image can't be
# pulled: postgres is already down, so a stuck pull should fail fast.
log "Waiting for the upgrade pod to start..."
POD_DEADLINE=$((SECONDS + 600))
PULL_ERROR_SINCE=""
while :; do
  POD_STATE=$(kubectl -n "$NAMESPACE" get pod -l "job-name=$JOB_NAME" \
    -o jsonpath='{.items[0].status.phase}/{.items[0].status.containerStatuses[0].state.waiting.reason}' \
    2>/dev/null || true)
  IFS='/' read -r POD_PHASE POD_WAIT_REASON <<<"$POD_STATE"
  case "$POD_PHASE" in
    Running|Succeeded|Failed) break ;;
  esac
  case "$POD_WAIT_REASON" in
    ErrImagePull|ImagePullBackOff|InvalidImageName)
      PULL_ERROR_SINCE="${PULL_ERROR_SINCE:-$SECONDS}"
      if (( SECONDS - PULL_ERROR_SINCE >= 120 )); then
        die_before_job_started "Cannot pull the upgrade image '$UPGRADE_JOB_IMAGE' ($POD_WAIT_REASON). Check the image name, registry access and --image-pull-secret."
      fi
      ;;
    *) PULL_ERROR_SINCE="" ;;
  esac
  if (( SECONDS >= POD_DEADLINE )); then
    die_before_job_started "The upgrade pod did not start within 10m (phase: ${POD_PHASE:-<none>}, reason: ${POD_WAIT_REASON:-<none>}). Check: kubectl -n $NAMESPACE describe pod -l job-name=$JOB_NAME"
  fi
  sleep 5
done

log "Streaming Job logs (the Job continues running even if you Ctrl-C the stream)..."
echo "" >&2
kubectl -n "$NAMESPACE" logs -f "job/$JOB_NAME" 2>&1 || true
echo "" >&2

# ============================================================================
# Verify success
# ============================================================================
log ""
log "Waiting for the Job controller to record the result (timeout $JOB_TIMEOUT)..."
case "$JOB_TIMEOUT" in
  *s) JOB_TIMEOUT_SECONDS=${JOB_TIMEOUT%s} ;;
  *m) JOB_TIMEOUT_SECONDS=$(( ${JOB_TIMEOUT%m} * 60 )) ;;
  *h) JOB_TIMEOUT_SECONDS=$(( ${JOB_TIMEOUT%h} * 3600 )) ;;
esac
JOB_DEADLINE=$((SECONDS + JOB_TIMEOUT_SECONDS))
SUCCEEDED=0
FAILED=""
while (( SECONDS < JOB_DEADLINE )); do
  JOB_STATUS=$(kubectl -n "$NAMESPACE" get job "$JOB_NAME" \
    -o jsonpath='{.status.succeeded}/{.status.failed}' 2>/dev/null || true)
  IFS='/' read -r JOB_SUCCEEDED JOB_FAILED <<<"$JOB_STATUS"
  if (( ${JOB_SUCCEEDED:-0} >= 1 )); then SUCCEEDED=1; break; fi
  if (( ${JOB_FAILED:-0} >= 1 )); then FAILED="$JOB_FAILED"; break; fi
  sleep 10
done

if [[ "$SUCCEEDED" == "1" ]]; then
  ok "Upgrade Job completed successfully."
  cat >&2 <<EOF

═══════════════════════════════════════════════════════════════════════════════
NEXT STEPS
═══════════════════════════════════════════════════════════════════════════════

1. UPDATE your helm values file. Ensure the following three fields under
   postgresql.image are set to:

      registry: $POSTGRES_IMAGE_REGISTRY
      repository: $POSTGRES_IMAGE_REPOSITORY
      tag: $PG18_TAG

  (Full image reference: $FULL_POSTGRES_IMAGE)

2. RUN helm upgrade with the updated values:

  helm upgrade circleci-server \\
    oci://cciserver.azurecr.io/circleci-server \\
    --version <server-version> \\
    -f <path-to-your-values-file>

  The StatefulSet will roll with the new image and start against the
  upgraded data directory at /bitnami/postgresql/data.

3. VALIDATE once the new pod is Ready, and rebuild planner statistics:

  PGP=\$(kubectl -n $NAMESPACE get secret $SECRET_NAME \\
    -o jsonpath='{.data.$SECRET_KEY}' | base64 -d)
  kubectl -n $NAMESPACE exec -it postgresql-0 -- \\
    env PGPASSWORD="\$PGP" psql -U postgres -c 'SELECT version();'
  kubectl -n $NAMESPACE exec -it postgresql-0 -- \\
    env PGPASSWORD="\$PGP" vacuumdb -U postgres --all --analyze-in-stages --missing-stats-only
  kubectl -n $NAMESPACE exec -it postgresql-0 -- \\
    env PGPASSWORD="\$PGP" vacuumdb -U postgres --all --analyze-only

4. SCALE application deployments back up (if helm upgrade didn't already):

  kubectl -n $NAMESPACE scale deploy -l layer=application --replicas=1
  for d in \$(kubectl -n $NAMESPACE get deploy -l layer=application -o name); do
    kubectl -n $NAMESPACE rollout status "\$d" --timeout=10m
  done
EOF
  # Steps 5 and 6 are conditional; number the rest so there are no gaps.
  STEP=5
  if [[ -n "$RESUME_CMDS" ]]; then
    cat >&2 <<EOF

$STEP. RESUME the CronJobs this script suspended:

$RESUME_CMDS
EOF
    STEP=$((STEP + 1))
  fi
  if $HAS_PARTMAN_CRONJOB; then
    cat >&2 <<EOF

$STEP. RUN pg_partman maintenance once now instead of waiting for the hourly
   schedule, and check that it completes:

  kubectl -n $NAMESPACE create job --from=cronjob/partman-maintenance partman-maintenance-post-upgrade
  kubectl -n $NAMESPACE wait --for=condition=Complete job/partman-maintenance-post-upgrade --timeout=1h
EOF
    STEP=$((STEP + 1))
  fi
  cat >&2 <<EOF

$STEP. AFTER ≥24h of healthy operation, remove the old data directory to free
   disk space, and delete your snapshot when you no longer need it:

  kubectl -n $NAMESPACE exec -it postgresql-0 -- \\
    rm -rf /bitnami/postgresql/data-<old version>.preupgrade

  Also remove /bitnami/postgresql/data-12.preupgrade if it is left over from
  an earlier 12 → 14 upgrade. The upgrade Job auto-deletes 24h after
  completion (ttlSecondsAfterFinished).
═══════════════════════════════════════════════════════════════════════════════
EOF
  exit 0
else
  if [[ -z "$FAILED" ]]; then
    err "Timed out after $JOB_TIMEOUT waiting for the Job. It may still be running; do not touch the PVC until it finishes:"
    err "  kubectl -n $NAMESPACE logs -f job/$JOB_NAME"
  else
    err "Upgrade Job failed."
  fi
  err "See logs above for diagnostics. Do not blindly retry — the Job refuses to"
  err "re-run while data-<old>, data-18 or upgrade-logs-18 exist on the PVC."
  err "See README.md → 'Re-running after a failed Job' for the cleanup procedure."
  if [[ -n "$RESUME_CMDS" ]]; then
    err "CronJobs suspended by this script stay suspended. Resume them once postgres is back:"
    printf '%s' "$RESUME_CMDS" >&2
  fi
  exit 1
fi
