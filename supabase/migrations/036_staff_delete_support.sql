-- ============================================================
-- 036_staff_delete_support.sql
--
-- Support objects for the `delete-staff` Edge Function.
--
-- Deleting a staff row is permanently destructive in a way deactivating is
-- not: it either nulls out "who did this" on every clinical / financial
-- record that references the staff member, or (for staff_schedules) cascades
-- and erases rows outright. Both are unacceptable once real history exists,
-- so this path is only for staff who never accumulated any — everyone else
-- must be deactivated instead (already supported, see 030).
--
-- owner_can_delete_staff() mirrors owner_can_invite() (035): the Edge
-- Function runs as service_role and bypasses RLS entirely, so every
-- authorization decision it makes has to be re-derived here from the
-- caller's verified auth.uid(), never trusted from the request body.
--
-- Idempotent: safe to re-run.
-- ============================================================

-- Returns the clinic_id the caller may delete p_staff_id from, or NULL if
-- the caller is not an active OWNER of that staff member's clinic.
CREATE OR REPLACE FUNCTION owner_can_delete_staff(p_uid UUID, p_staff_id UUID)
RETURNS UUID
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
  SELECT owner.clinic_id
    FROM staff owner
    JOIN staff target
      ON target.clinic_id = owner.clinic_id
   WHERE owner.user_id = p_uid
     AND owner.role = 'OWNER'
     AND owner.is_active = TRUE
     AND target.id = p_staff_id
   LIMIT 1
$$;

REVOKE ALL ON FUNCTION owner_can_delete_staff(UUID, UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION owner_can_delete_staff(UUID, UUID) TO service_role;

COMMENT ON FUNCTION owner_can_delete_staff(UUID, UUID) IS
  'Returns the clinic_id if the given auth user actively OWNs the clinic '
  'that p_staff_id belongs to, else NULL. Used by the delete-staff Edge '
  'Function to authorize a request from the caller''s verified JWT rather '
  'than from anything in the request body.';

-- Counts every row across the clinic''s clinical/financial tables that
-- would lose its "who did this" attribution (or, for staff_schedules, be
-- cascade-deleted) if p_staff_id were removed. A non-zero result means the
-- Edge Function must refuse the delete and tell the caller to deactivate
-- instead.
--
-- audit_logs is intentionally excluded: every staff row accumulates at
-- least one audit entry from its own creation, which would make this guard
-- block every deletion unconditionally.
CREATE OR REPLACE FUNCTION staff_history_count(p_staff_id UUID)
RETURNS BIGINT
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
  SELECT
      (SELECT count(*) FROM appointments WHERE doctor_id = p_staff_id)
    + (SELECT count(*) FROM treatment_records WHERE doctor_id = p_staff_id)
    + (SELECT count(*) FROM financial_records WHERE created_by = p_staff_id)
    + (SELECT count(*) FROM inventory_transactions WHERE created_by = p_staff_id)
    + (SELECT count(*) FROM message_logs WHERE sent_by = p_staff_id)
    + (SELECT count(*) FROM digital_notepads WHERE created_by = p_staff_id)
    + (SELECT count(*) FROM staff_schedules WHERE staff_id = p_staff_id)
$$;

REVOKE ALL ON FUNCTION staff_history_count(UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION staff_history_count(UUID) TO service_role;

COMMENT ON FUNCTION staff_history_count(UUID) IS
  'Number of rows referencing p_staff_id across clinical/financial tables '
  'plus staff_schedules. Non-zero means the delete-staff Edge Function must '
  'refuse a hard delete and direct the caller to deactivate instead.';

-- ─────────────────────────────────────────────────────────────
-- Post-conditions
-- ─────────────────────────────────────────────────────────────

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'owner_can_delete_staff') THEN
    RAISE EXCEPTION 'post-check failed: owner_can_delete_staff() missing';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'staff_history_count') THEN
    RAISE EXCEPTION 'post-check failed: staff_history_count() missing';
  END IF;

  -- The last-owner delete guard from 030 must still be in place; this
  -- migration adds a privileged path and must not be applied to a database
  -- that lost it.
  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger WHERE tgname = 'staff_guard_last_owner_delete_trg'
  ) THEN
    RAISE EXCEPTION
      'refusing to install delete support: migration 030 last-owner guard is missing';
  END IF;

  RAISE NOTICE '036_staff_delete_support applied successfully.';
END $$;
