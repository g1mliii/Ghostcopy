import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghostcopy/services/auth_service.dart';
import 'package:ghostcopy/services/crash_reporting_service.dart';
import 'package:ghostcopy/services/device_service.dart';
import 'package:ghostcopy/startup/startup_recovery.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// Both service interfaces are wide and this only exercises three members of
/// them, so the doubles answer through noSuchMethod rather than stubbing
/// everything. Anything these tests do not name would throw, which is the
/// behaviour wanted: it would mean startup called something unexpected.
class _FakeAuth implements IAuthService {
  _FakeAuth({this.initError, this.user});

  final Object? initError;
  User? user;
  bool initialized = false;

  @override
  Future<void> initialize() async {
    initialized = true;
    final error = initError;
    if (error != null) Error.throwWithStackTrace(error, StackTrace.current);
  }

  @override
  User? get currentUser => user;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeDevice implements IDeviceService {
  _FakeDevice({this.initError, this.registerError});

  final Object? initError;
  final Object? registerError;
  bool initialized = false;
  bool registerAttempted = false;

  @override
  Future<void> initialize() async {
    initialized = true;
    final error = initError;
    if (error != null) Error.throwWithStackTrace(error, StackTrace.current);
  }

  @override
  Future<bool> registerCurrentDevice({String? fcmToken}) async {
    registerAttempted = true;
    final error = registerError;
    if (error != null) Error.throwWithStackTrace(error, StackTrace.current);
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordingReporter implements ICrashReportingService {
  final List<String> contexts = [];
  final List<Object> errors = [];

  @override
  Future<void> run(FutureOr<void> Function() app) async => app();

  @override
  Future<void> reportHandled(
    Object error,
    StackTrace stackTrace, {
    required String context,
  }) async {
    contexts.add(context);
    errors.add(error);
  }
}

/// A reporter whose send never completes, as one offline might not.
class _HangingReporter extends _RecordingReporter {
  @override
  Future<void> reportHandled(
    Object error,
    StackTrace stackTrace, {
    required String context,
  }) => Completer<void>().future;
}

/// A stand-in for a signed-in user. Only its non-nullness is read here.
User _someUser() => User(
  id: 'f0f0f0f0-0000-4000-8000-000000000000',
  appMetadata: const {},
  userMetadata: const {},
  aud: 'authenticated',
  createdAt: DateTime.utc(2026).toIso8601String(),
);

void main() {
  group('recoverSession', recoverySessionTests);

  TestWidgetsFlutterBinding.ensureInitialized();

  group('optionalStep', () {
    test('a step that completes reports nothing and says so', () async {
      final reporter = _RecordingReporter();
      final ok = await StartupRecovery(
        reporter,
      ).optionalStep('step', () async {});
      expect(ok, isTrue);
      expect(reporter.contexts, isEmpty);
    });

    // An Error, not an Exception, is what escaped _appMain and left a
    // process with no tray icon (lessons.md, 2026-09-25).
    for (final failure in <Object>[
      StateError('User not authenticated. Cannot register device.'),
      Exception('offline'),
      'a bare string, as package:dbus throws',
    ]) {
      test(
        'a step throwing ${failure.runtimeType} is reported and absorbed',
        () async {
          final reporter = _RecordingReporter();
          final ok = await StartupRecovery(reporter).optionalStep(
            'register_current_device',
            () async => Error.throwWithStackTrace(failure, StackTrace.current),
          );
          expect(ok, isFalse);
          expect(reporter.contexts, ['register_current_device']);
          expect(reporter.errors, [failure]);
        },
      );
    }

    test(
      'a step that never reports back does not block on the report',
      () async {
        final ok = await StartupRecovery(
          _HangingReporter(),
        ).optionalStep('step', () async => throw Exception('x'));
        expect(ok, isFalse);
      },
    );
  });

  test('the happy path initializes both and registers the device', () async {
    final auth = _FakeAuth(user: _someUser());
    final device = _FakeDevice();
    final reporter = _RecordingReporter();

    await StartupRecovery(reporter).startAuthAndDevice(auth, device);

    expect(auth.initialized, isTrue);
    expect(device.initialized, isTrue);
    expect(device.registerAttempted, isTrue);
    expect(reporter.contexts, isEmpty);
  });

  // The crash this was written for: sign-in leaves no session, and
  // registerCurrentDevice throws a StateError that used to abandon the rest of
  // startup - the tray icon and hotkey included.
  test(
    'no session after init skips registration instead of throwing',
    () async {
      final auth = _FakeAuth(); // currentUser stays null
      final device = _FakeDevice(
        registerError: StateError('User not authenticated.'),
      );
      final reporter = _RecordingReporter();

      await StartupRecovery(reporter).startAuthAndDevice(auth, device);

      expect(
        device.registerAttempted,
        isFalse,
        reason: 'it must not call a method it knows will throw',
      );
      expect(reporter.contexts, isEmpty);
    },
  );

  test('an auth failure is reported and startup continues', () async {
    final auth = _FakeAuth(initError: AuthException('offline'));
    final device = _FakeDevice();
    final reporter = _RecordingReporter();

    await StartupRecovery(reporter).startAuthAndDevice(auth, device);

    expect(reporter.contexts, ['auth_and_device_init']);
    expect(reporter.errors.single, isA<AuthException>());
  });

  test('device init failing still lets auth finish, and is reported', () async {
    final auth = _FakeAuth(user: _someUser());
    final device = _FakeDevice(initError: StateError('no storage'));
    final reporter = _RecordingReporter();

    await StartupRecovery(reporter).startAuthAndDevice(auth, device);

    expect(auth.initialized, isTrue);
    expect(reporter.contexts, ['auth_and_device_init']);
  });

  // A session exists, so registration is attempted; it fails on its own terms
  // (offline, a unique-index conflict) and must not take startup with it.
  test('a registration failure is reported and swallowed', () async {
    final auth = _FakeAuth(user: _someUser());
    final device = _FakeDevice(registerError: Exception('conflict'));
    final reporter = _RecordingReporter();

    await StartupRecovery(reporter).startAuthAndDevice(auth, device);

    expect(device.registerAttempted, isTrue);
    expect(reporter.contexts, ['register_current_device']);
  });

  test('nothing it absorbs is ever rethrown', () async {
    final auth = _FakeAuth(initError: AuthException('offline'));
    final device = _FakeDevice(
      initError: StateError('no storage'),
      registerError: Exception('conflict'),
    );

    await expectLater(
      StartupRecovery(_RecordingReporter()).startAuthAndDevice(auth, device),
      completes,
    );
  });
}

/// Fails its first [failures] sign-ins, then signs in as [_someUser].
class _FlakyAuth extends _FakeAuth {
  _FlakyAuth(this.failures);

  int failures;
  int attempts = 0;

  @override
  Future<void> initialize() async {
    attempts++;
    if (failures > 0) {
      failures--;
      throw const AuthException('offline');
    }
    user = _someUser();
  }
}

void recoverySessionTests() {
  const backoff = [Duration(milliseconds: 1)];

  // Started offline: the sign-in threw, the app came up without a session,
  // and nothing ever tried again - sync stayed off until a restart.
  test('a launch without a session keeps retrying until it has one', () async {
    final auth = _FlakyAuth(2);
    final device = _FakeDevice();
    var recovered = 0;

    await StartupRecovery(
      _RecordingReporter(),
      recoveryBackoff: backoff,
    ).recoverSession(auth, device, onRecovered: () => recovered++);

    expect(auth.attempts, 3);
    expect(auth.currentUser, isNotNull);
    expect(device.registerAttempted, isTrue);
    expect(recovered, 1);
  });

  test('a session that arrived another way ends the retry untouched', () async {
    final auth = _FlakyAuth(1000)..user = _someUser();
    final device = _FakeDevice();
    var recovered = 0;

    await StartupRecovery(
      _RecordingReporter(),
      recoveryBackoff: backoff,
    ).recoverSession(auth, device, onRecovered: () => recovered++);

    // The auth panel signed in and rebound realtime itself.
    expect(auth.attempts, 0);
    expect(device.registerAttempted, isFalse);
    expect(recovered, 0);
  });

  test('a failed registration after recovery still rebinds', () async {
    final auth = _FlakyAuth(0);
    final device = _FakeDevice(registerError: Exception('network'));
    var recovered = 0;

    await StartupRecovery(
      _RecordingReporter(),
      recoveryBackoff: backoff,
    ).recoverSession(auth, device, onRecovered: () => recovered++);

    expect(recovered, 1);
  });
}
