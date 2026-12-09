import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;
import 'package:sentry_flutter/sentry_flutter.dart';

import '../cloud_consent_service.dart';
import '../crash_reporting_service.dart';
import '../distribution_consent_service.dart';
import '../packaged_app_data.dart';

/// The GhostCopy Sentry project (spiderweb/flutter). A DSN only lets a client
/// submit events - it grants no read access - so, like the Supabase
/// publishable key in main.dart, it is compiled in rather than hidden.
const _sentryDsn =
    'https://e0c0077d7dadc346ef2e6b41d508f583@o4511233616969728.ingest.us.sentry.io/4512145211392000';

/// Environment variable that disables Sentry crash reporting at runtime,
/// including in release builds (used by CI and local smoke tests so they never
/// send events to production Sentry).
const crashReportingDisableEnvVar = 'GHOSTCOPY_DISABLE_CRASH_REPORTING';

/// Returns whether crash reporting should be enabled for [releaseMode] and
/// [environment].
///
/// [releaseMode] enables reporting only for release builds.
/// [environment] defaults to [Platform.environment]; setting
/// [crashReportingDisableEnvVar] to `1`, `true`, `yes`, or `on`
/// (case-insensitive) disables crash reporting even in release builds.
@visibleForTesting
bool crashReportingEnabledFor({
  required bool releaseMode,
  Map<String, String>? environment,
}) {
  if (!releaseMode) return false;
  final raw = (environment ?? Platform.environment)[crashReportingDisableEnvVar]
      ?.trim()
      .toLowerCase();
  return raw != '1' && raw != 'true' && raw != 'yes' && raw != 'on';
}

/// Crash reporting through Sentry, in release builds only.
///
/// Debug and profile builds run the app directly: their errors are for the
/// developer's console, not the project's issue list.
class SentryCrashReportingService implements ICrashReportingService {
  /// Creates a Sentry-backed crash reporting service.
  ///
  /// [enabled] overrides the default [crashReportingEnabledFor] check.
  /// [deferUntilAuthorized] delays SDK initialization until server
  /// authorization confirms an opted-in independent adult.
  /// [authorization] notifies the service when server authorization changes.
  /// [optedIn] reads the local diagnostics opt-in preference.
  /// [initializeSdk] initializes the Sentry SDK (injectable for tests).
  /// [stopSdk] shuts down the Sentry SDK (injectable for tests).
  /// [environment] overrides [Platform.environment] when checking
  /// [crashReportingDisableEnvVar].
  SentryCrashReportingService({
    bool? enabled,
    this.deferUntilAuthorized = false,
    ValueListenable<CloudAuthorization?>? authorization,
    Future<bool> Function()? optedIn,
    Future<void> Function()? initializeSdk,
    Future<void> Function()? stopSdk,
    Map<String, String>? environment,
  }) : _enabled =
           enabled ??
           crashReportingEnabledFor(
             releaseMode: kReleaseMode,
             environment: environment,
           ),
       _authorization = authorization,
       _optedIn = optedIn ?? _receiptOptedIn,
       _initializeSdk = initializeSdk ?? _initializeSentry,
       _stopSdk = stopSdk ?? Sentry.close {
    if (_enabled) authorization?.addListener(_followAuthorization);
  }

  final bool _enabled;
  final bool deferUntilAuthorized;
  final ValueListenable<CloudAuthorization?>? _authorization;
  final Future<bool> Function() _optedIn;
  final Future<void> Function() _initializeSdk;
  final Future<void> Function() _stopSdk;
  Future<void>? _initializing;
  Future<void> _following = Future<void>.value();
  bool _pausedForAccountChange = false;
  bool _active = false;

  /// Whether the last applied classification was an allowed, independent
  /// adult; null before the first. The opt-in is read only when it changes.
  bool? _followedAdult;

  static Future<void> _initializeSentry() =>
      SentryFlutter.init(configureCrashReporting);

  /// The adult's own choice on this device's setup receipt.
  static Future<bool> _receiptOptedIn() async => DistributionConsentService(
    await loadConsentPreferences(),
  ).diagnosticsAllowed;

  /// Run diagnostics only while the server classifies the current session as
  /// an allowed, independent adult who opted in on this device. Anything else -
  /// parent-managed, withdrawn, signed out - stops them. Changes are applied in
  /// order, each against the latest classification.
  void _followAuthorization() {
    _following = _following.then((_) async {
      final current = _authorization?.value;
      final adult =
          current != null && current.allowed && current.independentAdult;
      // Lease renewals and repeat checks of the same account change nothing.
      if (adult == _followedAdult) return;
      _followedAdult = adult;
      try {
        if (adult && await _optedIn()) {
          await startAfterAuthorization();
        } else {
          await _stop();
        }
      } on Exception catch (e) {
        debugPrint('[CrashReporting] Could not follow authorization: $e');
      }
    });
  }

  /// Called only after server authorization confirms an opted-in adult.
  @visibleForTesting
  Future<void> startAfterAuthorization() async {
    if (!_enabled || _pausedForAccountChange) return;
    try {
      await (_initializing ??= _start());
    } on Exception catch (e) {
      _pausedForAccountChange = true;
      _initializing = null;
      await _stopSdk();
      debugPrint('[CrashReporting] Could not start diagnostics: $e');
    }
  }

  Future<void> _start() async {
    await _initializeSdk();
    _active = true;
  }

  Future<void> _stop() async {
    final starting = _initializing;
    _initializing = null;
    try {
      await starting;
    } finally {
      if (_active) {
        _active = false;
        await _stopSdk();
      }
    }
  }

  /// Stop before installing any new session. Re-enable only on the next launch,
  /// after fresh classification, so stale authorizations cannot restart it.
  Future<void> pauseForAccountChange() async {
    _pausedForAccountChange = true;
    await _stop();
  }

  @override
  Future<void> run(FutureOr<void> Function() app) async {
    if (!_enabled || deferUntilAuthorized) {
      await app();
      return;
    }
    _active = true;
    await SentryFlutter.init(configureCrashReporting, appRunner: app);
  }

  @override
  Future<void> reportHandled(
    Object error,
    StackTrace stackTrace, {
    required String context,
  }) async {
    debugPrint('[CrashReporting] $context: $error');
    if (!_enabled || !_active) return;
    // The same beforeSend scrubbing applies to these as to crashes; the
    // context is a fixed string from the call site, never user content.
    await Sentry.captureException(
      error,
      stackTrace: stackTrace,
      withScope: (scope) => scope.setTag('startup_step', context),
    );
  }
}

/// Sentry settings, chosen for an app whose whole job is carrying other
/// people's clipboard contents: crashes and errors only, and nothing that
/// could hold a clip.
@visibleForTesting
void configureCrashReporting(SentryFlutterOptions options) {
  options
    ..dsn = _sentryDsn
    ..environment = 'production'
    // No IP address or device user name on events.
    ..sendDefaultPii = false
    // A screenshot would show the composer and history. (The widget tree,
    // attachViewHierarchy, is off by default and stays that way.)
    ..attachScreenshot = false
    // debugPrint output names files and counts clips; it stays on the device.
    ..enablePrintBreadcrumbs = false
    ..enableUserInteractionBreadcrumbs = false
    // Native breadcrumbs (system events, and network calls made by plugins
    // with their URLs) are recorded by the iOS/Android/macOS SDKs and never
    // pass through beforeSend below, so nothing here could scrub them.
    ..enableAutoNativeBreadcrumbs = false
    // Sessions report every launch and its length whether or not anything
    // went wrong. Errors and crashes only.
    ..enableAutoSessionTracking = false
    // Errors only. Performance was profiled directly (docs/*-performance.md),
    // and tracing costs CPU on an app that must idle at zero.
    ..enableAutoPerformanceTracing = false
    ..enableUserInteractionTracing = false
    ..enableFramesTracking = false
    ..tracesSampleRate = null
    // Kept at their defaults: app-hang (iOS, macOS) and ANR (Android) reports,
    // declared on the App Store as Performance Data, not linked to the user.
    // Native crash handling stays on too: a native crash report is a signal
    // or exception name and a stack. Its reason text is the one thing the
    // Dart-side scrubbing below cannot reach.
    // Foreground, background and low-memory warnings, recorded from Dart so
    // they go through scrubBreadcrumb like everything else. Without them a
    // report cannot tell apart the three ways a phone app dies in the
    // foreground: out of memory (memory warnings first), frozen and killed,
    // or frozen and force-quit - which Sentry also files as a
    // WatchdogTermination, because a frozen app cannot record that it left
    // the foreground. FLUTTER-7 arrived with nothing to go on.
    ..enableAppLifecycleBreadcrumbs = true
    ..enableMemoryPressureBreadcrumbs = true
    ..maxBreadcrumbs = 40
    ..nativeDatabasePath = _nativeDatabasePath()
    ..beforeSend = scrubEvent
    ..beforeBreadcrumb = scrubBreadcrumb;
}

/// Where sentry-native keeps its crash database on Windows and Linux.
///
/// Left unset it defaults to `.sentry-native` in the *current working
/// directory*, which is only ever right by accident. Launched from the Start
/// menu the working directory is not the app's own, and in an MSIX package the
/// install directory is read-only - so the database cannot be created, and
/// native crashes are dropped with nothing to say so. Running a build from the
/// repository root is what makes it look fine: the folder appears next to the
/// source and everything works.
///
/// `%LOCALAPPDATA%` is the right home for an unpackaged build. A Store
/// install uses its package's LocalCache instead: measured by sideloading on
/// 2026-09-25, a full-trust MSIX does NOT redirect writes under
/// `%LOCALAPPDATA%` into the package, so the database landed in the real
/// folder - where uninstalling left it. See PackagedAppData.
///
/// Returns null on platforms that do not use sentry-native (iOS, Android,
/// macOS have their own), and on a Windows session with no LOCALAPPDATA, where
/// the default is no worse than a path built from nothing.
String? _nativeDatabasePath() {
  if (!Platform.isWindows && !Platform.isLinux) return null;

  // A Store install keeps it in the package, which Windows deletes with it -
  // by package identity, not by whether the move finished: a launch whose
  // move had to stop startup still reports through here, and its database
  // must not land in AppData either.
  final packaged = PackagedAppData.thisPackage;
  if (packaged != null) return path.join(packaged.localCache, 'sentry-native');

  final home = Platform.environment['HOME'];
  final root = Platform.isWindows
      ? Platform.environment['LOCALAPPDATA']
      : Platform.environment['XDG_CACHE_HOME'] ??
            (home == null ? null : path.join(home, '.cache'));
  if (root == null || root.isEmpty) return null;

  return PackagedAppData.unpackagedCrashDatabase(root);
}

// Anything quoted is treated as content: exception messages quote the value
// they choked on - a path, a JSON fragment, a filename - and for this app
// that value is often a clip.
final _quoted = RegExp('''"[^"]*"|'[^']*'|“[^”]*”|‘[^’]*’''');
// Postgres puts the offending row values in detail text:
// Key (fcm_token)=(abc...) already exists.
final _keyValue = RegExp(r'\)=\([^)]*\)');
// Signed storage URLs carry credentials in the query string.
final _urlQuery = RegExp(r'(https?://[^\s?#]+)[?#]\S*');
const _maxTextLength = 200;

/// A message or exception value with anything that could be content removed.
///
/// First line only: exceptions put the text they choked on after it,
/// unquoted - Dart's FormatException prints the source on the next line,
/// which for this app is often the clip itself.
@visibleForTesting
String? redact(String? text) {
  if (text == null) return null;
  final firstLine = text.split('\n').first.trimRight();
  var out = firstLine
      .replaceAll(_quoted, '[redacted]')
      .replaceAll(_keyValue, ')=([redacted])')
      .replaceAllMapped(_urlQuery, (m) => m[1]!);
  if (out.length > _maxTextLength) {
    out = '${out.substring(0, _maxTextLength)}…';
  }
  return out;
}

/// Strip clip content from an event before it leaves the device.
@visibleForTesting
FutureOr<SentryEvent?> scrubEvent(SentryEvent event, Hint hint) {
  final message = event.message;
  if (message != null) {
    event.message = SentryMessage(redact(message.formatted) ?? '');
  }
  for (final exception in event.exceptions ?? const <SentryException>[]) {
    exception.value = redact(exception.value);
  }
  event
    ..breadcrumbs = event.breadcrumbs
        ?.map((b) => scrubBreadcrumb(b, hint))
        .whereType<Breadcrumb>()
        .toList()
    // Nothing in the app sets these; cleared so nothing can.
    // ignore: deprecated_member_use
    ..extra = null;
  return event;
}

/// Keep a breadcrumb's shape - what kind of thing happened, and when - and
/// drop anything in it that could be content.
/// String data that is kept on a breadcrumb, by category. Everything else in
/// `data` that is a string is dropped, because for this app a string is often
/// a clip. These are enum names Sentry's own breadcrumbs carry, and without
/// them the breadcrumb says nothing: `state` is resumed / inactive / hidden /
/// paused, `action` is LOW_MEMORY.
const _vocabularyData = <String, Set<String>>{
  'app.lifecycle': {'state'},
  'device.event': {'action'},
};

final _identifier = RegExp(r'^[A-Za-z_]{1,32}$');

bool _isVocabulary(String? category, String key, Object? value) =>
    (_vocabularyData[category]?.contains(key) ?? false) &&
    value is String &&
    _identifier.hasMatch(value);

/// Record what the app was doing, for the next crash or hang report to carry.
///
/// Counts and sizes only, never content: [message] is a fixed description
/// and [data] holds numbers. It goes through [scrubBreadcrumb] regardless, and
/// does nothing where crash reporting is off (debug builds, tests).
void recordDiagnostic(
  String category,
  String message, {
  Map<String, num>? data,
}) {
  // Fire-and-forget breadcrumb; never block callers on diagnostics.
  unawaited(
    Sentry.addBreadcrumb(
      Breadcrumb(category: category, message: message, data: data),
    ),
  );
}

@visibleForTesting
Breadcrumb? scrubBreadcrumb(Breadcrumb? crumb, Hint hint) {
  if (crumb == null) return null;
  final data = crumb.data;
  crumb
    ..message = redact(crumb.message)
    ..data = data == null
        ? null
        : {
            for (final entry in data.entries)
              if (entry.value is num || entry.value is bool)
                entry.key: entry.value
              else if (_isVocabulary(crumb.category, entry.key, entry.value))
                entry.key: entry.value
              else if (entry.key == 'url' && entry.value is String)
                'url': redact(entry.value as String)
              else if (entry.key == 'method' && entry.value is String)
                'method': entry.value,
          };
  return crumb;
}
