import 'package:supabase_flutter/supabase_flutter.dart';
import '../models/models.dart';
import '../services/logger_service.dart';
import 'base_repository.dart';

class StaffRepository extends BaseRepository {
  StaffRepository(SupabaseClient client) : super(client, 'staff');

  Future<List<Staff>> list({
    required String clinicId,
    bool activeOnly = true,
  }) async {
    var query = client
        .from(tableName)
        .select()
        .eq('clinic_id', clinicId);

    if (activeOnly) query = query.eq('is_active', true);

    final data = await query.order('full_name', ascending: true);
    return data.map(Staff.fromJson).toList();
  }

  Future<Staff?> get(String id) async {
    final data = await getById(id);
    return data != null ? Staff.fromJson(data) : null;
  }

  Future<Staff> create(Staff staff) async {
    final data = await insert(staff.toInsertJson());
    return Staff.fromJson(data);
  }

  Future<Staff> updateStaff(Staff staff) async {
    final data = await update(staff.id, staff.toUpdateJson());
    return Staff.fromJson(data);
  }

  /// Claim the staff row an OWNER pre-created for this account's email.
  ///
  /// Backed by the `claim_staff_invitation()` RPC (migration 030). Role and
  /// clinic come from the row the OWNER created — the client cannot choose
  /// either, which is what makes this safe to expose to `authenticated`.
  ///
  /// Returns null when no pending invitation matches the signed-in email.
  Future<Staff?> claimInvitation() async {
    final result = await client.rpc('claim_staff_invitation');
    if (result is! List || result.isEmpty) return null;

    final row = result.first;
    if (row is! Map) return null;

    final staffId = row['staff_id'] as String?;
    return staffId != null ? get(staffId) : null;
  }

  /// Get the current logged-in staff member.
  ///
  /// When the account has no membership yet, this attempts to claim a
  /// pending invitation once. That covers the "OWNER added me, then I signed
  /// up" flow without needing an admin key anywhere in the stack.
  Future<Staff?> getCurrentStaff() async {
    final userId = client.auth.currentUser?.id;
    if (userId == null) return null;

    final data = await client
        .from(tableName)
        .select()
        .eq('user_id', userId)
        .eq('is_active', true)
        .maybeSingle();

    if (data != null) return Staff.fromJson(data);

    try {
      return await claimInvitation();
    } catch (e) {
      // Never hard-fail the auth path: callers treat null as "no clinic
      // membership" and render the appropriate screen. Surfacing the reason
      // matters though — a silent null here is what made the original
      // "staff added but cannot log in" bug so hard to diagnose.
      Log.w('StaffRepo', 'claim_staff_invitation failed: $e');
      return null;
    }
  }

  /// Get doctors only.
  Future<List<Staff>> getDoctors(String clinicId) async {
    final data = await client
        .from(tableName)
        .select()
        .eq('clinic_id', clinicId)
        .eq('role', StaffRole.doctor.dbValue)
        .eq('is_active', true)
        .order('full_name', ascending: true);
    return data.map(Staff.fromJson).toList();
  }
}
