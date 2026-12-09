import 'dart:async';

import 'package:ghostcopy/services/crash_reporting_service.dart';

/// A crash reporter that records what it was given instead of sending it.
class RecordingCrashReporter implements ICrashReportingService {
  /// Whether [run] was called.
  bool runCalled = false;

  /// The `context` of every handled report, in order.
  final List<String> contexts = [];

  /// The error of every handled report, in order.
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
