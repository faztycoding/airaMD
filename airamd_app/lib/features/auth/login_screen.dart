import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../config/constants.dart';
import '../../config/theme.dart';
import '../../core/providers/repository_providers.dart';
import '../../core/localization/app_localizations.dart';
import '../../core/widgets/aira_tap_effect.dart';

// ═══════════════════════════════════════════════════════════════
// LOGIN SCREEN — World-class clinic auth experience
// Warm luxury aesthetic, smooth animations, Supabase Auth
// ═══════════════════════════════════════════════════════════════

enum _AuthMode { login, signup, forgotPassword, otpVerify }

class LoginScreen extends ConsumerStatefulWidget {
  const LoginScreen({super.key});

  @override
  ConsumerState<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends ConsumerState<LoginScreen>
    with TickerProviderStateMixin {
  final _formKey = GlobalKey<FormState>();
  final _emailCtrl = TextEditingController();
  final _passwordCtrl = TextEditingController();
  final _confirmCtrl = TextEditingController();
  final _nameCtrl = TextEditingController();
  final _clinicCtrl = TextEditingController();
  final _otpCtrl = TextEditingController();

  _AuthMode _mode = _AuthMode.login;
  bool _loading = false;
  bool _obscurePassword = true;
  bool _obscureConfirm = true;
  String? _errorMessage;

  late AnimationController _fadeCtrl;
  late Animation<double> _fadeAnim;
  late AnimationController _slideCtrl;
  late Animation<Offset> _slideAnim;
  late AnimationController _logoCtrl;
  late Animation<double> _logoScale;

  @override
  void initState() {
    super.initState();
    _fadeCtrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 600));
    _fadeAnim = CurvedAnimation(parent: _fadeCtrl, curve: Curves.easeOut);

    _slideCtrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 500));
    _slideAnim = Tween<Offset>(begin: const Offset(0, 0.08), end: Offset.zero)
        .animate(CurvedAnimation(parent: _slideCtrl, curve: Curves.easeOutCubic));

    _logoCtrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 900));
    _logoScale = CurvedAnimation(parent: _logoCtrl, curve: Curves.elasticOut);

    _logoCtrl.forward();
    Future.delayed(const Duration(milliseconds: 200), () {
      if (!mounted) return;
      _fadeCtrl.forward();
      _slideCtrl.forward();
    });
  }

  @override
  void dispose() {
    _fadeCtrl.dispose();
    _slideCtrl.dispose();
    _logoCtrl.dispose();
    _emailCtrl.dispose();
    _passwordCtrl.dispose();
    _confirmCtrl.dispose();
    _nameCtrl.dispose();
    _clinicCtrl.dispose();
    _otpCtrl.dispose();
    super.dispose();
  }

  void _switchMode(_AuthMode newMode) {
    _slideCtrl.reset();
    _fadeCtrl.reset();
    setState(() {
      _mode = newMode;
      _errorMessage = null;
    });
    _fadeCtrl.forward();
    _slideCtrl.forward();
  }

  // ─── Auth Actions ────────────────────────────────────────────

  Future<void> _handleLogin() async {
    if (!_formKey.currentState!.validate()) return;
    setState(() { _loading = true; _errorMessage = null; });

    try {
      await ref.read(supabaseClientProvider).auth.signInWithPassword(
        email: _emailCtrl.text.trim(),
        password: _passwordCtrl.text,
      );
      // Auth state change will be handled by auth_gate
    } on AuthException catch (e) {
      setState(() => _errorMessage = _mapAuthError(e.message));
    } catch (e) {
      setState(() => _errorMessage = _mapGenericError(e));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _handleSignup() async {
    if (!_formKey.currentState!.validate()) return;
    if (_passwordCtrl.text != _confirmCtrl.text) {
      setState(() => _errorMessage = context.l10n.passwordMismatch);
      return;
    }
    setState(() { _loading = true; _errorMessage = null; });

    try {
      // Redirect URL must match the Supabase project env the app was
      // built against — never hardcode a project ref in source. `build()`
      // asserts `supabaseUrl` is non-empty, so this is always safe.
      final redirectTo = '${AppConstants.supabaseUrl}/auth/v1/verify';
      final res = await ref.read(supabaseClientProvider).auth.signUp(
        email: _emailCtrl.text.trim(),
        password: _passwordCtrl.text,
        emailRedirectTo: redirectTo,
        data: {
          'full_name': _nameCtrl.text.trim(),
          'clinic_name': _clinicCtrl.text.trim(),
        },
      );

      if (res.user != null && mounted) {
        // Create clinic + staff records
        await _createClinicAndStaff(res.user!);
        _switchMode(_AuthMode.login);
        setState(() => _errorMessage = null);
        if (mounted) {
          _showSignupSuccessDialog();
        }
      }
    } on AuthException catch (e) {
      setState(() => _errorMessage = _mapAuthError(e.message));
    } catch (e) {
      setState(() => _errorMessage = _mapGenericError(e));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _createClinicAndStaff(User user) async {
    // Wrap clinic + owner staff creation in a single atomic transaction
    // via `bootstrap_owner_signup` (migration 012). The previous
    // client-side pair of INSERTs could leave an orphan clinic when the
    // staff insert failed — the RPC rolls both back together.
    final client = ref.read(supabaseClientProvider);
    await client.rpc(
      'bootstrap_owner_signup',
      params: {
        'p_full_name': _nameCtrl.text.trim(),
        'p_clinic_name': _clinicCtrl.text.trim(),
      },
    );
  }

  Future<void> _handleForgotPassword() async {
    if (_emailCtrl.text.trim().isEmpty) {
      setState(() => _errorMessage = context.l10n.enterEmailFirst);
      return;
    }
    setState(() { _loading = true; _errorMessage = null; });

    try {
      // No `redirectTo`: recovery is completed with the emailed CODE, not a
      // link. The link form resolves to the project's `site_url`, which has
      // no meaning on a phone — that is why this button used to send mail
      // nobody could act on.
      await ref.read(supabaseClientProvider).auth.resetPasswordForEmail(
        _emailCtrl.text.trim(),
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(context.l10n.resetCodeSent),
            backgroundColor: AiraColors.sage,
          ),
        );
        _switchMode(_AuthMode.otpVerify);
      }
    } on AuthException catch (e) {
      setState(() => _errorMessage = _mapAuthError(e.message));
    } catch (e) {
      setState(() => _errorMessage = _mapGenericError(e));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  /// Complete a password recovery started from the forgot-password screen.
  ///
  /// Two server calls that must both succeed:
  ///   1. `verifyOTP(type: recovery)` exchanges the emailed code for a
  ///      short-lived session. Without a session the update below is
  ///      rejected — this is what makes the code a proof of email ownership.
  ///   2. `updateUser(password:)` sets the new password on that session.
  ///
  /// If step 2 fails the user is left signed in with the old password
  /// intact, which is recoverable; they can simply try again.
  Future<void> _handleOtpVerify() async {
    final otp = _otpCtrl.text.trim();
    if (otp.isEmpty) {
      setState(() => _errorMessage = context.l10n.otpRequired);
      return;
    }
    final newPassword = _passwordCtrl.text;
    if (newPassword.length < 8) {
      setState(() => _errorMessage = context.l10n.passwordTooShort);
      return;
    }

    setState(() { _loading = true; _errorMessage = null; });

    try {
      final client = ref.read(supabaseClientProvider);
      await client.auth.verifyOTP(
        email: _emailCtrl.text.trim(),
        token: otp,
        type: OtpType.recovery,
      );
      await client.auth.updateUser(UserAttributes(password: newPassword));

      // Sign back out so the user proves the new password works, instead of
      // being dropped into the app on a session created by an email code.
      await client.auth.signOut();

      if (!mounted) return;
      _otpCtrl.clear();
      _passwordCtrl.clear();
      _switchMode(_AuthMode.login);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(context.l10n.passwordResetSuccess),
          backgroundColor: AiraColors.sage,
        ),
      );
    } on AuthException catch (e) {
      final lower = e.message.toLowerCase();
      final expired = lower.contains('expired') ||
          lower.contains('invalid') ||
          lower.contains('token');
      setState(() => _errorMessage =
          expired ? context.l10n.otpInvalid : _mapAuthError(e.message));
    } catch (e) {
      setState(() => _errorMessage = _mapGenericError(e));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  /// Re-send the recovery code without leaving OTP mode.
  Future<void> _resendRecoveryCode() async {
    if (_loading) return;
    setState(() { _loading = true; _errorMessage = null; });
    try {
      await ref
          .read(supabaseClientProvider)
          .auth
          .resetPasswordForEmail(_emailCtrl.text.trim());
      if (!mounted) return;
      _otpCtrl.clear();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(context.l10n.resetCodeSent),
          backgroundColor: AiraColors.sage,
        ),
      );
    } on AuthException catch (e) {
      setState(() => _errorMessage = _mapAuthError(e.message));
    } catch (e) {
      setState(() => _errorMessage = _mapGenericError(e));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _showSignupSuccessDialog() {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        backgroundColor: Colors.white,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 36),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 64,
                height: 64,
                decoration: BoxDecoration(
                  gradient: const LinearGradient(
                    colors: [Color(0xFF7A9B6D), Color(0xFF5A8A4A)],
                  ),
                  shape: BoxShape.circle,
                  boxShadow: [
                    BoxShadow(
                      color: const Color(0xFF7A9B6D).withValues(alpha: 0.35),
                      blurRadius: 20,
                      offset: const Offset(0, 6),
                    ),
                  ],
                ),
                child: const Icon(Icons.mark_email_read_rounded, color: Colors.white, size: 32),
              ),
              const SizedBox(height: 20),
              Text(
                context.l10n.signupSuccessTitle,
                style: GoogleFonts.playfairDisplay(
                  fontSize: 20,
                  fontWeight: FontWeight.w700,
                  color: AiraColors.charcoal,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 12),
              Text(
                context.l10n.signupSuccessBody,
                style: GoogleFonts.plusJakartaSans(
                  fontSize: 14,
                  color: AiraColors.muted,
                  height: 1.5,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 28),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  style: ElevatedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                  ),
                  child: Text(context.l10n.understood),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Maps non-Auth exceptions (network/host-lookup/timeout) to a friendly,
  /// localised message instead of dumping a raw `SocketException` string at
  /// the user. A paused Supabase project surfaces as "failed host lookup".
  String _mapGenericError(Object e) {
    final s = e.toString().toLowerCase();
    // Clearly the device itself is offline.
    final offline = s.contains('network is unreachable') ||
        s.contains('no address associated with hostname');
    if (offline) return context.l10n.noInternet;
    // Host unreachable / DNS fail / timeout — most often a paused or
    // restoring Supabase project. Show a calm "try again" message.
    final unreachable = s.contains('socketexception') ||
        s.contains('failed host lookup') ||
        s.contains('clientexception') ||
        s.contains('connection refused') ||
        s.contains('connection closed') ||
        s.contains('connection reset') ||
        s.contains('timeout');
    if (unreachable) return context.l10n.serviceUnavailable;
    // Unknown error — still avoid leaking a raw stack/exception string.
    return context.l10n.serviceUnavailable;
  }

  String _mapAuthError(String message) {
    final lower = message.toLowerCase();
    if (lower.contains('invalid login')) return context.l10n.invalidCredentials;
    if (lower.contains('email not confirmed')) return context.l10n.emailNotConfirmed;
    if (lower.contains('already registered')) return context.l10n.emailAlreadyUsed;
    if (lower.contains('weak password')) return context.l10n.weakPassword;
    if (lower.contains('rate limit')) return context.l10n.tooManyAttempts;
    return message;
  }

  // ─── Build ───────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.of(context).size;
    final isTablet = size.shortestSide > 600;
    final topPad = MediaQuery.of(context).padding.top;

    return Scaffold(
      backgroundColor: AiraColors.cream,
      body: GestureDetector(
        onTap: () => FocusScope.of(context).unfocus(),
        child: Stack(
          children: [
            // ─── Background gradient circles ───
            Positioned(
              top: -size.width * 0.3,
              right: -size.width * 0.2,
              child: Container(
                width: size.width * 0.8,
                height: size.width * 0.8,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    colors: [
                      AiraColors.woodWash.withValues(alpha: 0.3),
                      AiraColors.cream.withValues(alpha: 0),
                    ],
                  ),
                ),
              ),
            ),
            Positioned(
              bottom: -size.width * 0.4,
              left: -size.width * 0.3,
              child: Container(
                width: size.width * 0.9,
                height: size.width * 0.9,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    colors: [
                      AiraColors.woodPale.withValues(alpha: 0.15),
                      AiraColors.cream.withValues(alpha: 0),
                    ],
                  ),
                ),
              ),
            ),

            // ─── Main content ───
            SafeArea(
              child: Center(
                child: SingleChildScrollView(
                  padding: EdgeInsets.symmetric(
                    horizontal: isTablet ? 60 : 28,
                    vertical: 24,
                  ),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: isTablet ? 460 : 400),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        SizedBox(height: topPad > 40 ? 0 : 20),
                        // ─── Logo ───
                        ScaleTransition(
                          scale: _logoScale,
                          child: _buildLogo(),
                        ),
                        const SizedBox(height: 12),
                        // ─── Title ───
                        FadeTransition(
                          opacity: _fadeAnim,
                          child: Column(
                            children: [
                              Text(
                                'airaMD',
                                style: GoogleFonts.playfairDisplay(
                                  fontSize: 32,
                                  fontWeight: FontWeight.w700,
                                  color: AiraColors.charcoal,
                                  letterSpacing: 1.5,
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                context.l10n.loginSubtitle,
                                style: GoogleFonts.plusJakartaSans(
                                  fontSize: 13,
                                  color: AiraColors.muted,
                                  fontWeight: FontWeight.w400,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 36),

                        // ─── Form Card ───
                        SlideTransition(
                          position: _slideAnim,
                          child: FadeTransition(
                            opacity: _fadeAnim,
                            child: _buildFormCard(),
                          ),
                        ),

                        const SizedBox(height: 40),
                        // ─── Footer ───
                        FadeTransition(
                          opacity: _fadeAnim,
                          child: Text(
                            '${context.l10n.poweredBy} airaMD v1.0',
                            style: GoogleFonts.plusJakartaSans(
                              fontSize: 11,
                              color: AiraColors.muted.withValues(alpha: 0.5),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLogo() {
    return Container(
      width: 88,
      height: 88,
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          colors: [Color(0xFF5A3F2C), Color(0xFF7A5840), Color(0xFFA8806A)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(28),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF5A3F2C).withValues(alpha: 0.35),
            blurRadius: 24,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: Center(
        child: Text(
          'aira',
          style: GoogleFonts.playfairDisplay(
            fontSize: 26,
            fontWeight: FontWeight.w700,
            color: Colors.white,
            letterSpacing: 1.5,
          ),
        ),
      ),
    );
  }

  Widget _buildFormCard() {
    return Container(
      padding: const EdgeInsets.all(28),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.85),
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: AiraColors.creamDk.withValues(alpha: 0.5)),
        boxShadow: [
          BoxShadow(
            color: AiraColors.woodDk.withValues(alpha: 0.06),
            blurRadius: 30,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Form(
        key: _formKey,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Mode title
            Text(
              _modeTitle,
              style: GoogleFonts.playfairDisplay(
                fontSize: 22,
                fontWeight: FontWeight.w700,
                color: AiraColors.charcoal,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              _modeSubtitle,
              style: GoogleFonts.plusJakartaSans(
                fontSize: 13,
                color: AiraColors.muted,
              ),
            ),
            const SizedBox(height: 24),

            // Error message
            if (_errorMessage != null) ...[
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: AiraColors.terra.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: AiraColors.terra.withValues(alpha: 0.2)),
                ),
                child: Row(
                  children: [
                    Icon(Icons.error_outline_rounded, size: 18, color: AiraColors.terra),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        _errorMessage!,
                        style: GoogleFonts.plusJakartaSans(fontSize: 12, color: AiraColors.terra),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
            ],

            // Mode-specific fields
            if (_mode == _AuthMode.signup) ...[
              _buildField(
                controller: _nameCtrl,
                label: context.l10n.fullName,
                icon: Icons.person_outline_rounded,
                validator: (v) => v == null || v.trim().isEmpty ? context.l10n.fieldRequired : null,
              ),
              const SizedBox(height: 14),
              _buildField(
                controller: _clinicCtrl,
                label: context.l10n.clinicName,
                icon: Icons.local_hospital_rounded,
                hint: context.l10n.clinicNameHint,
              ),
              const SizedBox(height: 14),
            ],

            // Email
            _buildField(
              controller: _emailCtrl,
              label: context.l10n.email,
              icon: Icons.email_outlined,
              keyboardType: TextInputType.emailAddress,
              // The address is fixed once a code has been sent to it —
              // editing it here would verify the code against a different
              // account and fail confusingly.
              enabled: _mode != _AuthMode.otpVerify,
              validator: (v) {
                if (v == null || v.trim().isEmpty) return context.l10n.fieldRequired;
                if (!v.contains('@') || !v.contains('.')) return context.l10n.invalidEmail;
                return null;
              },
            ),

            // Recovery code from the email.
            if (_mode == _AuthMode.otpVerify) ...[
              const SizedBox(height: 14),
              _buildField(
                controller: _otpCtrl,
                label: context.l10n.otpLabel,
                hint: context.l10n.otpHint,
                icon: Icons.pin_rounded,
                keyboardType: TextInputType.number,
                validator: (v) => (v == null || v.trim().isEmpty)
                    ? context.l10n.otpRequired
                    : null,
              ),
            ],

            if (_mode != _AuthMode.forgotPassword) ...[
              const SizedBox(height: 14),
              // Password
              _buildField(
                controller: _passwordCtrl,
                label: _mode == _AuthMode.otpVerify
                    ? context.l10n.newPassword
                    : context.l10n.password,
                icon: Icons.lock_outline_rounded,
                obscure: _obscurePassword,
                suffixIcon: IconButton(
                  icon: Icon(
                    _obscurePassword ? Icons.visibility_off_rounded : Icons.visibility_rounded,
                    size: 20,
                    color: AiraColors.muted,
                  ),
                  onPressed: () => setState(() => _obscurePassword = !_obscurePassword),
                ),
                validator: (v) {
                  if (v == null || v.isEmpty) return context.l10n.fieldRequired;
                  // 8 is the server minimum (password_min_length). Enforcing
                  // it here too keeps the failure on the field instead of
                  // coming back as an opaque AuthException.
                  if ((_mode == _AuthMode.signup ||
                          _mode == _AuthMode.otpVerify) &&
                      v.length < 8) {
                    return context.l10n.passwordTooShort;
                  }
                  return null;
                },
              ),
            ],

            if (_mode == _AuthMode.signup) ...[
              const SizedBox(height: 14),
              _buildField(
                controller: _confirmCtrl,
                label: context.l10n.confirmPassword,
                icon: Icons.lock_outline_rounded,
                obscure: _obscureConfirm,
                suffixIcon: IconButton(
                  icon: Icon(
                    _obscureConfirm ? Icons.visibility_off_rounded : Icons.visibility_rounded,
                    size: 20,
                    color: AiraColors.muted,
                  ),
                  onPressed: () => setState(() => _obscureConfirm = !_obscureConfirm),
                ),
                validator: (v) {
                  if (v == null || v.isEmpty) return context.l10n.fieldRequired;
                  if (v != _passwordCtrl.text) return context.l10n.passwordMismatch;
                  return null;
                },
              ),
            ],

            // Forgot password link
            if (_mode == _AuthMode.login) ...[
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerRight,
                child: AiraTapEffect(
                  onTap: () => _switchMode(_AuthMode.forgotPassword),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Text(
                      context.l10n.forgotPassword,
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: AiraColors.woodMid,
                      ),
                    ),
                  ),
                ),
              ),
            ],

            const SizedBox(height: 20),

            // Primary action button
            _buildPrimaryButton(),

            const SizedBox(height: 20),

            // Mode switch
            _buildModeSwitch(),
          ],
        ),
      ),
    );
  }

  Widget _buildField({
    required TextEditingController controller,
    required String label,
    required IconData icon,
    String? hint,
    TextInputType? keyboardType,
    bool obscure = false,
    bool enabled = true,
    Widget? suffixIcon,
    String? Function(String?)? validator,
  }) {
    return TextFormField(
      controller: controller,
      enabled: enabled,
      obscureText: obscure,
      keyboardType: keyboardType,
      validator: validator,
      style: GoogleFonts.plusJakartaSans(fontSize: 14, color: AiraColors.charcoal),
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        labelStyle: GoogleFonts.plusJakartaSans(fontSize: 13, color: AiraColors.muted),
        hintStyle: GoogleFonts.plusJakartaSans(fontSize: 13, color: AiraColors.muted.withValues(alpha: 0.5)),
        prefixIcon: Icon(icon, size: 20, color: AiraColors.woodMid),
        suffixIcon: suffixIcon,
        filled: true,
        fillColor: AiraColors.cream.withValues(alpha: 0.5),
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: AiraColors.creamDk),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: AiraColors.creamDk),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: const BorderSide(color: AiraColors.woodMid, width: 1.5),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: const BorderSide(color: AiraColors.terra),
        ),
        focusedErrorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: const BorderSide(color: AiraColors.terra, width: 1.5),
        ),
        errorStyle: GoogleFonts.plusJakartaSans(fontSize: 11, color: AiraColors.terra),
      ),
    );
  }

  Widget _buildPrimaryButton() {
    return AiraTapEffect(
      onTap: _loading ? null : _onPrimaryAction,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        height: 52,
        decoration: BoxDecoration(
          gradient: _loading ? null : AiraColors.heroGradient,
          color: _loading ? AiraColors.woodPale : null,
          borderRadius: BorderRadius.circular(16),
          boxShadow: _loading
              ? []
              : [
                  BoxShadow(
                    color: AiraColors.woodDk.withValues(alpha: 0.3),
                    blurRadius: 12,
                    offset: const Offset(0, 4),
                  ),
                ],
        ),
        child: Center(
          child: _loading
              ? const SizedBox(
                  width: 22, height: 22,
                  child: CircularProgressIndicator(
                    color: Colors.white,
                    strokeWidth: 2.5,
                  ),
                )
              : Text(
                  _primaryButtonLabel,
                  style: GoogleFonts.plusJakartaSans(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                    letterSpacing: 0.5,
                  ),
                ),
        ),
      ),
    );
  }

  Widget _buildModeSwitch() {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: Text(
            _modeSwitchLabel,
            style: GoogleFonts.plusJakartaSans(fontSize: 13, color: AiraColors.muted),
            overflow: TextOverflow.ellipsis,
          ),
        ),
        const SizedBox(width: 4),
        AiraTapEffect(
          // In OTP mode this link is "resend code", not a mode switch —
          // sending the user back to login here would throw away the address
          // they already asked a code for.
          onTap: () => _mode == _AuthMode.otpVerify
              ? _resendRecoveryCode()
              : _switchMode(_modeSwitchTarget),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
            child: Text(
              _modeSwitchAction,
              style: GoogleFonts.plusJakartaSans(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: AiraColors.woodMid,
              ),
            ),
          ),
        ),
      ],
    );
  }

  // ─── Helpers ─────────────────────────────────────────────────

  void _onPrimaryAction() {
    HapticFeedback.lightImpact();
    switch (_mode) {
      case _AuthMode.login:
        _handleLogin();
        break;
      case _AuthMode.signup:
        _handleSignup();
        break;
      case _AuthMode.forgotPassword:
        _handleForgotPassword();
        break;
      case _AuthMode.otpVerify:
        _handleOtpVerify();
        break;
    }
  }

  String get _modeTitle {
    final l = context.l10n;
    switch (_mode) {
      case _AuthMode.login: return l.loginTitle;
      case _AuthMode.signup: return l.signupTitle;
      case _AuthMode.forgotPassword: return l.forgotPasswordTitle;
      case _AuthMode.otpVerify: return l.verifyOtp;
    }
  }

  String get _modeSubtitle {
    final l = context.l10n;
    switch (_mode) {
      case _AuthMode.login: return l.loginDesc;
      case _AuthMode.signup: return l.signupDesc;
      case _AuthMode.forgotPassword: return l.forgotPasswordDesc;
      case _AuthMode.otpVerify: return l.otpDesc;
    }
  }

  String get _primaryButtonLabel {
    final l = context.l10n;
    switch (_mode) {
      case _AuthMode.login: return l.loginButton;
      case _AuthMode.signup: return l.signupButton;
      case _AuthMode.forgotPassword: return l.sendResetLink;
      case _AuthMode.otpVerify: return l.verifyButton;
    }
  }

  String get _modeSwitchLabel {
    final l = context.l10n;
    switch (_mode) {
      case _AuthMode.login: return l.noAccount;
      case _AuthMode.signup: return l.haveAccount;
      case _AuthMode.forgotPassword: return l.rememberedPassword;
      case _AuthMode.otpVerify: return '';
    }
  }

  String get _modeSwitchAction {
    final l = context.l10n;
    switch (_mode) {
      case _AuthMode.login: return l.signupButton;
      case _AuthMode.signup: return l.loginButton;
      case _AuthMode.forgotPassword: return l.loginButton;
      case _AuthMode.otpVerify: return l.resendOtp;
    }
  }

  _AuthMode get _modeSwitchTarget {
    switch (_mode) {
      case _AuthMode.login: return _AuthMode.signup;
      case _AuthMode.signup: return _AuthMode.login;
      case _AuthMode.forgotPassword: return _AuthMode.login;
      case _AuthMode.otpVerify: return _AuthMode.login;
    }
  }
}
