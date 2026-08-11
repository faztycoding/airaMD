// supabase/functions/invite-staff/index.ts
//
// Creates an auth user AND its staff row for a clinic. Callable only by an
// active OWNER of that clinic.
//
// Public sign-up is disabled on this project, so this is the only way a new
// staff member can get an account. It is therefore the most privileged code
// in the system: it runs with service_role and bypasses RLS completely.
// Every guard below exists because RLS is NOT protecting us here.
//
// Non-obvious invariants, each of which has a matching case in
// scripts/verify_invite_flow.sh:
//
//   * The clinic comes from owner_can_invite(caller_uid), never from the
//     request body. A caller who posts someone else's clinic_id gets their
//     own clinic, not the one they asked for.
//   * If the staff INSERT fails after the auth user was created, the auth
//     user is deleted again. Without that compensating delete the address is
//     permanently burned: createUser refuses it next time, but no staff row
//     exists, so the person logs in and sees nothing.
//   * Every "this address is taken" outcome returns one generic 409 so the
//     endpoint cannot be used to enumerate which emails have accounts.
//   * service_role is read from Deno.env only. CI fails the build if key
//     material appears anywhere in the repo.
// Fully-qualified npm: specifier on purpose. The Management API deploy path
// uploads a single file with no import map, so a bare "@supabase/supabase-js"
// specifier cannot resolve and the function dies with BOOT_ERROR at startup.
import { createClient } from "npm:@supabase/supabase-js@2.58.0";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, content-type, apikey",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const ROLES = ["OWNER", "DOCTOR", "RECEPTIONIST"] as const;
type Role = (typeof ROLES)[number];

// Per clinic, per hour. A stolen owner session should not be able to mint
// accounts in bulk before anyone notices.
const MAX_INVITES_PER_HOUR = 10;

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, "Content-Type": "application/json" },
  });
}

// Ambiguous glyphs (0/O, 1/l/I) are excluded: this password is read aloud
// across a desk or typed from a screenshot, so O-versus-zero costs a support
// call. 14 chars from a 56-char alphabet is ~81 bits, well past the 8-char
// server minimum.
function tempPassword(): string {
  const alphabet =
    "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789";
  const specials = "!@#$%&*";
  const bytes = crypto.getRandomValues(new Uint8Array(14));
  let out = "";
  for (let i = 0; i < 12; i++) out += alphabet[bytes[i] % alphabet.length];
  out += specials[bytes[12] % specials.length];
  out += String(bytes[13] % 10);
  return out;
}

function isEmail(value: string): boolean {
  return /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(value);
}

Deno.serve(async (req: Request): Promise<Response> => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);

  const url = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !serviceKey) return json({ error: "misconfigured" }, 500);

  const jwt = (req.headers.get("Authorization") ?? "").replace(
    /^Bearer\s+/i,
    "",
  );
  if (!jwt) return json({ error: "unauthenticated" }, 401);

  const admin = createClient(url, serviceKey, {
    auth: { autoRefreshToken: false, persistSession: false },
  });

  // ─── 1. Who is calling? ──────────────────────────────────
  // Verified against GoTrue rather than decoded locally, so an expired or
  // forged token cannot get past this line.
  const { data: caller, error: callerErr } = await admin.auth.getUser(jwt);
  if (callerErr || !caller?.user) return json({ error: "unauthenticated" }, 401);

  // ─── 2. What are they allowed to do? ─────────────────────
  // Answer comes from the database, not the request.
  const { data: clinicId, error: roleErr } = await admin.rpc(
    "owner_can_invite",
    { p_uid: caller.user.id },
  );
  if (roleErr) return json({ error: "authorization_failed" }, 500);
  if (!clinicId) return json({ error: "forbidden" }, 403);

  // ─── 3. Validate the payload ─────────────────────────────
  let body: Record<string, unknown>;
  try {
    body = await req.json();
  } catch {
    return json({ error: "invalid_json" }, 400);
  }

  const email = String(body.email ?? "").trim().toLowerCase();
  const fullName = String(body.full_name ?? "").trim();
  const role = String(body.role ?? "") as Role;
  const nicknameRaw = String(body.nickname ?? "").trim();
  const licenseRaw = String(body.license_number ?? "").trim();
  const nickname = nicknameRaw.length > 0 ? nicknameRaw : null;
  const licenseNumber = licenseRaw.length > 0 ? licenseRaw : null;

  if (!isEmail(email)) return json({ error: "invalid_email" }, 400);
  if (fullName.length < 2) return json({ error: "invalid_full_name" }, 400);
  if (!ROLES.includes(role)) return json({ error: "invalid_role" }, 400);

  // ─── 4. Rate limit ───────────────────────────────────────
  const since = new Date(Date.now() - 3600_000).toISOString();
  const { count, error: countErr } = await admin
    .from("staff")
    .select("id", { count: "exact", head: true })
    .eq("clinic_id", clinicId)
    .gte("created_at", since);
  if (countErr) return json({ error: "rate_check_failed" }, 500);
  if ((count ?? 0) >= MAX_INVITES_PER_HOUR) {
    return json({ error: "rate_limited" }, 429);
  }

  // ─── 5. Create the auth user ─────────────────────────────
  const password = tempPassword();
  const { data: created, error: createErr } = await admin.auth.admin
    .createUser({
      email,
      password,
      email_confirm: true,
      user_metadata: { full_name: fullName, invited_by: caller.user.id },
    });

  if (createErr || !created?.user) {
    const msg = (createErr?.message ?? "").toLowerCase();
    if (
      msg.includes("already") || msg.includes("registered") ||
      msg.includes("exists") || msg.includes("duplicate")
    ) {
      return json({ error: "email_taken" }, 409);
    }
    return json({ error: "create_user_failed" }, 500);
  }

  // ─── 6. Create the staff row ─────────────────────────────
  // user_id is set immediately, so there is no claim step and no way for a
  // mistyped address to produce a staff row nobody can log in to.
  const { data: staffRow, error: staffErr } = await admin
    .from("staff")
    .insert({
      clinic_id: clinicId,
      user_id: created.user.id,
      full_name: fullName,
      nickname,
      role,
      license_number: licenseNumber,
      invited_email: email,
      is_active: true,
    })
    .select("id, role")
    .single();

  if (staffErr || !staffRow) {
    // Compensating action — see the header comment.
    await admin.auth.admin.deleteUser(created.user.id);
    return json({ error: "create_staff_failed" }, 500);
  }

  // ─── 7. Audit ────────────────────────────────────────────
  // audit_logs.user_id references staff(id), not auth.users(id) — storing
  // the auth uid here is the FK bug migration 029 had to fix.
  // Never fail the request over bookkeeping.
  try {
    await admin.from("audit_logs").insert({
      clinic_id: clinicId,
      user_id: staffRow.id,
      action: "STAFF_INVITED",
      entity_type: "staff",
      entity_id: staffRow.id,
      new_data: { email, role, invited_by: caller.user.id },
      timestamp: new Date().toISOString(),
    });
  } catch (_) {
    // ignore
  }

  return json({
    staff_id: staffRow.id,
    clinic_id: clinicId,
    role: staffRow.role,
    email,
    temp_password: password,
  }, 201);
});
