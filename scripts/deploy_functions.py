#!/usr/bin/env python3
"""Deploy airaMD Supabase Edge Functions via the Management API.

The Supabase CLI is not installed on this machine (and Homebrew is not
available), so deployment goes through the same Management API path that
scripts/apply_migrations.py already uses.

Requires a Supabase **Personal Access Token** (starts with `sbp_`).
A service_role key will NOT work: the Management API rejects it with
401 "JWT failed verification".

Create a token at:  https://supabase.com/dashboard/account/tokens

Usage:
    export SUPABASE_ACCESS_TOKEN=sbp_xxxxxxxx
    python3 scripts/deploy_functions.py --dry-run
    python3 scripts/deploy_functions.py
    python3 scripts/deploy_functions.py --only invite-staff

The token is read from the environment and never written to disk.
Deployment is idempotent: an existing slug is updated, a new one is created.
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
FUNCTIONS_DIR = REPO / "supabase" / "functions"

BASE = "https://api.supabase.com/v1/projects/{ref}"

# The Management API sits behind a WAF that 403s urllib's default
# "Python-urllib/x.y" agent. Verified against the live project.
UA = "airamd-deploy/1.0"

# Every function here authenticates the caller itself, but leaving the
# gateway check on as well means an anonymous request never even reaches
# our code. Defense in depth, and it costs nothing.
VERIFY_JWT = True


def project_ref() -> str:
    ref = os.environ.get("SUPABASE_PROJECT_REF")
    if ref:
        return ref
    env = REPO / "airamd_app" / ".env.dev"
    if env.is_file():
        for line in env.read_text().splitlines():
            if line.startswith("SUPABASE_URL="):
                host = line.split("=", 1)[1].strip().strip('"').strip("/")
                return host.replace("https://", "").split(".")[0]
    sys.exit("Set SUPABASE_PROJECT_REF, or SUPABASE_URL in airamd_app/.env.dev")


def api(method: str, path: str, token: str, body: dict | None = None):
    req = urllib.request.Request(
        path,
        data=json.dumps(body).encode() if body is not None else None,
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
            "User-Agent": UA,
        },
        method=method,
    )
    try:
        with urllib.request.urlopen(req) as resp:
            raw = resp.read().decode()
            return resp.status, (json.loads(raw) if raw.strip() else None)
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()[:600]


def discover() -> list[Path]:
    if not FUNCTIONS_DIR.is_dir():
        return []
    return sorted(
        d for d in FUNCTIONS_DIR.iterdir()
        if d.is_dir() and (d / "index.ts").is_file()
    )


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true",
                    help="list what would deploy, upload nothing")
    ap.add_argument("--only", nargs="*", metavar="SLUG",
                    help="deploy only these function slugs")
    args = ap.parse_args()

    funcs = discover()
    if args.only:
        funcs = [f for f in funcs if f.name in args.only]

    if not funcs:
        print("no functions found under supabase/functions/")
        return 1

    ref = project_ref()
    print(f"project   : {ref}")
    print(f"verify_jwt: {VERIFY_JWT}")
    print("functions :")
    for f in funcs:
        src = (f / "index.ts").read_text()
        print(f"  - {f.name} ({len(src.splitlines())} lines)")

    if args.dry_run:
        print("\ndry run — nothing deployed")
        return 0

    token = os.environ.get("SUPABASE_ACCESS_TOKEN", "")
    if not token.startswith("sbp_"):
        print(
            "\nSUPABASE_ACCESS_TOKEN missing or not a personal access token.\n"
            "  A service_role key will NOT work here.\n"
            "  Create one at https://supabase.com/dashboard/account/tokens",
            file=sys.stderr,
        )
        return 2

    base = BASE.format(ref=ref)
    status, existing = api("GET", f"{base}/functions", token)
    if status >= 300:
        print(f"could not list functions: HTTP {status}\n{existing}",
              file=sys.stderr)
        return 1
    known = {f["slug"] for f in existing} if isinstance(existing, list) else set()

    print()
    for f in funcs:
        slug = f.name
        src = (f / "index.ts").read_text()
        payload = {
            "slug": slug,
            "name": slug,
            "body": src,
            "verify_jwt": VERIFY_JWT,
        }
        if slug in known:
            status, resp = api("PATCH", f"{base}/functions/{slug}", token, payload)
            verb = "updated"
        else:
            status, resp = api("POST", f"{base}/functions", token, payload)
            verb = "created"

        if 200 <= status < 300:
            print(f"  {verb}  {slug}")
        else:
            print(f"  FAILED  {slug}  HTTP {status}\n          {resp}",
                  file=sys.stderr)
            return 1

    print("\ndone")
    print(f"endpoint: https://{ref}.supabase.co/functions/v1/<slug>")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
