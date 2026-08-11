import 'enums.dart';

/// Why a [StaffInvite] cannot be sent yet.
///
/// Mirrors the checks the `invite-staff` Edge Function performs, so the user
/// gets a field-level message instead of a round trip ending in a bare 400.
enum StaffInviteError { invalidEmail, invalidName }

/// A request to create a login account plus a staff row, in one call.
///
/// Deliberately does NOT carry `clinic_id`, `user_id` or `is_active`. The
/// Edge Function derives the clinic from the caller's verified JWT via
/// `owner_can_invite()` and sets the rest itself. Anything this class sent
/// for those fields would be ignored — including them would only tempt a
/// future maintainer into trusting client-supplied values.
class StaffInvite {
  final String email;
  final String fullName;
  final StaffRole role;
  final String? nickname;
  final String? licenseNumber;

  const StaffInvite({
    required this.email,
    required this.fullName,
    required this.role,
    this.nickname,
    this.licenseNumber,
  });

  static final RegExp _emailPattern = RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$');

  /// The address as it will be sent and stored: trimmed and lower-cased.
  ///
  /// Normalising here rather than at the call site matters because the same
  /// string is used to create the auth user AND to fill `staff.invited_email`.
  /// A trailing space in one but not the other used to be the whole reason a
  /// staff row could exist that nobody could ever log in to.
  String get normalisedEmail => email.trim().toLowerCase();

  StaffInviteError? validationError() {
    if (!_emailPattern.hasMatch(normalisedEmail)) {
      return StaffInviteError.invalidEmail;
    }
    if (fullName.trim().length < 2) return StaffInviteError.invalidName;
    return null;
  }

  Map<String, dynamic> toJson() {
    final nick = nickname?.trim();
    final license = licenseNumber?.trim();
    return {
      'email': normalisedEmail,
      'full_name': fullName.trim(),
      'role': role.dbValue,
      if (nick != null && nick.isNotEmpty) 'nickname': nick,
      if (license != null && license.isNotEmpty) 'license_number': license,
    };
  }
}

/// What the Edge Function returns after creating the account.
///
/// [tempPassword] is shown to the OWNER once and never persisted anywhere —
/// not in the database, not in logs, not in this object beyond the lifetime
/// of the dialog that displays it.
class InviteResult {
  final String staffId;
  final String clinicId;
  final StaffRole role;
  final String email;
  final String tempPassword;

  const InviteResult({
    required this.staffId,
    required this.clinicId,
    required this.role,
    required this.email,
    required this.tempPassword,
  });

  factory InviteResult.fromJson(Map<String, dynamic> json) => InviteResult(
        staffId: json['staff_id'] as String,
        clinicId: json['clinic_id'] as String,
        role: StaffRole.fromDb(json['role'] as String?),
        email: json['email'] as String,
        tempPassword: json['temp_password'] as String? ?? '',
      );
}
