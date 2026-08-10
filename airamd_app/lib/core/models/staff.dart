import 'enums.dart';

class Staff {
  final String id;
  final String clinicId;
  final String? userId;
  final String fullName;
  final String? nickname;
  final StaffRole role;
  final double? baseSalary;
  final bool isActive;
  final String? pinHash;
  final String? avatarUrl;
  /// Medical license number (เลข ว.) — stored as nullable text so
  /// non-clinical staff (e.g. receptionists) need not provide one.
  final String? licenseNumber;

  /// Email the OWNER invited for this row. The invitee signs up with this
  /// address and `claim_staff_invitation()` (migration 030) links their
  /// auth user into [userId]. Null once the person was added manually
  /// without an invitation.
  final String? invitedEmail;
  final DateTime? createdAt;
  final DateTime? updatedAt;

  /// True while the row is a pending invitation — created by the OWNER but
  /// not yet linked to an auth account, so the person cannot log in yet.
  bool get isPendingInvitation => userId == null && invitedEmail != null;

  const Staff({
    required this.id,
    required this.clinicId,
    this.userId,
    required this.fullName,
    this.nickname,
    this.role = StaffRole.doctor,
    this.baseSalary,
    this.isActive = true,
    this.pinHash,
    this.avatarUrl,
    this.licenseNumber,
    this.invitedEmail,
    this.createdAt,
    this.updatedAt,
  });

  factory Staff.fromJson(Map<String, dynamic> json) => Staff(
        id: json['id'] as String,
        clinicId: json['clinic_id'] as String,
        userId: json['user_id'] as String?,
        fullName: json['full_name'] as String,
        nickname: json['nickname'] as String?,
        role: StaffRole.fromDb(json['role'] as String?),
        baseSalary: (json['base_salary'] as num?)?.toDouble(),
        isActive: json['is_active'] as bool? ?? true,
        pinHash: json['pin_hash'] as String?,
        avatarUrl: json['avatar_url'] as String?,
        licenseNumber: json['license_number'] as String?,
        invitedEmail: json['invited_email'] as String?,
        createdAt: json['created_at'] != null
            ? DateTime.tryParse(json['created_at'].toString())
            : null,
        updatedAt: json['updated_at'] != null
            ? DateTime.tryParse(json['updated_at'].toString())
            : null,
      );

  Map<String, dynamic> toInsertJson() => {
        'clinic_id': clinicId,
        if (userId != null) 'user_id': userId,
        'full_name': fullName,
        if (nickname != null) 'nickname': nickname,
        'role': role.dbValue,
        if (baseSalary != null) 'base_salary': baseSalary,
        'is_active': isActive,
        if (pinHash != null) 'pin_hash': pinHash,
        if (avatarUrl != null) 'avatar_url': avatarUrl,
        if (licenseNumber != null) 'license_number': licenseNumber,
        if (invitedEmail != null) 'invited_email': invitedEmail,
      };

  Map<String, dynamic> toUpdateJson() => {
        'full_name': fullName,
        'nickname': nickname,
        'role': role.dbValue,
        'base_salary': baseSalary,
        'is_active': isActive,
        'pin_hash': pinHash,
        'avatar_url': avatarUrl,
        'license_number': licenseNumber,
        'invited_email': invitedEmail,
      };

  Staff copyWith({
    String? id,
    String? clinicId,
    String? userId,
    String? fullName,
    String? nickname,
    StaffRole? role,
    double? baseSalary,
    bool? isActive,
    String? pinHash,
    String? avatarUrl,
    String? licenseNumber,
    String? invitedEmail,
  }) =>
      Staff(
        id: id ?? this.id,
        clinicId: clinicId ?? this.clinicId,
        userId: userId ?? this.userId,
        fullName: fullName ?? this.fullName,
        nickname: nickname ?? this.nickname,
        role: role ?? this.role,
        baseSalary: baseSalary ?? this.baseSalary,
        isActive: isActive ?? this.isActive,
        pinHash: pinHash ?? this.pinHash,
        avatarUrl: avatarUrl ?? this.avatarUrl,
        licenseNumber: licenseNumber ?? this.licenseNumber,
        invitedEmail: invitedEmail ?? this.invitedEmail,
        createdAt: createdAt,
        updatedAt: updatedAt,
      );
}
