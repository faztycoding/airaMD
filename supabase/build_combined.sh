#!/usr/bin/env bash
# Regenerates apply_030_032.sql from the individual migration files so the
# paste-ready bundle can never drift from the source of truth.
set -euo pipefail
cd "$(dirname "$0")"
{
  echo "-- ============================================================"
  echo "-- GENERATED FILE — do not edit by hand."
  echo "-- Regenerate:  bash supabase/build_combined.sh"
  echo "--"
  echo "-- Paste this whole file into the Supabase SQL Editor and Run."
  echo "-- Order matters: 030 -> 031 -> 032."
  echo "-- Every file is idempotent, so re-running is safe."
  echo "-- ============================================================"
  echo
  for f in migrations/030_membership_hardening.sql \
           migrations/031_atomic_course_sale.sql \
           migrations/032_storage_helper_hardening.sql \
           migrations/033_rls_state_repair.sql; do
    echo
    echo "-- ############################################################"
    echo "-- ## $f"
    echo "-- ############################################################"
    echo
    cat "$f"
    echo
  done
} > apply_030_032.sql
echo "wrote apply_030_032.sql ($(wc -l < apply_030_032.sql) lines)"
