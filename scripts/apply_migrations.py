#!/usr/bin/env python3
"""Apply airaMD SQL migrations to a Supabase project and verify the result.

DDL (CREATE POLICY / CREATE FUNCTION / ALTER TABLE) cannot be executed with
the anon or service_role key — those are PostgREST roles and PostgREST only
exposes tables and RPCs. Arbitrary SQL needs one of:

  * a Supabase **Personal Access Token** (starts with `sbp_`), used against
    the Management API  <-- what this script uses
  * the database password, used with a direct Postgres connection
  * the dashboard SQL Editor (manual paste)

Create a PAT at:  https://supabase.com/dashboard/account/tokens

Usage:
    export SUPABASE_ACCESS_TOKEN=sbp_xxxxxxxx
    python3 scripts/apply_migrations.py --dry-run
    python3 scripts/apply_migrations.py
    python3 scripts/apply_migrations.py --only 030 031

The token is read from the environment and never written to disk.
Every migration in DEFAULT_FILES is idempotent, so re-running is safe.
"""
from __future__ import annotations

import argparse
import json
import os
import sys
import urllib.error
import urllib.request
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SUPA = REPO / "supabase"

DEFAULT_FILES = [
    SUPA / "migrations" / "030_membership_hardening.sql",
    SUPA / "migrations" / "031_atomic_course_sale.sql",
    SUPA / "migrations" / "032_storage_helper_hardening.sql",
    # 033 repairs the live policy state: `staff`, `financial_records` and
    # `treatment_records` were still on migration 004's permissive FOR ALL
    # policy, which ORs with — and therefore cancels — every role gate.
    # It must run after 030, which installs the two staff UPDATE policies.
    SUPA / "migrations" / "033_rls_state_repair.sql",
    SUPA / "migrations" / "034_drop_foreign_app_objects.sql",
    # 035 adds the authorization helper the invite-staff Edge Function calls.
    # Its post-check refuses to install if 030's guard triggers are missing,
    # so it cannot be applied to a database that lost the hardening.
    SUPA / "migrations" / "035_invite_support.sql",
    # 036 adds the authorization + history-check helpers the delete-staff
    # Edge Function calls. Its post-check refuses to install if 030's
    # last-owner delete guard is missing.
    SUPA / "migrations" / "036_staff_delete_support.sql",
    # 037 makes get_today_revenue() cut the day at Thai midnight, not UTC.
    SUPA / "migrations" / "037_today_revenue_local_day.sql",
]
VERIFY_FILE = SUPA / "verify_030.sql"

API = "https://api.supabase.com/v1/projects/{ref}/database/query"


def project_ref() -> str:
    ref = os.environ.get("SUPABASE_PROJECT_REF")
    if ref:
        return ref
    # Derive from SUPABASE_URL in airamd_app/.env.dev
    env = REPO / "airamd_app" / ".env.dev"
    if env.is_file():
        for line in env.read_text().splitlines():
            if line.startswith("SUPABASE_URL="):
                host = line.split("=", 1)[1].strip().strip('"').strip("/")
                return host.replace("https://", "").split(".")[0]
    sys.exit("Set SUPABASE_PROJECT_REF, or SUPABASE_URL in airamd_app/.env.dev")


def run_sql(ref: str, token: str, sql: str):
    req = urllib.request.Request(
        API.format(ref=ref),
        data=json.dumps({"query": sql}).encode(),
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
            # The Management API sits behind a WAF that 403s urllib's default
            # "Python-urllib/x.y" agent. Verified against the live project.
            "User-Agent": "airamd-migrate/1.0",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req) as resp:
            raw = resp.read().decode()
            return resp.status, (json.loads(raw) if raw.strip() else None)
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()[:800]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true",
                    help="list what would run, execute nothing")
    ap.add_argument("--only", nargs="*", metavar="PREFIX",
                    help="apply only migrations whose filename starts with these prefixes")
    ap.add_argument("--skip-verify", action="store_true")
    args = ap.parse_args()

    files = DEFAULT_FILES
    if args.only:
        files = [f for f in files if any(f.name.startswith(p) for p in args.only)]

    missing = [f for f in files if not f.is_file()]
    if missing:
        return print("missing:", *[m.name for m in missing], sep="\n  ") or 1

    ref = project_ref()
    print(f"project : {ref}")
    print("files   :")
    for f in files:
        print(f"  - {f.name} ({len(f.read_text().splitlines())} lines)")

    if args.dry_run:
        print("\ndry run — nothing executed")
        return 0

    token = os.environ.get("SUPABASE_ACCESS_TOKEN", "")
    if not token.startswith("sbp_"):
        print(
            "\nSUPABASE_ACCESS_TOKEN missing or not a personal access token.\n"
            "  A service_role key will NOT work here: the Management API\n"
            "  rejects it with 401 'JWT failed verification'.\n"
            "  Create one at https://supabase.com/dashboard/account/tokens",
            file=sys.stderr,
        )
        return 2

    print()
    failed = 0
    for f in files:
        status, body = run_sql(ref, token, f.read_text())
        if 200 <= status < 300:
            print(f"  applied  {f.name}")
        else:
            failed += 1
            print(f"  FAILED   {f.name}  HTTP {status}\n           {body}")
            break  # ordering matters; do not continue past a failure

    if failed:
        print("\nstopped on first failure — nothing after it was applied")
        return 1

    if not args.skip_verify and VERIFY_FILE.is_file():
        print("\nverification:")
        status, body = run_sql(ref, token, VERIFY_FILE.read_text())
        print(f"  HTTP {status}")
        print("  " + json.dumps(body, ensure_ascii=False, indent=2)[:2000]
              if isinstance(body, (list, dict)) else f"  {body}")

    print("\ndone")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
