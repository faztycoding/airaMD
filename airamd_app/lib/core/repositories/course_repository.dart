import 'package:supabase_flutter/supabase_flutter.dart';
import '../models/models.dart';
import '../services/offline_sync_service.dart';
import 'base_repository.dart';
import 'repository_exceptions.dart';

class CourseRepository extends BaseRepository {
  CourseRepository(SupabaseClient client) : super(client, 'courses');

  Future<List<Course>> list({
    required String clinicId,
    String orderBy = 'created_at',
    bool ascending = false,
  }) async {
    final data = await getAll(clinicId: clinicId, orderBy: orderBy, ascending: ascending);
    return data.map(Course.fromJson).toList();
  }

  Future<Course?> get(String id) async {
    final data = await getById(id);
    return data != null ? Course.fromJson(data) : null;
  }

  Future<Course> create(Course course) async {
    final data = await insert(course.toInsertJson());
    return Course.fromJson(data);
  }

  /// Sell a course: create the course row and, optionally, its outstanding
  /// charge **in a single Postgres transaction**.
  ///
  /// Backed by the `sell_course_atomic` RPC (migration 031). Replaces the old
  /// two-call sequence (`courses.insert` then `financial_records.insert`),
  /// where a failure on the second call left a course the clinic delivers but
  /// never bills — silent revenue loss.
  ///
  /// Pass [charge] as null to record a course without billing it.
  ///
  /// The RPC is idempotent on `course.id`, so when the device is offline the
  /// call is queued and replayed later without ever duplicating the sale.
  /// Network failures are rethrown after queuing so the caller can show
  /// "saved offline, will sync" instead of pretending it succeeded.
  ///
  /// Throws [ForbiddenException] when the signed-in staff member is neither
  /// OWNER nor DOCTOR, and [InvalidQuantityException] when the charge amount
  /// is not positive.
  Future<Course> sellCourseAtomic({
    required Course course,
    FinancialRecord? charge,
  }) async {
    final params = <String, dynamic>{
      'p_course': {
        ...course.toInsertJson(),
        if (course.id.isNotEmpty) 'id': course.id,
      },
      'p_charge': charge == null
          ? null
          : {
              ...charge.toInsertJson(),
              if (charge.id.isNotEmpty) 'id': charge.id,
            },
    };

    try {
      final result = await client.rpc('sell_course_atomic', params: params);
      if (result == null) {
        throw const UnknownRepositoryException('sell_course_atomic returned no row');
      }
      return Course.fromJson(Map<String, dynamic>.from(result as Map));
    } on PostgrestException catch (e) {
      if (e.message.contains('forbidden')) {
        throw ForbiddenException(e.message, e);
      }
      if (e.message.contains('charge_amount_must_be_positive')) {
        throw InvalidQuantityException(e);
      }
      throw UnknownRepositoryException(e.message, e);
    } on Exception catch (e) {
      if (BaseRepository.looksLikeNetworkError(e)) {
        await OfflineSyncService.enqueueRpc(
          functionName: 'sell_course_atomic',
          params: params,
        );
      }
      rethrow;
    }
  }

  Future<Course> updateCourse(Course course) async {
    final data = await update(course.id, course.toUpdateJson());
    return Course.fromJson(data);
  }

  Future<void> deleteCourse(String id) => delete(id);

  /// Get active courses for a patient.
  Future<List<Course>> getByPatient({
    required String patientId,
    bool activeOnly = true,
  }) async {
    var query = client
        .from(tableName)
        .select()
        .eq('patient_id', patientId);

    if (activeOnly) {
      query = query.inFilter('status', [
        CourseStatus.active.dbValue,
        CourseStatus.low.dbValue,
      ]);
    }

    final data = await query.order('created_at', ascending: false);
    return data.map(Course.fromJson).toList();
  }

  /// Atomically increment `sessions_used` by 1 and refresh status.
  ///
  /// Backed by the `use_course_session` RPC (migration 015). Two
  /// concurrent calls are serialised by a row-level lock inside the
  /// RPC — the previous client-side read-modify-write could double-
  /// spend a session when two staff members clicked at the same time.
  ///
  /// Throws [NotFoundException] when the course id is unknown and
  /// [UnknownRepositoryException] for the `course_exhausted` case
  /// (all sessions already used) — callers can `toString()` to
  /// surface the server message.
  Future<Course> useSession(String courseId) async {
    try {
      final result = await client.rpc(
        'use_course_session',
        params: {'p_course_id': courseId},
      );
      if (result == null) {
        throw const NotFoundException('course');
      }
      // The RPC returns a single courses row (as JSONB via PostgREST).
      return Course.fromJson(Map<String, dynamic>.from(result as Map));
    } on PostgrestException catch (e) {
      if (e.code == 'P0002' || e.message.contains('not found')) {
        throw const NotFoundException('course');
      }
      throw UnknownRepositoryException(e.message, e);
    }
  }
}
