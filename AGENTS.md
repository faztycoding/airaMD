# airaMD — project notes

Flutter/Supabase clinic-management app. Supabase project ref:
`pzqjqqaekxmfdlrxbgmk` (`ap-northeast-1`).

## Applying a new SQL migration / deploying an Edge Function

DDL and Edge Function deploys go through the Supabase **Management API**,
not the anon/service_role key (those are PostgREST-only). This needs a
**Personal Access Token** (`sbp_...`).

1. Get a token: https://supabase.com/dashboard/account/tokens (they expire
   after ~30 days — generate a new one and revoke the old one when it stops
   working).
2. Put it in `airamd_app/.env.tools` (already `.gitignore`d, never commit
   it):
   ```
   SUPABASE_ACCESS_TOKEN=sbp_...
   ```
3. Run the scripts with that token loaded:
   ```bash
   cd /Users/faztycoding/Documents/GitHub/airaMD
   set -a && source airamd_app/.env.tools && set +a

   # Migrations — add new files to DEFAULT_FILES in the script first.
   python3 scripts/apply_migrations.py --dry-run
   python3 scripts/apply_migrations.py

   # Edge Functions
   python3 scripts/deploy_functions.py --dry-run
   python3 scripts/deploy_functions.py --only <function-name>
   ```

Both scripts are idempotent — safe to re-run.

## Security notes

- `SUPABASE_ACCESS_TOKEN`, the `service_role` key, and any App Store Connect
  `.p8` key are full-trust credentials. Never commit them, never put them in
  `.md` files, never log them. They live only in `.env.*` files (git-ignored)
  or the user's local keychain/CLI config.
- The anon key is safe to embed in the app; nothing else is.
- Public sign-up is disabled on this project. The only way to create a staff
  login is the `invite-staff` Edge Function (owner-driven, from the app's
  Staff Management screen).
- Deleting a staff row is only allowed via the `delete-staff` Edge Function
  when the staff member has zero clinical/financial history (enforced by
  `staff_history_count()`, migration 036). Anyone with history must be
  deactivated (`is_active = false`) instead — never hard-deleted — so
  existing records keep their "who did this" attribution.

## iOS build / TestFlight

Production build:
```bash
cd airamd_app
./scripts/build_prod.sh ipa
```
Requires `.env.prod` (`SUPABASE_URL`, `SUPABASE_ANON_KEY`) and a valid Apple
Distribution signing identity + provisioning profile already installed
locally (see git history of this file / `ios/Runner.xcodeproj` for the
current profile name `airaMD AppStore`).

`pod` (CocoaPods) may not be on `PATH` by default — it's a user gem install
at `~/.gem/ruby/2.6.0/bin`. Add that to `PATH` if `flutter build ios`
reports CocoaPods as not installed even though `gem list cocoapods` shows
it present.
