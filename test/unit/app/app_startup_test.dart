import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghostcopy/app/app_startup.dart';
import 'package:ghostcopy/services/auto_start_service.dart';
import 'package:ghostcopy/services/crash_reporting_service.dart';
import 'package:ghostcopy/services/packaged_app_data.dart';
import 'package:ghostcopy/services/settings_service.dart';
import 'package:mocktail/mocktail.dart';

class _MockSettingsService extends Mock implements ISettingsService {}

class _MockAutoStartService extends Mock implements IAutoStartService {}

class _RecordingCrashReporter implements ICrashReportingService {
  bool runCalled = false;
  final List<String> contexts = [];
  final List<Object> errors = [];

  @override
  Future<void> run(FutureOr<void> Function() app) async {
    runCalled = true;
    await app();
  }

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

void main() {
  group('AppStartup.launch', () {
    test(
      'defers PackagedAppDataRecoveryException and rethrows inside crash reporting',
      () async {
        final order = <String>[];
        final reporter = _RecordingCrashReporter();
        var appMainRan = false;
        final startup = AppStartup(
          isDesktop: () => true,
          isIOS: () => false,
          preparePackagedAppData: () async {
            order.add('prepare');
            throw const PackagedAppDataRecoveryException(
              'move failed; rollback failed',
            );
          },
          ensureBindingInitialized: () => order.add('binding'),
          acquireSingleInstance: (_) async {
            order.add('singleInstance');
            return true;
          },
          ensureConsent: ({required headless}) async {
            order.add('consent:$headless');
          },
          createCrashReporting: () => reporter,
          runAppMain: (_, _) async {
            appMainRan = true;
          },
        );

        await expectLater(
          startup.launch(const []),
          throwsA(isA<PackagedAppDataRecoveryException>()),
        );
        expect(reporter.runCalled, isTrue);
        expect(appMainRan, isFalse);
        expect(order, [
          'prepare',
          'binding',
          'singleInstance',
          'consent:false',
        ]);
      },
    );

    test(
      'secondary desktop instance exits early before consent or crash reporting',
      () async {
        var secondaryCalled = false;
        var consentCalled = false;
        final reporter = _RecordingCrashReporter();
        final startup = AppStartup(
          isDesktop: () => true,
          isIOS: () => false,
          preparePackagedAppData: () async {},
          ensureBindingInitialized: () {},
          acquireSingleInstance: (_) async => false,
          onSecondaryInstance: () {
            secondaryCalled = true;
            throw const _SecondaryExitSignal();
          },
          ensureConsent: ({required headless}) async {
            consentCalled = true;
          },
          createCrashReporting: () => reporter,
          runAppMain: (_, _) async {},
        );

        await expectLater(
          startup.launch(const []),
          throwsA(isA<_SecondaryExitSignal>()),
        );
        expect(secondaryCalled, isTrue);
        expect(consentCalled, isFalse);
        expect(reporter.runCalled, isFalse);
      },
    );

    test(
      '--send-file skips single-instance acquisition and runs consent headless',
      () async {
        var singleInstanceCalled = false;
        bool? consentHeadless;
        var appMainArgs = <String>[];
        final reporter = _RecordingCrashReporter();
        final startup = AppStartup(
          isDesktop: () => true,
          isIOS: () => false,
          preparePackagedAppData: () async {},
          ensureBindingInitialized: () {},
          acquireSingleInstance: (_) async {
            singleInstanceCalled = true;
            return true;
          },
          ensureConsent: ({required headless}) async {
            consentHeadless = headless;
          },
          createCrashReporting: () => reporter,
          runAppMain: (args, _) async {
            appMainArgs = args;
          },
        );

        await startup.launch(const ['--send-file', '/tmp/report.pdf']);

        expect(singleInstanceCalled, isFalse);
        expect(consentHeadless, isTrue);
        expect(reporter.runCalled, isTrue);
        expect(appMainArgs, const ['--send-file', '/tmp/report.pdf']);
      },
    );

    test(
      'iOS launch clears leftover keychain before consent and skips desktop single-instance',
      () async {
        final order = <String>[];
        final reporter = _RecordingCrashReporter();
        final startup = AppStartup(
          isDesktop: () => false,
          isIOS: () => true,
          preparePackagedAppData: () async => order.add('prepare'),
          ensureBindingInitialized: () => order.add('binding'),
          clearIosKeychain: () async => order.add('clearIosKeychain'),
          acquireSingleInstance: (_) async {
            order.add('singleInstance');
            return true;
          },
          ensureConsent: ({required headless}) async => order.add('consent'),
          createCrashReporting: () => reporter,
          runAppMain: (_, _) async => order.add('appMain'),
        );

        await startup.launch(const []);

        expect(order, [
          'prepare',
          'binding',
          'clearIosKeychain',
          'consent',
          'appMain',
        ]);
      },
    );
  });

  group('AppStartup.syncAutoStart', () {
    late _MockSettingsService settings;
    late _MockAutoStartService autoStart;
    late _RecordingCrashReporter reporter;

    setUp(() {
      settings = _MockSettingsService();
      autoStart = _MockAutoStartService();
      reporter = _RecordingCrashReporter();
    });

    test(
      'enables system auto-start when saved preference is on and unlocked',
      () async {
        when(
          () => settings.getAutoStartEnabled(),
        ).thenAnswer((_) async => true);
        when(() => autoStart.isEnabled()).thenAnswer((_) async => false);
        when(
          () => autoStart.lock(),
        ).thenAnswer((_) async => AutoStartLock.none);
        when(() => autoStart.enable()).thenAnswer((_) async => true);

        await AppStartup.syncAutoStart(
          settingsService: settings,
          autoStartService: autoStart,
          crashReporting: reporter,
        );

        verify(() => autoStart.enable()).called(1);
        verifyNever(() => autoStart.disable());
        expect(reporter.contexts, isEmpty);
      },
    );

    test('does not toggle auto-start when locked by OS policy', () async {
      when(() => settings.getAutoStartEnabled()).thenAnswer((_) async => true);
      when(() => autoStart.isEnabled()).thenAnswer((_) async => false);
      when(
        () => autoStart.lock(),
      ).thenAnswer((_) async => AutoStartLock.byPolicy);

      await AppStartup.syncAutoStart(
        settingsService: settings,
        autoStartService: autoStart,
        crashReporting: reporter,
      );

      verifyNever(() => autoStart.enable());
      verifyNever(() => autoStart.disable());
      expect(reporter.contexts, isEmpty);
    });

    test(
      'reports auto-start sync errors and allows startup to continue',
      () async {
        when(
          () => settings.getAutoStartEnabled(),
        ).thenThrow(Exception('prefs unreadable'));

        await AppStartup.syncAutoStart(
          settingsService: settings,
          autoStartService: autoStart,
          crashReporting: reporter,
        );

        expect(reporter.contexts, ['auto_start_sync']);
        expect(reporter.errors.single, isA<Exception>());
      },
    );
  });
}

class _SecondaryExitSignal implements Exception {
  const _SecondaryExitSignal();
}
