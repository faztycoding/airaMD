-- ============================================================
-- 037_today_revenue_local_day.sql
--
-- get_today_revenue() (009) cut the day with date_trunc('day', now()),
-- which follows the session time zone — UTC on Supabase. "Today" therefore
-- ran 07:00 -> 07:00 Thai time: before 07:00 the dashboard still showed
-- yesterday's takings, and payments made 00:00-06:59 counted on the wrong
-- day.
--
-- Same signature and same payments-minus-refunds rule; only the day
-- boundary changes, so app versions already installed keep working.
--
-- Idempotent: safe to re-run.
-- ============================================================

CREATE OR REPLACE FUNCTION get_today_revenue(p_clinic_id UUID)
RETURNS NUMERIC
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = public
AS $$
  SELECT COALESCE(SUM(
    CASE
      WHEN type = 'PAYMENT' THEN amount
      WHEN type = 'REFUND'  THEN -amount
      ELSE 0
    END
  ), 0)::NUMERIC
    FROM financial_records
   WHERE clinic_id = p_clinic_id
     AND created_at >= date_trunc('day', now(), 'Asia/Bangkok')
     AND created_at <  date_trunc('day', now(), 'Asia/Bangkok') + interval '1 day'
$$;

COMMENT ON FUNCTION get_today_revenue IS
  'Sum of payments minus refunds for today (Asia/Bangkok calendar day), computed in a single SQL pass.';
