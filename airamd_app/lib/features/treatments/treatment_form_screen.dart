import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:intl/intl.dart';
import 'package:uuid/uuid.dart';
import '../../config/theme.dart';
import '../../core/models/models.dart';
import '../../core/providers/providers.dart';
import '../../core/repositories/base_repository.dart';
import '../../core/repositories/repository_exceptions.dart';
import '../../core/services/safety_check_service.dart';
import '../../core/services/audit_service.dart';
import '../../core/widgets/aira_feedback.dart';
import '../../core/widgets/aira_tap_effect.dart';
import '../../core/widgets/aira_premium_form.dart';
import '../../core/localization/app_localizations.dart';
import 'smart_pickers.dart';
import 'treatment_post_save_service.dart';
import '../settings/device_providers.dart';

part '_treatment_form_providers.dart';
part '_treatment_doctor_info_card.dart';

class TreatmentFormScreen extends ConsumerStatefulWidget {
  final String patientId;
  final String? treatmentId; // null = new
  final TreatmentCategory? initialCategory;
  final String? appointmentId;

  const TreatmentFormScreen({
    super.key,
    required this.patientId,
    this.treatmentId,
    this.initialCategory,
    this.appointmentId,
  });

  bool get isEdit => treatmentId != null && treatmentId != 'new';

  @override
  ConsumerState<TreatmentFormScreen> createState() =>
      _TreatmentFormScreenState();
}

class _TreatmentFormScreenState extends ConsumerState<TreatmentFormScreen> {
  final _formKey = GlobalKey<FormState>();
  bool _loading = false;
  bool _safetyChecked = false;
  List<SafetyWarning> _warnings = [];

  // SOAP Fields
  final _treatmentNameCtrl = TextEditingController();
  final _ccCtrl = TextEditingController(); // Chief Complaint
  final _objectiveCtrl = TextEditingController(); // Objective
  final _assessmentCtrl = TextEditingController(); // Assessment
  final _planCtrl = TextEditingController(); // Plan
  final _notesCtrl = TextEditingController();

  // Device / Laser fields
  final _deviceCtrl = TextEditingController();
  final _energyCtrl = TextEditingController();
  final _pulseSpotCtrl = TextEditingController();
  final _totalShotsCtrl = TextEditingController();
  final _unitsUsedCtrl = TextEditingController();

  // Follow-up
  final _followUpTimeCtrl = TextEditingController();
  DateTime? _followUpDate;
  // When true (default), saving the treatment also creates a calendar
  // appointment for the follow-up so the patient/clinic both see it on the
  // booking screen — fulfils the client's "link appointments to treatment
  // history" request.
  bool _createFollowUpAppointment = true;

  // Dropdowns
  late TreatmentCategory _category;
  TreatmentResponse _response = TreatmentResponse.notApplicable;
  String? _selectedDoctorId;
  bool _doctorSelectionPrimed = false;

  // Products used — list of {name, quantity}
  final List<Map<String, dynamic>> _productsUsed = [];

  // Additional machines used (laser/device sessions) — list of
  // {name, parameters}. Parallel controllers keep cursor position
  // stable while typing. Added in Round 4 (May 24 2026).
  final List<Map<String, dynamic>> _machinesUsed = [];
  final List<TextEditingController> _machineNameCtrls = [];
  final List<TextEditingController> _machineParamCtrls = [];

  // Adverse events & instructions
  final List<String> _adverseEvents = [];
  final List<String> _instructions = [];
  final _adverseCtrl = TextEditingController();
  final _instructionCtrl = TextEditingController();

  // ─── Optional embedded service/course sale (per client Jun 2026) ───
  // Lets the doctor record the SOAP treatment AND sell a single service or
  // course (with price + outstanding charge) in one screen — no need to
  // open the separate course form.
  bool _sellService = false;
  bool _svcIsCourse = false;
  int _svcDiscountPct = 0;
  final _svcPriceCtrl = TextEditingController();
  final _svcSessionsCtrl = TextEditingController(text: '5');
  final _svcBonusCtrl = TextEditingController(text: '0');

  @override
  void dispose() {
    _treatmentNameCtrl.dispose();
    _ccCtrl.dispose();
    _objectiveCtrl.dispose();
    _assessmentCtrl.dispose();
    _planCtrl.dispose();
    _notesCtrl.dispose();
    _deviceCtrl.dispose();
    _energyCtrl.dispose();
    _pulseSpotCtrl.dispose();
    _totalShotsCtrl.dispose();
    _unitsUsedCtrl.dispose();
    _followUpTimeCtrl.dispose();
    _adverseCtrl.dispose();
    _instructionCtrl.dispose();
    _svcPriceCtrl.dispose();
    _svcSessionsCtrl.dispose();
    _svcBonusCtrl.dispose();
    for (final c in _machineNameCtrls) {
      c.dispose();
    }
    for (final c in _machineParamCtrls) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _category = widget.initialCategory ?? TreatmentCategory.injectable;
    if (widget.isEdit) {
      _loadExisting();
    }
  }

  Future<void> _loadExisting() async {
    final repo = ref.read(treatmentRepoProvider);
    final record = await repo.get(widget.treatmentId!);
    if (record == null || !mounted) return;

    setState(() {
      _treatmentNameCtrl.text = record.treatmentName;
      _ccCtrl.text = record.chiefComplaint ?? '';
      _objectiveCtrl.text = record.objective ?? '';
      _assessmentCtrl.text = record.assessment ?? '';
      _planCtrl.text = record.plan ?? '';
      _notesCtrl.text = record.notes ?? '';
      _deviceCtrl.text = record.device ?? '';
      _energyCtrl.text = record.energy ?? '';
      _pulseSpotCtrl.text = record.pulseSpot ?? '';
      _totalShotsCtrl.text = record.totalShots ?? '';
      _unitsUsedCtrl.text =
          record.actualUnitsUsed?.toString() ?? '';
      _followUpDate = record.followUpDate;
      _followUpTimeCtrl.text = record.followUpTime ?? '';
      _category = record.category;
      _selectedDoctorId = record.doctorId;
      _doctorSelectionPrimed = true;
      _response = record.responseToPrevious;
      _adverseEvents.addAll(record.adverseEvents);
      _instructions.addAll(record.instructions);
      for (final p in record.productsUsed) {
        if (p is Map) {
          _productsUsed.add(Map<String, dynamic>.from(p));
        }
      }
      for (final m in record.machinesUsed) {
        if (m is Map) {
          final entry = Map<String, dynamic>.from(m);
          _machinesUsed.add(entry);
          _machineNameCtrls
              .add(TextEditingController(text: (entry['name'] ?? '').toString()));
          _machineParamCtrls.add(
              TextEditingController(text: (entry['parameters'] ?? '').toString()));
        }
      }
      _safetyChecked = true; // Skip safety for edits
    });
  }

  void _addMachine() {
    setState(() {
      _machinesUsed.add({'name': '', 'parameters': ''});
      _machineNameCtrls.add(TextEditingController());
      _machineParamCtrls.add(TextEditingController());
    });
  }

  void _removeMachine(int index) {
    setState(() {
      _machinesUsed.removeAt(index);
      _machineNameCtrls.removeAt(index).dispose();
      _machineParamCtrls.removeAt(index).dispose();
    });
  }

  // ─── Phase 5: Smart picker integration ──────────────────────────────

  /// Maps a `ServiceCategory` (catalog) → `TreatmentCategory` (record).
  /// `HA` and `INJECTABLE` both become injectable; everything else
  /// passes straight through.
  TreatmentCategory _serviceToTreatmentCategory(ServiceCategory c) {
    switch (c) {
      case ServiceCategory.ha:
      case ServiceCategory.injectable:
        return TreatmentCategory.injectable;
      case ServiceCategory.laser:
        return TreatmentCategory.laser;
      case ServiceCategory.treatment:
        return TreatmentCategory.treatment;
      case ServiceCategory.other:
        return TreatmentCategory.other;
    }
  }

  Future<void> _onPickService() async {
    final selected = await pickService(context: context, ref: ref);
    if (selected == null || !mounted) return;
    setState(() {
      _treatmentNameCtrl.text = selected.name;
      _category = _serviceToTreatmentCategory(selected.category);
      _safetyChecked = false;
    });
  }

  Future<void> _onPickProductFromCatalog() async {
    final entry = await pickProductForUse(context: context, ref: ref);
    if (entry == null || !mounted) return;
    setState(() {
      _productsUsed.add(entry);
      _safetyChecked = false;
    });
  }

  Future<void> _onPickTemplate() async {
    final tpl = await pickTreatmentTemplate(context: context, ref: ref);
    if (tpl == null || !mounted) return;

    // Resolve service-name suggestions → real Service rows (so we get
    // pricing + the canonical name) and append them to the treatment
    // name if the field is empty.
    final services = await ref.read(serviceListProvider.future);
    final matchedServices = <Service>[];
    for (final name in tpl.suggestedServices) {
      try {
        matchedServices.add(services.firstWhere(
          (s) => s.name.toLowerCase() == name.toLowerCase(),
        ));
      } catch (_) {
        // No matching service — skip silently.
      }
    }

    if (!mounted) return;
    setState(() {
      // Treatment name: prefer template name, but if user already typed
      // something, keep theirs and append the combo as a hint.
      if (_treatmentNameCtrl.text.trim().isEmpty) {
        _treatmentNameCtrl.text = tpl.name;
      }
      _category = tpl.category;

      // Append suggested products to the existing list.
      for (final raw in tpl.suggestedProducts) {
        if (raw is Map) {
          _productsUsed.add(Map<String, dynamic>.from(raw));
        }
      }

      // Append default instructions (deduplicated).
      for (final ins in tpl.defaultInstructions) {
        if (!_instructions.contains(ins)) _instructions.add(ins);
      }

      _safetyChecked = false;
    });

    if (mounted && matchedServices.isNotEmpty) {
      final isThai = context.l10n.isThai;
      final names = matchedServices.map((s) => s.name).join(', ');
      AiraFeedback.success(
        context,
        isThai
            ? 'ใช้ template "${tpl.name}" แล้ว • บริการ: $names'
            : 'Applied "${tpl.name}" template • Services: $names',
      );
    }
  }

  Future<void> _runSafetyCheck() async {
    final patient =
        await ref.read(patientByIdProvider(widget.patientId).future);
    if (patient == null) return;

    final history =
        await ref.read(treatmentsByPatientProvider(widget.patientId).future);
    final rules = await ref.read(treatmentRulesProvider.future);

    final productNames = _productsUsed.map((p) => p['name']?.toString() ?? '').toList();

    final warnings = SafetyCheckService.checkAll(
      patient: patient,
      treatmentName: _treatmentNameCtrl.text.trim(),
      category: _category,
      patientHistory: history,
      rules: rules,
      productsToUse: productNames,
    );

    setState(() {
      _warnings = warnings;
      _safetyChecked = true;
    });

    if (warnings.any((w) => w.level == WarningLevel.danger)) {
      if (!mounted) return;
      final proceed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Row(
            children: [
              const Icon(Icons.warning_amber_rounded,
                  color: Colors.red, size: 28),
              const SizedBox(width: 8),
              Text(context.l10n.safetyWarning),
            ],
          ),
          content: SizedBox(
            width: double.maxFinite,
            child: ListView(
              shrinkWrap: true,
              children: warnings
                  .where((w) => w.level == WarningLevel.danger)
                  .map((w) => Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Icon(Icons.error, color: Colors.red, size: 20),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(w.title,
                                      style: const TextStyle(
                                          fontWeight: FontWeight.bold)),
                                  Text(w.message,
                                      style: TextStyle(
                                          fontSize: 13,
                                          color: Colors.grey[700])),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ))
                  .toList(),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(context.l10n.cancel),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(context.l10n.proceedAnyway,
                  style: const TextStyle(color: Colors.white)),
            ),
          ],
        ),
      );
      if (proceed != true) {
        setState(() => _safetyChecked = false);
      }
    }
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;

    if (!_safetyChecked) {
      await _runSafetyCheck();
      if (!_safetyChecked) return;
    }

    setState(() => _loading = true);

    final clinicId = ref.read(currentClinicIdProvider);
    if (clinicId == null) {
      setState(() => _loading = false);
      if (mounted) {
        AiraFeedback.error(context, context.l10n.clinicContextMissing);
      }
      return;
    }

    final stockValidationError = await _validateProductUsage();
    if (stockValidationError != null) {
      if (mounted) {
        AiraFeedback.error(context, stockValidationError);
      }
      setState(() => _loading = false);
      return;
    }

    final record = TreatmentRecord(
      id: widget.isEdit ? widget.treatmentId! : const Uuid().v4(),
      clinicId: clinicId,
      patientId: widget.patientId,
      doctorId: _selectedDoctorId,
      appointmentId: widget.appointmentId,
      date: DateTime.now(),
      category: _category,
      treatmentName: _treatmentNameCtrl.text.trim(),
      chiefComplaint:
          _ccCtrl.text.trim().isEmpty ? null : _ccCtrl.text.trim(),
      objective: _objectiveCtrl.text.trim().isEmpty
          ? null
          : _objectiveCtrl.text.trim(),
      assessment: _assessmentCtrl.text.trim().isEmpty
          ? null
          : _assessmentCtrl.text.trim(),
      plan:
          _planCtrl.text.trim().isEmpty ? null : _planCtrl.text.trim(),
      device: _deviceCtrl.text.trim().isEmpty
          ? null
          : _deviceCtrl.text.trim(),
      energy: _energyCtrl.text.trim().isEmpty
          ? null
          : _energyCtrl.text.trim(),
      pulseSpot: _pulseSpotCtrl.text.trim().isEmpty
          ? null
          : _pulseSpotCtrl.text.trim(),
      totalShots: _totalShotsCtrl.text.trim().isEmpty
          ? null
          : _totalShotsCtrl.text.trim(),
      productsUsed: _productsUsed,
      // Drop entries where both fields are empty so the DB row stays clean.
      machinesUsed: _machinesUsed.where((m) {
        final n = (m['name'] ?? '').toString().trim();
        final p = (m['parameters'] ?? '').toString().trim();
        return n.isNotEmpty || p.isNotEmpty;
      }).toList(),
      actualUnitsUsed: double.tryParse(_unitsUsedCtrl.text.trim()),
      responseToPrevious: _response,
      adverseEvents: _adverseEvents,
      instructions: _instructions,
      followUpDate: _followUpDate,
      followUpTime: _followUpTimeCtrl.text.trim().isEmpty
          ? null
          : _followUpTimeCtrl.text.trim(),
      notes:
          _notesCtrl.text.trim().isEmpty ? null : _notesCtrl.text.trim(),
    );

    try {
      final repo = ref.read(treatmentRepoProvider);
      final linkedAppointment = widget.appointmentId != null && widget.appointmentId!.isNotEmpty
          ? await ref.read(
              _preferredAppointmentProvider((
                patientId: widget.patientId,
                appointmentId: widget.appointmentId,
              )).future,
            )
          : null;
      if (widget.isEdit) {
        await repo.updateRecord(record);
      } else {
        // Atomic save: treatment row + inventory_transactions + per-product
        // stock deduction all happen inside one Postgres transaction
        // (`record_treatment_atomic` RPC). Either everything is persisted, or
        // nothing is — no more half-saved treatments with un-deducted stock.
        final inventoryOps = TreatmentPostSaveService.buildInventoryOps(
          productsUsed: _productsUsed,
          treatmentName: record.treatmentName,
        );
        try {
          await repo.createWithInventory(
            record: record,
            inventory: inventoryOps,
          );
        } on InsufficientStockException catch (e) {
          if (mounted) {
            final productLabel =
                e.productName != null ? ': ${e.productName}' : '';
            AiraFeedback.error(
              context,
              context.l10n.isThai
                  ? 'สต็อกไม่พอ$productLabel — ยังไม่ได้บันทึกการรักษา'
                  : 'Insufficient stock$productLabel — treatment not saved',
            );
          }
          return;
        }

        // Mark the linked appointment completed AFTER the atomic save.
        // Kept outside the transaction because a missed status update is
        // recoverable and shouldn't roll back the patient's clinical record.
        await const TreatmentPostSaveService().markLinkedAppointmentCompleted(
          record: record,
          updateAppointmentStatus: (appointmentId, status) async {
            await ref.read(appointmentRepoProvider).updateStatus(
                  appointmentId,
                  status,
                );
          },
        );
      }
      // ─── Auto-create follow-up appointment ───
      // When the user has set a follow-up date AND time AND kept the toggle
      // enabled, also create a calendar appointment so the follow-up shows up
      // in the booking screen and can be reminded on. We do this only on
      // *new* records (not edit) to avoid duplicating appointments on every
      // re-save and only for records with a clear follow-up plan.
      var followUpAppointmentCreated = false;
      DateTime? createdFollowUpDate;
      if (!widget.isEdit &&
          _createFollowUpAppointment &&
          _followUpDate != null &&
          _followUpTimeCtrl.text.trim().isNotEmpty) {
        try {
          final time = _followUpTimeCtrl.text.trim();
          // End time = +30 min (best-effort, falls back to start time on parse fail)
          String endTime = time;
          final parts = time.split(':');
          if (parts.length == 2) {
            final h = int.tryParse(parts[0]);
            final m = int.tryParse(parts[1]);
            if (h != null && m != null) {
              final endDt = DateTime(0, 1, 1, h, m).add(const Duration(minutes: 30));
              endTime = '${endDt.hour.toString().padLeft(2, '0')}:${endDt.minute.toString().padLeft(2, '0')}';
            }
          }
          final apptRepo = ref.read(appointmentRepoProvider);
          // Build the follow-up label without touching `context` after the
          // earlier awaits to avoid use_build_context_synchronously warnings —
          // the prefix is intentionally hard-coded EN/TH because saving to the
          // DB shouldn't depend on the active locale at save-time anyway.
          final tnameTrim = _treatmentNameCtrl.text.trim();
          final newAppt = Appointment(
            id: '',
            clinicId: clinicId,
            patientId: widget.patientId,
            doctorId: _selectedDoctorId,
            date: _followUpDate!,
            startTime: time,
            endTime: endTime,
            status: AppointmentStatus.newAppt,
            treatmentType: tnameTrim.isEmpty
                ? null
                : 'Follow-up: $tnameTrim',
            // Bidirectional link (migration 016): store the originating
            // treatment record ID on the appointment so the calendar card
            // can navigate back to the treatment.
            treatmentRecordId: record.id,
            notes:
                'Follow-up for treatment ${record.id} (${record.treatmentName})',
          );
          final createdAppt = await apptRepo.create(newAppt);
          followUpAppointmentCreated = true;
          createdFollowUpDate = _followUpDate;

          // Back-link: update treatment record with the new appointment ID
          // so the treatment card can show "📅 Follow-up booked on {date}".
          if (createdAppt.id.isNotEmpty) {
            try {
              await ref.read(treatmentRepoProvider).updateFollowUpAppointmentId(
                    treatmentId: record.id,
                    followUpAppointmentId: createdAppt.id,
                  );
            } catch (_) {
              // Non-fatal — the appointment was still created; the link
              // will be set on the next retry / manual save.
            }
          }
        } catch (e) {
          // Non-fatal: surface to the user but don't block the success flow.
          if (mounted) {
            AiraFeedback.warning(
              context,
              context.l10n.isThai
                  ? 'บันทึกการรักษาสำเร็จ แต่สร้างนัดติดตามผลอัตโนมัติไม่สำเร็จ: $e'
                  : 'Treatment saved, but auto-creating follow-up appointment failed: $e',
            );
          }
        }
      }

      ref.invalidate(treatmentsByPatientProvider(widget.patientId));
      ref.invalidate(todayTreatmentsProvider);
      ref.invalidate(dashboardStatsProvider);
      ref.invalidate(productListProvider);
      ref.invalidate(lowStockAlertsProvider);
      ref.invalidate(appointmentsByPatientProvider(widget.patientId));
      ref.invalidate(todayAppointmentsProvider);
      ref.invalidate(todayAppointmentCountProvider);
      if (linkedAppointment != null) {
        ref.invalidate(
          appointmentsByDateProvider(
            DateTime(
              linkedAppointment.date.year,
              linkedAppointment.date.month,
              linkedAppointment.date.day,
            ),
          ),
        );
      }
      if (createdFollowUpDate != null) {
        ref.invalidate(
          appointmentsByDateProvider(
            DateTime(
              createdFollowUpDate.year,
              createdFollowUpDate.month,
              createdFollowUpDate.day,
            ),
          ),
        );
      }

      // Audit log
      ref.read(auditServiceProvider).log(
        action: widget.isEdit ? 'UPDATE_TREATMENT' : 'CREATE_TREATMENT',
        entityType: 'treatment_records',
        entityId: record.id,
        newData: {'treatment_name': record.treatmentName, 'patient_id': record.patientId, 'category': record.category.dbValue, 'doctor_id': record.doctorId, 'appointment_id': record.appointmentId},
      );

      // ─── Optional: sell single service / course + outstanding charge ───
      // Only on new records, only when the user enabled the pricing block and
      // entered a positive price. Non-fatal: a failure here must not roll back
      // the clinical record (mirrors the follow-up appointment side-effect).
      var serviceSold = false;
      if (!widget.isEdit && _sellService) {
        final base = double.tryParse(_svcPriceCtrl.text.trim());
        if (base != null && base > 0) {
          final finalPrice =
              _svcDiscountPct > 0 ? base * (1 - _svcDiscountPct / 100) : base;
          final bought = _svcIsCourse
              ? (int.tryParse(_svcSessionsCtrl.text.trim()) ?? 1)
              : 1;
          final bonus = _svcIsCourse
              ? (int.tryParse(_svcBonusCtrl.text.trim()) ?? 0)
              : 0;
          final discountTag =
              _svcDiscountPct > 0 ? 'ส่วนลด $_svcDiscountPct%' : '';
          try {
            final courseId = const Uuid().v4();
            // One transaction for the course + its charge (migration 031).
            // Selling them as two separate calls could bill nothing while the
            // course still existed, which is unrecoverable revenue loss.
            await ref.read(courseRepoProvider).sellCourseAtomic(
                  course: Course(
                    id: courseId,
                    clinicId: clinicId,
                    patientId: widget.patientId,
                    name: record.treatmentName,
                    price: finalPrice,
                    sessionsBought: bought,
                    sessionsBonus: bonus,
                    treatmentCategory: _category.dbValue.toLowerCase(),
                    responsibleDoctorId: (_selectedDoctorId != null &&
                            _selectedDoctorId!.isNotEmpty)
                        ? _selectedDoctorId
                        : null,
                    notes: discountTag.isEmpty ? null : discountTag,
                  ),
                  charge: FinancialRecord(
                    id: const Uuid().v4(),
                    clinicId: clinicId,
                    patientId: widget.patientId,
                    courseId: courseId,
                    type: FinancialType.charge,
                    amount: finalPrice,
                    description:
                        'ค่าบริการ: ${record.treatmentName}${discountTag.isNotEmpty ? ' • $discountTag' : ''}',
                    isOutstanding: true,
                  ),
                );
            serviceSold = true;
            ref.invalidate(courseListProvider);
            ref.invalidate(coursesByPatientProvider(widget.patientId));
            ref.invalidate(financialListProvider);
            ref.invalidate(outstandingRecordsProvider);
            ref.invalidate(financialsByPatientProvider(widget.patientId));
          } catch (e) {
            // The clinical record is already committed and must not be rolled
            // back, so the sale failure is reported instead of thrown. It is
            // now all-or-nothing: either both course and charge exist, or
            // neither does — so the warning is always actionable.
            if (mounted) {
              final offline = BaseRepository.looksLikeNetworkError(e);
              final forbidden = e is ForbiddenException;
              AiraFeedback.warning(
                context,
                offline
                    ? (context.l10n.isThai
                        ? 'บันทึกการรักษาแล้ว — รายการขายอยู่ในคิว จะซิงค์เมื่อกลับมาออนไลน์'
                        : 'Treatment saved — the sale is queued and will sync when back online.')
                    : forbidden
                        ? (context.l10n.isThai
                            ? 'บันทึกการรักษาแล้ว แต่บัญชีนี้ไม่มีสิทธิ์ขายคอร์ส/ออกบิล'
                            : 'Treatment saved, but this account cannot sell courses or issue bills.')
                        : (context.l10n.isThai
                            ? 'บันทึกการรักษาสำเร็จ แต่ยังไม่ได้สร้างรายการขายและบิล (ไม่มีบิลค้างครึ่งใบ): $e'
                            : 'Treatment saved, but no sale or bill was created (no half-written bill): $e'),
              );
            }
          }
        }
      }

      if (mounted) {
        AiraFeedback.success(
          context,
          widget.isEdit
              ? (context.l10n.isThai ? 'อัปเดตบันทึกการรักษาเรียบร้อยแล้ว' : 'Treatment record updated successfully')
              : (context.l10n.isThai ? 'บันทึกการรักษาเรียบร้อยแล้ว' : 'Treatment record saved successfully'),
        );
        if (followUpAppointmentCreated) {
          AiraFeedback.info(context, context.l10n.followUpCreated);
        }
        if (serviceSold) {
          AiraFeedback.info(
            context,
            context.l10n.isThai
                ? 'สร้างรายการบริการ/คอร์ส และค่าใช้จ่ายค้างชำระเรียบร้อย'
                : 'Service/course and outstanding charge created',
          );
        }
        context.pop();
      }
    } catch (e) {
      if (mounted) {
        AiraFeedback.error(context, context.l10n.saveFailed('$e'));
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  // ─── ครั้งเดียว / คอร์ส toggle (embedded sale) ───
  Widget _buildSvcTypeToggle() {
    final isThai = context.l10n.isThai;
    Widget seg(String label, IconData icon, bool selected, VoidCallback onTap) {
      return Expanded(
        child: AiraTapEffect(
          onTap: onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            padding: const EdgeInsets.symmetric(vertical: 10),
            decoration: BoxDecoration(
              color: selected ? AiraColors.woodDk : Colors.transparent,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              Icon(icon, size: 16, color: selected ? Colors.white : AiraColors.muted),
              const SizedBox(width: 6),
              Text(
                label,
                style: GoogleFonts.plusJakartaSans(fontSize: 13, fontWeight: FontWeight.w700, color: selected ? Colors.white : AiraColors.muted),
              ),
            ]),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: AiraColors.creamDk,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AiraColors.woodPale.withValues(alpha: 0.3)),
      ),
      child: Row(children: [
        seg(isThai ? 'ครั้งเดียว' : 'Single', Icons.bolt_rounded, !_svcIsCourse,
            () => setState(() => _svcIsCourse = false)),
        seg(isThai ? 'คอร์ส' : 'Course', Icons.card_membership_rounded, _svcIsCourse,
            () => setState(() => _svcIsCourse = true)),
      ]),
    );
  }

  // ─── บริการ / ค่าใช้จ่าย (ขายบริการ/คอร์ส ในหน้าเดียวกับการบันทึกหัตถการ) ───
  Widget _buildServiceSaleSection() {
    final l = context.l10n;
    final isThai = l.isThai;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AiraSectionHeader(
          step: 0,
          icon: Icons.sell_rounded,
          title: isThai ? 'บริการ / ค่าใช้จ่าย' : 'Service / Charge',
          subtitle: isThai
              ? 'ขายบริการครั้งเดียวหรือคอร์ส + ตั้งราคา (ไม่บังคับ)'
              : 'Sell a single service or course + set price (optional)',
        ),
        AiraPremiumCard(accentColor: AiraColors.gold, children: [
          Row(children: [
            Icon(Icons.receipt_long_rounded, size: 18, color: _sellService ? AiraColors.gold : AiraColors.muted),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    isThai ? 'คิดราคา / ขายบริการนี้' : 'Charge / sell this service',
                    style: GoogleFonts.plusJakartaSans(fontSize: 14, fontWeight: FontWeight.w700, color: AiraColors.charcoal),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    isThai ? 'สร้างรายการค้างชำระให้อัตโนมัติเมื่อบันทึก' : 'Auto-creates an outstanding charge on save',
                    style: GoogleFonts.plusJakartaSans(fontSize: 11, color: AiraColors.muted, height: 1.3),
                  ),
                ],
              ),
            ),
            Switch(value: _sellService, activeColor: AiraColors.gold, onChanged: (v) => setState(() => _sellService = v)),
          ]),
          if (_sellService) ...[
            const SizedBox(height: 14),
            _buildSvcTypeToggle(),
            const SizedBox(height: 14),
            if (_svcIsCourse) ...[
              Row(children: [
                Expanded(
                  child: TextFormField(
                    controller: _svcSessionsCtrl,
                    style: airaFieldTextStyle,
                    decoration: airaFieldDecoration(label: isThai ? 'จำนวนครั้ง' : 'Sessions', prefixIcon: Icons.confirmation_number_rounded),
                    keyboardType: TextInputType.number,
                    onChanged: (_) => setState(() {}),
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: TextFormField(
                    controller: _svcBonusCtrl,
                    style: airaFieldTextStyle,
                    decoration: airaFieldDecoration(label: isThai ? 'แถม (ครั้ง)' : 'Bonus', prefixIcon: Icons.card_giftcard_rounded),
                    keyboardType: TextInputType.number,
                    onChanged: (_) => setState(() {}),
                  ),
                ),
              ]),
              const SizedBox(height: 14),
            ],
            TextFormField(
              controller: _svcPriceCtrl,
              style: airaFieldTextStyle,
              decoration: airaFieldDecoration(
                label: '${_svcIsCourse ? l.pricePerCourse : l.pricePerSession} (฿)',
                hint: isThai ? 'เช่น 15000' : 'e.g. 15000',
                prefixIcon: Icons.payments_rounded,
              ),
              keyboardType: TextInputType.number,
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 12),
            Row(children: [
              const Icon(Icons.local_offer_rounded, size: 16, color: AiraColors.muted),
              const SizedBox(width: 6),
              Text(isThai ? 'ส่วนลด' : 'Discount', style: GoogleFonts.plusJakartaSans(fontSize: 12, fontWeight: FontWeight.w600, color: AiraColors.muted)),
              const SizedBox(width: 10),
              ...[0, 5, 10, 20].map((pct) {
                final selected = _svcDiscountPct == pct;
                return Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: AiraTapEffect(
                    onTap: () => setState(() => _svcDiscountPct = pct),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        color: selected ? AiraColors.gold : AiraColors.creamDk,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: selected ? AiraColors.gold : AiraColors.woodPale.withValues(alpha: 0.3)),
                      ),
                      child: Text(
                        pct == 0 ? (isThai ? 'ไม่มี' : 'None') : '$pct%',
                        style: GoogleFonts.plusJakartaSans(fontSize: 12, fontWeight: FontWeight.w700, color: selected ? Colors.white : AiraColors.charcoal),
                      ),
                    ),
                  ),
                );
              }),
            ]),
            Builder(builder: (_) {
              final base = double.tryParse(_svcPriceCtrl.text.trim()) ?? 0;
              if (base <= 0) return const SizedBox.shrink();
              final finalAmt = _svcDiscountPct > 0 ? base * (1 - _svcDiscountPct / 100) : base;
              final sessions = _svcIsCourse
                  ? ((int.tryParse(_svcSessionsCtrl.text.trim()) ?? 0) + (int.tryParse(_svcBonusCtrl.text.trim()) ?? 0))
                  : 1;
              final perSession = sessions > 0 ? finalAmt / sessions : finalAmt;
              return Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: AiraColors.sage.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: AiraColors.sage.withValues(alpha: 0.25)),
                  ),
                  child: Row(children: [
                    const Icon(Icons.check_circle_rounded, size: 16, color: AiraColors.sage),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _svcIsCourse
                            ? (isThai
                                ? 'รวม ฿${finalAmt.toStringAsFixed(0)} • ฿${perSession.toStringAsFixed(0)}/ครั้ง × $sessions'
                                : 'Total ฿${finalAmt.toStringAsFixed(0)} • ฿${perSession.toStringAsFixed(0)}/session × $sessions')
                            : (isThai ? 'ราคาสุทธิ ฿${finalAmt.toStringAsFixed(0)}' : 'Net ฿${finalAmt.toStringAsFixed(0)}'),
                        style: GoogleFonts.plusJakartaSans(fontSize: 13, fontWeight: FontWeight.w700, color: AiraColors.sage),
                      ),
                    ),
                  ]),
                ),
              );
            }),
          ],
        ]),
        const SizedBox(height: 28),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final _ = ref.watch(isThaiProvider); // keep provider active for l10n rebuild
    final doctorsAsync = ref.watch(_availableDoctorsProvider);
    final currentStaff = ref.watch(currentStaffProvider).valueOrNull;
    final preferredAppointment = ref.watch(
      _preferredAppointmentProvider((patientId: widget.patientId, appointmentId: widget.appointmentId)),
    ).valueOrNull;
    final catLabel = _categoryLabel(_category);
    _primeDoctorSelection(doctorsAsync.valueOrNull ?? const [], currentStaff, preferredAppointment);
    return Scaffold(
      backgroundColor: AiraColors.cream,
      body: Column(
        children: [
          AiraPremiumHeader(
            title: widget.isEdit
                ? context.l10n.editRecord(catLabel)
                : context.l10n.newRecord(catLabel),
            subtitle: context.l10n.soapSubtitle,
            loading: _loading,
            onBack: () => context.pop(),
            onSave: _loading ? null : _save,
            saveLabel: context.l10n.save,
            steps: premiumSteps([
              (1, context.l10n.info),
              (2, 'SOAP'),
              (3, context.l10n.products),
              (4, context.l10n.results),
            ]),
          ),
          Expanded(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 760),
                child: Form(
                  key: _formKey,
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(24, 28, 24, 24),
                    children: [
                      // Safety warnings banner
                      if (_warnings.isNotEmpty) _buildWarningsBanner(),

                      // ─── Quick Start (Phase 5) ─────────────────────────
                      // Combo template + service catalog pickers — let the
                      // doctor fill the entire form with one tap when the
                      // procedure matches a saved combo or seeded service.
                      _buildQuickStartRow(),
                      const SizedBox(height: 24),

                      // ─── Section 1: Treatment Info ───
                      const AiraSectionHeader(
                        step: 1,
                        icon: Icons.medical_services_rounded,
                        title: 'ข้อมูลการรักษา',
                        subtitle: 'ชื่อหัตถการ, หมวดหมู่, แพทย์ผู้รับผิดชอบ',
                      ),
                      _buildTreatmentInfoSection(doctorsAsync, preferredAppointment),
                      const SizedBox(height: 28),

                      // ─── Service / Course sale (optional, new records only) ───
                      if (!widget.isEdit) _buildServiceSaleSection(),

                      // ─── Section 2: SOAP Notes ───
                      const AiraSectionHeader(
                        step: 2,
                        icon: Icons.edit_note_rounded,
                        title: 'SOAP Notes',
                        subtitle: 'Chief Complaint, Objective, Assessment, Plan',
                      ),
                      _buildSoapSection(),
                      const SizedBox(height: 28),

                      // ─── Section 3: อุปกรณ์ + ผลิตภัณฑ์ที่ใช้ (รวมกลุ่มเดียว) ───
                      // Per client feedback (May 17): "ผลิตภัณฑ์ที่ใช้ ให้อยู่
                      // ส่วนเดียวกัน" — device parameters and products are now
                      // shown under one section header so the user sees them
                      // as a single "what was used" group.
                      AiraSectionHeader(
                        step: 3,
                        icon: Icons.inventory_2_rounded,
                        title: context.l10n.isThai
                            ? 'อุปกรณ์ + ผลิตภัณฑ์ที่ใช้'
                            : 'Devices + Products Used',
                        subtitle: context.l10n.isThai
                            ? 'เครื่อง, พารามิเตอร์, ผลิตภัณฑ์, จำนวน'
                            : 'Device, parameters, products, quantity',
                      ),
                      if (_category == TreatmentCategory.laser) ...[
                        _buildDeviceSection(),
                        const SizedBox(height: 14),
                      ],
                      _buildProductsSection(),
                      const SizedBox(height: 28),

                      // ─── Section 4: Response + Adverse events ───
                      const AiraSectionHeader(
                        step: 4,
                        icon: Icons.assessment_rounded,
                        title: 'ผลการรักษา',
                        subtitle: 'Response, Adverse Events',
                      ),
                      _buildResponseSection(),
                      const SizedBox(height: 28),

                      // ─── Follow-up ───
                      const AiraSectionHeader(
                        step: 0,
                        icon: Icons.calendar_month_rounded,
                        title: 'นัดติดตามผล',
                        subtitle: 'วันนัด, เวลานัด',
                      ),
                      _buildFollowUpSection(),
                      const SizedBox(height: 28),

                      // ─── Instructions ───
                      const AiraSectionHeader(
                        step: 0,
                        icon: Icons.checklist_rounded,
                        title: 'คำแนะนำหลังทำหัตถการ',
                        subtitle: 'เลือกจากรายการ หรือเพิ่มเอง',
                      ),
                      _buildInstructionsSection(),
                      const SizedBox(height: 28),

                      // ─── Notes ───
                      const AiraSectionHeader(
                        step: 0,
                        icon: Icons.note_rounded,
                        title: 'หมายเหตุเพิ่มเติม',
                      ),
                      AiraPremiumCard(
                        accentColor: AiraColors.muted,
                        children: [
                          TextFormField(
                            controller: _notesCtrl,
                            maxLines: 3,
                            style: airaFieldTextStyle,
                            decoration: airaFieldDecoration(label: 'หมายเหตุ', hint: 'หมายเหตุ...', prefixIcon: Icons.notes_rounded),
                          ),
                          const SizedBox(height: 8),
                        ],
                      ),
                      const SizedBox(height: 32),

                      // Optional pre-flight safety check (still surfaced for
                      // users who want to see warnings before saving). The
                      // primary Save button is now ALWAYS visible — when tapped
                      // it runs the safety check internally before persisting.
                      if (!_safetyChecked) ...[
                        AiraSafetyCheckButton(
                          onTap: () {
                            if (_treatmentNameCtrl.text.trim().isNotEmpty) {
                              _runSafetyCheck();
                            } else {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(content: Text(context.l10n.specifyTreatmentFirst)),
                              );
                            }
                          },
                        ),
                        const SizedBox(height: 12),
                      ],
                      AiraPremiumSaveButton(
                        label: _loading
                            ? context.l10n.saving
                            : context.l10n.saveTreatment,
                        loading: _loading,
                        onTap: _save,
                      ),
                      const SizedBox(height: 16),
                      const AiraBrandingFooter(),
                      const SizedBox(height: 40),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }


  Widget _buildWarningsBanner() {
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: _warnings.any((w) => w.level == WarningLevel.danger)
            ? Colors.red.shade50
            : Colors.orange.shade50,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: _warnings.any((w) => w.level == WarningLevel.danger)
              ? Colors.red.shade200
              : Colors.orange.shade200,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.shield_rounded,
                size: 18,
                color: _warnings.any((w) => w.level == WarningLevel.danger)
                    ? Colors.red
                    : Colors.orange,
              ),
              const SizedBox(width: 6),
              Text(
                'ผลตรวจสอบความปลอดภัย (${_warnings.length} รายการ)',
                style: GoogleFonts.plusJakartaSans(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ...(_warnings.map((w) => Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      w.level == WarningLevel.danger
                          ? Icons.error
                          : w.level == WarningLevel.caution
                              ? Icons.warning_amber_rounded
                              : Icons.info_outline,
                      size: 16,
                      color: w.level == WarningLevel.danger
                          ? Colors.red
                          : w.level == WarningLevel.caution
                              ? Colors.orange
                              : AiraColors.woodMid,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '${w.title}: ${w.message}',
                        style: GoogleFonts.plusJakartaSans(fontSize: 12),
                      ),
                    ),
                  ],
                ),
              ))),
        ],
      ),
    );
  }

  double? _parseQuantity(dynamic raw) {
    if (raw is num) return raw.toDouble();
    return double.tryParse(raw?.toString() ?? '');
  }

  Future<String?> _validateProductUsage() async {
    final isThai = context.l10n.isThai;
    final products = await ref.read(productListProvider.future);
    final productById = <String, Product>{
      for (final product in products) product.id: product,
    };

    for (final productUsage in _productsUsed) {
      final name = productUsage['name']?.toString() ?? (isThai ? 'สินค้า' : 'Product');
      final quantity = _parseQuantity(productUsage['quantity']) ?? 0;
      if (quantity <= 0) {
        return isThai
            ? 'กรุณาระบุจำนวนที่ใช้ของ $name ให้มากกว่า 0'
            : 'Please enter a quantity greater than 0 for $name';
      }

      final productId = productUsage['product_id'] as String?;
      if (productId == null) continue;

      final product = productById[productId];
      if (product == null) {
        return isThai
            ? 'ไม่พบข้อมูลสินค้า $name ในคลัง'
            : 'Product $name was not found in inventory';
      }

      if (quantity > product.stockQuantity) {
        return isThai
            ? '$name มีสต็อกไม่พอ (${NumberFormat('#,##0.###').format(product.stockQuantity)} ${product.unit} คงเหลือ)'
            : '$name does not have enough stock (${NumberFormat('#,##0.###').format(product.stockQuantity)} ${product.unit} remaining)';
      }
    }

    return null;
  }

  void _primeDoctorSelection(List<_DoctorOption> doctors, Staff? currentStaff, Appointment? preferredAppointment) {
    if (_doctorSelectionPrimed || doctors.isEmpty) return;

    _DoctorOption? preferred;
    final appointmentDoctorId = preferredAppointment?.doctorId;
    if (appointmentDoctorId != null && appointmentDoctorId.isNotEmpty) {
      for (final option in doctors) {
        if (option.staff.id == appointmentDoctorId) {
          preferred = option;
          break;
        }
      }
    }

    preferred ??= doctors.cast<_DoctorOption?>().firstWhere(
          (option) => option?.staff.id == currentStaff?.id,
          orElse: () => doctors.where((option) => option.isOnDuty).cast<_DoctorOption?>().firstWhere(
                (option) => option != null,
                orElse: () => doctors.first,
              ),
        );

    if (preferred == null) return;
    final selectedDoctorId = preferred.staff.id;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _doctorSelectionPrimed) return;
      setState(() {
        _selectedDoctorId = selectedDoctorId;
        _doctorSelectionPrimed = true;
      });
    });
  }

  String _doctorStatusLabel(ScheduleStatus? status) {
    switch (status) {
      case ScheduleStatus.onDuty:
        return context.l10n.onDuty;
      case ScheduleStatus.leave:
        return context.l10n.leave;
      case ScheduleStatus.halfDay:
        return context.l10n.halfDay;
      case null:
        return context.l10n.noSchedule;
    }
  }

  Widget _buildTreatmentInfoSection(AsyncValue<List<_DoctorOption>> doctorsAsync, Appointment? preferredAppointment) {
    final preferredAppointmentDate = preferredAppointment?.date;
    return AiraPremiumCard(
      accentColor: AiraColors.woodMid,
      children: [
        TextFormField(
          controller: _treatmentNameCtrl,
          style: airaFieldTextStyle,
          decoration: airaFieldDecoration(label: 'ชื่อหัตถการ *', hint: 'เช่น Botox Forehead, Filler Chin...', prefixIcon: Icons.medical_services_rounded),
          validator: (v) => v == null || v.trim().isEmpty ? 'กรุณาระบุชื่อหัตถการ' : null,
          onChanged: (_) => setState(() => _safetyChecked = false),
        ),
        const SizedBox(height: 14),
        DropdownButtonFormField<TreatmentCategory>(
          value: _category,
          style: airaFieldTextStyle,
          decoration: airaFieldDecoration(label: 'หมวดหมู่', prefixIcon: Icons.category_rounded),
          items: TreatmentCategory.values.map((c) => DropdownMenuItem(value: c, child: Text(_categoryLabel(c), style: airaFieldTextStyle))).toList(),
          onChanged: (v) { if (v != null) setState(() => _category = v); },
        ),
        if ((preferredAppointment?.doctorId ?? '').isNotEmpty && preferredAppointmentDate != null) ...[
          const SizedBox(height: 10),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: AiraColors.sage.withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: AiraColors.sage.withValues(alpha: 0.2)),
            ),
            child: Text(
              context.l10n.isThai
                  ? 'อ้างอิงแพทย์จากนัดหมายวันที่ ${DateFormat('d/M/y').format(preferredAppointmentDate)}'
                  : 'Doctor suggested from appointment on ${DateFormat('d/M/y').format(preferredAppointmentDate)}',
              style: GoogleFonts.plusJakartaSans(fontSize: 12, fontWeight: FontWeight.w600, color: AiraColors.sage),
            ),
          ),
        ],
        const SizedBox(height: 14),
        doctorsAsync.when(
          data: (doctors) {
            final selectedDoctor = doctors.firstWhere(
              (o) => o.staff.id == _selectedDoctorId,
              orElse: () => doctors.isNotEmpty
                  ? doctors.first
                  : _DoctorOption(
                      staff: Staff(
                        id: '',
                        clinicId: '',
                        fullName: '',
                      ),
                    ),
            );
            final hasSelection = doctors.any((o) => o.staff.id == _selectedDoctorId);
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                DropdownButtonFormField<String>(
                  value: hasSelection ? _selectedDoctorId : null,
                  isExpanded: true,
                  style: airaFieldTextStyle,
                  decoration: airaFieldDecoration(
                    // Clearer label so the client knows this IS the doctor field.
                    label: context.l10n.isThai
                        ? 'แพทย์ผู้รักษา (Treating Doctor) *'
                        : 'Treating Doctor *',
                    hint: context.l10n.isThai
                        ? 'เลือกแพทย์ที่ทำหัตถการ'
                        : 'Select the treating doctor',
                    prefixIcon: Icons.person_rounded,
                  ),
                  items: doctors.map((option) {
                    final lic = option.staff.licenseNumber;
                    final licLabel = (lic != null && lic.trim().isNotEmpty)
                        ? ' • ว.${lic.trim()}'
                        : '';
                    return DropdownMenuItem(
                      value: option.staff.id,
                      child: Text(
                        '${option.staff.fullName}$licLabel',
                        style: airaFieldTextStyle,
                        overflow: TextOverflow.ellipsis,
                      ),
                    );
                  }).toList(),
                  onChanged: doctors.isEmpty
                      ? null
                      : (value) {
                          setState(() {
                            _selectedDoctorId = value;
                            _doctorSelectionPrimed = true;
                          });
                        },
                  validator: (_) {
                    if (doctors.isEmpty) {
                      return context.l10n.isThai
                          ? 'ยังไม่มีข้อมูลแพทย์ในระบบ'
                          : 'No doctors in the system yet';
                    }
                    if (_selectedDoctorId == null || _selectedDoctorId!.isEmpty) {
                      return context.l10n.isThai
                          ? 'กรุณาเลือกแพทย์ผู้รักษา'
                          : 'Please select a treating doctor';
                    }
                    return null;
                  },
                ),
                if (hasSelection) ...[
                  const SizedBox(height: 12),
                  _DoctorInfoCard(
                    fullName: selectedDoctor.staff.fullName,
                    licenseNumber: selectedDoctor.staff.licenseNumber,
                    statusLabel: _doctorStatusLabel(selectedDoctor.schedule?.status),
                    isThai: context.l10n.isThai,
                  ),
                ],
              ],
            );
          },
          loading: () => const Padding(
            padding: EdgeInsets.symmetric(vertical: 16),
            child: Center(child: CircularProgressIndicator(color: AiraColors.woodMid)),
          ),
          error: (e, _) => Container(
            width: double.infinity,
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: AiraColors.terra.withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: AiraColors.terra.withValues(alpha: 0.2)),
            ),
            child: Text(
              'โหลดรายชื่อแพทย์ไม่สำเร็จ: $e',
              style: GoogleFonts.plusJakartaSans(fontSize: 13, color: AiraColors.terra),
            ),
          ),
        ),
        const SizedBox(height: 8),
      ],
    );
  }

  Widget _buildSoapSection() {
    return AiraPremiumCard(
      accentColor: AiraColors.sage,
      children: [
        _soapField(_ccCtrl, 'S — Subjective (อาการสำคัญ)', 'ผู้รับบริการมาด้วยเรื่อง...', Icons.record_voice_over_rounded),
        _soapField(_objectiveCtrl, 'O — Objective (ตรวจร่างกาย)', 'PE: ผิวหน้า...', Icons.visibility_rounded),
        _soapField(_assessmentCtrl, 'A — Assessment (การวินิจฉัย)', 'Dx: ...', Icons.analytics_rounded),
        _soapField(_planCtrl, 'P — Plan (แผนการรักษา)', 'Plan: Botox 20U forehead...', Icons.assignment_rounded),
      ],
    );
  }

  Widget _soapField(TextEditingController ctrl, String label, String hint, IconData icon) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: TextFormField(
        controller: ctrl,
        maxLines: 2,
        style: airaFieldTextStyle,
        decoration: airaFieldDecoration(label: label, hint: hint, prefixIcon: icon),
      ),
    );
  }

  Widget _buildDeviceQuickPicks(bool isThai) {
    final devicesAsync = ref.watch(activeDevicesProvider);
    return devicesAsync.maybeWhen(
      data: (devices) {
        if (devices.isEmpty) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                isThai ? 'เลือกเครื่องด่วน' : 'Quick-pick device',
                style: GoogleFonts.plusJakartaSans(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: AiraColors.muted,
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: devices.map((d) {
                  final selected = _deviceCtrl.text.trim() == d.name;
                  return AiraTapEffect(
                    onTap: () => setState(() => _deviceCtrl.text = d.name),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 14, vertical: 8),
                      decoration: BoxDecoration(
                        color: selected ? AiraColors.woodDk : AiraColors.white,
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(
                            color: selected
                                ? AiraColors.woodDk
                                : AiraColors.woodPale),
                      ),
                      child: Text(
                        d.name,
                        style: GoogleFonts.plusJakartaSans(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: selected ? Colors.white : AiraColors.charcoal,
                        ),
                      ),
                    ),
                  );
                }).toList(),
              ),
            ],
          ),
        );
      },
      orElse: () => const SizedBox.shrink(),
    );
  }

  Widget _buildDeviceSection() {
    final isThai = context.l10n.isThai;
    return AiraPremiumCard(
      accentColor: AiraColors.gold,
      children: [
        // ── Quick-pick chips from the clinic's managed device list ──
        // The OWNER manages these in Settings → Devices (Ulthera Prime,
        // Ultraformer III, Oligio, …). Tapping a chip fills the device field;
        // free-text typing still works.
        _buildDeviceQuickPicks(isThai),
        Row(children: [
          Expanded(child: _premiumField('เครื่อง/อุปกรณ์', _deviceCtrl, icon: Icons.devices_rounded)),
          const SizedBox(width: 14),
          Expanded(child: _premiumField('Energy / Power', _energyCtrl, icon: Icons.bolt_rounded)),
        ]),
        Row(children: [
          Expanded(child: _premiumField('Pulse / Spot size', _pulseSpotCtrl, icon: Icons.timer_rounded)),
          const SizedBox(width: 14),
          Expanded(child: _premiumField('จำนวน Shots', _totalShotsCtrl, icon: Icons.tag_rounded, keyboard: TextInputType.number)),
        ]),
        // ── Additional machines list (Round 4 feedback) ───────────────
        // Lets the user log MORE machines used in the same session, each
        // with a free-text parameters string. Backed by `machines_used`
        // JSONB column (migration 020).
        if (_machinesUsed.isNotEmpty) ...[
          const SizedBox(height: 4),
          Divider(color: AiraColors.woodPale.withValues(alpha: 0.3), height: 24),
          Text(
            isThai ? 'เครื่องเพิ่มเติม' : 'Additional Machines',
            style: GoogleFonts.plusJakartaSans(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: AiraColors.charcoal,
            ),
          ),
          const SizedBox(height: 10),
          ..._machinesUsed.asMap().entries.map((entry) {
            final i = entry.key;
            return Container(
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.fromLTRB(12, 10, 8, 4),
              decoration: BoxDecoration(
                color: AiraColors.parchment.withValues(alpha: 0.5),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: AiraColors.woodPale.withValues(alpha: 0.25),
                ),
              ),
              child: Column(
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: _premiumField(
                          isThai ? 'เครื่อง' : 'Machine',
                          _machineNameCtrls[i],
                          icon: Icons.precision_manufacturing_rounded,
                          onChanged: (v) => _machinesUsed[i]['name'] = v,
                        ),
                      ),
                      const SizedBox(width: 6),
                      IconButton(
                        tooltip: isThai ? 'ลบ' : 'Remove',
                        icon: const Icon(Icons.close_rounded,
                            color: AiraColors.terra, size: 20),
                        onPressed: () => _removeMachine(i),
                      ),
                    ],
                  ),
                  _premiumField(
                    isThai ? 'พารามิเตอร์' : 'Parameters',
                    _machineParamCtrls[i],
                    icon: Icons.tune_rounded,
                    onChanged: (v) => _machinesUsed[i]['parameters'] = v,
                  ),
                ],
              ),
            );
          }),
        ],
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: _addMachine,
            icon: const Icon(Icons.add_circle_outline_rounded,
                color: AiraColors.woodMid, size: 20),
            label: Text(
              isThai ? 'เพิ่มเครื่อง' : 'Add machine',
              style: GoogleFonts.plusJakartaSans(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: AiraColors.woodDk,
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildProductsSection() {
    return AiraPremiumCard(
      accentColor: AiraColors.gold,
      children: [
        ..._productsUsed.asMap().entries.map((entry) {
          final i = entry.key;
          final p = entry.value;
          return Container(
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: AiraColors.parchment.withValues(alpha: 0.5),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: AiraColors.woodPale.withValues(alpha: 0.2)),
            ),
            child: Row(
              children: [
                Icon(Icons.inventory_2_rounded, size: 16, color: AiraColors.woodLt),
                const SizedBox(width: 10),
                Expanded(
                  flex: 3,
                  child: Text(p['name'] ?? '', style: GoogleFonts.plusJakartaSans(fontSize: 14, fontWeight: FontWeight.w600, color: AiraColors.charcoal)),
                ),
                const SizedBox(width: 8),
                Text('${p['quantity'] ?? 0} ${p['unit'] ?? 'U'}', style: GoogleFonts.plusJakartaSans(fontSize: 13, color: AiraColors.muted, fontWeight: FontWeight.w600)),
                const SizedBox(width: 8),
                AiraTapEffect(
                  onTap: () { setState(() { _productsUsed.removeAt(i); _safetyChecked = false; }); },
                  child: Container(
                    padding: const EdgeInsets.all(4),
                    decoration: BoxDecoration(color: AiraColors.terra.withValues(alpha: 0.1), borderRadius: BorderRadius.circular(8)),
                    child: Icon(Icons.close_rounded, size: 16, color: AiraColors.terra),
                  ),
                ),
              ],
            ),
          );
        }),
        _premiumField('จำนวนหน่วยรวมที่ใช้ (Units)', _unitsUsedCtrl, hint: 'เช่น 20 หรือ 2.5', icon: Icons.straighten_rounded, keyboard: const TextInputType.numberWithOptions(decimal: true)),
        // ─── Catalog vs manual product entry (Phase 5) ──────────────
        // Two complementary actions: catalog picker (search + filter)
        // for seeded products, and the legacy free-text dialog for
        // anything not yet in the inventory.
        Row(
          children: [
            Expanded(
              child: AiraTapEffect(
                onTap: _onPickProductFromCatalog,
                child: Container(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  decoration: BoxDecoration(
                    gradient: AiraColors.primaryGradient,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      const Icon(Icons.search_rounded,
                          size: 18, color: Colors.white),
                      const SizedBox(width: 8),
                      Text(
                        context.l10n.isThai
                            ? 'เลือกจากคลัง'
                            : 'Pick from Catalog',
                        style: GoogleFonts.plusJakartaSans(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: Colors.white),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(width: 10),
            AiraTapEffect(
              onTap: _showAddProductDialog,
              child: Container(
                padding: const EdgeInsets.symmetric(
                    horizontal: 16, vertical: 14),
                decoration: BoxDecoration(
                  color: AiraColors.woodWash.withValues(alpha: 0.4),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: AiraColors.woodPale.withValues(alpha: 0.3),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(Icons.add_circle_outline_rounded,
                        size: 18, color: AiraColors.woodMid),
                    const SizedBox(width: 6),
                    Text(
                      context.l10n.isThai ? 'พิมพ์เอง' : 'Manual',
                      style: GoogleFonts.plusJakartaSans(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: AiraColors.woodMid),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
      ],
    );
  }

  // ─── Quick Start row (Phase 5) ─────────────────────────────────────
  Widget _buildQuickStartRow() {
    final isThai = context.l10n.isThai;
    return Row(
      children: [
        Expanded(
          child: _QuickStartButton(
            icon: Icons.auto_awesome_rounded,
            title: isThai ? 'ใช้ Combo' : 'Use Combo',
            subtitle: isThai ? 'เลือก template' : 'Pick template',
            color: AiraColors.gold,
            onTap: _onPickTemplate,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: _QuickStartButton(
            icon: Icons.medical_services_rounded,
            title: isThai ? 'เลือกบริการ' : 'Pick Service',
            subtitle: isThai ? 'จากแคตตาล็อก' : 'From catalog',
            color: AiraColors.woodMid,
            onTap: _onPickService,
          ),
        ),
      ],
    );
  }

  void _showAddProductDialog() async {
    final products = await ref.read(productListProvider.future);
    if (!mounted) return;

    Product? selectedProduct;
    final qtyCtrl = TextEditingController();
    final nameCtrl = TextEditingController();
    final unitCtrl = TextEditingController(text: 'U');
    bool manualMode = false;

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlgState) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          title: Text(context.l10n.addProduct, style: GoogleFonts.plusJakartaSans(fontSize: 18, fontWeight: FontWeight.w700, color: AiraColors.charcoal)),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (!manualMode && products.isNotEmpty) ...[
                  Text(context.l10n.selectFromLibrary, style: GoogleFonts.plusJakartaSans(fontSize: 12, color: AiraColors.muted)),
                  const SizedBox(height: 8),
                  DropdownButtonFormField<Product>(
                    value: selectedProduct,
                    style: GoogleFonts.plusJakartaSans(fontSize: 14, color: AiraColors.charcoal),
                    decoration: InputDecoration(
                      hintText: 'เลือกผลิตภัณฑ์...',
                      hintStyle: GoogleFonts.plusJakartaSans(color: AiraColors.muted),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    ),
                    items: products.map((p) => DropdownMenuItem(
                      value: p,
                      child: Text('${p.name} (สต็อก: ${NumberFormat('#,##0.###').format(p.stockQuantity)} ${p.unit})', overflow: TextOverflow.ellipsis),
                    )).toList(),
                    onChanged: (v) {
                      setDlgState(() {
                        selectedProduct = v;
                        if (v != null) unitCtrl.text = v.unit;
                      });
                    },
                  ),
                  if (selectedProduct?.stockPerContainer != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      context.l10n.isThai
                          ? '1 ขวด/กล่อง = ${NumberFormat('#,##0.###').format(selectedProduct!.stockPerContainer)} ${selectedProduct!.unit}'
                          : '1 container = ${NumberFormat('#,##0.###').format(selectedProduct!.stockPerContainer)} ${selectedProduct!.unit}',
                      style: GoogleFonts.plusJakartaSans(fontSize: 12, color: AiraColors.muted),
                    ),
                  ],
                  const SizedBox(height: 8),
                  AiraTapEffect(
                    onTap: () => setDlgState(() => manualMode = true),
                    child: Text(context.l10n.orTypeManually, style: GoogleFonts.plusJakartaSans(fontSize: 12, color: AiraColors.woodMid, decoration: TextDecoration.underline)),
                  ),
                ] else ...[
                  TextField(
                    controller: nameCtrl,
                    decoration: InputDecoration(
                      labelText: 'ชื่อผลิตภัณฑ์',
                      hintText: 'เช่น Botulinum Toxin Type A',
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                  ),
                  if (products.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    AiraTapEffect(
                      onTap: () => setDlgState(() => manualMode = false),
                      child: Text(context.l10n.selectProduct, style: GoogleFonts.plusJakartaSans(fontSize: 12, color: AiraColors.woodMid, decoration: TextDecoration.underline)),
                    ),
                  ],
                ],
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: qtyCtrl,
                        decoration: InputDecoration(labelText: 'จำนวน', border: OutlineInputBorder(borderRadius: BorderRadius.circular(12))),
                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: TextField(
                        controller: unitCtrl,
                        decoration: InputDecoration(labelText: 'หน่วย', border: OutlineInputBorder(borderRadius: BorderRadius.circular(12))),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(context.l10n.cancel, style: GoogleFonts.plusJakartaSans(color: AiraColors.muted)),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: AiraColors.woodMid, foregroundColor: Colors.white, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))),
              onPressed: () {
                final name = selectedProduct?.name ?? nameCtrl.text.trim();
                final quantity = double.tryParse(qtyCtrl.text.trim()) ?? 0;
                if (name.isEmpty || quantity <= 0) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        context.l10n.isThai
                            ? 'กรุณาเลือกสินค้าและระบุจำนวนที่มากกว่า 0'
                            : 'Please choose a product and enter a quantity greater than 0',
                      ),
                      backgroundColor: AiraColors.terra,
                    ),
                  );
                  return;
                }
                if (selectedProduct != null && quantity > selectedProduct!.stockQuantity) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        context.l10n.isThai
                            ? 'สต็อกของ ${selectedProduct!.name} ไม่พอ'
                            : 'Not enough stock for ${selectedProduct!.name}',
                      ),
                      backgroundColor: AiraColors.terra,
                    ),
                  );
                  return;
                }
                setState(() {
                  _productsUsed.add({
                    'name': name,
                    'quantity': quantity,
                    'unit': unitCtrl.text.trim(),
                    if (selectedProduct != null) 'product_id': selectedProduct!.id,
                  });
                  _safetyChecked = false;
                });
                Navigator.pop(ctx);
              },
              child: Text(context.l10n.add, style: GoogleFonts.plusJakartaSans(fontWeight: FontWeight.w700)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildResponseSection() {
    return AiraPremiumCard(
      accentColor: AiraColors.terra,
      children: [
        DropdownButtonFormField<TreatmentResponse>(
          value: _response,
          style: airaFieldTextStyle,
          decoration: airaFieldDecoration(label: 'Response to Previous Treatment', prefixIcon: Icons.trending_up_rounded),
          items: TreatmentResponse.values.map((r) => DropdownMenuItem(value: r, child: Text(_responseLabel(r), style: airaFieldTextStyle))).toList(),
          onChanged: (v) { if (v != null) setState(() => _response = v); },
        ),
        const SizedBox(height: 14),
        Text('Adverse Events', style: GoogleFonts.plusJakartaSans(fontSize: 13, fontWeight: FontWeight.w700, color: AiraColors.charcoal)),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: _adverseEvents.map((e) => Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: AiraColors.terra.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: AiraColors.terra.withValues(alpha: 0.3)),
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Text(e, style: GoogleFonts.plusJakartaSans(fontSize: 12, fontWeight: FontWeight.w600, color: AiraColors.terra)),
              const SizedBox(width: 6),
              AiraTapEffect(
                onTap: () => setState(() => _adverseEvents.remove(e)),
                child: Icon(Icons.close_rounded, size: 14, color: AiraColors.terra),
              ),
            ]),
          )).toList(),
        ),
        const SizedBox(height: 8),
        Row(children: [
          Expanded(
            child: TextField(
              controller: _adverseCtrl,
              style: airaFieldTextStyle,
              decoration: airaFieldDecoration(label: '', hint: 'เช่น บวม, แดง, ช้ำ...', prefixIcon: Icons.warning_amber_rounded),
            ),
          ),
          const SizedBox(width: 8),
          AiraTapEffect(
            onTap: () {
              if (_adverseCtrl.text.trim().isNotEmpty) {
                setState(() { _adverseEvents.add(_adverseCtrl.text.trim()); _adverseCtrl.clear(); });
              }
            },
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(gradient: AiraColors.primaryGradient, borderRadius: BorderRadius.circular(12)),
              child: const Icon(Icons.add_rounded, size: 20, color: Colors.white),
            ),
          ),
        ]),
        const SizedBox(height: 8),
      ],
    );
  }

  Widget _buildFollowUpSection() {
    return AiraPremiumCard(
      accentColor: AiraColors.woodLt,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 14),
          child: AiraTapEffect(
            onTap: () async {
              final picked = await showDatePicker(
                context: context,
                initialDate: _followUpDate ?? DateTime.now().add(const Duration(days: 14)),
                firstDate: DateTime.now(),
                lastDate: DateTime.now().add(const Duration(days: 365)),
              );
              if (picked != null) setState(() => _followUpDate = picked);
            },
            child: AbsorbPointer(
              child: TextFormField(
                style: airaFieldTextStyle,
                decoration: airaFieldDecoration(
                  label: 'วันนัดติดตามผล',
                  hint: 'เลือกวันที่',
                  prefixIcon: Icons.calendar_month_rounded,
                  suffixIcon: const Icon(Icons.calendar_today_rounded, size: 16, color: AiraColors.woodMid),
                ),
                controller: TextEditingController(
                  text: _followUpDate != null ? DateFormat('dd/MM/yyyy').format(_followUpDate!) : '',
                ),
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(bottom: 14),
          child: AiraTapEffect(
            onTap: () async {
              final initial = TimeOfDay(
                hour: int.tryParse(_followUpTimeCtrl.text.split(':').first) ?? 10,
                minute: int.tryParse(_followUpTimeCtrl.text.split(':').last) ?? 0,
              );
              final picked = await showTimePicker(context: context, initialTime: initial);
              if (picked != null) {
                setState(() {
                  _followUpTimeCtrl.text = '${picked.hour.toString().padLeft(2, '0')}:${picked.minute.toString().padLeft(2, '0')}';
                });
              }
            },
            child: AbsorbPointer(
              child: TextFormField(
                controller: _followUpTimeCtrl,
                style: airaFieldTextStyle,
                decoration: airaFieldDecoration(
                  label: 'เวลานัด',
                  hint: 'กดเพื่อเลือกเวลา',
                  prefixIcon: Icons.access_time_rounded,
                  suffixIcon: const Icon(Icons.schedule_rounded, size: 16, color: AiraColors.woodMid),
                ),
              ),
            ),
          ),
        ),
        // ─── Auto-create follow-up appointment toggle ───
        // The toggle only takes effect when both date AND time are set,
        // so we visually disable it in that case to make the requirement
        // obvious rather than silently doing nothing on save.
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: AiraColors.sage.withValues(alpha: 0.06),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: AiraColors.sage.withValues(alpha: 0.2)),
          ),
          child: Row(
            children: [
              const Icon(Icons.event_available_rounded, size: 18, color: AiraColors.sage),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      context.l10n.createFollowUpAppt,
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: AiraColors.charcoal,
                      ),
                    ),
                    Text(
                      context.l10n.isThai
                          ? 'ระบบจะสร้างนัดในปฏิทินอัตโนมัติเมื่อบันทึก'
                          : 'A calendar appointment will be created on save',
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 11,
                        color: AiraColors.muted,
                      ),
                    ),
                  ],
                ),
              ),
              Switch(
                value: _createFollowUpAppointment,
                activeColor: AiraColors.sage,
                onChanged: (v) =>
                    setState(() => _createFollowUpAppointment = v),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildInstructionsSection() {
    const quickInstructions = [
      'ห้ามโดนแดด 2 สัปดาห์',
      'ประคบเย็น 10 นาที',
      'ทาครีมกันแดด SPF50+',
      'งดออกกำลังกายหนัก 24 ชม.',
      'ห้ามนวดหน้า 2 สัปดาห์',
      'งดแอลกอฮอล์ 24 ชม.',
    ];
    return AiraPremiumCard(
      accentColor: AiraColors.sage,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: quickInstructions.map((instr) {
            final selected = _instructions.contains(instr);
            return AiraTapEffect(
              onTap: () {
                setState(() {
                  if (selected) { _instructions.remove(instr); } else { _instructions.add(instr); }
                });
              },
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 150),
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                decoration: BoxDecoration(
                  color: selected ? AiraColors.sage.withValues(alpha: 0.12) : AiraColors.parchment.withValues(alpha: 0.5),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: selected ? AiraColors.sage : AiraColors.woodPale.withValues(alpha: 0.25)),
                ),
                child: Text(instr, style: GoogleFonts.plusJakartaSans(fontSize: 12, fontWeight: FontWeight.w600, color: selected ? AiraColors.sage : AiraColors.charcoal)),
              ),
            );
          }).toList(),
        ),
        const SizedBox(height: 12),
        // Custom instructions
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: _instructions.where((i) => !quickInstructions.contains(i)).map((i) => Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: AiraColors.woodWash.withValues(alpha: 0.5),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: AiraColors.woodPale.withValues(alpha: 0.3)),
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Text(i, style: GoogleFonts.plusJakartaSans(fontSize: 12, fontWeight: FontWeight.w600, color: AiraColors.charcoal)),
              const SizedBox(width: 6),
              AiraTapEffect(
                onTap: () => setState(() => _instructions.remove(i)),
                child: Icon(Icons.close_rounded, size: 14, color: AiraColors.muted),
              ),
            ]),
          )).toList(),
        ),
        const SizedBox(height: 8),
        Row(children: [
          Expanded(
            child: TextField(
              controller: _instructionCtrl,
              style: airaFieldTextStyle,
              decoration: airaFieldDecoration(label: '', hint: 'เพิ่มคำแนะนำเอง...', prefixIcon: Icons.edit_rounded),
            ),
          ),
          const SizedBox(width: 8),
          AiraTapEffect(
            onTap: () {
              if (_instructionCtrl.text.trim().isNotEmpty) {
                setState(() { _instructions.add(_instructionCtrl.text.trim()); _instructionCtrl.clear(); });
              }
            },
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(gradient: AiraColors.primaryGradient, borderRadius: BorderRadius.circular(12)),
              child: const Icon(Icons.add_rounded, size: 20, color: Colors.white),
            ),
          ),
        ]),
        const SizedBox(height: 8),
      ],
    );
  }

  Widget _premiumField(String label, TextEditingController ctrl, {String? hint, IconData? icon, TextInputType? keyboard, ValueChanged<String>? onChanged}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: TextFormField(
        controller: ctrl,
        keyboardType: keyboard,
        style: airaFieldTextStyle,
        decoration: airaFieldDecoration(label: label, hint: hint, prefixIcon: icon),
        onChanged: onChanged,
      ),
    );
  }

  String _categoryLabel(TreatmentCategory c) {
    switch (c) {
      case TreatmentCategory.injectable:
        return 'Injectable (ฉีด)';
      case TreatmentCategory.laser:
        return 'Laser (เลเซอร์)';
      case TreatmentCategory.treatment:
        return 'Treatment (ทรีทเมนต์)';
      case TreatmentCategory.other:
        return 'อื่นๆ';
    }
  }

  String _responseLabel(TreatmentResponse r) {
    switch (r) {
      case TreatmentResponse.improved:
        return 'ดีขึ้น (Improved)';
      case TreatmentResponse.stable:
        return 'คงที่ (Stable)';
      case TreatmentResponse.worse:
        return 'แย่ลง (Worse)';
      case TreatmentResponse.notApplicable:
        return 'ไม่ระบุ (N/A)';
    }
  }
}

// ─── Quick Start button (Phase 5) ────────────────────────────────────
class _QuickStartButton extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final Color color;
  final VoidCallback onTap;

  const _QuickStartButton({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.color,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return AiraTapEffect(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: color.withValues(alpha: 0.25)),
          boxShadow: [
            BoxShadow(
              color: color.withValues(alpha: 0.06),
              blurRadius: 12,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Row(
          children: [
            Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                color: color.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(icon, size: 20, color: color),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: GoogleFonts.plusJakartaSans(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: AiraColors.charcoal,
                    ),
                  ),
                  Text(
                    subtitle,
                    style: GoogleFonts.plusJakartaSans(
                      fontSize: 11,
                      color: AiraColors.muted,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
