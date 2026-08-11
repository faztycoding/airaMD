import 'package:flutter_test/flutter_test.dart';
import 'package:airamd/core/models/models.dart';

/// Pins the request/response contract between `StaffRepository.inviteStaff`
/// and the `invite-staff` Edge Function.
///
/// The function reads each field by exact key (`body.full_name`,
/// `body.license_number`, ...). A rename on the Dart side does not fail to
/// compile — it degrades into "field silently ignored, staff created with
/// missing data", which is far worse than a build error. These tests are the
/// build error.
void main() {
  group('StaffInvite request payload', () {
    test('uses the exact keys the edge function reads', () {
      final payload = const StaffInvite(
        email: 'bow@clinic.com',
        fullName: 'หมอโบว์',
        role: StaffRole.doctor,
        licenseNumber: '12345',
        nickname: 'โบว์',
      ).toJson();

      expect(payload['email'], 'bow@clinic.com');
      expect(payload['full_name'], 'หมอโบว์');
      expect(payload['role'], 'DOCTOR');
      expect(payload['license_number'], '12345');
      expect(payload['nickname'], 'โบว์');
    });

    test('never sends clinic_id — the function derives it from the JWT', () {
      // Sending it would be harmless (the function ignores it) but including
      // it invites a future reader to think it matters, and to "fix" the
      // function by trusting it.
      final payload = const StaffInvite(
        email: 'a@b.com',
        fullName: 'Someone',
        role: StaffRole.receptionist,
      ).toJson();

      expect(payload.containsKey('clinic_id'), isFalse);
      expect(payload.containsKey('user_id'), isFalse);
      expect(payload.containsKey('is_active'), isFalse);
    });

    test('normalises the email so a stray space or capital cannot orphan a row',
        () {
      final payload = const StaffInvite(
        email: '  Bow@Clinic.COM ',
        fullName: 'หมอโบว์',
        role: StaffRole.doctor,
      ).toJson();

      expect(payload['email'], 'bow@clinic.com');
    });

    test('omits optional fields when blank instead of sending empty strings',
        () {
      final payload = const StaffInvite(
        email: 'a@b.com',
        fullName: 'Someone',
        role: StaffRole.receptionist,
        nickname: '   ',
        licenseNumber: '',
      ).toJson();

      expect(payload.containsKey('nickname'), isFalse);
      expect(payload.containsKey('license_number'), isFalse);
    });

    test('carries every role the function accepts', () {
      for (final role in StaffRole.values) {
        final payload = StaffInvite(
          email: 'a@b.com',
          fullName: 'Someone',
          role: role,
        ).toJson();
        expect(payload['role'], role.dbValue);
      }
    });
  });

  group('StaffInvite validation', () {
    test('accepts a well-formed request', () {
      expect(
        const StaffInvite(
          email: 'a@b.com',
          fullName: 'Someone',
          role: StaffRole.doctor,
        ).validationError(),
        isNull,
      );
    });

    test('rejects a malformed email', () {
      for (final bad in ['', 'nope', 'a@b', 'a b@c.com', '@b.com']) {
        expect(
          StaffInvite(
            email: bad,
            fullName: 'Someone',
            role: StaffRole.doctor,
          ).validationError(),
          StaffInviteError.invalidEmail,
          reason: 'should reject "$bad"',
        );
      }
    });

    test('rejects a name shorter than the function will accept', () {
      // The edge function requires >= 2 characters; failing here saves a
      // round trip and gives a field-level message instead of a 400.
      expect(
        const StaffInvite(
          email: 'a@b.com',
          fullName: 'x',
          role: StaffRole.doctor,
        ).validationError(),
        StaffInviteError.invalidName,
      );
    });
  });

  group('InviteResult response parsing', () {
    test('reads the fields the function returns', () {
      final result = InviteResult.fromJson(const {
        'staff_id': 'staff-1',
        'clinic_id': 'clinic-1',
        'role': 'DOCTOR',
        'email': 'bow@clinic.com',
        'temp_password': 'Kx7mQp2rStuv!4',
      });

      expect(result.staffId, 'staff-1');
      expect(result.clinicId, 'clinic-1');
      expect(result.role, StaffRole.doctor);
      expect(result.email, 'bow@clinic.com');
      expect(result.tempPassword, 'Kx7mQp2rStuv!4');
    });
  });
}
