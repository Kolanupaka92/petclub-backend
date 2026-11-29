#!/usr/bin/env bash
# Author: Sai Kolanupaka
# ══════════════════════════════════════════════════════════════════
#  Daily database backups
#
#  The Supabase free plan has no backups. This sets up our own:
#    Cloud Scheduler (daily 03:30 UTC)
#      → Cloud Run job "petclub-db-backup" (postgres:17-alpine)
#      → pg_dump of the production database (custom format)
#      → checked with pg_restore --list, then uploaded to a private bucket
#
#  Bucket: no public access, uniform IAM, objects deleted after 30 days.
#  The job's service account can create and read objects but not delete or
#  overwrite them, so a leaked job credential cannot wipe the backups.
#  The DB password lives in Secret Manager (petclub-db-password).
#
#  Usage:
#    scripts/setup-backups.sh setup   # create or update everything (idempotent)
#    scripts/setup-backups.sh run     # take a backup now and wait for it
#    scripts/setup-backups.sh check   # fail if the newest backup is older than 26h
#    scripts/setup-backups.sh list    # list backups
#    scripts/setup-backups.sh verify  # restore the newest backup into a throwaway DB, print row counts
#
#  Restore: see docs/BACKUPS.md
# ══════════════════════════════════════════════════════════════════
set -euo pipefail

PROJECT="${PROJECT:-project-c736b433-1b47-40c0-a2c}"
REGION="${REGION:-us-west1}"
BUCKET="${BUCKET:-petclub-db-backups-${PROJECT}}"
JOB="petclub-db-backup"
SA_NAME="petclub-backup"
SA="${SA_NAME}@${PROJECT}.iam.gserviceaccount.com"
SCHED_SA="petclub-scheduler@${PROJECT}.iam.gserviceaccount.com"
MONITOR_SA="1084002294076-compute@developer.gserviceaccount.com"   # Cloud Run Monitor workflow
SECRET="petclub-db-password"
SUPABASE_REF="zjrgbsrsthtmxkislgcm"
# Supavisor session pooler: IPv4, supports pg_dump. Direct db.<ref> host is IPv6-only.
DB_HOST="${DB_HOST:-aws-1-us-west-2.pooler.supabase.com}"
DB_USER="postgres.${SUPABASE_REF}"
RETENTION_DAYS=30
MAX_AGE_HOURS=26

# Runs inside the job container (postgres:17-alpine, no gcloud).
# curl is added at start: busybox wget cuts binary uploads at the first zero byte.
read -r -d '' JOB_SCRIPT <<'EOS' || true
set -eu
TS=$(date -u +%Y-%m-%dT%H%M%SZ)
F=/tmp/petclub-$TS.dump
export PGPASSWORD="$DB_PASSWORD" PGSSLMODE=require
pg_dump -h "$DB_HOST" -p 5432 -U "$DB_USER" -d postgres -Fc --no-owner --no-privileges --schema=public --schema=storage --schema=auth -f "$F"
pg_restore --list "$F" > /tmp/toc
TABLES=$(grep -c "TABLE DATA public" /tmp/toc || true)
if [ "$TABLES" -lt 20 ]; then echo "backup check failed: only $TABLES public tables"; exit 1; fi
SIZE=$(wc -c < "$F")
apk add --no-cache -q curl
TOKEN=$(curl -sf -H "Metadata-Flavor: Google" http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token | sed -E 's/.*"access_token":"([^"]+)".*/\1/')
RESP=$(curl -sf -X POST -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/octet-stream" --data-binary "@$F" "https://storage.googleapis.com/upload/storage/v1/b/$BUCKET/o?uploadType=media&name=daily/petclub-$TS.dump")
UP=$(echo "$RESP" | sed -nE 's/.*"size": *"([0-9]+)".*/\1/p')
if [ "$UP" != "$SIZE" ]; then echo "upload size mismatch: local=$SIZE uploaded=$UP"; exit 1; fi
echo "backup ok: daily/petclub-$TS.dump bytes=$SIZE public_tables=$TABLES"
EOS

read -r -d '' VERIFY_SCRIPT <<'EOS' || true
set -eu
apk add --no-cache -q curl
mkdir -p /tmp/pg && chown postgres /tmp/pg
su postgres -s /bin/sh -c "initdb -D /tmp/pg -A trust -U postgres" >/dev/null
su postgres -s /bin/sh -c "pg_ctl -D /tmp/pg -o '-k /tmp -c listen_addresses=' -l /tmp/pg.log -w start" >/dev/null
TOKEN=$(curl -sf -H "Metadata-Flavor: Google" http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token | sed -E 's/.*"access_token":"([^"]+)".*/\1/')
NAME=$(curl -sf -H "Authorization: Bearer $TOKEN" "https://storage.googleapis.com/storage/v1/b/$BUCKET/o?prefix=daily/" | sed -nE 's/.*"name": *"([^"]+)".*/\1/p' | sort | tail -1)
ENC=$(echo "$NAME" | sed 's#/#%2F#g')
curl -sf -H "Authorization: Bearer $TOKEN" -o /tmp/b.dump "https://storage.googleapis.com/storage/v1/b/$BUCKET/o/$ENC?alt=media"
echo "restoring $NAME ($(wc -c < /tmp/b.dump) bytes) into a throwaway database"
P="psql -h /tmp -U postgres -d postgres -q -v ON_ERROR_STOP=0"
$P -c "create role anon nologin; create role authenticated nologin; create role service_role nologin; create role authenticator nologin; create role supabase_auth_admin nologin; create role supabase_storage_admin nologin; create role supabase_admin nologin; create schema extensions; create extension pg_trgm schema public; create extension pgcrypto schema extensions; create extension \"uuid-ossp\" schema extensions;" >/dev/null 2>&1 || true
pg_restore -h /tmp -U postgres -d postgres --no-owner --no-privileges /tmp/b.dump 2>/tmp/err || true
# "schema public already exists" is expected (initdb creates it); anything else is a real problem.
grep 'error:' /tmp/err | grep -v 'schema "public" already exists' > /tmp/realerr || true
echo "restore errors: $(wc -l < /tmp/realerr)"
head -5 /tmp/realerr
$P -At -c "select 'rows ' || table_name || '=' || (xpath('/row/c/text()', query_to_xml(format('select count(*) c from public.%I', table_name), false, true, '')))[1]::text from information_schema.tables where table_schema='public' and table_type='BASE TABLE' order by 1"
EOS

g() { gcloud --project "$PROJECT" --quiet "$@"; }

setup() {
  echo "== service account"
  g iam service-accounts describe "$SA" >/dev/null 2>&1 \
    || g iam service-accounts create "$SA_NAME" --display-name "PETclub DB backup job"

  echo "== secret (copied from the backend's SUPABASE_DB_PASSWORD; never printed)"
  if ! g secrets describe "$SECRET" >/dev/null 2>&1; then
    g run services describe petclub-backend --region "$REGION" --format=json \
      | python3 -c 'import json,sys; e=json.load(sys.stdin)["spec"]["template"]["spec"]["containers"][0]["env"]; sys.stdout.write(next(x["value"] for x in e if x["name"]=="SUPABASE_DB_PASSWORD"))' \
      | g secrets create "$SECRET" --replication-policy=user-managed --locations="$REGION" --data-file=-
  fi
  g secrets add-iam-policy-binding "$SECRET" --member "serviceAccount:$SA" --role roles/secretmanager.secretAccessor >/dev/null

  echo "== bucket gs://$BUCKET"
  if ! g storage buckets describe "gs://$BUCKET" >/dev/null 2>&1; then
    g storage buckets create "gs://$BUCKET" --location "$REGION" \
      --uniform-bucket-level-access --public-access-prevention
  fi
  local lc; lc=$(mktemp)
  echo "{\"rule\":[{\"action\":{\"type\":\"Delete\"},\"condition\":{\"age\":$RETENTION_DAYS}}]}" > "$lc"
  g storage buckets update "gs://$BUCKET" --lifecycle-file="$lc" >/dev/null; rm -f "$lc"
  g storage buckets add-iam-policy-binding "gs://$BUCKET" --member "serviceAccount:$SA" --role roles/storage.objectCreator >/dev/null
  g storage buckets add-iam-policy-binding "gs://$BUCKET" --member "serviceAccount:$SA" --role roles/storage.objectViewer >/dev/null
  g storage buckets add-iam-policy-binding "gs://$BUCKET" --member "serviceAccount:$MONITOR_SA" --role roles/storage.objectViewer >/dev/null

  echo "== cloud run job $JOB"
  local verb=create
  g run jobs describe "$JOB" --region "$REGION" >/dev/null 2>&1 && verb=update
  g run jobs "$verb" "$JOB" --region "$REGION" \
    --image postgres:17-alpine \
    --service-account "$SA" \
    --set-secrets "DB_PASSWORD=${SECRET}:latest" \
    --set-env-vars "DB_HOST=${DB_HOST},DB_USER=${DB_USER},BUCKET=${BUCKET}" \
    --command sh --args="^@@^-c@@${JOB_SCRIPT}" \
    --cpu 1 --memory 1Gi --task-timeout 15m --max-retries 1

  echo "== restore-test job ${JOB}-verify"
  verb=create
  g run jobs describe "${JOB}-verify" --region "$REGION" >/dev/null 2>&1 && verb=update
  g run jobs "$verb" "${JOB}-verify" --region "$REGION" \
    --image postgres:17-alpine \
    --service-account "$SA" \
    --set-env-vars "BUCKET=${BUCKET}" \
    --command sh --args="^@@^-c@@${VERIFY_SCRIPT}" \
    --cpu 1 --memory 2Gi --task-timeout 20m --max-retries 0

  echo "== scheduler (daily 03:30 UTC)"
  g run jobs add-iam-policy-binding "$JOB" --region "$REGION" \
    --member "serviceAccount:$SCHED_SA" --role roles/run.invoker >/dev/null
  local uri="https://run.googleapis.com/v2/projects/${PROJECT}/locations/${REGION}/jobs/${JOB}:run"
  local sverb=create
  g scheduler jobs describe petclub-db-backup --location "$REGION" >/dev/null 2>&1 && sverb=update
  g scheduler jobs "$sverb" http petclub-db-backup --location "$REGION" \
    --schedule "30 3 * * *" --time-zone "Etc/UTC" \
    --uri "$uri" --http-method POST \
    --oauth-service-account-email "$SCHED_SA" \
    --attempt-deadline 60s
  echo "done"
}

verify() {
  g run jobs execute "${JOB}-verify" --region "$REGION" --wait
  echo "--- verify job output"
  g logging read "resource.type=\"cloud_run_job\" AND resource.labels.job_name=\"${JOB}-verify\"" \
    --freshness=30m --limit 80 --order=asc --format="value(textPayload)" | grep -v '^$' | tail -60
}

run_now() { g run jobs execute "$JOB" --region "$REGION" --wait; }

list() { g storage ls -l "gs://$BUCKET/daily/" | sort -k2; }

check() {
  local newest
  newest=$(g storage ls -l "gs://$BUCKET/daily/" | awk 'NF==3{print $2}' | sort | tail -1)
  if [ -z "$newest" ]; then echo "no backups found"; return 1; fi
  local age=$(( ( $(date -u +%s) - $(python3 -c "import datetime,sys;print(int(datetime.datetime.fromisoformat(sys.argv[1].replace('Z','+00:00')).timestamp()))" "$newest") ) / 3600 ))
  echo "newest backup: $newest (${age}h old)"
  [ "$age" -lt "$MAX_AGE_HOURS" ] || { echo "backup is older than ${MAX_AGE_HOURS}h"; return 1; }
}

case "${1:-}" in
  setup) setup ;;
  run)   run_now ;;
  list)  list ;;
  check) check ;;
  verify) verify ;;
  *) echo "usage: $0 setup|run|list|check|verify"; exit 2 ;;
esac
