// ═══════════════════════════════════════════════════════════════
// airaMD — Full-App Integration Test (E2E on real device/simulator)
//
// Run:
//   source .env.dev && flutter test integration_test/app_test.dart \
//     -d <device_id> \
//     --dart-define=SUPABASE_URL="$SUPABASE_URL" \
//     --dart-define=SUPABASE_ANON_KEY="$SUPABASE_ANON_KEY" \
//     --dart-define=ENV=dev \
//     --dart-define=TEST_EMAIL=<email> \
//     --dart-define=TEST_PASSWORD=<password>
//
// Covers: login (validation + wrong password + real login), PIN
// setup/unlock, dashboard, bottom-nav, patient CRUD, calendar +
// appointment form, courses, financial, all settings sub-screens,
// language toggle, and logout.
// ═══════════════════════════════════════════════════════════════

import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'package:airamd/app.dart';
import 'package:airamd/config/supabase_config.dart';
import 'package:airamd/core/providers/auth_providers.dart';
import 'package:airamd/core/providers/patient_providers.dart';
import 'package:airamd/core/services/pin_auth_service.dart';
import 'package:airamd/firebase_options.dart';

const _testEmail = String.fromEnvironment('TEST_EMAIL');
const _testPassword = String.fromEnvironment('TEST_PASSWORD');
const _testPin = '135790';
const patientFirst = 'ทดสอบE2E';
const patientLast = 'อินทิเกรชัน';

bool _bootstrapped = false;

/// One-time bootstrap replicating main.dart minus push notifications.
Future<void> _bootstrap() async {
  if (_bootstrapped) return;
  _bootstrapped = true;

  await SystemChrome.setPreferredOrientations([
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
  ]);

  try {
    await Firebase.initializeApp(
      options: DefaultFirebaseOptions.currentPlatform,
    );
  } catch (_) {
    // Already initialised or unavailable on this platform — non-fatal.
  }

  await SupabaseConfig.initialize();

  // Start from a clean slate: no session, no stored PIN.
  try {
    await Supabase.instance.client.auth.signOut();
  } catch (_) {}
  await pinAuthService.clearPin();
}

/// Ensure the test account has clinic + staff records (bootstrap RPC).
Future<void> _ensureStaffBootstrapped() async {
  final client = Supabase.instance.client;
  final uid = client.auth.currentUser?.id;
  if (uid == null) return;
  final staff = await client
      .from('staff')
      .select('id')
      .eq('user_id', uid)
      .maybeSingle();
  if (staff == null) {
    await client.rpc('bootstrap_owner_signup', params: {
      'p_full_name': 'E2E Tester',
      'p_clinic_name': 'E2E Test Clinic',
    });
  }
}

// ─── Pump helpers (NEVER use pumpAndSettle — shimmer loops forever) ───

Future<void> pumpFor(WidgetTester tester, Duration duration) async {
  final end = DateTime.now().add(duration);
  while (DateTime.now().isBefore(end)) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<bool> pumpUntilFound(
  WidgetTester tester,
  Finder finder, {
  Duration timeout = const Duration(seconds: 20),
}) async {
  final end = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(end)) {
    await tester.pump(const Duration(milliseconds: 100));
    if (_found(finder)) {
      await tester.pump(const Duration(milliseconds: 300));
      return true;
    }
  }
  return false;
}

/// Safe evaluate — `.first`/`.last` finders throw on empty candidate sets.
bool _found(Finder finder) {
  try {
    return finder.evaluate().isNotEmpty;
  } catch (_) {
    return false;
  }
}

Future<void> expectFound(
  WidgetTester tester,
  Finder finder, {
  String? reason,
  Duration timeout = const Duration(seconds: 30),
}) async {
  final ok = await pumpUntilFound(tester, finder, timeout: timeout);
  if (!ok) dumpTexts(tester, 'expectFound-timeout');
  // NOTE: use `finder.description` — interpolating the finder itself calls
  // toString() which re-evaluates it against a possibly-mutating tree.
  expect(ok, isTrue,
      reason: reason ?? 'Expected to find: ${finder.description}');
}

/// Tap a widget (works for AiraTapEffect: real down→up gesture).
Future<void> tapOn(WidgetTester tester, Finder finder) async {
  await expectFound(tester, finder);
  try {
    await tester.ensureVisible(finder.first);
  } catch (_) {}
  await tester.pump(const Duration(milliseconds: 100));
  final center = tester.getCenter(finder.first);
  final gesture = await tester.startGesture(center);
  await tester.pump(const Duration(milliseconds: 80));
  await gesture.up();
  await pumpFor(tester, const Duration(milliseconds: 600));
}

/// Enter text into the TextFormField whose decoration label matches.
Future<void> enterField(
  WidgetTester tester,
  String label,
  String text,
) async {
  final field = find.ancestor(
    of: find.text(label),
    matching: find.byType(TextFormField),
  );
  await expectFound(tester, field, reason: 'field "$label" not found');
  try {
    await tester.ensureVisible(field.first);
  } catch (_) {}
  await tester.pump(const Duration(milliseconds: 100));
  await tester.enterText(field.first, text);
  await tester.pump(const Duration(milliseconds: 200));
}

/// Scroll the main scrollable until finder is visible.
Future<void> scrollTo(
  WidgetTester tester,
  Finder finder, {
  double delta = 200,
  int maxScrolls = 30,
}) async {
  final scrollable = find.byType(Scrollable).first;
  for (var i = 0; i < maxScrolls; i++) {
    if (finder.evaluate().isNotEmpty) {
      try {
        await tester.ensureVisible(finder.first);
      } catch (_) {}
      await tester.pump(const Duration(milliseconds: 200));
      return;
    }
    await tester.drag(scrollable, Offset(0, -delta));
    await tester.pump(const Duration(milliseconds: 200));
  }
}

/// Build the real app. [unlocked] skips the PIN gate.
Widget buildApp({bool unlocked = true}) {
  return ProviderScope(
    overrides: [
      if (unlocked) appUnlockedProvider.overrideWith((ref) => true),
    ],
    child: const AiraApp(),
  );
}

/// Bootstrap (idempotent) + pump the app.
///
/// With [unlocked] (groups 2-7) a Supabase session is ensured
/// programmatically so every test is self-sufficient; with
/// `unlocked: false` (group 1) the raw signed-out state is preserved.
Future<void> startApp(WidgetTester tester, {bool unlocked = true}) async {
  await _bootstrap();
  if (unlocked && Supabase.instance.client.auth.currentSession == null) {
    await Supabase.instance.client.auth.signInWithPassword(
      email: _testEmail,
      password: _testPassword,
    );
    await _ensureStaffBootstrapped();
  }
  await tester.pumpWidget(buildApp(unlocked: unlocked));
}

/// Debug aid — print every visible Text widget's content.
void dumpTexts(WidgetTester tester, String tag) {
  final texts = find
      .byType(Text)
      .evaluate()
      .map((e) => (e.widget as Text).data)
      .whereType<String>()
      .where((s) => s.trim().isNotEmpty)
      .toList();
  // ignore: avoid_print
  print('[$tag] visible texts: $texts');
}

/// Dismiss any open dialog/route by tapping back arrow if present.
Future<void> goBack(WidgetTester tester) async {
  final back = find.byIcon(Icons.arrow_back_rounded);
  final backIos = find.byIcon(Icons.arrow_back_ios_new_rounded);
  if (back.evaluate().isNotEmpty) {
    await tapOn(tester, back);
  } else if (backIos.evaluate().isNotEmpty) {
    await tapOn(tester, backIos);
  } else {
    final nav = tester.state<NavigatorState>(find.byType(Navigator).first);
    nav.maybePop();
    await pumpFor(tester, const Duration(milliseconds: 600));
  }
}

Future<void> gotoTab(WidgetTester tester, String label) async {
  await tapOn(tester, find.text(label).last);
  await pumpFor(tester, const Duration(milliseconds: 800));
}

Future<void> goRoute(WidgetTester tester, String location) async {
  await expectFound(tester, find.byType(Scaffold));
  final context = tester.element(find.byType(Scaffold).first);
  GoRouter.of(context).go(location);
  await pumpFor(tester, const Duration(seconds: 2));
}

Future<String> ensureE2EPatient() async {
  final client = Supabase.instance.client;
  final uid = client.auth.currentUser!.id;
  final staff = await client
      .from('staff')
      .select('clinic_id')
      .eq('user_id', uid)
      .single();
  final clinicId = staff['clinic_id'] as String;
  final existing = await client
      .from('patients')
      .select('id')
      .eq('clinic_id', clinicId)
      .eq('first_name', patientFirst)
      .limit(1);
  if (existing.isNotEmpty) return existing.first['id'] as String;
  final created = await client
      .from('patients')
      .insert({
        'clinic_id': clinicId,
        'first_name': patientFirst,
        'last_name': patientLast,
        'phone': '0891234567',
        'passport_no': 'E2E-${DateTime.now().millisecondsSinceEpoch}',
      })
      .select('id')
      .single();
  return created['id'] as String;
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  assert(
    _testEmail.isNotEmpty && _testPassword.isNotEmpty,
    'Pass --dart-define=TEST_EMAIL / TEST_PASSWORD',
  );

  // ─── 1. LOGIN SCREEN ─────────────────────────────────────────

  group('1. Login', () {
    testWidgets('1.1 shows login screen when signed out', (tester) async {
      await startApp(tester, unlocked: false);
      await expectFound(tester, find.text('เข้าสู่ระบบ'),
          reason: 'Login screen should appear when signed out');
    });

    testWidgets('1.2 empty form shows validation errors', (tester) async {
      await startApp(tester, unlocked: false);
      await expectFound(tester, find.text('เข้าสู่ระบบ'));
      // Tap the login button (the last 'เข้าสู่ระบบ' text = button label)
      await tapOn(tester, find.text('เข้าสู่ระบบ').last);
      await expectFound(tester, find.text('กรุณากรอกข้อมูล'),
          reason: 'Empty submit should show required-field validation');
    });

    testWidgets('1.3 invalid email format rejected', (tester) async {
      await startApp(tester, unlocked: false);
      await expectFound(tester, find.text('เข้าสู่ระบบ'));
      await enterField(tester, 'อีเมล', 'not-an-email');
      await enterField(tester, 'รหัสผ่าน', 'whatever123');
      await tapOn(tester, find.text('เข้าสู่ระบบ').last);
      await expectFound(tester, find.text('รูปแบบอีเมลไม่ถูกต้อง'),
          reason: 'Malformed email should be rejected');
    });

    testWidgets('1.4 wrong password shows auth error', (tester) async {
      await startApp(tester, unlocked: false);
      await expectFound(tester, find.text('เข้าสู่ระบบ'));
      await enterField(tester, 'อีเมล', _testEmail);
      await enterField(tester, 'รหัสผ่าน', 'WrongPassword!999');
      await tapOn(tester, find.text('เข้าสู่ระบบ').last);
      await expectFound(
        tester,
        find.textContaining('ไม่ถูกต้อง'),
        timeout: const Duration(seconds: 30),
        reason: 'Wrong password should surface an auth error',
      );
    });

    testWidgets('1.5 forgot-password mode opens and returns',
        (tester) async {
      await startApp(tester, unlocked: false);
      await expectFound(tester, find.text('เข้าสู่ระบบ'));
      await tapOn(tester, find.text('ลืมรหัสผ่าน?'));
      await expectFound(tester, find.text('ส่งลิงก์รีเซ็ต'));
      // switch back to login mode
      await tapOn(tester, find.text('เข้าสู่ระบบ').last);
      await expectFound(tester, find.text('รหัสผ่าน'));
    });

    testWidgets('1.6 real login succeeds → PIN setup + unlock',
        (tester) async {
      await startApp(tester, unlocked: false);
      await expectFound(tester, find.text('เข้าสู่ระบบ'));
      await enterField(tester, 'อีเมล', _testEmail);
      await enterField(tester, 'รหัสผ่าน', _testPassword);
      await tapOn(tester, find.text('เข้าสู่ระบบ').last);

      // PIN lock screen should appear (first time = setup mode)
      final pinSetup = find.text('ตั้งรหัส PIN 6 หลัก');
      final pinEnter = find.text('ใส่รหัส PIN เพื่อเข้าใช้งาน');
      final gotPin = await pumpUntilFound(
        tester,
        find.byWidgetPredicate((w) =>
            w is Text &&
            (w.data == 'ตั้งรหัส PIN 6 หลัก' ||
                w.data == 'ใส่รหัส PIN เพื่อเข้าใช้งาน')),
        timeout: const Duration(seconds: 45),
      );
      if (!gotPin) {
        dumpTexts(tester, 'after-login');
        // ignore: avoid_print
        print('[after-login] session='
            '${Supabase.instance.client.auth.currentSession != null} '
            'user=${Supabase.instance.client.auth.currentUser?.email}');
      }
      expect(gotPin, isTrue,
          reason: 'Expected PIN screen after successful login. '
              'If login failed, check TEST_EMAIL/TEST_PASSWORD and that '
              'the account email is confirmed in Supabase.');

      // Make sure clinic/staff records exist for this account.
      await _ensureStaffBootstrapped();

      Future<void> typePin() async {
        for (final d in _testPin.split('')) {
          await tapOn(tester, find.text(d).last);
        }
      }

      if (pinSetup.evaluate().isNotEmpty) {
        await typePin(); // set
        await expectFound(tester, find.text('ยืนยันรหัส PIN อีกครั้ง'));
        await typePin(); // confirm
      } else if (pinEnter.evaluate().isNotEmpty) {
        await typePin();
      }

      // Should land on dashboard
      await expectFound(
        tester,
        find.textContaining('สวัสดี'),
        timeout: const Duration(seconds: 45),
        reason: 'Dashboard should appear after PIN unlock',
      );
    });
  });

  // ─── 2. DASHBOARD ────────────────────────────────────────────

  group('2. Dashboard', () {
    testWidgets('2.1 dashboard renders stats + sections', (tester) async {
      await startApp(tester);
      await expectFound(tester, find.textContaining('สวัสดี'),
          timeout: const Duration(seconds: 45));
      await expectFound(tester, find.text('นัดวันนี้'));
      await expectFound(tester, find.text('คนไข้ทั้งหมด'));
      await expectFound(tester, find.text('รอ Follow-up'));
    });

    testWidgets('2.2 bottom nav shows 4 tabs', (tester) async {
      await startApp(tester);
      await expectFound(tester, find.text('แดชบอร์ด'));
      await expectFound(tester, find.text('ผู้ป่วย'));
      await expectFound(tester, find.text('ปฏิทิน'));
      await expectFound(tester, find.text('ตั้งค่า'));
    });

    testWidgets('2.3 navigate all 4 tabs and back', (tester) async {
      await startApp(tester);
      await expectFound(tester, find.text('แดชบอร์ด'));

      await gotoTab(tester, 'ผู้ป่วย');
      await expectFound(tester, find.text('ผู้รับบริการ'),
          reason: 'Patient list should render');

      await gotoTab(tester, 'ปฏิทิน');
      await expectFound(tester, find.text('ปฏิทินนัดหมาย'),
          reason: 'Calendar should render');

      await gotoTab(tester, 'ตั้งค่า');
      await expectFound(tester, find.text('ออกจากระบบ'),
          reason: 'Settings should render');

      await gotoTab(tester, 'แดชบอร์ด');
      await expectFound(tester, find.textContaining('สวัสดี'));
    });
  });

  // ─── 3. PATIENTS CRUD ────────────────────────────────────────

  group('3. Patients', () {
    testWidgets('3.1 open add-patient form', (tester) async {
      await startApp(tester);
      await gotoTab(tester, 'ผู้ป่วย');
      await expectFound(tester, find.text('ผู้รับบริการ'));
      await tapOn(tester, find.text('เพิ่มผู้รับบริการ'));
      await expectFound(tester, find.text('ลงทะเบียนผู้รับบริการใหม่'),
          reason: 'Patient form should open');
    });

    testWidgets('3.2 empty save shows validation', (tester) async {
      await startApp(tester);
      await gotoTab(tester, 'ผู้ป่วย');
      await tapOn(tester, find.text('เพิ่มผู้รับบริการ'));
      await expectFound(tester, find.text('ลงทะเบียนผู้รับบริการใหม่'));
      await tapOn(tester, find.text('บันทึก').last);
      final gotValidation = await pumpUntilFound(
        tester,
        find.byWidgetPredicate((w) =>
            w is Text &&
            (w.data?.contains('กรุณากรอก') ?? false)),
        timeout: const Duration(seconds: 10),
      );
      expect(gotValidation, isTrue,
          reason: 'Empty patient form should show validation errors');
    });

    testWidgets('3.3 register a real patient', (tester) async {
      await startApp(tester);
      await gotoTab(tester, 'ผู้ป่วย');
      await tapOn(tester, find.text('เพิ่มผู้รับบริการ'));
      await expectFound(tester, find.text('ลงทะเบียนผู้รับบริการใหม่'));

      await enterField(tester, 'ชื่อ *', patientFirst);
      await enterField(tester, 'นามสกุล *', patientLast);
      await enterField(tester, 'เบอร์โทร *', '0891234567');
      await scrollTo(tester, find.text('เลขบัตรประชาชน'));
      await enterField(tester, 'เลขบัตรประชาชน', '1234567890123');

      await tapOn(tester, find.text('บันทึก').last);
      await pumpFor(tester, const Duration(seconds: 3));

      // Server truth: the patient row must exist in Supabase.
      final client = Supabase.instance.client;
      List<dynamic> rows = const [];
      for (var i = 0; i < 12 && rows.isEmpty; i++) {
        rows = await client
            .from('patients')
            .select('id, clinic_id, first_name')
            .eq('first_name', patientFirst);
        if (rows.isEmpty) await pumpFor(tester, const Duration(seconds: 5));
      }
      // ignore: avoid_print
      print('[3.3] server rows: $rows (my clinic staff check follows)');
      expect(rows, isNotEmpty,
          reason: 'Patient must be created on the server');

      // Back on list; new patient should appear. The save may be queued
      // offline (simulator connectivity flakiness), so poll with tab
      // switches to force list refreshes.
      var found = false;
      for (var i = 0; i < 6 && !found; i++) {
        found = await pumpUntilFound(
          tester,
          find.textContaining(patientFirst),
          timeout: const Duration(seconds: 10),
        );
        if (!found) {
          await gotoTab(tester, 'แดชบอร์ด');
          await pumpFor(tester, const Duration(seconds: 2));
          await gotoTab(tester, 'ผู้ป่วย');
        }
      }
      if (!found) {
        dumpTexts(tester, 'patient-not-in-list');
        final el = tester.element(find.byType(Scaffold).first);
        final container = ProviderScope.containerOf(el, listen: false);
        // ignore: avoid_print
        print('[3.3] staff=${container.read(currentStaffProvider)} '
            'clinicId=${container.read(currentClinicIdProvider)} '
            'list=${container.read(patientListProvider)}');
      }
      expect(found, isTrue,
          reason: 'Newly registered patient should appear');
    });

    testWidgets('3.4 search finds the patient', (tester) async {
      await startApp(tester);
      await gotoTab(tester, 'ผู้ป่วย');
      await expectFound(tester, find.text('ผู้รับบริการ'));
      final search = find.byType(TextField).first;
      await tester.enterText(search, patientFirst);
      await expectFound(tester, find.textContaining(patientFirst),
          reason: 'Search should find the created patient');
    });

    testWidgets('3.5 open profile → edit → save', (tester) async {
      await startApp(tester);
      await gotoTab(tester, 'ผู้ป่วย');
      await expectFound(tester, find.textContaining(patientFirst),
          timeout: const Duration(seconds: 30));
      await tapOn(tester, find.textContaining(patientFirst).first);
      // Profile screen shows patient name
      await expectFound(tester, find.textContaining(patientFirst),
          timeout: const Duration(seconds: 30),
          reason: 'Patient profile should open');
      // Find an edit affordance
      final editIcon = find.byIcon(Icons.edit_rounded);
      final editText = find.text('แก้ไข');
      if (editIcon.evaluate().isNotEmpty || editText.evaluate().isNotEmpty) {
        await tapOn(
            tester, editIcon.evaluate().isNotEmpty ? editIcon : editText);
        await expectFound(tester, find.text('แก้ไขข้อมูลผู้รับบริการ'),
            timeout: const Duration(seconds: 15));
        await enterField(tester, 'ชื่อเล่น', 'E2E');
        await tapOn(tester, find.text('บันทึก').last);
        await pumpFor(tester, const Duration(seconds: 2));
      }
    });
  });

  // ─── 4. CALENDAR + APPOINTMENT ───────────────────────────────

  group('4. Calendar', () {
    testWidgets('4.1 calendar renders + today button', (tester) async {
      await startApp(tester);
      await gotoTab(tester, 'ปฏิทิน');
      await expectFound(tester, find.text('ปฏิทินนัดหมาย'));
      await tapOn(tester, find.text('วันนี้'));
    });

    testWidgets('4.2 appointment form: open, validate, fill, save',
        (tester) async {
      await startApp(tester);
      await gotoTab(tester, 'ปฏิทิน');
      await expectFound(tester, find.text('ปฏิทินนัดหมาย'));
      await tapOn(tester, find.text('นัดหมายใหม่').last);
      await expectFound(tester, find.text('จัดการตารางนัดหมาย'),
          reason: 'Appointment form should open');

      // Saving without a patient should complain (header save button)
      await tapOn(tester, find.text('บันทึก').last);
      final gotWarn = await pumpUntilFound(
        tester,
        find.textContaining('กรุณาเลือก'),
        timeout: const Duration(seconds: 10),
      );
      expect(gotWarn, isTrue,
          reason: 'Appointment save without patient should warn');

      // Pick our E2E patient via search
      final search = find.ancestor(
        of: find.textContaining('ค้นหาผู้รับบริการ'),
        matching: find.byType(TextField),
      );
      if (search.evaluate().isNotEmpty) {
        await tester.enterText(search.first, patientFirst);
        await pumpFor(tester, const Duration(seconds: 2));
        final match = find.textContaining(patientFirst).last;
        if (_found(match)) {
          await tapOn(tester, match);
        }
      }
      await goBack(tester);
    });
  });

  // ─── 5. CRITICAL CLINICAL + FINANCIAL ROUTES ─────────────────

  group('5. Critical feature routes', () {
    testWidgets('5.1 treatment form opens for a real patient', (tester) async {
      await startApp(tester);
      final patientId = await ensureE2EPatient();
      await goRoute(tester, '/patients/$patientId/treatments/new');
      await expectFound(tester, find.text('ชื่อหัตถการ *'));
      await expectFound(tester, find.text('บันทึก'));
      expect(find.byType(ErrorWidget), findsNothing);
    });

    testWidgets('5.2 consent form opens for a real patient', (tester) async {
      await startApp(tester);
      final patientId = await ensureE2EPatient();
      await goRoute(tester, '/patients/$patientId/consent');
      await expectFound(tester, find.text('ใบยินยอมรับการรักษา'));
      expect(find.byType(ErrorWidget), findsNothing);
    });

    testWidgets('5.3 face diagram opens for a real patient', (tester) async {
      await startApp(tester);
      final patientId = await ensureE2EPatient();
      await goRoute(tester, '/patients/$patientId/diagram');
      await expectFound(tester, find.text('FRONT'));
      expect(find.byType(ErrorWidget), findsNothing);
    });

    testWidgets('5.4 digital notepad opens for a real patient',
        (tester) async {
      await startApp(tester);
      final patientId = await ensureE2EPatient();
      await goRoute(tester, '/patients/$patientId/notepad');
      await expectFound(tester, find.text('กระดาษโน้ตดิจิทัล'));
      expect(find.byType(ErrorWidget), findsNothing);
    });

    testWidgets('5.5 new course form opens for a real patient',
        (tester) async {
      await startApp(tester);
      final patientId = await ensureE2EPatient();
      await goRoute(tester, '/courses/new?patientId=$patientId');
      await expectFound(tester, find.text('ชื่อบริการ *'));
      expect(find.byType(ErrorWidget), findsNothing);
    });

    testWidgets('5.6 inventory transaction screen opens', (tester) async {
      await startApp(tester);
      await goRoute(tester, '/settings/inventory');
      await expectFound(tester, find.text('ธุรกรรมสต็อก'));
      expect(find.byType(ErrorWidget), findsNothing);
    });
  });

  // ─── 6. SETTINGS — every sub-screen ──────────────────────────

  group('6. Settings sub-screens', () {
    const subScreens = <String>[
      'ข้อมูลคลินิก',
      'จัดการพนักงาน',
      'คลังผลิตภัณฑ์',
      'ธุรกรรมสต็อก',
      'การเงิน',
      'รายการบริการ',
      'คอร์ส',
      'ใบยินยอม',
      'เครื่อง / อุปกรณ์',
      'กฎระยะห่าง',
      'การแจ้งเตือน',
      'ตั้งค่าข้อความ',
      'ความปลอดภัย',
      'PDPA',
      'ประวัติการใช้งานระบบ',
    ];

    for (final item in subScreens) {
      testWidgets('5.x opens "$item" and returns', (tester) async {
        await startApp(tester);
        await gotoTab(tester, 'ตั้งค่า');
        await expectFound(tester, find.text('ออกจากระบบ'));
        final target = find.text(item);
        await scrollTo(tester, target);
        expect(target.evaluate().isNotEmpty, isTrue,
            reason: 'Settings menu "$item" not found');
        await tapOn(tester, target.last);
        await pumpFor(tester, const Duration(seconds: 2));
        // Screen must not crash — verify a Scaffold is present and no
        // Flutter error widget is shown.
        expect(find.byType(ErrorWidget), findsNothing,
            reason: '"$item" screen crashed');
        await goBack(tester);
      });
    }

    testWidgets('5.y language picker opens', (tester) async {
      await startApp(tester);
      await gotoTab(tester, 'ตั้งค่า');
      await expectFound(tester, find.text('ออกจากระบบ'));
      final lang = find.text('ภาษา');
      await scrollTo(tester, lang);
      if (lang.evaluate().isNotEmpty) {
        await tapOn(tester, lang.last);
        await expectFound(tester, find.text('English'),
            timeout: const Duration(seconds: 10));
        // Keep Thai selected
        final thai = find.text('ภาษาไทย');
        if (thai.evaluate().isNotEmpty) {
          await tapOn(tester, thai.last);
        }
      }
    });
  });

  // ─── 6. COURSES + FINANCIAL ──────────────────────────────────

  group('6. Courses & Financial', () {
    testWidgets('6.1 course overview via settings', (tester) async {
      await startApp(tester);
      await gotoTab(tester, 'ตั้งค่า');
      await expectFound(tester, find.text('ออกจากระบบ'));
      final course = find.text('คอร์ส');
      await scrollTo(tester, course);
      await tapOn(tester, course.last);
      await pumpFor(tester, const Duration(seconds: 2));
      expect(find.byType(ErrorWidget), findsNothing);
      await goBack(tester);
    });

    testWidgets('6.2 financial screen + add-record dialog', (tester) async {
      await startApp(tester);
      await gotoTab(tester, 'ตั้งค่า');
      await expectFound(tester, find.text('ออกจากระบบ'));
      final fin = find.text('การเงิน');
      await scrollTo(tester, fin);
      await tapOn(tester, fin.last);
      await pumpFor(tester, const Duration(seconds: 2));
      // Filter chips
      final chips = find.text('ค้างชำระ');
      if (chips.evaluate().isNotEmpty) {
        await tapOn(tester, chips.last);
        await tapOn(tester, find.text('ทั้งหมด').last);
      }
      // Open add dialog if FAB present
      final fab = find.byIcon(Icons.add_rounded);
      if (fab.evaluate().isNotEmpty) {
        await tapOn(tester, fab.last);
        final dialog = await pumpUntilFound(
            tester, find.text('บันทึกรายการเงิน'),
            timeout: const Duration(seconds: 10));
        if (dialog) {
          await tapOn(tester, find.text('ยกเลิก').last);
        }
      }
      expect(find.byType(ErrorWidget), findsNothing);
    });
  });

  // ─── 7. CLEANUP + LOGOUT ─────────────────────────────────────

  group('7. Cleanup & Logout', () {
    testWidgets('7.1 delete E2E patient (cleanup)', (tester) async {
      // Remove test patient directly via repository (server round-trip),
      // keeping the client DB clean for the customer.
      final client = Supabase.instance.client;
      final rows = await client
          .from('patients')
          .select('id')
          .eq('first_name', patientFirst);
      for (final row in rows) {
        try {
          await client.from('patients').delete().eq('id', row['id']);
        } catch (_) {
          // soft-delete fallback
          try {
            await client
                .from('patients')
                .update({'is_active': false}).eq('id', row['id']);
          } catch (_) {}
        }
      }
      await startApp(tester);
      await gotoTab(tester, 'ผู้ป่วย');
      await pumpFor(tester, const Duration(seconds: 3));
    });

    testWidgets('7.2 logout returns to login screen', (tester) async {
      await startApp(tester);
      await gotoTab(tester, 'ตั้งค่า');
      final logout = find.text('ออกจากระบบ');
      await scrollTo(tester, logout);
      await tapOn(tester, logout.last);
      // Confirm dialog: [ยกเลิก] [ออกจากระบบ]
      final dialogUp = await pumpUntilFound(tester, find.text('ยกเลิก'),
          timeout: const Duration(seconds: 10));
      if (dialogUp) {
        await tapOn(tester, find.text('ออกจากระบบ').last);
      }
      await expectFound(
        tester,
        find.text('เข้าสู่ระบบ'),
        timeout: const Duration(seconds: 30),
        reason: 'Logout should return to login screen',
      );
    });
  });
}
