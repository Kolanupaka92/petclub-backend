# Pre-CLI schema history

These files in `supabase/legacy/` were applied by hand in the Supabase SQL editor before
CLI migrations were adopted. They are already live in prod. Kept for reference;
all new changes go in `supabase/migrations/`. Listed in rough dependency order (originally named `supabase-*.sql` at the repo root):

1. `supabase/legacy/schema.sql` — base schema (read by scripts/setup-db.js and scripts/try-connect.js)
- `supabase/legacy/add-pet-size.sql`
- `supabase/legacy/booking-transaction.sql`
- `supabase/legacy/clickwrap.sql`
- `supabase/legacy/cron-rpc.sql`
- `supabase/legacy/fix-partner-revenue-report.sql`
- `supabase/legacy/grant.sql`
- `supabase/legacy/indexes.sql`
- `supabase/legacy/loyalty-hardening.sql`
- `supabase/legacy/loyalty.sql`
- `supabase/legacy/redeem-loyalty-coupon.sql`
- `supabase/legacy/refresh-professional-rating.sql`
- `supabase/legacy/booking-assignment.sql`
- `supabase/legacy/monetary-types.sql`
- `supabase/legacy/notifications.sql`
- `supabase/legacy/partner-referral.sql`
- `supabase/legacy/refresh-tokens-fk-fix.sql`
- `supabase/legacy/reschedule.sql`
- `supabase/legacy/rls.sql`
- `supabase/legacy/security-hardening.sql`
- `supabase/legacy/subscriptions.sql`
