import 'package:flutter_test/flutter_test.dart';
import 'package:airamd/core/models/models.dart';
import 'package:airamd/core/repositories/_helpers.dart';

void main() {
  const raw = '2026-12-16T03:18:00+00:00';
  final instant = DateTime.utc(2026, 12, 16, 3, 18);

  group('parseServerTimestamp', () {
    test('keeps the instant but returns it in local time', () {
      final parsed = parseServerTimestamp(raw)!;
      expect(parsed.isUtc, isFalse);
      expect(parsed.isAtSameMomentAs(instant), isTrue);
    });

    test('returns null for null or unparseable input', () {
      expect(parseServerTimestamp(null), isNull);
      expect(parseServerTimestamp('not a date'), isNull);
    });
  });

  test('models shown with a clock time expose created_at in local time', () {
    const base = {
      'id': '1',
      'clinic_id': 'c',
      'patient_id': 'p',
      'created_at': raw,
    };
    final values = <String, DateTime?>{
      'financial_records': FinancialRecord.fromJson(
          {...base, 'type': 'PAYMENT', 'amount': 100}).createdAt,
      'face_diagrams':
          FaceDiagram.fromJson({...base, 'image_url': 'x'}).createdAt,
      'digital_notepads': DigitalNotepad.fromJson(base).createdAt,
      'inventory_transactions': InventoryTransaction.fromJson({
        ...base,
        'product_id': 'x',
        'transaction_type': 'USED',
        'quantity': 1,
      }).createdAt,
      'audit_logs': AuditLog.fromJson(
          {...base, 'action': 'UPDATE', 'timestamp': raw}).timestamp,
    };

    values.forEach((table, value) {
      expect(value, isNotNull, reason: table);
      expect(value!.isUtc, isFalse, reason: table);
      expect(value.isAtSameMomentAs(instant), isTrue, reason: table);
    });
  });

  // This column is written as offset-less local time, so converting it on
  // read would move evening treatments to the next day.
  test('treatment date is read back as the wall-clock time entered', () {
    final entered = DateTime(2026, 12, 16, 18, 30);
    final written = TreatmentRecord(
      id: 't',
      clinicId: 'c',
      patientId: 'p',
      date: entered,
      category: TreatmentCategory.values.first,
      treatmentName: 'Botox',
    ).toInsertJson()['date'] as String;

    final read = TreatmentRecord.fromJson({
      'id': 't',
      'clinic_id': 'c',
      'patient_id': 'p',
      'treatment_name': 'Botox',
      'date': '$written+00:00', // Postgres stores and returns it as UTC
    }).date;

    expect([read.day, read.hour, read.minute], [16, 18, 30]);
  });
}
