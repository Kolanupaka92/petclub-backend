# Database backups

Author: Sai Kolanupaka

The Supabase free plan keeps no backups, so we take our own.

| What | Where |
|---|---|
| Schedule | Cloud Scheduler `petclub-db-backup`, daily 03:30 UTC |
| Job | Cloud Run job `petclub-db-backup` (us-west1, `postgres:17-alpine`) |
| Contents | `pg_dump -Fc` of schemas `public`, `storage`, `auth` |
| Stored in | `gs://petclub-db-backups-project-c736b433-1b47-40c0-a2c/daily/` (private, us-west1) |
| Kept for | 30 days, then deleted automatically |
| Alert | Cloud Run Monitor workflow (every 6h) opens a GitHub issue if the newest backup is older than 26h |

Everything is created by `scripts/setup-backups.sh setup` (safe to re-run).

## Safety

- The bucket has public access prevention and uniform IAM.
- The job runs as `petclub-backup@…`, which can create and read backups but
  **cannot delete or overwrite** them.
- The DB password is in Secret Manager (`petclub-db-password`), not in the job.
- Each run checks the dump with `pg_restore --list` and that the uploaded size
  matches before reporting success.

## Not covered

Files in Supabase Storage (ID documents, pet health uploads). The dump holds
their metadata (`storage.objects`), not the files themselves.

## Everyday commands

```bash
scripts/setup-backups.sh run      # take a backup now
scripts/setup-backups.sh list     # list backups
scripts/setup-backups.sh check    # is the newest one under 26h old?
scripts/setup-backups.sh verify   # restore the newest into a throwaway DB, print row counts
```

Run `verify` monthly. It never touches production.

## Restoring to production

Only after deciding production data is lost or corrupted. A restore replaces
what is there now: anything written after the backup is lost.

1. Pick the backup:

   ```bash
   scripts/setup-backups.sh list
   gcloud storage cp gs://petclub-db-backups-project-c736b433-1b47-40c0-a2c/daily/<file>.dump .
   ```

2. Pause writes: scale the API to zero so nothing writes mid-restore.

   ```bash
   gcloud run services update petclub-backend --region us-west1 --max-instances 0
   ```

3. Restore the app tables (needs Postgres 17 client tools and the DB password
   from Supabase → Project Settings → Database). Use the session pooler:

   ```bash
   PGSSLMODE=require pg_restore --clean --if-exists --no-owner --no-privileges \
     -h aws-1-us-west-2.pooler.supabase.com -p 5432 \
     -U postgres.zjrgbsrsthtmxkislgcm -d postgres \
     --schema=public <file>.dump
   ```

   To restore a single table instead, add `--table=<name>`.

4. Re-apply grants if needed (the dump skips them) and check
   `/api/health`, then restore traffic:

   ```bash
   gcloud run services update petclub-backend --region us-west1 --max-instances 10
   ```

   Check the current max-instances before step 2 so you can put the same value back.
