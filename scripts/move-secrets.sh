#!/usr/bin/env bash
# Author: Sai Kolanupaka
# ══════════════════════════════════════════════════════════════════
#  Move the backend's secrets from plain Cloud Run env vars into
#  Secret Manager, keeping the same values (no rotation).
#
#  For each secret below:
#    1. copy the current value from the live service into Secret Manager
#       (piped, never printed or written to disk)
#    2. let the runtime service account read only that secret
#  Then one service update swaps the plain env var for a secret reference.
#  Cloud Run only moves traffic once the new revision starts, so a failed
#  start leaves the current revision serving.
#
#  Deploys (deploy.yml, cloudbuild.yaml) use --update-env-vars, which keeps
#  existing secret references, so this survives future deploys.
#
#  Usage:
#    scripts/move-secrets.sh plan     # show what would move (names only)
#    scripts/move-secrets.sh apply    # copy secrets and update the service
#    scripts/move-secrets.sh check    # fail if any listed secret is still plain text
# ══════════════════════════════════════════════════════════════════
set -euo pipefail

PROJECT="${PROJECT:-project-c736b433-1b47-40c0-a2c}"
REGION="${REGION:-us-west1}"
SERVICE="${SERVICE:-petclub-backend}"
RUNTIME_SA="1084002294076-compute@developer.gserviceaccount.com"

# ENV_VAR=secret-name
SECRETS=(
  JWT_SECRET=petclub-jwt-secret
  SUPABASE_SERVICE_KEY=petclub-supabase-service-key
  SUPABASE_DB_PASSWORD=petclub-db-password
  RESEND_API_KEY=petclub-resend-api-key
  ZOHO_SMTP_PASS=petclub-zoho-smtp-pass
  MAPPLS_STATIC_KEY=petclub-mappls-static-key
  ADMIN_SECRET=petclub-admin-secret
  HEALTH_SECRET=petclub-health-secret
)

g() { gcloud --project "$PROJECT" --quiet "$@"; }

service_json() { g run services describe "$SERVICE" --region "$REGION" --format=json; }

# Prints "plain", "secret" or "missing" for an env var on the live service.
env_kind() {
  python3 -c '
import json,sys
env=json.load(sys.stdin)["spec"]["template"]["spec"]["containers"][0].get("env",[])
e=next((x for x in env if x["name"]==sys.argv[1]),None)
print("missing" if e is None else ("secret" if "valueFrom" in e else ("plain" if e.get("value") else "empty")))
' "$1"
}

plain_value() {
  python3 -c '
import json,sys
env=json.load(sys.stdin)["spec"]["template"]["spec"]["containers"][0]["env"]
sys.stdout.write(next(x["value"] for x in env if x["name"]==sys.argv[1]))
' "$1"
}

plan() {
  local js; js=$(service_json)
  for pair in "${SECRETS[@]}"; do
    local var=${pair%%=*} sec=${pair#*=}
    echo "$var -> $sec : $(echo "$js" | env_kind "$var")"
  done
}

apply() {
  local js; js=$(service_json)
  local refs=() removes=()
  for pair in "${SECRETS[@]}"; do
    local var=${pair%%=*} sec=${pair#*=}
    local kind; kind=$(echo "$js" | env_kind "$var")
    case "$kind" in
      secret)  echo "skip $var (already a secret reference)"; continue ;;
      missing|empty) echo "skip $var ($kind on the service)"; continue ;;
    esac
    if ! g secrets describe "$sec" >/dev/null 2>&1; then
      echo "$js" | plain_value "$var" \
        | g secrets create "$sec" --replication-policy=user-managed --locations="$REGION" --data-file=- >/dev/null
      echo "created $sec"
    else
      # Exists already (e.g. petclub-db-password from the backup setup): must hold the same value.
      if [ "$(echo "$js" | plain_value "$var" | sha256sum)" != "$(g secrets versions access latest --secret "$sec" | sha256sum)" ]; then
        echo "ERROR: $sec exists with a different value than $var; not touching it"; exit 1
      fi
      echo "reuse $sec (same value)"
    fi
    g secrets add-iam-policy-binding "$sec" --member "serviceAccount:$RUNTIME_SA" \
      --role roles/secretmanager.secretAccessor >/dev/null
    refs+=("${var}=${sec}:latest"); removes+=("$var")
  done
  if [ ${#refs[@]} -eq 0 ]; then echo "nothing to move"; return; fi
  local IFS=,
  echo "updating $SERVICE: ${removes[*]}"
  g run services update "$SERVICE" --region "$REGION" \
    --remove-env-vars "${removes[*]}" --update-secrets "${refs[*]}"
}

check() {
  local js bad=0; js=$(service_json)
  for pair in "${SECRETS[@]}"; do
    local var=${pair%%=*}
    if [ "$(echo "$js" | env_kind "$var")" = plain ]; then echo "still plain text: $var"; bad=1; fi
  done
  [ $bad -eq 0 ] && echo "ok: no listed secret is plain text on $SERVICE"
  return $bad
}

case "${1:-}" in
  plan) plan ;;
  apply) apply ;;
  check) check ;;
  *) echo "usage: $0 plan|apply|check"; exit 2 ;;
esac
