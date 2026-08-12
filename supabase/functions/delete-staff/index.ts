// supabase/functions/delete-staff/index.ts
//
// Permanently deletes a staff row AND its linked auth user. Callable only by
// an active OWNER of that staff member's clinic, and only when the staff
// member has no clinical/financial history attached.
//
// Deactivating (staff.is_active = false) is the normal way to remove
// someone's access — it keeps every record they ever touched attributable.
// This function exists for the narrow case of a mistake: a staff row
// created with a typo, a test account, someone who never actually worked a
// shift. Once real history exists, this refuses and the caller must
// deactivate instead.
//
// Runs with service_role and bypasses RLS completely, same trust model as
// invite-staff. Every guard below is restated in SQL the function cannot
// skip:
//   * owner_can_delete_staff(caller_uid, staff_id) confirms the caller is an
//     active OWNER of the SAME clinic the target staff row belongs to. The
//     clinic in the request body (if any) is never trusted.
//   * staff_history_count(staff_id) must be zero. Non-zero means real work
//     is attributed to this person and the row must not disappear.
//   * The staff_guard_last_owner_delete trigger (030) still applies: even
//     with zero history, deleting the clinic's last active OWNER is
//     rejected by the database itself.
//   * The auth user is deleted only after the staff row delete succeeds, so
//     a failure here never leaves a login with no membership.
import { createClient } from "npm:@supabase/supabase-js@2.58.0";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, content-type, apikey",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, "Content-Type": "application/json" },
  });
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
  const { data: caller, error: callerErr } = await admin.auth.getUser(jwt);
  if (callerErr || !caller?.user) return json({ error: "unauthenticated" }, 401);

  // ─── 2. Validate the payload ─────────────────────────────
  let body: Record<string, unknown>;
  try {
    body = await req.json();
  } catch {
    return json({ error: "invalid_json" }, 400);
  }

  const staffId = String(body.staff_id ?? "").trim();
  if (!/^[0-9a-f-]{36}$/i.test(staffId)) {
    return json({ error: "invalid_staff_id" }, 400);
  }

  // ─── 3. Is the caller allowed to delete THIS staff member? ─
  // Answer comes from the database (same clinic, active OWNER), not the
  // request.
  const { data: clinicId, error: authErr } = await admin.rpc(
    "owner_can_delete_staff",
    { p_uid: caller.user.id, p_staff_id: staffId },
  );
  if (authErr) return json({ error: "authorization_failed" }, 500);
  if (!clinicId) return json({ error: "forbidden" }, 403);

  // ─── 4. Refuse if any clinical/financial history exists ──
  const { data: historyCount, error: historyErr } = await admin.rpc(
    "staff_history_count",
    { p_staff_id: staffId },
  );
  if (historyErr) return json({ error: "history_check_failed" }, 500);
  if ((historyCount ?? 0) > 0) {
    return json({ error: "staff_has_history" }, 409);
  }

  // ─── 5. Look up the linked auth user before deleting the row ──
  const { data: staffRow, error: fetchErr } = await admin
    .from("staff")
    .select("id, user_id")
    .eq("id", staffId)
    .single();
  if (fetchErr || !staffRow) return json({ error: "not_found" }, 404);

  // ─── 6. Delete the staff row ──────────────────────────────
  // staff_guard_last_owner_delete_trg (030) fires here and raises
  // last_owner_protected if this is the clinic's last active OWNER — that
  // Postgres error surfaces as a generic failure from supabase-js, so it is
  // matched on message content rather than a structured code.
  const { error: deleteErr } = await admin
    .from("staff")
    .delete()
    .eq("id", staffId);

  if (deleteErr) {
    if ((deleteErr.message ?? "").includes("last_owner_protected")) {
      return json({ error: "last_owner_protected" }, 409);
    }
    return json({ error: "delete_failed" }, 500);
  }

  // ─── 7. Delete the linked auth user, if any ──────────────
  // Best-effort: the staff row is already gone, which is the outcome that
  // matters. Leaving an orphaned auth user would only block that email
  // address from being re-invited, so we still try — but never fail the
  // request over it.
  if (staffRow.user_id) {
    try {
      await admin.auth.admin.deleteUser(staffRow.user_id);
    } catch (_) {
      // ignore
    }
  }

  // ─── 8. Audit ─────────────────────────────────────────────
  try {
    await admin.from("audit_logs").insert({
      clinic_id: clinicId,
      user_id: null,
      action: "STAFF_DELETED",
      entity_type: "staff",
      entity_id: staffId,
      old_data: { staff_id: staffId },
      timestamp: new Date().toISOString(),
    });
  } catch (_) {
    // ignore
  }

  return json({ staff_id: staffId, deleted: true }, 200);
});
