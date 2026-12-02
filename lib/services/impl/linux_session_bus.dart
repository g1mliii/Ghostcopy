import 'dart:async';

import 'package:dbus/dbus.dart';
import 'package:flutter/foundation.dart';

/// Whether this process can reach a D-Bus session bus.
///
/// Not every Linux launch has one. `sudo ghostcopy` is the usual way to end up
/// without: sudo drops `DBUS_SESSION_BUS_ADDRESS`, root has no login session,
/// and package:dbus then falls back to `/run/user/0/bus`, which does not exist.
/// Seen in production 2026-12-02 on 1.0.13+31 as a fatal SocketException.
///
/// It has to be asked before anything subscribes to a signal on that bus.
/// package:dbus 0.7.15 resolves a signal's sender with an unawaited
/// `_findUniqueName()` in `DBusSignalStream.onListen`, so a missing socket
/// there is an uncaught async error no listener's `onError` can catch.
/// flutter_local_notifications' Linux backend subscribes to
/// org.freedesktop.Notifications signals as part of `initialize()`, which is
/// how that crash happened. A plain method call, as made here, fails inside
/// the awaited future instead.
///
/// [client] is for tests; by default this opens and closes its own session
/// connection, so it never leaves another client half-connected (a client
/// whose first connect failed waits forever on every later call).
/// [timeout] bounds the probe, for a bus whose socket accepts the connection
/// but never answers. Running out counts as no bus: the result is false.
Future<bool> linuxSessionBusAvailable({
  DBusClient? client,
  Duration timeout = const Duration(seconds: 3),
}) async {
  final DBusClient bus;
  try {
    bus = client ?? DBusClient.session();
  } on Object catch (error) {
    debugPrint('[SessionBus] No session bus address: $error');
    return false;
  }
  try {
    await bus.listNames().timeout(timeout);
    return true;
    // Object, not Exception: package:dbus throws bare strings for a malformed
    // DBUS_SESSION_BUS_ADDRESS, and letting one through would recreate the
    // uncaught error this probe exists to prevent.
  } on Object catch (error) {
    debugPrint('[SessionBus] Session bus unavailable: $error');
    return false;
  } finally {
    if (client == null) unawaited(bus.close().catchError((Object _) {}));
  }
}
