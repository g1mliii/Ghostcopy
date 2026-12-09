import 'package:flutter_test/flutter_test.dart';
import 'package:ghostcopy/services/packaged_app_data.dart';
import 'package:ghostcopy/startup/app_launch.dart';

import 'recording_crash_reporter.dart';

/// Adapted from the tests the parallel attempt in #156 wrote for its
/// AppStartup.
void main() {
  group('AppLaunch.launch', () {
    test(
      'defers PackagedAppDataRecoveryException and rethrows inside crash reporting',
      () async {
        final order = <String>[];
        final reporter = RecordingCrashReporter();
        var appMainRan = false;
        final startup = AppLaunch<RecordingCrashReporter>(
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
        final reporter = RecordingCrashReporter();
        final startup = AppLaunch<RecordingCrashReporter>(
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
        final reporter = RecordingCrashReporter();
        final startup = AppLaunch<RecordingCrashReporter>(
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
        final reporter = RecordingCrashReporter();
        final startup = AppLaunch<RecordingCrashReporter>(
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
}

class _SecondaryExitSignal implements Exception {
  const _SecondaryExitSignal();
}
