-- ============================================================
-- GENERATED FILE — do not edit by hand.
-- Regenerate:  bash supabase/build_combined.sh
--
-- Paste this whole file into the Supabase SQL Editor and Run.
-- Order matters: 030 -> 031 -> 032.
-- Every file is idempotent, so re-running is safe.
-- ============================================================


-- ############################################################
-- ## migrations/030_membership_hardening.sql
-- ############################################################

-- ============================================================
-- 030_membership_hardening.sql
--
-- Closes the privilege-escalation holes in the membership model and
-- adds a service_role-free invitation flow for adding doctors /
-- receptionists.
--
-- WHY (verified against the migration history, not guessed):
--
--   1. Migration 004 added two "first-time signup" policies that were
--      never removed:
--        * "Allow new clinic creation" ON clinics  (INSERT: any auth user)
--        * "Allow self staff creation" ON staff    (INSERT: user_id = uid)
--      Postgres ORs permissive policies together, so these silently
--      override "Staff write owner only" from migration 005. Any signed-in
--      user could INSERT a staff row for themselves with role = 'OWNER'
--      into a clinic whose UUID they know (e.g. their own clinic).
--
--   2. Migration 005's "Staff update owner only" policy allows
--      `user_id = auth.uid()` so staff can edit their own profile. RLS
--      cannot restrict *columns*, so the same policy also allowed:
--          PATCH /rest/v1/staff?user_id=eq.<self>  {"role":"OWNER"}
--      A receptionist could promote themselves and then read the whole
--      clinic's clinical + financial history. This is the most serious
--      issue: it is reachable with nothing but the app's anon key.
--
--   3. financial_records SELECT was open to every clinic member while the
--      Flutter UI claims (and the client was told) that revenue and
--      outstanding balances are doctor/owner only. UI-only gating is not
--      a control — PostgREST is reachable directly.
--
--   4. Adding a staff member created a row with user_id = NULL, so the
--      person had no way to log in. There was no invitation mechanism.
--
-- DESIGN NOTES:
--
--   * bootstrap_owner_signup() and settle_charge() are SECURITY DEFINER
--     and owned by postgres, so they bypass RLS. Dropping the two
--     permissive INSERT policies does NOT break owner signup or payment
--     settlement.
--   * Column-level privileges were rejected in favour of a trigger:
--     REVOKE/GRANT (col) would also stop OWNER from changing role.
--   * The invitation flow deliberately avoids Edge Functions and the
--     service_role key. Role and clinic_id are chosen by the OWNER and
--     stored server-side *before* the invitee signs up, so the invitee
--     never gets to pick either one.
--
-- Idempotent: safe to re-run.
-- ============================================================

-- ─────────────────────────────────────────────────────────────
-- 1. Remove the self-service escalation policies
-- ─────────────────────────────────────────────────────────────

DROP POLICY IF EXISTS "Allow self staff creation" ON staff;
DROP POLICY IF EXISTS "Allow new clinic creation" ON clinics;

-- ─────────────────────────────────────────────────────────────
-- 2. Invitation support column
--    (declared before the trigger, which references it)
-- ─────────────────────────────────────────────────────────────

ALTER TABLE staff ADD COLUMN IF NOT EXISTS invited_email TEXT;

COMMENT ON COLUMN staff.invited_email IS
  'Email the OWNER invited for this staff row. The invitee signs up '
  'normally with this address, then claim_staff_invitation() links '
  'auth.users.id into staff.user_id. Kept after claiming for audit.';

-- One pending invitation per email per clinic.
CREATE UNIQUE INDEX IF NOT EXISTS uniq_staff_pending_invite
  ON staff (clinic_id, lower(invited_email))
  WHERE user_id IS NULL AND invited_email IS NOT NULL;

-- ─────────────────────────────────────────────────────────────
-- 3. Split staff UPDATE: "manage members" vs "edit own profile"
-- ─────────────────────────────────────────────────────────────

DROP POLICY IF EXISTS "Staff update owner only" ON staff;
DROP POLICY IF EXISTS "Staff update owner" ON staff;
DROP POLICY IF EXISTS "Staff update own profile" ON staff;

CREATE POLICY "Staff update owner" ON staff
  FOR UPDATE USING (
    clinic_id IN (SELECT get_my_clinic_ids())
    AND get_my_role(clinic_id) = 'OWNER'
  );

-- Self-service profile edits. Column freezing is enforced by the
-- trigger below, because RLS cannot express "these columns only".
CREATE POLICY "Staff update own profile" ON staff
  FOR UPDATE USING (user_id = (SELECT auth.uid()));

-- ─────────────────────────────────────────────────────────────
-- 4. Freeze privileged columns for non-OWNER callers
--    + protect the last active OWNER from lockout
-- ─────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION staff_guard_privileged_columns()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_uid          UUID := auth.uid();
  v_role         staff_role;
  v_caller_email TEXT;
  v_other_owners INT;
BEGIN
  -- 4a. Last-owner protection. Applies to EVERYONE including OWNER, so a
  --     clinic can never end up with zero active owners (unrecoverable
  --     without dashboard access).
  IF OLD.role = 'OWNER'
     AND (NEW.role IS DISTINCT FROM OLD.role OR NEW.is_active = FALSE)
  THEN
    SELECT count(*) INTO v_other_owners
      FROM staff s
     WHERE s.clinic_id = OLD.clinic_id
       AND s.role = 'OWNER'
       AND s.is_active = TRUE
       AND s.id <> OLD.id;

    IF v_other_owners = 0 THEN
      RAISE EXCEPTION 'last_owner_protected'
        USING ERRCODE = '23514',
              HINT = 'Promote another active OWNER before demoting or deactivating this one.';
    END IF;
  END IF;

  -- 4b. Admin / migration context (service_role, postgres, SQL editor):
  --     auth.uid() is NULL. Let it through — it is already privileged.
  IF v_uid IS NULL THEN
    RETURN NEW;
  END IF;

  v_role := get_my_role(OLD.clinic_id);

  -- 4c. OWNER may change anything (still bound by 4a).
  IF v_role = 'OWNER' THEN
    RETURN NEW;
  END IF;

  -- 4d. Invitation claim: an unlinked row invited for THIS caller's email
  --     may have user_id filled in, and nothing else. Reached only via
  --     claim_staff_invitation(); RLS blocks the direct PATCH path because
  --     a non-owner satisfies neither UPDATE policy for an unlinked row.
  IF OLD.user_id IS NULL AND NEW.user_id = v_uid THEN
    SELECT u.email INTO v_caller_email FROM auth.users u WHERE u.id = v_uid;

    IF OLD.invited_email IS NOT NULL
       AND v_caller_email IS NOT NULL
       AND lower(OLD.invited_email) = lower(v_caller_email)
       AND NEW.role       IS NOT DISTINCT FROM OLD.role
       AND NEW.clinic_id  IS NOT DISTINCT FROM OLD.clinic_id
       AND NEW.is_active  IS NOT DISTINCT FROM OLD.is_active
       AND NEW.base_salary IS NOT DISTINCT FROM OLD.base_salary
    THEN
      RETURN NEW;
    END IF;

    RAISE EXCEPTION 'staff_invitation_mismatch'
      USING ERRCODE = '42501',
            HINT = 'Claim only works for the exact email the OWNER invited.';
  END IF;

  -- 4e. Everyone else: privileged columns are read-only.
  IF NEW.role        IS DISTINCT FROM OLD.role
  OR NEW.clinic_id   IS DISTINCT FROM OLD.clinic_id
  OR NEW.user_id     IS DISTINCT FROM OLD.user_id
  OR NEW.base_salary IS DISTINCT FROM OLD.base_salary
  OR NEW.is_active   IS DISTINCT FROM OLD.is_active
  OR NEW.invited_email IS DISTINCT FROM OLD.invited_email
  THEN
    RAISE EXCEPTION 'staff_privileged_field_locked'
      USING ERRCODE = '42501',
            HINT = 'role, clinic_id, user_id, base_salary, is_active and invited_email are OWNER-only.';
  END IF;

  RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS staff_guard_privileged_columns_trg ON staff;
CREATE TRIGGER staff_guard_privileged_columns_trg
  BEFORE UPDATE ON staff
  FOR EACH ROW EXECUTE FUNCTION staff_guard_privileged_columns();

-- Same lockout protection on hard DELETE.
CREATE OR REPLACE FUNCTION staff_guard_last_owner_delete()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_other_owners INT;
BEGIN
  IF OLD.role = 'OWNER' AND OLD.is_active = TRUE THEN
    SELECT count(*) INTO v_other_owners
      FROM staff s
     WHERE s.clinic_id = OLD.clinic_id
       AND s.role = 'OWNER'
       AND s.is_active = TRUE
       AND s.id <> OLD.id;

    IF v_other_owners = 0 THEN
      RAISE EXCEPTION 'last_owner_protected'
        USING ERRCODE = '23514',
              HINT = 'Promote another active OWNER before deleting this one.';
    END IF;
  END IF;
  RETURN OLD;
END $$;

DROP TRIGGER IF EXISTS staff_guard_last_owner_delete_trg ON staff;
CREATE TRIGGER staff_guard_last_owner_delete_trg
  BEFORE DELETE ON staff
  FOR EACH ROW EXECUTE FUNCTION staff_guard_last_owner_delete();

-- ─────────────────────────────────────────────────────────────
-- 5. One membership row per (user, clinic)
--    get_my_role() uses LIMIT 1 with no ORDER BY, so duplicate rows
--    make the effective role non-deterministic.
--    Reports duplicates instead of aborting the migration.
-- ─────────────────────────────────────────────────────────────

DO $$
DECLARE
  v_dupes INT;
BEGIN
  SELECT count(*) INTO v_dupes FROM (
    SELECT user_id, clinic_id
      FROM staff
     WHERE user_id IS NOT NULL
     GROUP BY user_id, clinic_id
    HAVING count(*) > 1
  ) d;

  IF v_dupes > 0 THEN
    RAISE WARNING
      'Skipped uniq_staff_user_clinic: % (user_id, clinic_id) pair(s) are duplicated. '
      'Clean them up then re-run this migration.', v_dupes;
  ELSE
    CREATE UNIQUE INDEX IF NOT EXISTS uniq_staff_user_clinic
      ON staff (user_id, clinic_id)
      WHERE user_id IS NOT NULL;
  END IF;
END $$;

-- ─────────────────────────────────────────────────────────────
-- 6. Align financial_records reads with the UI contract
--    (Flutter already hides these from RECEPTIONIST.)
--
--    settle_charge() is SECURITY DEFINER, so receipt-taking keeps
--    working even for roles that cannot SELECT the table.
--
--    TO LET A RECEPTIONIST SEE BALANCES LATER, replace the policy body
--    with: get_my_role(clinic_id) IN ('OWNER','DOCTOR','RECEPTIONIST')
-- ─────────────────────────────────────────────────────────────

DROP POLICY IF EXISTS "Financial records read own clinic" ON financial_records;
DROP POLICY IF EXISTS "Financial records read authorized" ON financial_records;

CREATE POLICY "Financial records read authorized" ON financial_records
  FOR SELECT USING (
    clinic_id IN (SELECT get_my_clinic_ids())
    AND get_my_role(clinic_id) IN ('OWNER', 'DOCTOR')
  );

-- Clinic record: everyone reads, OWNER writes (matches the
-- config-table pattern established in migration 011).
DROP POLICY IF EXISTS "Clinics access own" ON clinics;
DROP POLICY IF EXISTS "Clinics read own" ON clinics;
DROP POLICY IF EXISTS "Clinics update owner only" ON clinics;

CREATE POLICY "Clinics read own" ON clinics
  FOR SELECT USING (id IN (SELECT get_my_clinic_ids()));

CREATE POLICY "Clinics update owner only" ON clinics
  FOR UPDATE USING (
    id IN (SELECT get_my_clinic_ids())
    AND get_my_role(id) = 'OWNER'
  );

-- ─────────────────────────────────────────────────────────────
-- 7. claim_staff_invitation()
--
--    Called by the app after a successful login when the account has
--    no staff row. Role and clinic come from the row the OWNER created;
--    the caller cannot influence either. Idempotent.
-- ─────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION claim_staff_invitation()
-- OUT names are deliberately non-colliding with staff column names:
-- an OUT parameter called "role" would shadow staff.role inside the body.
RETURNS TABLE (
  clinic_id   UUID,
  staff_id    UUID,
  member_role staff_role
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_uid   UUID := auth.uid();
  v_email TEXT;
  v_row   staff;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'not authenticated' USING ERRCODE = '28000';
  END IF;

  SELECT u.email INTO v_email FROM auth.users u WHERE u.id = v_uid;
  IF v_email IS NULL THEN
    RAISE EXCEPTION 'account has no email' USING ERRCODE = '22023';
  END IF;

  -- Already a member: return the existing membership (idempotent).
  SELECT * INTO v_row
    FROM staff s
   WHERE s.user_id = v_uid
     AND s.is_active = TRUE
   ORDER BY s.created_at ASC
   LIMIT 1;

  IF FOUND THEN
    clinic_id := v_row.clinic_id;
    staff_id  := v_row.id;
    member_role := v_row.role;
    RETURN NEXT;
    RETURN;
  END IF;

  -- Claim exactly one pending invitation matching this account's email.
  UPDATE staff s
     SET user_id = v_uid
   WHERE s.id = (
           SELECT s2.id
             FROM staff s2
            WHERE lower(s2.invited_email) = lower(v_email)
              AND s2.user_id IS NULL
              AND s2.is_active = TRUE
            ORDER BY s2.created_at ASC
            LIMIT 1
         )
  RETURNING * INTO v_row;

  -- No invitation: return zero rows. The client shows the
  -- "no clinic / contact your owner" screen.
  IF NOT FOUND THEN
    RETURN;
  END IF;

  BEGIN
    INSERT INTO audit_logs (clinic_id, user_id, action, entity_type, entity_id,
                            new_data, timestamp)
    VALUES (v_row.clinic_id, v_row.id, 'STAFF_INVITATION_CLAIMED', 'staff',
            v_row.id,
            jsonb_build_object('role', v_row.role, 'email', v_email),
            now());
  EXCEPTION WHEN OTHERS THEN
    NULL; -- never fail the claim because of audit bookkeeping
  END;

  clinic_id := v_row.clinic_id;
  staff_id  := v_row.id;
  member_role := v_row.role;
  RETURN NEXT;
END $$;

REVOKE ALL ON FUNCTION claim_staff_invitation() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION claim_staff_invitation() TO authenticated;

COMMENT ON FUNCTION claim_staff_invitation() IS
  'Links the signed-in auth user to the staff row the OWNER pre-created '
  'for their email address. Role and clinic_id come from the DB, never '
  'from the client. Idempotent; returns zero rows when no invitation exists.';

-- ─────────────────────────────────────────────────────────────
-- 8. Post-conditions — fail loudly if anything did not apply
-- ─────────────────────────────────────────────────────────────

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_policies
              WHERE tablename = 'staff'
                AND policyname = 'Allow self staff creation') THEN
    RAISE EXCEPTION 'post-check failed: "Allow self staff creation" still present';
  END IF;

  IF EXISTS (SELECT 1 FROM pg_policies
              WHERE tablename = 'clinics'
                AND policyname = 'Allow new clinic creation') THEN
    RAISE EXCEPTION 'post-check failed: "Allow new clinic creation" still present';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_trigger
                  WHERE tgname = 'staff_guard_privileged_columns_trg') THEN
    RAISE EXCEPTION 'post-check failed: privileged-column trigger missing';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'claim_staff_invitation') THEN
    RAISE EXCEPTION 'post-check failed: claim_staff_invitation() missing';
  END IF;

  RAISE NOTICE '030_membership_hardening applied successfully.';
END $$;


-- ############################################################
-- ## migrations/031_atomic_course_sale.sql
-- ############################################################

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


-- ############################################################
-- ## migrations/032_storage_helper_hardening.sql
-- ############################################################

-- ============================================================
-- 032_storage_helper_hardening.sql
--
-- 1. Re-declares is_own_clinic_path() WITH `SET search_path = public`.
--    Migration 005 created it SECURITY DEFINER *without* a pinned
--    search_path, so a caller able to set a session search_path could
--    shadow get_my_clinic_ids() and make the helper return TRUE for any
--    path. The signature is byte-identical to 005's, so this REPLACEs
--    the function rather than creating an overload.
--
-- 2. Locks down the `clinic-assets` bucket, which migration 006 left
--    with a read policy that has NO clinic scoping at all:
--        USING (bucket_id = 'clinic-assets')
--    Every authenticated user could read every clinic's assets.
--
-- 3. Flips `clinic-assets` to private. It is currently public=true, and
--    a public bucket serves objects over /storage/v1/object/public/...
--    with no auth whatsoever — which makes ANY read policy above it
--    decorative. Verified against the live project: the bucket is empty
--    and unreferenced by the Flutter app, so flipping it now breaks
--    nothing and prevents a future upload from being world-readable.
--
-- Idempotent: safe to re-run.
-- ============================================================

CREATE OR REPLACE FUNCTION public.is_own_clinic_path(bucket TEXT, path TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
DECLARE
  path_clinic_id UUID;
BEGIN
  path_clinic_id := split_part(path, '/', 1)::UUID;
  RETURN path_clinic_id IN (SELECT public.get_my_clinic_ids());
EXCEPTION
  WHEN OTHERS THEN RETURN FALSE;
END;
$$;

REVOKE ALL ON FUNCTION public.is_own_clinic_path(TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_own_clinic_path(TEXT, TEXT) TO authenticated;

DROP POLICY IF EXISTS "Clinic staff can upload clinic assets" ON storage.objects;
DROP POLICY IF EXISTS "Clinic staff can delete clinic assets" ON storage.objects;
-- The unscoped SELECT policy from migration 006 — this is the actual leak.
DROP POLICY IF EXISTS "Clinic staff can read clinic assets" ON storage.objects;
DROP POLICY IF EXISTS "clinic-assets_clinic_read" ON storage.objects;
DROP POLICY IF EXISTS "clinic-assets_clinic_write" ON storage.objects;
DROP POLICY IF EXISTS "clinic-assets_clinic_update" ON storage.objects;
DROP POLICY IF EXISTS "clinic-assets_clinic_delete" ON storage.objects;

CREATE POLICY "clinic-assets_clinic_read" ON storage.objects
  FOR SELECT TO authenticated
  USING (
    bucket_id = 'clinic-assets'
    AND public.is_own_clinic_path(bucket_id, name)
  );

CREATE POLICY "clinic-assets_clinic_write" ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'clinic-assets'
    AND public.is_own_clinic_path(bucket_id, name)
  );

CREATE POLICY "clinic-assets_clinic_update" ON storage.objects
  FOR UPDATE TO authenticated
  USING (
    bucket_id = 'clinic-assets'
    AND public.is_own_clinic_path(bucket_id, name)
  )
  WITH CHECK (
    bucket_id = 'clinic-assets'
    AND public.is_own_clinic_path(bucket_id, name)
  );

CREATE POLICY "clinic-assets_clinic_delete" ON storage.objects
  FOR DELETE TO authenticated
  USING (
    bucket_id = 'clinic-assets'
    AND public.is_own_clinic_path(bucket_id, name)
  );

-- Private bucket: without this, everything above is decorative because
-- public buckets bypass storage RLS on the public object route.
UPDATE storage.buckets SET public = FALSE WHERE id = 'clinic-assets';

DO $$
DECLARE
  v_public BOOLEAN;
  v_unscoped INT;
BEGIN
  SELECT public INTO v_public FROM storage.buckets WHERE id = 'clinic-assets';

  SELECT count(*) INTO v_unscoped
    FROM pg_policies
   WHERE schemaname = 'storage'
     AND tablename = 'objects'
     AND policyname = 'Clinic staff can read clinic assets';

  IF COALESCE(v_public, FALSE) THEN
    RAISE EXCEPTION 'post-check failed: clinic-assets is still public';
  END IF;
  IF v_unscoped > 0 THEN
    RAISE EXCEPTION 'post-check failed: unscoped clinic-assets read policy remains';
  END IF;

  RAISE NOTICE '032_storage_helper_hardening applied successfully.';
END $$;


-- ############################################################
-- ## migrations/033_rls_state_repair.sql
-- ############################################################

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

