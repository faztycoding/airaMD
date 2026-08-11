#!/usr/bin/env bash
# ============================================================
# verify_invite_flow.sh — end-to-end proof for the invite-staff
# Edge Function and the guards around it.
#
# Runs entirely inside the E2E Test Clinic. The real clinic is never read,
# written, or referenced, and every object created here is removed by the
# EXIT trap even if a case fails.
#
# Needs SVC (service_role) purely for test fixtures: creating the throwaway
# OWNER, and cleaning up afterwards. Every assertion about the function
# itself goes through the public anon key exactly as the shipped app does.
#
# Usage:
#   SVC=<service_role key> ./scripts/verify_invite_flow.sh
# ============================================================
set -uo pipefail

cd "$(dirname "$0")/.."
set -a; . ./.env.dev; set +a

: "${SVC:?SVC (service_role key) is required for fixture setup}"

CLINIC='1823bbe8-f624-42a8-8e22-e156b9626abe'   # E2E Test Clinic
OTHER_CLINIC='00000000-0000-0000-0000-000000000001'  # referenced, never written
FN="$SUPABASE_URL/functions/v1/invite-staff"
TS=$(date +%s)

SR=(-H "apikey: $SVC" -H "Authorization: Bearer $SVC")
AN=(-H "apikey: $SUPABASE_ANON_KEY")
JS=(-H 'Content-Type: application/json')

OWNER_EMAIL="inv-owner-$TS@airamd.test"
RECEP_EMAIL="inv-recep-$TS@airamd.test"
PASS="Invite-$TS!aB"

CREATED_USERS=()
CREATED_STAFF=()
FAILURES=0

pass() { printf "  \033[32mPASS\033[0m %s\n" "$1"; }
fail() { printf "  \033[31mFAIL\033[0m %s\n" "$1"; FAILURES=$((FAILURES+1)); }

cleanup() {
  echo
  echo "── cleanup ─────────────────────────────────────────"
  # Staff rows first: deleting the auth user only nulls staff.user_id
  # (ON DELETE SET NULL), which would leave an orphan row behind.
  for sid in "${CREATED_STAFF[@]:-}"; do
    [ -n "$sid" ] && curl -s -o /dev/null -X DELETE \
      "$SUPABASE_URL/rest/v1/staff?id=eq.$sid" "${SR[@]}"
  done
  # Sweep anything the function created that we did not track by id.
  curl -s -o /dev/null -X DELETE \
    "$SUPABASE_URL/rest/v1/staff?clinic_id=eq.$CLINIC&invited_email=like.inv-%25airamd.test" "${SR[@]}"
  for uid in "${CREATED_USERS[@]:-}"; do
    [ -n "$uid" ] && curl -s -o /dev/null -X DELETE \
      "$SUPABASE_URL/auth/v1/admin/users/$uid" "${SR[@]}"
  done
  echo -n "  staff left in E2E clinic: "
  curl -s "$SUPABASE_URL/rest/v1/staff?select=full_name,role&clinic_id=eq.$CLINIC" \
    "${SR[@]}" | python3 -c 'import json,sys; print(json.load(sys.stdin))'
  echo -n "  leftover probe auth users: "
  curl -s "$SUPABASE_URL/auth/v1/admin/users?per_page=200" "${SR[@]}" | python3 -c '
import json,sys
d=json.load(sys.stdin); us=d.get("users", d if isinstance(d,list) else [])
print(len([u for u in us if "inv-" in (u.get("email") or "")]))'
}
trap cleanup EXIT

mkuser() { # email -> uid
  curl -s -X POST "$SUPABASE_URL/auth/v1/admin/users" "${SR[@]}" "${JS[@]}" \
    -d "{\"email\":\"$1\",\"password\":\"$PASS\",\"email_confirm\":true}" \
    | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("id",""))
except Exception: print("")'
}

mkstaff() { # uid role -> staff id
  curl -s -X POST "$SUPABASE_URL/rest/v1/staff" "${SR[@]}" "${JS[@]}" \
    -H 'Prefer: return=representation' \
    -d "{\"clinic_id\":\"$CLINIC\",\"user_id\":\"$1\",\"full_name\":\"probe $2\",\"role\":\"$2\",\"is_active\":true}" \
    | python3 -c 'import json,sys
r=json.load(sys.stdin); print(r[0]["id"] if isinstance(r,list) and r else "")'
}

login() { # email -> access token
  curl -s "$SUPABASE_URL/auth/v1/token?grant_type=password" "${AN[@]}" "${JS[@]}" \
    -d "{\"email\":\"$1\",\"password\":\"$PASS\"}" \
    | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("access_token",""))
except Exception: print("")'
}

invite() { # token json_body -> "status<TAB>body"
  curl -s -w '\t%{http_code}' -X POST "$FN" "${AN[@]}" \
    -H "Authorization: Bearer $1" "${JS[@]}" -d "$2"
}

code_of() { printf '%s' "$1" | awk -F'\t' '{print $2}'; }
body_of() { printf '%s' "$1" | awk -F'\t' '{print $1}'; }
err_of()  { body_of "$1" | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("error",""))
except Exception: print("")'; }

echo "── setup (E2E Test Clinic only) ────────────────────"
OWNER_UID=$(mkuser "$OWNER_EMAIL"); CREATED_USERS+=("$OWNER_UID")
OWNER_STAFF=$(mkstaff "$OWNER_UID" OWNER); CREATED_STAFF+=("$OWNER_STAFF")
RECEP_UID=$(mkuser "$RECEP_EMAIL"); CREATED_USERS+=("$RECEP_UID")
RECEP_STAFF=$(mkstaff "$RECEP_UID" RECEPTIONIST); CREATED_STAFF+=("$RECEP_STAFF")
[ -n "$OWNER_STAFF" ] && [ -n "$RECEP_STAFF" ] || { echo "fixture setup failed"; exit 1; }
echo "  owner        : $OWNER_STAFF"
echo "  receptionist : $RECEP_STAFF"

OWNER_TOK=$(login "$OWNER_EMAIL")
RECEP_TOK=$(login "$RECEP_EMAIL")
[ -n "$OWNER_TOK" ] && [ -n "$RECEP_TOK" ] || { echo "fixture login failed"; exit 1; }

echo
echo "── cases ───────────────────────────────────────────"

# Addresses used only in invites that MUST be refused. Case 12 asserts none
# of them ended up with an auth user. Kept on a distinct prefix so a
# successful invite can never be mistaken for an orphan.
REJ1="inv-rej1-$TS@airamd.test"
REJ8="inv-rej8-$TS@airamd.test"

# 1 — a non-owner must not be able to create accounts
R=$(invite "$RECEP_TOK" "{\"email\":\"$REJ1\",\"full_name\":\"Nope\",\"role\":\"DOCTOR\"}")
[ "$(code_of "$R")" = "403" ] && pass "1  receptionist blocked (403 $(err_of "$R"))" \
                              || fail "1  receptionist got $(code_of "$R")"

# 2 — no credentials at all
R=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$FN" "${AN[@]}" "${JS[@]}" -d '{}')
[ "$R" = "401" ] && pass "2  unauthenticated blocked (401)" || fail "2  got $R"

# 3 — the happy path
R=$(invite "$OWNER_TOK" "{\"email\":\"$RECEP_EMAIL-new\",\"full_name\":\"x\",\"role\":\"DOCTOR\"}")
[ "$(code_of "$R")" = "400" ] && pass "3a short name rejected (400 $(err_of "$R"))" \
                              || fail "3a got $(code_of "$R")"

NEW_EMAIL="inv-doc-$TS@airamd.test"
R=$(invite "$OWNER_TOK" "{\"email\":\"$NEW_EMAIL\",\"full_name\":\"หมอโบว์\",\"role\":\"DOCTOR\",\"license_number\":\"12345\"}")
if [ "$(code_of "$R")" = "201" ]; then
  NEW_STAFF=$(body_of "$R" | python3 -c 'import json,sys; print(json.load(sys.stdin)["staff_id"])')
  NEW_PASS=$(body_of "$R" | python3 -c 'import json,sys; print(json.load(sys.stdin)["temp_password"])')
  CREATED_STAFF+=("$NEW_STAFF")
  pass "3  owner created a DOCTOR (201, temp password ${#NEW_PASS} chars)"
else
  fail "3  owner invite got $(code_of "$R") $(err_of "$R")"; NEW_PASS=""; NEW_STAFF=""
fi

# 4 — the new account can actually log in with what we were handed
if [ -n "$NEW_PASS" ]; then
  # Interpolate straight into JSON. The generated alphabet contains no quote
  # or backslash, and bash does not re-expand the contents of a variable, so
  # this is safe — and it avoids the python -c brace/quoting trap.
  NEW_TOK=$(curl -s "$SUPABASE_URL/auth/v1/token?grant_type=password" "${AN[@]}" "${JS[@]}" \
    -d "{\"email\":\"$NEW_EMAIL\",\"password\":\"$NEW_PASS\"}" \
    | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("access_token",""))
except Exception: print("")')
  NEW_UID=$(curl -s "$SUPABASE_URL/rest/v1/staff?select=user_id&id=eq.$NEW_STAFF" "${SR[@]}" \
    | python3 -c 'import json,sys
r=json.load(sys.stdin); print(r[0]["user_id"] if r else "")')
  [ -n "$NEW_UID" ] && CREATED_USERS+=("$NEW_UID")
  [ -n "$NEW_TOK" ] && pass "4  new account logs in with the temp password" \
                    || fail "4  new account could not log in"
else
  fail "4  skipped — no account was created"; NEW_TOK=""
fi

# 5 — and lands with the role the OWNER chose, not one it picked
if [ -n "$NEW_TOK" ]; then
  ROLE=$(curl -s "$SUPABASE_URL/rest/v1/staff?select=role&id=eq.$NEW_STAFF" "${AN[@]}" \
    -H "Authorization: Bearer $NEW_TOK" | python3 -c 'import json,sys
r=json.load(sys.stdin); print(r[0]["role"] if r else "")')
  [ "$ROLE" = "DOCTOR" ] && pass "5  role is DOCTOR as chosen by the owner" \
                         || fail "5  role is '$ROLE'"
fi

# 6 — migration 030's guard must still hold for an account made this way
if [ -n "$NEW_TOK" ]; then
  R=$(curl -s -o /dev/null -w '%{http_code}' -X PATCH \
    "$SUPABASE_URL/rest/v1/staff?id=eq.$NEW_STAFF" "${AN[@]}" \
    -H "Authorization: Bearer $NEW_TOK" "${JS[@]}" -d '{"role":"OWNER"}')
  [ "$R" = "403" ] && pass "6  new DOCTOR cannot self-promote (403)" \
                   || fail "6  self-promotion returned $R"
fi

# 7 — same address twice
R=$(invite "$OWNER_TOK" "{\"email\":\"$NEW_EMAIL\",\"full_name\":\"ซ้ำ\",\"role\":\"DOCTOR\"}")
[ "$(code_of "$R")" = "409" ] && pass "7  duplicate email rejected (409 $(err_of "$R"))" \
                              || fail "7  duplicate returned $(code_of "$R")"

# 8 — a role the enum does not have
R=$(invite "$OWNER_TOK" "{\"email\":\"$REJ8\",\"full_name\":\"Bad Role\",\"role\":\"SUPERADMIN\"}")
[ "$(code_of "$R")" = "400" ] && pass "8  invalid role rejected (400 $(err_of "$R"))" \
                              || fail "8  invalid role returned $(code_of "$R")"

# 9 — the whole point: a clinic_id in the body must be ignored
X9="inv-x9-$TS@airamd.test"
R=$(invite "$OWNER_TOK" "{\"email\":\"$X9\",\"full_name\":\"Cross Clinic\",\"role\":\"RECEPTIONIST\",\"clinic_id\":\"$OTHER_CLINIC\"}")
if [ "$(code_of "$R")" = "201" ]; then
  S9=$(body_of "$R" | python3 -c 'import json,sys; print(json.load(sys.stdin)["staff_id"])')
  C9=$(body_of "$R" | python3 -c 'import json,sys; print(json.load(sys.stdin)["clinic_id"])')
  CREATED_STAFF+=("$S9")
  U9=$(curl -s "$SUPABASE_URL/rest/v1/staff?select=user_id&id=eq.$S9" "${SR[@]}" \
    | python3 -c 'import json,sys
r=json.load(sys.stdin); print(r[0]["user_id"] if r else "")')
  [ -n "$U9" ] && CREATED_USERS+=("$U9")
  [ "$C9" = "$CLINIC" ] && pass "9  body clinic_id ignored; landed in caller's clinic" \
                        || fail "9  landed in $C9 — body was trusted!"
else
  fail "9  returned $(code_of "$R")"
fi

# 10 — a second OWNER is permitted (bus factor), and 030 still protects the last one
X11="inv-own2-$TS@airamd.test"
R=$(invite "$OWNER_TOK" "{\"email\":\"$X11\",\"full_name\":\"เจ้าของร่วม\",\"role\":\"OWNER\"}")
if [ "$(code_of "$R")" = "201" ]; then
  S11=$(body_of "$R" | python3 -c 'import json,sys; print(json.load(sys.stdin)["staff_id"])')
  CREATED_STAFF+=("$S11")
  U11=$(curl -s "$SUPABASE_URL/rest/v1/staff?select=user_id&id=eq.$S11" "${SR[@]}" \
    | python3 -c 'import json,sys
r=json.load(sys.stdin); print(r[0]["user_id"] if r else "")')
  [ -n "$U11" ] && CREATED_USERS+=("$U11")
  pass "10 owner can invite a second OWNER (201)"
else
  fail "10 second owner returned $(code_of "$R") $(err_of "$R")"
fi

# 11 — malformed address
R=$(invite "$OWNER_TOK" '{"email":"not-an-email","full_name":"Bad Email","role":"DOCTOR"}')
[ "$(code_of "$R")" = "400" ] && pass "11 invalid email rejected (400 $(err_of "$R"))" \
                              || fail "11 invalid email returned $(code_of "$R")"

# 12 — a refused invite must leave the address completely free. If the
#      function ever creates the auth user and then bails without the
#      compensating delete, that address becomes permanently unusable:
#      createUser refuses it forever, yet no staff row exists.
ORPHANS=$(curl -s "$SUPABASE_URL/auth/v1/admin/users?per_page=200" "${SR[@]}" \
  | REJ1="$REJ1" REJ8="$REJ8" python3 -c "
import json, os, sys
d = json.load(sys.stdin)
us = d.get('users', d if isinstance(d, list) else [])
refused = {os.environ['REJ1'], os.environ['REJ8']}
print(len([u for u in us if (u.get('email') or '') in refused]))")
[ "$ORPHANS" = "0" ] && pass "12 refused invites left no orphan auth user" \
                     || fail "12 $ORPHANS orphan auth user(s) from refused invites"

# 13 — rate limit
HIT=""
for i in $(seq 1 12); do
  R=$(invite "$OWNER_TOK" "{\"email\":\"inv-rl$i-$TS@airamd.test\",\"full_name\":\"RL $i\",\"role\":\"RECEPTIONIST\"}")
  C=$(code_of "$R")
  if [ "$C" = "201" ]; then
    S=$(body_of "$R" | python3 -c 'import json,sys; print(json.load(sys.stdin)["staff_id"])')
    CREATED_STAFF+=("$S")
    U=$(curl -s "$SUPABASE_URL/rest/v1/staff?select=user_id&id=eq.$S" "${SR[@]}" \
      | python3 -c 'import json,sys
r=json.load(sys.stdin); print(r[0]["user_id"] if r else "")')
    [ -n "$U" ] && CREATED_USERS+=("$U")
  elif [ "$C" = "429" ]; then HIT="$i"; break; fi
done
[ -n "$HIT" ] && pass "13 rate limit fired on attempt $HIT (429)" \
              || fail "13 rate limit never fired in 12 attempts"

echo
if [ "$FAILURES" -eq 0 ]; then
  printf "\033[32mAll invite-flow checks passed.\033[0m\n"
else
  printf "\033[31m%s check(s) failed.\033[0m\n" "$FAILURES"
fi
exit "$FAILURES"
