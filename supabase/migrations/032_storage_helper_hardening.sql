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
