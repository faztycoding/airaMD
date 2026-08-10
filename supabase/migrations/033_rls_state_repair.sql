-- ============================================================
-- 033_rls_state_repair.sql
--
-- Repairs the LIVE policy state, which does not match what the migration
-- history implies. Written from an audit of the running database, not from
-- reading the earlier migration files.
--
-- WHAT WAS FOUND (project pzqjqqaekxmfdlrxbgmk, PG 17.6):
--
--   `staff`, `financial_records` and `treatment_records` each had exactly
--   ONE policy — the permissive `FOR ALL USING (clinic_id IN
--   (SELECT get_my_clinic_ids()))` created by migration 004. The role-split
--   policies that migration 005 was supposed to install are absent.
--
--   Seven more tables carried BOTH the 004 `FOR ALL` policy and the
--   role-locked policies from 011. Postgres ORs permissive policies
--   together, so the `FOR ALL` policy silently defeated every role gate
--   sitting next to it.
--
--   Most likely cause: 004_drop_dev_rls.sql was re-run after 005/011. Its
--   "recreate with WITH CHECK" section re-creates all the FOR ALL policies.
--
-- IMPACT — verified by live probe with a throwaway RECEPTIONIST account
-- using nothing but the public anon key:
--
--   PATCH /staff {"role":"OWNER"} on own row  -> HTTP 200, escalated
--   POST  /staff second OWNER row for self    -> HTTP 201, inserted
--   PATCH own base_salary = 999999            -> HTTP 200, changed
--   GET   /financial_records                  -> rows readable
--
--   A receptionist could also INSERT/UPDATE treatment_records, face
--   diagrams, notepads, patient photos and stock movements.
--
-- WHAT THIS MIGRATION DOES
--   1. Drops the leftover `FOR ALL` policies that defeat role gates.
--   2. Installs the SELECT/INSERT/DELETE policies that 030 assumes already
--      exist for staff, plus the full set for financial_records and
--      treatment_records. Without this, dropping the FOR ALL policy would
--      leave those tables with NO read policy and break the whole app.
--   3. Revokes TRUNCATE from `authenticated` on the audit-critical tables.
--      Supabase grants ALL by default; TRUNCATE bypasses RLS entirely, so
--      it must not sit on the tamper-evident audit log.
--
-- DELIBERATELY LEFT PERMISSIVE (front-desk workflow, matches 011's intent):
--   appointments, message_logs, staff_schedules, audit_logs(SELECT only —
--   INSERT/UPDATE/DELETE are already revoked at the grant level by 010).
--
-- Run AFTER 030. Idempotent.
-- ============================================================

-- ─────────────────────────────────────────────────────────────
-- 1. staff — role-split (030 adds the two UPDATE policies)
-- ─────────────────────────────────────────────────────────────

DROP POLICY IF EXISTS "Staff access own clinic" ON staff;

DROP POLICY IF EXISTS "Staff read own clinic" ON staff;
CREATE POLICY "Staff read own clinic" ON staff
  FOR SELECT USING (clinic_id IN (SELECT get_my_clinic_ids()));

DROP POLICY IF EXISTS "Staff write owner only" ON staff;
CREATE POLICY "Staff write owner only" ON staff
  FOR INSERT WITH CHECK (
    clinic_id IN (SELECT get_my_clinic_ids())
    AND get_my_role(clinic_id) = 'OWNER'
  );

DROP POLICY IF EXISTS "Staff delete owner only" ON staff;
CREATE POLICY "Staff delete owner only" ON staff
  FOR DELETE USING (
    clinic_id IN (SELECT get_my_clinic_ids())
    AND get_my_role(clinic_id) = 'OWNER'
  );

-- ─────────────────────────────────────────────────────────────
-- 2. financial_records — money is OWNER/DOCTOR only
--    (030 installs the SELECT policy; these are the writes)
-- ─────────────────────────────────────────────────────────────

DROP POLICY IF EXISTS "Financial records access own clinic" ON financial_records;

DROP POLICY IF EXISTS "Financial records write authorized" ON financial_records;
CREATE POLICY "Financial records write authorized" ON financial_records
  FOR INSERT WITH CHECK (
    clinic_id IN (SELECT get_my_clinic_ids())
    AND get_my_role(clinic_id) IN ('OWNER', 'DOCTOR')
  );

DROP POLICY IF EXISTS "Financial records update authorized" ON financial_records;
CREATE POLICY "Financial records update authorized" ON financial_records
  FOR UPDATE USING (
    clinic_id IN (SELECT get_my_clinic_ids())
    AND get_my_role(clinic_id) IN ('OWNER', 'DOCTOR')
  );

DROP POLICY IF EXISTS "Financial records delete owner only" ON financial_records;
CREATE POLICY "Financial records delete owner only" ON financial_records
  FOR DELETE USING (
    clinic_id IN (SELECT get_my_clinic_ids())
    AND get_my_role(clinic_id) = 'OWNER'
  );

-- Safety net: if 030 has not run yet, financial_records would be left with
-- no SELECT policy at all and the app would show empty finances.
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies
     WHERE tablename = 'financial_records' AND cmd = 'SELECT'
  ) THEN
    EXECUTE $p$
      CREATE POLICY "Financial records read authorized" ON financial_records
        FOR SELECT USING (
          clinic_id IN (SELECT get_my_clinic_ids())
          AND get_my_role(clinic_id) IN ('OWNER', 'DOCTOR')
        )
    $p$;
  END IF;
END $$;

-- ─────────────────────────────────────────────────────────────
-- 3. treatment_records — clinical writes are OWNER/DOCTOR
-- ─────────────────────────────────────────────────────────────

DROP POLICY IF EXISTS "Treatment records access own clinic" ON treatment_records;

DROP POLICY IF EXISTS "Treatment records read own clinic" ON treatment_records;
CREATE POLICY "Treatment records read own clinic" ON treatment_records
  FOR SELECT USING (clinic_id IN (SELECT get_my_clinic_ids()));

DROP POLICY IF EXISTS "Treatment records write clinical staff" ON treatment_records;
CREATE POLICY "Treatment records write clinical staff" ON treatment_records
  FOR INSERT WITH CHECK (
    clinic_id IN (SELECT get_my_clinic_ids())
    AND get_my_role(clinic_id) IN ('OWNER', 'DOCTOR')
  );

DROP POLICY IF EXISTS "Treatment records update clinical staff" ON treatment_records;
CREATE POLICY "Treatment records update clinical staff" ON treatment_records
  FOR UPDATE USING (
    clinic_id IN (SELECT get_my_clinic_ids())
    AND get_my_role(clinic_id) IN ('OWNER', 'DOCTOR')
  );

DROP POLICY IF EXISTS "Treatment records delete clinical staff" ON treatment_records;
CREATE POLICY "Treatment records delete clinical staff" ON treatment_records
  FOR DELETE USING (
    clinic_id IN (SELECT get_my_clinic_ids())
    AND get_my_role(clinic_id) = 'OWNER'
  );

-- ─────────────────────────────────────────────────────────────
-- 4. Drop the duplicate FOR ALL policies that sit next to (and
--    therefore cancel) the role-locked policies from 011
-- ─────────────────────────────────────────────────────────────

DROP POLICY IF EXISTS "Diagrams access own clinic"     ON face_diagrams;
DROP POLICY IF EXISTS "Notepads access own clinic"     ON digital_notepads;
DROP POLICY IF EXISTS "Photos access own clinic"       ON patient_photos;
DROP POLICY IF EXISTS "Inventory tx access own clinic" ON inventory_transactions;

-- ─────────────────────────────────────────────────────────────
-- 5. TRUNCATE bypasses RLS — it must not be grantable on the
--    audit trail or on clinical/financial history.
-- ─────────────────────────────────────────────────────────────

REVOKE TRUNCATE ON audit_logs        FROM authenticated, anon;
REVOKE TRUNCATE ON staff             FROM authenticated, anon;
REVOKE TRUNCATE ON financial_records FROM authenticated, anon;
REVOKE TRUNCATE ON treatment_records FROM authenticated, anon;
REVOKE TRUNCATE ON patients          FROM authenticated, anon;
REVOKE TRUNCATE ON consent_forms     FROM authenticated, anon;

-- ─────────────────────────────────────────────────────────────
-- 6. Post-conditions
-- ─────────────────────────────────────────────────────────────

DO $$
DECLARE
  v_leftover INT;
  v_missing  TEXT := '';
BEGIN
  SELECT count(*) INTO v_leftover
    FROM pg_policies
   WHERE schemaname = 'public'
     AND cmd = 'ALL'
     AND tablename IN ('staff','financial_records','treatment_records',
                       'face_diagrams','digital_notepads','patient_photos',
                       'inventory_transactions','clinics');
  IF v_leftover > 0 THEN
    RAISE EXCEPTION 'post-check failed: % permissive FOR ALL policy(ies) still defeat the role gates', v_leftover;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE tablename='staff' AND cmd='SELECT') THEN
    v_missing := v_missing || ' staff/SELECT';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE tablename='financial_records' AND cmd='SELECT') THEN
    v_missing := v_missing || ' financial_records/SELECT';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE tablename='treatment_records' AND cmd='SELECT') THEN
    v_missing := v_missing || ' treatment_records/SELECT';
  END IF;
  IF v_missing <> '' THEN
    RAISE EXCEPTION 'post-check failed: missing read policy for%', v_missing;
  END IF;

  RAISE NOTICE '033_rls_state_repair applied successfully.';
END $$;
