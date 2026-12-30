import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:airamd/core/repositories/financial_repository.dart';
import 'package:airamd/core/repositories/staff_repository.dart';

/// Pins the PostgREST queries the repositories send, using a loopback server
/// in place of Supabase.
void main() {
  late HttpServer server;
  late SupabaseClient client;
  late List<Uri> requests;

  setUp(() async {
    requests = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      requests.add(request.uri);
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(<Object>[]));
      await request.response.close();
    });
    client = SupabaseClient('http://127.0.0.1:${server.port}', 'test-key');
  });

  tearDown(() async {
    await client.dispose();
    await server.close(force: true);
  });

  test('getDoctors asks for active DOCTOR and OWNER staff', () async {
    await StaffRepository(client).getDoctors('clinic-1');

    final params = requests.single.queryParameters;
    expect(params['role'], startsWith('in.('));
    expect(params['role'], contains('DOCTOR'));
    expect(params['role'], contains('OWNER'));
    expect(params['role'], isNot(contains('RECEPTIONIST')));
    expect(params['is_active'], 'eq.true');
  });

  test('revenueForDate sends the local day as UTC instants', () async {
    await FinancialRepository(client)
        .revenueForDate('clinic-1', DateTime(2026, 12, 16, 10, 24));

    final bounds = requests.single.queryParametersAll['created_at']!;
    final from = bounds.firstWhere((b) => b.startsWith('gte.')).substring(4);
    final to = bounds.firstWhere((b) => b.startsWith('lte.')).substring(4);

    // Without the trailing Z, Postgres reads the value as UTC wall-clock.
    expect(from, endsWith('Z'));
    expect(to, endsWith('Z'));
    expect(DateTime.parse(from).toLocal(), DateTime(2026, 12, 16));
    expect(DateTime.parse(to).toLocal(), DateTime(2026, 12, 17));
  });
}
