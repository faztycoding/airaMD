-- ============================================================
-- verify_030.sql — read-only audit for 030_membership_hardening
--
-- Paste into the Supabase SQL Editor. Makes NO changes: every statement
-- is a SELECT or a DO block that only raises messages.
--
-- Run it BEFORE the migration to see the holes, and AFTER to confirm
-- they are closed.
-- ============================================================

-- ─── 1. Policies that must NOT exist ─────────────────────────
SELECT
  'MUST BE GONE'                              AS check,
  tablename,
  policyname,
  cmd,
  COALESCE(qual, with_check)                  AS predicate
FROM pg_policies
WHERE (tablename = 'staff'   AND policyname = 'Allow self staff creation')
   OR (tablename = 'clinics' AND policyname = 'Allow new clinic creation');
-- Expected AFTER migration: 0 rows.

-- ─── 2. Current staff policies ───────────────────────────────
SELECT tablename, policyname, cmd, qual, with_check
FROM pg_policies
WHERE tablename = 'staff'
ORDER BY cmd, policyname;
-- Expected AFTER migration:
--   SELECT  Staff read own clinic
--   INSERT  Staff write owner only
--   UPDATE  Staff update owner          (OWNER manages members)
--   UPDATE  Staff update own profile    (self edits; columns frozen by trigger)
--   DELETE  Staff delete owner only

-- ─── 3. Who can read money ───────────────────────────────────
SELECT tablename, policyname, cmd, qual
FROM pg_policies
WHERE tablename = 'financial_records' AND cmd = 'SELECT';
-- Expected AFTER migration: predicate mentions OWNER + DOCTOR only.

-- ─── 4. Guard objects present ────────────────────────────────
SELECT
  t.tgname                                    AS trigger_name,
  c.relname                                   AS table_name,
  NOT t.tgisinternal                          AS is_user_trigger
FROM pg_trigger t
JOIN pg_class c ON c.oid = t.tgrelid
WHERE t.tgname IN ('staff_guard_privileged_columns_trg',
                   'staff_guard_last_owner_delete_trg');
-- Expected AFTER migration: 2 rows.

SELECT p.proname, p.prosecdef AS is_security_definer
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname IN ('claim_staff_invitation',
                    'staff_guard_privileged_columns',
                    'staff_guard_last_owner_delete',
                    'bootstrap_owner_signup',
                    'get_my_role',
                    'get_my_clinic_ids')
ORDER BY p.proname;
-- All must show is_security_definer = true.

-- ─── 5. Membership integrity ─────────────────────────────────
SELECT user_id, clinic_id, count(*) AS rows
FROM staff
WHERE user_id IS NOT NULL
GROUP BY user_id, clinic_id
HAVING count(*) > 1;
-- Expected: 0 rows. Any row here makes get_my_role() non-deterministic
-- (it uses LIMIT 1 with no ORDER BY) and blocks uniq_staff_user_clinic.

SELECT
  c.id                                        AS clinic_id,
  c.name,
  count(*) FILTER (WHERE s.role = 'OWNER' AND s.is_active) AS active_owners,
  count(*) FILTER (WHERE s.user_id IS NULL AND s.invited_email IS NOT NULL)
                                              AS pending_invitations,
  count(*) FILTER (WHERE s.user_id IS NULL AND s.invited_email IS NULL)
                                              AS orphan_rows_cannot_login
FROM clinics c
LEFT JOIN staff s ON s.clinic_id = c.id
GROUP BY c.id, c.name
ORDER BY c.name;
-- active_owners must be >= 1 for every clinic.
-- orphan_rows_cannot_login = staff added before 030 with no way to log in;
-- give each of them an invited_email so they can claim an account.

-- ─── 6. Summary verdict ──────────────────────────────────────
DO $$
DECLARE
  v_bad_policies INT;
  v_triggers     INT;
  v_claim_fn     INT;
  v_fin_open     BOOLEAN;
BEGIN
  SELECT count(*) INTO v_bad_policies
    FROM pg_policies
   WHERE (tablename = 'staff'   AND policyname = 'Allow self staff creation')
      OR (tablename = 'clinics' AND policyname = 'Allow new clinic creation');

  SELECT count(*) INTO v_triggers
    FROM pg_trigger
   WHERE tgname IN ('staff_guard_privileged_columns_trg',
                    'staff_guard_last_owner_delete_trg');

  SELECT count(*) INTO v_claim_fn
    FROM pg_proc WHERE proname = 'claim_staff_invitation';

  SELECT bool_or(qual NOT LIKE '%OWNER%') INTO v_fin_open
    FROM pg_policies
   WHERE tablename = 'financial_records' AND cmd = 'SELECT';

  RAISE NOTICE '--------------------------------------------';
  RAISE NOTICE 'self-signup policies still present : %  (want 0)', v_bad_policies;
  RAISE NOTICE 'guard triggers installed           : %  (want 2)', v_triggers;
  RAISE NOTICE 'claim_staff_invitation() present   : %  (want 1)', v_claim_fn;
  RAISE NOTICE 'financial SELECT open to all roles : %  (want false)', COALESCE(v_fin_open, false);
  RAISE NOTICE '--------------------------------------------';

  IF v_bad_policies = 0 AND v_triggers = 2 AND v_claim_fn = 1
     AND COALESCE(v_fin_open, false) = false THEN
    RAISE NOTICE 'RESULT: 030 is fully applied.';
  ELSE
    RAISE NOTICE 'RESULT: 030 NOT fully applied — run 030_membership_hardening.sql.';
  END IF;
END $$;
