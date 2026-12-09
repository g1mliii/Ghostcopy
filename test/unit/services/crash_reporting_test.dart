import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostcopy/services/cloud_consent_service.dart';
import 'package:ghostcopy/services/crash_reporting_service.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('redact', () {
    test('quoted values - paths, JSON, clip text - are removed', () {
      expect(
        redact("FileSystemException: Cannot open file, path = '/tmp/tax.pdf'"),
        'FileSystemException: Cannot open file, path = [redacted]',
      );
      expect(
        redact('FormatException: Unexpected character "my secret clip"'),
        'FormatException: Unexpected character [redacted]',
      );
    });

    test('database key values are removed', () {
      expect(
        redact('Key (fcm_token)=(abc123) already exists.'),
        'Key (fcm_token)=([redacted]) already exists.',
      );
    });

    test('signed URLs lose their query string', () {
      expect(
        redact(
          'GET https://r2.example.com/u1/file.png?X-Amz-Signature=deadbeef failed',
        ),
        'GET https://r2.example.com/u1/file.png failed',
      );
    });

    test('long text is cut short', () {
      final out = redact('x' * 500)!;
      expect(out.length, lessThanOrEqualTo(201));
      expect(out, endsWith('…'));
    });

    test('text after the first line is dropped', () {
      // Dart's FormatException prints the source it could not parse on the
      // next line, unquoted - often the clip itself.
      final error = FormatException(
        'Unexpected character',
        'private clipboard text',
        0,
      ).toString();
      expect(error, contains('private clipboard text'));
      expect(redact(error), isNot(contains('private clipboard text')));
      expect(
        redact(error),
        startsWith('FormatException: Unexpected character'),
      );
    });

    test('null stays null', () => expect(redact(null), isNull));
  });

  test(
    'an event keeps its shape and loses anything that could be a clip',
    () async {
      final event = SentryEvent(
        message: SentryMessage('Could not send "hunter2"'),
        exceptions: [
          SentryException(
            type: 'FormatException',
            value: 'Unexpected character "private clip text"',
          ),
        ],
        breadcrumbs: [
          Breadcrumb(
            message: 'Sent "private clip text"',
            category: 'http',
            data: {
              'url': 'https://x.supabase.co/rest/v1/clipboard?select=*',
              'method': 'POST',
              'status_code': 201,
              'request_body': 'private clip text',
            },
          ),
        ],
      );

      final scrubbed = (await scrubEvent(event, Hint()))!;

      expect(scrubbed.message?.formatted, 'Could not send [redacted]');
      expect(scrubbed.exceptions!.single.type, 'FormatException');
      expect(
        scrubbed.exceptions!.single.value,
        'Unexpected character [redacted]',
      );
      final crumb = scrubbed.breadcrumbs!.single;
      expect(crumb.message, 'Sent [redacted]');
      expect(crumb.data, {
        'url': 'https://x.supabase.co/rest/v1/clipboard',
        'method': 'POST',
        'status_code': 201,
      });
      expect(
        scrubbed.toJson().toString(),
        isNot(contains('private clip text')),
      );
      expect(scrubbed.toJson().toString(), isNot(contains('hunter2')));
    },
  );

  group('breadcrumb string data', () {
    Map<String, dynamic>? scrub(String category, Map<String, dynamic> data) =>
        scrubBreadcrumb(
          Breadcrumb(category: category, data: data),
          Hint(),
        )!.data;

    // The state is the whole breadcrumb; dropped, it records nothing.
    test('app lifecycle and memory warnings keep their state', () {
      expect(scrub('app.lifecycle', {'state': 'paused'}), {'state': 'paused'});
      expect(scrub('device.event', {'action': 'LOW_MEMORY'}), {
        'action': 'LOW_MEMORY',
      });
    });

    test('anything else that is a string is still dropped', () {
      // The right key under another category.
      expect(scrub('share', {'state': 'paused'}), isEmpty);
      // The right key and category, but not an enum name.
      expect(scrub('app.lifecycle', {'state': 'my secret clip text'}), isEmpty);
      // Numbers are what diagnostics use, and they are kept.
      expect(scrub('composer', {'chars': 409423}), {'chars': 409423});
    });
  });

  test('crash reporting is configured for errors only, with no content', () {
    final options = SentryFlutterOptions();
    configureCrashReporting(options);

    expect(options.dsn, startsWith('https://'));
    expect(options.sendDefaultPii, isFalse);
    expect(options.attachScreenshot, isFalse);
    expect(options.enablePrintBreadcrumbs, isFalse);
    expect(options.enableUserInteractionBreadcrumbs, isFalse);
    // Native breadcrumbs bypass beforeSend; sessions report every launch.
    expect(options.enableAutoNativeBreadcrumbs, isFalse);
    expect(options.enableAutoSessionTracking, isFalse);
    // What a hang or WatchdogTermination report needs to be readable.
    expect(options.enableAppLifecycleBreadcrumbs, isTrue);
    expect(options.enableMemoryPressureBreadcrumbs, isTrue);
    expect(options.enableAutoPerformanceTracing, isFalse);
    expect(options.tracesSampleRate, isNull);
    expect(options.beforeSend, isNotNull);
    expect(options.beforeBreadcrumb, isNotNull);
  });

  test(
    'diagnostics wait for server classification and stay off after account changes',
    () async {
      final calls = <String>[];
      final initialized = Completer<void>();
      final reporting = SentryCrashReportingService(
        enabled: true,
        deferUntilAuthorized: true,
        initializeSdk: () async {
          calls.add('initialize');
          await initialized.future;
        },
        stopSdk: () async {
          calls.add('stop');
        },
      );
      await reporting.run(() => calls.add('app'));
      expect(calls, ['app']);
      final starting = reporting.startAfterAuthorization();
      final pausing = reporting.pauseForAccountChange();
      expect(calls, ['app', 'initialize']);
      initialized.complete();
      await Future.wait([starting, pausing]);
      expect(calls, ['app', 'initialize', 'stop']);
      // A late authorization of the old adult cannot restart during a child link.
      await reporting.startAfterAuthorization();
      expect(calls, ['app', 'initialize', 'stop']);
    },
  );

  test(
    'an account change before classification never initializes diagnostics',
    () async {
      var starts = 0;
      final reporting = SentryCrashReportingService(
        enabled: true,
        deferUntilAuthorized: true,
        initializeSdk: () async {
          starts++;
        },
        stopSdk: () async {},
      );
      await reporting.pauseForAccountChange();
      await reporting.startAfterAuthorization();
      expect(starts, 0);
    },
  );

  test('when disabled, the app runs without Sentry', () async {
    var ran = false;
    await SentryCrashReportingService(enabled: false).run(() => ran = true);
    expect(ran, isTrue);
  });

  group('crashReportingEnabledFor', () {
    test('returns false outside release mode regardless of env var', () {
      expect(
        crashReportingEnabledFor(releaseMode: false, environment: const {}),
        isFalse,
      );
      expect(
        crashReportingEnabledFor(
          releaseMode: false,
          environment: const {crashReportingDisableEnvVar: '0'},
        ),
        isFalse,
      );
    });

    test(
      'returns true in release mode when disable env var is unset or false',
      () {
        expect(
          crashReportingEnabledFor(releaseMode: true, environment: const {}),
          isTrue,
        );
        for (final value in ['', '0', 'false', 'no', 'off']) {
          expect(
            crashReportingEnabledFor(
              releaseMode: true,
              environment: {crashReportingDisableEnvVar: value},
            ),
            isTrue,
            reason: 'Expected "$value" to keep crash reporting enabled',
          );
        }
      },
    );

    test('returns false in release mode when disable env var is truthy', () {
      for (final value in ['1', 'true', 'TRUE', ' yes ', 'On']) {
        expect(
          crashReportingEnabledFor(
            releaseMode: true,
            environment: {crashReportingDisableEnvVar: value},
          ),
          isFalse,
          reason: 'Expected "$value" to disable crash reporting',
        );
      }
    });
  });

  group('follows server authorization', () {
    const adult = CloudAuthorization(
      allowed: true,
      parentManaged: false,
      fileSync: true,
      independentAdult: true,
    );
    const child = CloudAuthorization(
      allowed: true,
      parentManaged: true,
      fileSync: false,
    );

    Future<void> settle() => Future<void>.delayed(Duration.zero);

    test('runs only for an allowed, opted-in independent adult', () async {
      final authorization = ValueNotifier<CloudAuthorization?>(null);
      var optedIn = true;
      var reads = 0;
      final calls = <String>[];
      SentryCrashReportingService(
        enabled: true,
        deferUntilAuthorized: true,
        authorization: authorization,
        optedIn: () async {
          reads++;
          return optedIn;
        },
        initializeSdk: () async => calls.add('start'),
        stopSdk: () async => calls.add('stop'),
      );
      authorization.value = child;
      await settle();
      expect(calls, isEmpty);
      authorization.value = adult;
      await settle();
      expect(calls, ['start']);
      expect(reads, 1);
      // Re-authorizing the same adult keeps the one running SDK, and does
      // not read the opt-in again.
      authorization.value = CloudAuthorization(
        allowed: adult.allowed,
        parentManaged: adult.parentManaged,
        fileSync: adult.fileSync,
        independentAdult: adult.independentAdult,
      );
      await settle();
      expect(calls, ['start']);
      expect(reads, 1);
      authorization.value = const CloudAuthorization(
        allowed: false,
        parentManaged: false,
        fileSync: false,
        independentAdult: true,
      );
      await settle();
      expect(calls, ['start', 'stop']);
      authorization.value = adult;
      await settle();
      expect(calls, ['start', 'stop', 'start']);
      authorization.value = null;
      await settle();
      expect(calls, ['start', 'stop', 'start', 'stop']);
      optedIn = false;
      authorization.value = adult;
      await settle();
      expect(calls, ['start', 'stop', 'start', 'stop']);
      authorization.dispose();
    });

    test('an account change stops it for the rest of the run', () async {
      final authorization = ValueNotifier<CloudAuthorization?>(null);
      final calls = <String>[];
      final reporting = SentryCrashReportingService(
        enabled: true,
        deferUntilAuthorized: true,
        authorization: authorization,
        optedIn: () async => true,
        initializeSdk: () async => calls.add('start'),
        stopSdk: () async => calls.add('stop'),
      );
      authorization.value = adult;
      await settle();
      await reporting.pauseForAccountChange();
      authorization.value = null;
      await settle();
      authorization.value = adult;
      await settle();
      expect(calls, ['start', 'stop']);
      authorization.dispose();
    });
  });
}
