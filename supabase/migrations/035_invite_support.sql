-- ============================================================
-- 035_invite_support.sql
--
-- Support objects for the `invite-staff` Edge Function.
--
-- Public sign-up is disabled (migration-era config change, Aug 2026), so an
-- admin-side path is the ONLY way a new staff member can get an account.
-- That path runs with service_role and therefore bypasses RLS entirely —
-- every authorization decision it makes must be restated in SQL that the
-- function cannot skip or get wrong. owner_can_invite() is that check.
--
-- The function must never trust a clinic_id from the request body; it calls
-- this helper with the caller's auth.uid() and uses whatever clinic comes
-- back. If the caller is not an active OWNER anywhere, it gets NULL and the
-- request is rejected.
--
-- Idempotent: safe to re-run.
-- ============================================================

CREATE OR REPLACE FUNCTION owner_can_invite(p_uid UUID)
RETURNS UUID
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
  SELECT s.clinic_id
    FROM staff s
   WHERE s.user_id = p_uid
     AND s.role = 'OWNER'
     AND s.is_active = TRUE
   ORDER BY s.created_at ASC
   LIMIT 1
$$;

-- Only the Edge Function (service_role) needs this. `authenticated` must not
-- be able to probe other users' roles with it.
REVOKE ALL ON FUNCTION owner_can_invite(UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION owner_can_invite(UUID) TO service_role;

COMMENT ON FUNCTION owner_can_invite(UUID) IS
  'Returns the clinic_id the given auth user actively OWNs, else NULL. Used '
  'by the invite-staff Edge Function to authorize a request from the '
  'caller''s verified JWT rather than from anything in the request body.';

-- Supports the "how many staff has this clinic created in the last hour"
-- rate-limit query the Edge Function runs before creating an account.
CREATE INDEX IF NOT EXISTS idx_staff_clinic_created
  ON staff (clinic_id, created_at DESC);

-- ─────────────────────────────────────────────────────────────
-- Post-conditions
-- ─────────────────────────────────────────────────────────────

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'owner_can_invite') THEN
    RAISE EXCEPTION 'post-check failed: owner_can_invite() missing';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_indexes WHERE indexname = 'idx_staff_clinic_created'
  ) THEN
    RAISE EXCEPTION 'post-check failed: idx_staff_clinic_created missing';
  END IF;

  -- The guards from 030 must still be in place; this migration adds a
  -- privileged path and must not be applied to a database that lost them.
  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger WHERE tgname = 'staff_guard_privileged_columns_trg'
  ) THEN
    RAISE EXCEPTION
      'refusing to install invite support: migration 030 guards are missing';
  END IF;

  RAISE NOTICE '035_invite_support applied successfully.';
END $$;
