-- ============================================================
-- 031_atomic_course_sale.sql
--
-- Atomic "sell a course" = course row + its outstanding charge in ONE
-- transaction.
--
-- WHY:
--   course_form_screen.dart did:
--       1. courseRepo.create(course)                   -- committed
--       2. financialRepo.create(charge)                -- separate call
--          wrapped in `catch (_) { chargeFailed = true }`
--
--   Step 2 is a different HTTP request, so any failure between the two
--   (dropped connection, app killed, RLS rejection, tab closed) leaves a
--   course the clinic delivers but never bills. That is silent revenue
--   loss on a table nobody reconciles. `_profile_finance_tab.dart` even
--   grew a "courses whose bill was never created" warning badge to cope
--   with it — a symptom, not a fix.
--
--   treatment_form_screen.dart has the same two-step sale path.
--
-- FIX: one SECURITY DEFINER RPC, same shape as record_treatment_atomic
--      (009) / use_course_session (015) / settle_charge (029).
--      Either both rows exist or neither does.
--
-- IDEMPOTENT REPLAY: the client generates both UUIDs, so replaying a
--      queued offline RPC returns the existing course instead of
--      creating a duplicate sale. This is what makes the offline queue
--      safe to retry.
--
-- Idempotent migration: safe to re-run.
-- ============================================================

CREATE OR REPLACE FUNCTION sell_course_atomic(
  p_course JSONB,
  p_charge JSONB DEFAULT NULL
)
RETURNS courses
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid       UUID := auth.uid();
  v_clinic_id UUID;
  v_course_id UUID;
  v_staff_id  UUID;
  v_amount    NUMERIC;
  v_row       courses%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '28000';
  END IF;

  IF p_course IS NULL THEN
    RAISE EXCEPTION 'p_course is required' USING ERRCODE = '22023';
  END IF;

  v_clinic_id := NULLIF(p_course ->> 'clinic_id', '')::UUID;
  v_course_id := NULLIF(p_course ->> 'id', '')::UUID;

  IF v_clinic_id IS NULL THEN
    RAISE EXCEPTION 'course.clinic_id is required' USING ERRCODE = '22023';
  END IF;

  IF NULLIF(p_course ->> 'patient_id', '') IS NULL THEN
    RAISE EXCEPTION 'course.patient_id is required' USING ERRCODE = '22023';
  END IF;

  -- Role gate mirrors the `Courses write clinical staff` RLS policy from
  -- migration 011. SECURITY DEFINER bypasses RLS, so the check must be
  -- restated here or the RPC would become a privilege-escalation path.
  SELECT s.id INTO v_staff_id
    FROM staff s
   WHERE s.user_id = v_uid
     AND s.clinic_id = v_clinic_id
     AND s.is_active = TRUE
     AND s.role IN ('OWNER', 'DOCTOR')
   LIMIT 1;

  IF v_staff_id IS NULL THEN
    RAISE EXCEPTION 'forbidden: selling a course requires OWNER or DOCTOR'
      USING ERRCODE = '42501';
  END IF;

  -- Idempotent replay: same course id already sold -> return it untouched.
  IF v_course_id IS NOT NULL THEN
    SELECT * INTO v_row FROM courses WHERE id = v_course_id;
    IF FOUND THEN
      RETURN v_row;
    END IF;
  END IF;

  -- ─── Course ───────────────────────────────────────────────
  -- Explicit column list: sessions_total is a GENERATED column and must
  -- never appear in an INSERT (jsonb_populate_record would try to).
  INSERT INTO courses (
    id, clinic_id, patient_id, name, service_id, price,
    sessions_bought, sessions_bonus, sessions_used, status,
    expiry_date, notes, treatment_category, responsible_doctor_id,
    products_used
  )
  VALUES (
    COALESCE(v_course_id, gen_random_uuid()),
    v_clinic_id,
    (p_course ->> 'patient_id')::UUID,
    COALESCE(NULLIF(BTRIM(p_course ->> 'name'), ''), 'คอร์ส'),
    NULLIF(p_course ->> 'service_id', '')::UUID,
    NULLIF(p_course ->> 'price', '')::NUMERIC,
    COALESCE(NULLIF(p_course ->> 'sessions_bought', '')::INT, 1),
    COALESCE(NULLIF(p_course ->> 'sessions_bonus', '')::INT, 0),
    COALESCE(NULLIF(p_course ->> 'sessions_used', '')::INT, 0),
    COALESCE(NULLIF(p_course ->> 'status', '')::course_status, 'ACTIVE'),
    NULLIF(p_course ->> 'expiry_date', '')::DATE,
    NULLIF(p_course ->> 'notes', ''),
    NULLIF(p_course ->> 'treatment_category', ''),
    NULLIF(p_course ->> 'responsible_doctor_id', '')::UUID,
    COALESCE(p_course -> 'products_used', '[]'::JSONB)
  )
  RETURNING * INTO v_row;

  -- ─── Outstanding charge (optional) ────────────────────────
  IF p_charge IS NOT NULL THEN
    v_amount := NULLIF(p_charge ->> 'amount', '')::NUMERIC;

    IF v_amount IS NULL OR v_amount <= 0 THEN
      RAISE EXCEPTION 'charge_amount_must_be_positive: got %',
        COALESCE(p_charge ->> 'amount', 'null')
        USING ERRCODE = 'P0001';
    END IF;

    -- clinic_id / patient_id / course_id are taken from the course we just
    -- inserted, never from the payload, so a charge can't be attached to a
    -- different clinic's books.
    INSERT INTO financial_records (
      id, clinic_id, patient_id, course_id, type, amount,
      payment_method, description, is_outstanding, amount_paid, created_by
    )
    VALUES (
      COALESCE(NULLIF(p_charge ->> 'id', '')::UUID, gen_random_uuid()),
      v_row.clinic_id,
      v_row.patient_id,
      v_row.id,
      COALESCE(NULLIF(p_charge ->> 'type', '')::financial_type, 'CHARGE'),
      v_amount,
      NULLIF(p_charge ->> 'payment_method', '')::payment_method,
      NULLIF(p_charge ->> 'description', ''),
      COALESCE(NULLIF(p_charge ->> 'is_outstanding', '')::BOOLEAN, TRUE),
      COALESCE(NULLIF(p_charge ->> 'amount_paid', '')::NUMERIC, 0),
      -- financial_records.created_by REFERENCES staff(id) — NOT auth.users.
      -- Storing auth.uid() here is the exact FK bug migration 029 fixed.
      v_staff_id
    );
  END IF;

  RETURN v_row;
END;
$$;

REVOKE ALL ON FUNCTION sell_course_atomic(JSONB, JSONB) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION sell_course_atomic(JSONB, JSONB) TO authenticated;

COMMENT ON FUNCTION sell_course_atomic(JSONB, JSONB) IS
  'Atomic course sale: inserts the course and (optionally) its outstanding '
  'CHARGE in one transaction so a delivered course can never end up unbilled. '
  'Role-gated to OWNER/DOCTOR. Idempotent on the client-supplied course id, '
  'so replaying a queued offline call cannot duplicate a sale.';

-- ─── Reconciliation view for the courses that predate this fix ───
-- Any row here is a course that was sold before 031 and never billed.
--
-- security_invoker = true is MANDATORY here. A Postgres view without it
-- executes with the *view owner's* rights (postgres), which bypasses RLS on
-- courses / financial_records entirely — every authenticated user would be
-- able to read every clinic's course list through the view. With it, the
-- caller's own RLS applies and clinic isolation is preserved.
DROP VIEW IF EXISTS courses_missing_charge;
CREATE VIEW courses_missing_charge
WITH (security_invoker = true) AS
SELECT
  c.id          AS course_id,
  c.clinic_id,
  c.patient_id,
  c.name,
  c.price,
  c.created_at
FROM courses c
WHERE c.price IS NOT NULL
  AND c.price > 0
  AND NOT EXISTS (
        SELECT 1 FROM financial_records f
         WHERE f.course_id = c.id
           AND f.type = 'CHARGE'
      );

REVOKE ALL ON courses_missing_charge FROM PUBLIC;
GRANT SELECT ON courses_missing_charge TO authenticated;

COMMENT ON VIEW courses_missing_charge IS
  'Courses with a price but no CHARGE record — unbilled sales. Should only '
  'ever contain rows created before migration 031. Read it as OWNER or '
  'DOCTOR: after migration 030 a RECEPTIONIST cannot SELECT '
  'financial_records, so for them every priced course would look unbilled.';

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'sell_course_atomic') THEN
    RAISE EXCEPTION 'post-check failed: sell_course_atomic() missing';
  END IF;
  RAISE NOTICE '031_atomic_course_sale applied successfully.';
END $$;
