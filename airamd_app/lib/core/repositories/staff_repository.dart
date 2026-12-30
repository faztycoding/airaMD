import 'package:supabase_flutter/supabase_flutter.dart';
import '../models/models.dart';
import '../services/logger_service.dart';
import 'base_repository.dart';
import 'repository_exceptions.dart';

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

  /// Create a login account AND its staff row in one call, as an OWNER.
  ///
  /// Backed by the `invite-staff` Edge Function. Public sign-up is disabled
  /// on this project, so this is the only way a new staff member can get an
  /// account without someone opening the Supabase dashboard.
  ///
  /// The function derives the clinic and verifies OWNER from the caller's
  /// JWT — nothing this method sends can influence which clinic the new
  /// member lands in, or grant a role the caller is not entitled to give.
  ///
  /// Returns the created member plus a one-time temporary password. That
  /// password is not stored anywhere and cannot be fetched again; show it
  /// once and let the person change it in Settings → Security, or have them
  /// use "forgot password" so nobody else ever sees it.
  ///
  /// Throws [DomainValidationException] for a bad email or name,
  /// [ForbiddenException] when the caller is not an active OWNER,
  /// [EmailAlreadyInUseException] when the address is taken, and
  /// [RateLimitedException] when the clinic has invited too many people
  /// in the last hour.
  Future<InviteResult> inviteStaff(StaffInvite invite) async {
    final invalid = invite.validationError();
    if (invalid != null) {
      throw DomainValidationException(invalid.name);
    }

    final FunctionResponse res;
    try {
      res = await client.functions.invoke(
        'invite-staff',
        body: invite.toJson(),
      );
    } on FunctionException catch (e) {
      throw _mapInviteFailure(e.status, e.details, e);
    } on Exception catch (e) {
      if (BaseRepository.looksLikeNetworkError(e)) rethrow;
      throw UnknownRepositoryException('invite_failed: $e', e);
    }

    if (res.status < 200 || res.status >= 300) {
      throw _mapInviteFailure(res.status, res.data, null);
    }

    final data = res.data;
    if (data is! Map) {
      throw const UnknownRepositoryException('invite_bad_response');
    }
    return InviteResult.fromJson(Map<String, dynamic>.from(data));
  }

  /// Translate the Edge Function's status + error code into a typed failure.
  ///
  /// Matching on the status code first (not the message text) keeps this
  /// stable if the function's wording changes.
  static RepositoryException _mapInviteFailure(
    int status,
    Object? payload,
    Object? cause,
  ) {
    final code = payload is Map ? '${payload['error'] ?? ''}' : '$payload';
    return switch (status) {
      401 => const MissingContextException('session'),
      403 => ForbiddenException(code.isEmpty ? 'forbidden' : code, cause),
      409 => EmailAlreadyInUseException(cause),
      429 => RateLimitedException(cause),
      400 => DomainValidationException(code.isEmpty ? 'invalid' : code, cause),
      _ => UnknownRepositoryException(
          code.isEmpty ? 'invite_failed_$status' : code, cause),
    };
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

  /// Permanently delete a staff member's login and staff row.
  ///
  /// Backed by the `delete-staff` Edge Function. Only allowed when the
  /// staff member has zero clinical/financial history attached — anyone
  /// who has touched a treatment, appointment, charge, inventory move, or
  /// message must be deactivated instead (see [updateStaff] with
  /// `isActive: false`), so their existing records keep an owner.
  ///
  /// Throws [ForbiddenException] when the caller is not an active OWNER of
  /// this staff member's clinic, [StaffHasHistoryException] when the staff
  /// member has history and must be deactivated instead, and
  /// [LastOwnerException] when this is the clinic's last active OWNER.
  Future<void> deleteStaff(String staffId) async {
    final FunctionResponse res;
    try {
      res = await client.functions.invoke(
        'delete-staff',
        body: {'staff_id': staffId},
      );
    } on FunctionException catch (e) {
      throw _mapDeleteFailure(e.status, e.details, e);
    } on Exception catch (e) {
      if (BaseRepository.looksLikeNetworkError(e)) rethrow;
      throw UnknownRepositoryException('delete_failed: $e', e);
    }

    if (res.status < 200 || res.status >= 300) {
      throw _mapDeleteFailure(res.status, res.data, null);
    }
  }

  static RepositoryException _mapDeleteFailure(
    int status,
    Object? payload,
    Object? cause,
  ) {
    final code = payload is Map ? '${payload['error'] ?? ''}' : '$payload';
    if (status == 409 && code == 'last_owner_protected') {
      return LastOwnerException(cause);
    }
    if (status == 409 && code == 'staff_has_history') {
      return StaffHasHistoryException(cause);
    }
    return switch (status) {
      401 => const MissingContextException('session'),
      403 => ForbiddenException(code.isEmpty ? 'forbidden' : code, cause),
      404 => NotFoundException('staff', cause),
      _ => UnknownRepositoryException(
          code.isEmpty ? 'delete_failed_$status' : code, cause),
    };
  }

  /// Get active staff who can be the treating doctor: DOCTOR and OWNER.
  ///
  /// The OWNER is a clinical role here too (license number required, can
  /// write treatment records), so leaving them out makes a record they
  /// treated show an empty doctor field when it is edited.
  Future<List<Staff>> getDoctors(String clinicId) async {
    final data = await client
        .from(tableName)
        .select()
        .eq('clinic_id', clinicId)
        .inFilter('role', [
          StaffRole.doctor.dbValue,
          StaffRole.owner.dbValue,
        ])
        .eq('is_active', true)
        .order('full_name', ascending: true);
    return data.map(Staff.fromJson).toList();
  }
}
