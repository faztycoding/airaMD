-- ============================================================
-- 034_drop_foreign_app_objects.sql
--
-- Removes objects belonging to a DIFFERENT application (a language /
-- exam app) that were created in this project by running its SQL in the
-- wrong SQL Editor tab.
--
-- EVIDENCE THEY ARE NOT airaMD'S:
--   * profiles(student_code, current_streak, role='student')
--   * active_sessions(max_devices)  — device-limit feature
--   * categories, exam_publications, exam_schedule_history
--   * `grep -r` over airamd_app/ returns zero references to any of them
--   * every one of them is empty except profiles, whose only 2 rows are
--     airaMD's own auth users, auto-inserted by the trigger below
--
-- WHY THIS MATTERS TO airaMD (not just tidiness):
--
--   `on_auth_user_created` on auth.users runs handle_new_user(), which
--   INSERTs into public.profiles on EVERY signup. So airaMD's signup path
--   currently depends on a foreign app's table. If that table is dropped,
--   altered, or gains a constraint, **every airaMD signup starts failing**
--   with a 500 from GoTrue — including the staff-invitation flow added in
--   migration 030.
--
--   That is why the trigger and function are dropped FIRST. Dropping the
--   tables while the trigger still exists is exactly the outage this
--   migration is written to avoid.
--
-- REVERSIBILITY:
--   Full DDL, data, policies, indexes, constraints, function bodies and
--   the trigger definition were exported before running this, to
--   supabase/backups/foreign_tables_backup.json
--
-- Idempotent: safe to re-run.
-- ============================================================

-- ─────────────────────────────────────────────────────────────
-- 1. Detach the auth hook FIRST, so signups stop writing to a
--    table that is about to disappear.
-- ─────────────────────────────────────────────────────────────

DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
DROP FUNCTION IF EXISTS public.handle_new_user() CASCADE;

-- Only ever read/wrote active_sessions.
DROP FUNCTION IF EXISTS public.cleanup_stale_sessions() CASCADE;

-- ─────────────────────────────────────────────────────────────
-- 2. Tables, in FK dependency order (children first).
--
--    exam_schedule_history -> exam_publications -> profiles
--    active_sessions -> auth.users
--    categories      -> auth.users
--    profiles        -> auth.users
-- ─────────────────────────────────────────────────────────────

DROP TABLE IF EXISTS public.exam_schedule_history CASCADE;
DROP TABLE IF EXISTS public.exam_publications    CASCADE;
DROP TABLE IF EXISTS public.active_sessions      CASCADE;
DROP TABLE IF EXISTS public.categories           CASCADE;
DROP TABLE IF EXISTS public.profiles             CASCADE;

-- ─────────────────────────────────────────────────────────────
-- 3. Post-conditions
-- ─────────────────────────────────────────────────────────────

DO $$
DECLARE
  v_tables  INT;
  v_trigger INT;
  v_funcs   INT;
BEGIN
  SELECT count(*) INTO v_tables
    FROM pg_class
   WHERE relnamespace = 'public'::regnamespace
     AND relkind = 'r'
     AND relname IN ('profiles','active_sessions','categories',
                     'exam_publications','exam_schedule_history');
  IF v_tables > 0 THEN
    RAISE EXCEPTION 'post-check failed: % foreign table(s) remain', v_tables;
  END IF;

  SELECT count(*) INTO v_trigger
    FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
   WHERE c.relname = 'users' AND t.tgname = 'on_auth_user_created';
  IF v_trigger > 0 THEN
    RAISE EXCEPTION 'post-check failed: on_auth_user_created still attached to auth.users';
  END IF;

  SELECT count(*) INTO v_funcs
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
   WHERE n.nspname = 'public'
     AND p.proname IN ('handle_new_user', 'cleanup_stale_sessions');
  IF v_funcs > 0 THEN
    RAISE EXCEPTION 'post-check failed: % foreign function(s) remain', v_funcs;
  END IF;

  -- airaMD's own surface must be untouched.
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'bootstrap_owner_signup')
     OR NOT EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'claim_staff_invitation')
     OR NOT EXISTS (SELECT 1 FROM pg_class
                     WHERE relname = 'staff' AND relnamespace = 'public'::regnamespace)
  THEN
    RAISE EXCEPTION 'post-check failed: airaMD objects were affected — investigate immediately';
  END IF;

  RAISE NOTICE '034_drop_foreign_app_objects applied successfully.';
END $$;
