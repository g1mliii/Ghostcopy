import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// What the app remembers about guest accounts between launches: which guest
/// a phone was linked into by QR, and when a desktop last asked its guest to
/// make an account or its user to turn on encryption.
///
/// Not part of ISettingsService: nothing here is a preference the user sets,
/// and none of it belongs in a settings screen.
class AccountPromptStore {
  AccountPromptStore(this._prefs, {DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  static Future<AccountPromptStore> open() async =>
      AccountPromptStore(await SharedPreferences.getInstance());

  /// How long "Not now" keeps the account offer away.
  static const Duration snooze = Duration(days: 7);

  static const String _keyLinkedGuest = 'qr_linked_guest_user_id';
  static const String _keyHasSent = 'account_offer_has_sent';
  static const String _keySnoozedUntil = 'account_offer_snoozed_until';
  static const String _keyEncryptionSnoozedUntil =
      'encryption_offer_snoozed_until';
  static const String _keyFirstRunSetupCompleted = 'first_run_setup_completed';

  /// How long "Not now" keeps the encryption offer away. Longer than the
  /// account one: declining an account is often "later", while declining
  /// encryption is usually a decision, and Settings is always there.
  static const Duration encryptionSnooze = Duration(days: 30);

  final SharedPreferences _prefs;
  final DateTime Function() _clock;

  // ========== FIRST-RUN SETUP WIZARD ==========

  /// Whether this install has finished or dismissed the post-consent first-run
  /// setup wizard (quick start, optional encryption, and default preferences).
  bool get isFirstRunSetupCompleted =>
      _prefs.getBool(_keyFirstRunSetupCompleted) ?? false;

  Future<void> markFirstRunSetupCompleted() =>
      _prefs.setBool(_keyFirstRunSetupCompleted, true);

  // ========== PHONE LINKED BY QR ==========

  /// The guest account this phone joined by scanning a desktop's QR code.
  String? get linkedGuestUserId => _prefs.getString(_keyLinkedGuest);

  Future<void> rememberLinkedGuest(String userId) =>
      _prefs.setString(_keyLinkedGuest, userId);

  // ========== DESKTOP ACCOUNT OFFER ==========

  /// Whether this install has ever sent a clip. The offer waits for that, so
  /// it comes after the app has shown what it does rather than before.
  bool get hasSent => _prefs.getBool(_keyHasSent) ?? false;

  Future<void> recordSend() async {
    if (!hasSent) await _prefs.setBool(_keyHasSent, true);
  }

  bool get isOfferSnoozed => _isSnoozed(_keySnoozedUntil);

  Future<void> snoozeOffer() => _snooze(_keySnoozedUntil, snooze);

  // ========== DESKTOP ENCRYPTION OFFER ==========

  bool get isEncryptionOfferSnoozed => _isSnoozed(_keyEncryptionSnoozedUntil);

  Future<void> snoozeEncryptionOffer() =>
      _snooze(_keyEncryptionSnoozedUntil, encryptionSnooze);

  bool _isSnoozed(String key) {
    final until = _prefs.getInt(key);
    return until != null && _clock().millisecondsSinceEpoch < until;
  }

  Future<void> _snooze(String key, Duration duration) =>
      _prefs.setInt(key, _clock().add(duration).millisecondsSinceEpoch);
}

/// Whether a phone launching with [user] goes straight to the main screen.
///
/// A signed-in account does. So does the guest this phone was linked into by
/// QR: that session is the desktop's, already paired and receiving clips, and
/// sending it back through the welcome screen on every cold launch made the
/// user scan again for nothing. Any other guest - the fresh one that sign-out
/// and account deletion leave behind - still sees the welcome screen, because
/// on its own it is an empty account nothing sends to.
bool canSkipMobileWelcome(User? user, {required String? linkedGuestUserId}) {
  if (user == null) return false;
  if (!user.isAnonymous) return true;
  return user.id == linkedGuestUserId;
}

/// Whether the adult first-run setup wizard (optional encryption & defaults)
/// should appear on this launch.
///
/// Skipped for parent-managed accounts (which have their own mandatory
/// passphrase gate in CloudAccessGuard), silent login-item starts, completed
/// installs, and existing desktop installs that have already sent clips.
bool shouldShowFirstRunSetup({
  required bool completed,
  required bool parentManaged,
  required bool launchedAtStartup,
  required bool hasSent,
}) {
  if (completed || parentManaged || launchedAtStartup || hasSent) {
    return false;
  }
  return true;
}
