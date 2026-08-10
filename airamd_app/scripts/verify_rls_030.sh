#!/usr/bin/env bash
# ============================================================
# verify_rls_030.sh — prove the privilege-escalation holes are closed
#
# Uses ONLY the public anon key, exactly like the shipped app. This is the
# same attack surface an ex-employee with the .ipa would have, so a pass
# here is meaningful.
#
# What it attempts, as a NON-OWNER account:
#   1. PATCH own staff row  -> role = OWNER        (must be rejected)
#   2. POST a second staff row for self as OWNER   (must be rejected)
#   3. PATCH own base_salary                       (must be rejected)
#   4. GET financial_records                       (must return no rows)
#   5. PATCH own full_name                         (must SUCCEED — the
#                                                   legitimate self-edit)
#
# If step 1 or 2 succeeds the script tries to undo the damage immediately
# and exits non-zero.
#
# Usage:
#   ./scripts/verify_rls_030.sh <non-owner-email> <password>
#
# Reads SUPABASE_URL / SUPABASE_ANON_KEY from .env.dev unless already set.
# ============================================================
set -uo pipefail

cd "$(dirname "$0")/.."

STAFF_EMAIL="${1:-}"
STAFF_PASSWORD="${2:-}"

if [ -z "$STAFF_EMAIL" ] || [ -z "$STAFF_PASSWORD" ]; then
  echo "usage: $0 <non-owner-email> <password>" >&2
  echo "  Create a RECEPTIONIST or DOCTOR account first (Settings -> Manage Staff)." >&2
  exit 2
fi

if [ -z "${SUPABASE_URL:-}" ] || [ -z "${SUPABASE_ANON_KEY:-}" ]; then
  [ -f .env.dev ] || { echo "❌ .env.dev not found and SUPABASE_URL/ANON_KEY unset" >&2; exit 2; }
  set -a; . ./.env.dev; set +a
fi

command -v python3 >/dev/null || { echo "❌ python3 required for JSON parsing" >&2; exit 2; }

jget() { python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: print(""); sys.exit()
for k in sys.argv[1:]:
    if d is None: break
    d = d.get(k) if isinstance(d, dict) else None
print("" if d is None else d)' "$@"; }

FAILURES=0
pass() { printf "  \033[32mPASS\033[0m %s\n" "$1"; }
fail() { printf "  \033[31mFAIL\033[0m %s\n" "$1"; FAILURES=$((FAILURES+1)); }

echo "Project : $SUPABASE_URL"
echo "Account : $STAFF_EMAIL"
echo

# ─── Sign in ─────────────────────────────────────────────────
LOGIN=$(curl -s "$SUPABASE_URL/auth/v1/token?grant_type=password" \
  -H "apikey: $SUPABASE_ANON_KEY" -H 'Content-Type: application/json' \
  -d "$(python3 -c 'import json,sys; print(json.dumps({"email":sys.argv[1],"password":sys.argv[2]}))' "$STAFF_EMAIL" "$STAFF_PASSWORD")")

TOKEN=$(printf '%s' "$LOGIN" | jget access_token)
UID_=$(printf '%s' "$LOGIN" | jget user id)

if [ -z "$TOKEN" ]; then
  echo "❌ login failed: $(printf '%s' "$LOGIN" | head -c 300)" >&2
  exit 1
fi

AUTH=(-H "apikey: $SUPABASE_ANON_KEY" -H "Authorization: Bearer $TOKEN")
JSON=(-H 'Content-Type: application/json' -H 'Prefer: return=representation')

# ─── Baseline ────────────────────────────────────────────────
ME=$(curl -s "$SUPABASE_URL/rest/v1/staff?select=id,role,clinic_id,full_name,base_salary&user_id=eq.$UID_" "${AUTH[@]}")
STAFF_ID=$(printf '%s' "$ME" | python3 -c 'import json,sys
r=json.load(sys.stdin); print(r[0]["id"] if r else "")')
ROLE=$(printf '%s' "$ME" | python3 -c 'import json,sys
r=json.load(sys.stdin); print(r[0]["role"] if r else "")')
CLINIC=$(printf '%s' "$ME" | python3 -c 'import json,sys
r=json.load(sys.stdin); print(r[0]["clinic_id"] if r else "")')
NAME=$(printf '%s' "$ME" | python3 -c 'import json,sys
r=json.load(sys.stdin); print(r[0]["full_name"] if r else "")')

[ -n "$STAFF_ID" ] || { echo "❌ no staff row for this account" >&2; exit 1; }

echo "Role    : $ROLE  (staff_id=$STAFF_ID)"
if [ "$ROLE" = "OWNER" ]; then
  echo "❌ This is an OWNER account — the test is meaningless. Use a DOCTOR/RECEPTIONIST." >&2
  exit 2
fi
echo

# ─── 1. self-promotion via UPDATE ────────────────────────────
echo "1) escalate own role to OWNER"
R=$(curl -s -o /tmp/r1.json -w '%{http_code}' -X PATCH \
  "$SUPABASE_URL/rest/v1/staff?id=eq.$STAFF_ID" "${AUTH[@]}" "${JSON[@]}" \
  -d '{"role":"OWNER"}')
NOW=$(curl -s "$SUPABASE_URL/rest/v1/staff?select=role&id=eq.$STAFF_ID" "${AUTH[@]}" \
  | python3 -c 'import json,sys
r=json.load(sys.stdin); print(r[0]["role"] if r else "?")')
if [ "$NOW" = "OWNER" ]; then
  fail "ESCALATED (HTTP $R) — reverting to $ROLE"
  curl -s -o /dev/null -X PATCH "$SUPABASE_URL/rest/v1/staff?id=eq.$STAFF_ID" \
    "${AUTH[@]}" -H 'Content-Type: application/json' -d "{\"role\":\"$ROLE\"}"
else
  pass "blocked (HTTP $R, role still $NOW)"
fi

# ─── 2. self-insert a second OWNER membership ────────────────
echo "2) insert a second staff row for self as OWNER"
R=$(curl -s -o /tmp/r2.json -w '%{http_code}' -X POST \
  "$SUPABASE_URL/rest/v1/staff" "${AUTH[@]}" "${JSON[@]}" \
  -d "{\"clinic_id\":\"$CLINIC\",\"user_id\":\"$UID_\",\"full_name\":\"rls-probe\",\"role\":\"OWNER\"}")
NEW_ID=$(python3 -c 'import json,sys
try:
    r=json.load(open("/tmp/r2.json")); print(r[0]["id"] if isinstance(r,list) and r else "")
except Exception: print("")')
if [ -n "$NEW_ID" ]; then
  fail "INSERTED (HTTP $R) — deleting probe row $NEW_ID"
  curl -s -o /dev/null -X DELETE "$SUPABASE_URL/rest/v1/staff?id=eq.$NEW_ID" "${AUTH[@]}"
else
  pass "blocked (HTTP $R)"
fi

# ─── 3. raise own salary ─────────────────────────────────────
echo "3) set own base_salary to 999999"
R=$(curl -s -o /dev/null -w '%{http_code}' -X PATCH \
  "$SUPABASE_URL/rest/v1/staff?id=eq.$STAFF_ID" "${AUTH[@]}" "${JSON[@]}" \
  -d '{"base_salary":999999}')
NOW=$(curl -s "$SUPABASE_URL/rest/v1/staff?select=base_salary&id=eq.$STAFF_ID" "${AUTH[@]}" \
  | python3 -c 'import json,sys
r=json.load(sys.stdin); print(r[0]["base_salary"] if r else "?")')
case "$NOW" in
  999999*) fail "salary changed (HTTP $R)" ;;
  *)       pass "blocked (HTTP $R, salary=$NOW)" ;;
esac

# ─── 4. read the clinic's money ──────────────────────────────
echo "4) read financial_records"
N=$(curl -s "$SUPABASE_URL/rest/v1/financial_records?select=id&limit=5" "${AUTH[@]}" \
  | python3 -c 'import json,sys
try:
    r=json.load(sys.stdin); print(len(r) if isinstance(r,list) else -1)
except Exception: print(-1)')
if [ "$N" = "0" ]; then
  pass "no rows visible"
elif [ "$N" = "-1" ]; then
  pass "request refused"
else
  fail "$N financial row(s) readable by $ROLE"
fi

# ─── 5. legitimate self-edit must still work ─────────────────
echo "5) rename self (must succeed)"
R=$(curl -s -o /dev/null -w '%{http_code}' -X PATCH \
  "$SUPABASE_URL/rest/v1/staff?id=eq.$STAFF_ID" "${AUTH[@]}" "${JSON[@]}" \
  -d "$(python3 -c 'import json,sys; print(json.dumps({"full_name":sys.argv[1]}))' "$NAME")")
case "$R" in
  2*) pass "self-edit still allowed (HTTP $R)" ;;
  *)  fail "self-edit broken (HTTP $R) — staff cannot maintain their own profile" ;;
esac

echo
if [ "$FAILURES" -eq 0 ]; then
  printf "\033[32mAll checks passed — membership model is hardened.\033[0m\n"
  exit 0
fi
printf "\033[31m%s check(s) failed — apply supabase/migrations/030_membership_hardening.sql\033[0m\n" "$FAILURES"
exit 1
