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
