import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:airamd/core/localization/app_localizations.dart';
import 'package:airamd/core/models/models.dart';
import 'package:airamd/core/repositories/repository_exceptions.dart';

/// The staff dialog is the only place an account can be created now that
/// public sign-up is disabled, so its copy has to be right: an instruction
/// telling the owner to do something impossible is worse than no instruction.
void main() {
  final th = AppL10n(const Locale('th', 'TH'));
  final en = AppL10n(const Locale('en', 'US'));

  group('invite copy', () {
    test('never tells anyone to sign up or open the Supabase dashboard', () {
      // Sign-up is disabled project-wide and the whole point of the edge
      // function is that a doctor never touches the dashboard again.
      for (final l in [th, en]) {
        for (final copy in [
          l.loginEmailHint,
          l.loginEmailLinked,
          l.inviteStaffAction,
          l.tempPasswordChangeHint,
          l.tempPasswordShownOnce,
        ]) {
          final lower = copy.toLowerCase();
          expect(lower, isNot(contains('supabase')), reason: copy);
          expect(lower, isNot(contains('sign up')), reason: copy);
          expect(lower, isNot(contains('dashboard')), reason: copy);
          expect(copy, isNot(contains('สมัคร')), reason: copy);
        }
      }
    });

    test('is translated, not duplicated, for every new key', () {
      // A key that returns the same string in both locales is almost always
      // a forgotten translation.
      final pairs = <String, List<String>>{
        'inviteStaffAction': [th.inviteStaffAction, en.inviteStaffAction],
        'loginEmail': [th.loginEmail, en.loginEmail],
        'loginEmailHint': [th.loginEmailHint, en.loginEmailHint],
        'accountCreated': [th.accountCreated, en.accountCreated],
        'tempPassword': [th.tempPassword, en.tempPassword],
        'inviteEmailTaken': [th.inviteEmailTaken, en.inviteEmailTaken],
        'inviteForbidden': [th.inviteForbidden, en.inviteForbidden],
        'inviteRateLimited': [th.inviteRateLimited, en.inviteRateLimited],
        'ownerRoleWarning': [th.ownerRoleWarning, en.ownerRoleWarning],
      };
      pairs.forEach((key, value) {
        expect(value[0], isNotEmpty, reason: '$key th');
        expect(value[1], isNotEmpty, reason: '$key en');
        expect(value[0], isNot(value[1]), reason: '$key not translated');
      });
    });
  });

  group('credential dialog wording', () {
    test('promises the password is shown once and offers the private route',
        () {
      // If "shown once" is ever softened, someone will assume the password is
      // recoverable and dismiss the dialog without copying it.
      expect(th.tempPasswordShownOnce, contains('ครั้งเดียว'));
      expect(en.tempPasswordShownOnce.toLowerCase(), contains('once'));

      // The alternative that keeps the owner from ever seeing a colleague's
      // password must stay discoverable.
      expect(th.tempPasswordPrivateAlt, contains('ลืมรหัสผ่าน'));
      expect(en.tempPasswordPrivateAlt.toLowerCase(),
          contains('forgot password'));
    });

    test('warns before a second owner is created', () {
      // Inviting an OWNER is allowed on purpose, but it must never be a
      // silent side effect of picking the first dropdown entry.
      expect(th.ownerRoleWarning, isNotEmpty);
      expect(en.ownerRoleWarning.toLowerCase(), contains('full rights'));
    });
  });

  group('StaffInvite guards the dead-row case', () {
    test('a blank email is rejected before any network call', () {
      // A staff row with no login email is exactly the unusable record this
      // screen used to produce.
      expect(
        const StaffInvite(
          email: '',
          fullName: 'หมอโบว์',
          role: StaffRole.doctor,
        ).validationError(),
        StaffInviteError.invalidEmail,
      );
    });

    test('an OWNER invite is a valid request', () {
      expect(
        const StaffInvite(
          email: 'second.owner@clinic.com',
          fullName: 'หมอเจ้าของร่วม',
          role: StaffRole.owner,
        ).validationError(),
        isNull,
      );
    });
  });

  group('error mapping', () {
    test('every invite failure has its own typed exception', () {
      // Guards against a future refactor collapsing these into a generic
      // error, which would show "save failed: Instance of ..." to a doctor.
      expect(const EmailAlreadyInUseException().message, 'email_taken');
      expect(const RateLimitedException().message, 'rate_limited');
      expect(const ForbiddenException('forbidden').message, 'forbidden');
    });
  });
}
