import 'package:flutter_test/flutter_test.dart';
import 'package:airamd/core/models/models.dart';
import 'package:airamd/core/services/offline_sync_service.dart';

/// Guards the payload contract between `CourseRepository.sellCourseAtomic`
/// and the `sell_course_atomic` RPC (migration 031).
///
/// The RPC reads every field with `p_course ->> '<key>'`, so a rename on the
/// Dart side silently degrades into "column ignored, course sold with default
/// values" rather than a compile error. These tests pin the key names.
void main() {
  Course buildCourse() => const Course(
        id: 'course-1',
        clinicId: 'clinic-1',
        patientId: 'patient-1',
        name: 'Pico Laser 5 ครั้ง',
        price: 25000,
        sessionsBought: 5,
        sessionsBonus: 1,
        treatmentCategory: 'laser',
        responsibleDoctorId: 'staff-1',
        notes: 'ส่วนลด 10%',
      );

  FinancialRecord buildCharge() => const FinancialRecord(
        id: 'charge-1',
        clinicId: 'clinic-1',
        patientId: 'patient-1',
        courseId: 'course-1',
        type: FinancialType.charge,
        amount: 25000,
        description: 'ค่าคอร์ส: Pico Laser 5 ครั้ง',
        isOutstanding: true,
      );

  group('sell_course_atomic payload contract', () {
    test('course payload carries every column the RPC reads', () {
      final payload = {
        ...buildCourse().toInsertJson(),
        'id': buildCourse().id,
      };

      // Keys the RPC dereferences explicitly.
      for (final key in [
        'id',
        'clinic_id',
        'patient_id',
        'name',
        'price',
        'sessions_bought',
        'sessions_bonus',
        'status',
        'notes',
        'treatment_category',
        'responsible_doctor_id',
        'products_used',
      ]) {
        expect(payload.containsKey(key), isTrue,
            reason: 'sell_course_atomic reads p_course->>$key');
      }

      expect(payload['sessions_bought'], 5);
      expect(payload['sessions_bonus'], 1);
      expect(payload['status'], 'ACTIVE');
    });

    test('course payload never includes the generated sessions_total column',
        () {
      // sessions_total is GENERATED in Postgres; including it in the INSERT
      // column list makes the whole transaction fail.
      expect(
        buildCourse().toInsertJson().containsKey('sessions_total'),
        isFalse,
      );
    });

    test('charge payload carries the columns the RPC reads', () {
      final payload = {
        ...buildCharge().toInsertJson(),
        'id': buildCharge().id,
      };

      for (final key in [
        'id',
        'type',
        'amount',
        'description',
        'is_outstanding',
        'amount_paid',
      ]) {
        expect(payload.containsKey(key), isTrue,
            reason: 'sell_course_atomic reads p_charge->>$key');
      }

      expect(payload['type'], 'CHARGE');
      expect(payload['amount'], 25000);
      expect(payload['is_outstanding'], isTrue);
    });

    test('charge payload never sets created_by from the client', () {
      // financial_records.created_by REFERENCES staff(id). The RPC resolves it
      // from auth.uid() (the fix migration 029 made); a client-supplied value
      // would be either spoofable or an FK violation.
      expect(
        buildCharge().toInsertJson().containsKey('created_by'),
        isFalse,
      );
    });
  });

  group('offline replay safety', () {
    test('queued RPC keeps both client-generated ids so replay is idempotent',
        () {
      // The RPC returns the existing course when p_course->>id already exists.
      // That only protects against duplicate sales if the id is generated on
      // the client and preserved through the queue.
      final params = <String, dynamic>{
        'p_course': {
          ...buildCourse().toInsertJson(),
          'id': buildCourse().id,
        },
        'p_charge': {
          ...buildCharge().toInsertJson(),
          'id': buildCharge().id,
        },
      };

      final op = PendingOperation(
        id: 'op-1',
        table: 'sell_course_atomic',
        action: 'RPC',
        payload: params,
        createdAt: DateTime.utc(2026, 8, 11),
      );

      final round = PendingOperation.fromJson(op.toJson());

      expect(round.action, 'RPC');
      expect(round.table, 'sell_course_atomic');
      expect(round.payload['p_course']['id'], 'course-1');
      expect(round.payload['p_charge']['id'], 'charge-1');
      expect(round.payload['p_course']['price'], 25000);
    });

    test('a course sold without billing sends a null charge', () {
      final params = <String, dynamic>{
        'p_course': {...buildCourse().toInsertJson(), 'id': buildCourse().id},
        'p_charge': null,
      };

      final round = PendingOperation.fromJson(PendingOperation(
        id: 'op-2',
        table: 'sell_course_atomic',
        action: 'RPC',
        payload: params,
        createdAt: DateTime.utc(2026, 8, 11),
      ).toJson());

      // p_charge must survive as an explicit null, not vanish — the RPC
      // defaults to creating no charge only when the key is null.
      expect(round.payload.containsKey('p_charge'), isTrue);
      expect(round.payload['p_charge'], isNull);
    });
  });
}
