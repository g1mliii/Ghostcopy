import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostcopy/services/impl/linux_session_bus.dart';
import 'package:ghostcopy/services/impl/notification_service.dart';

void main() {
  group('linuxSessionBusAvailable', () {
    test(
      'is true when the bus answers',
      () async {
        final server = DBusServer();
        final address = await server.listenAddress(
          DBusAddress.tcp('127.0.0.1'),
        );
        final client = DBusClient(address);
        addTearDown(() async {
          await client.close();
          await server.close();
        });

        expect(await linuxSessionBusAvailable(client: client), isTrue);
      },
      skip: !Platform.isLinux
          ? 'D-Bus authentication requires Linux UID'
          : false,
    );

    // The production failure: `sudo ghostcopy` leaves package:dbus pointing
    // at /run/user/0/bus, which does not exist. This must come back as false,
    // not as an error escaping the zone.
    test(
      'is false, without an uncaught error, when the socket is missing',
      () async {
        final dir = await Directory.systemTemp.createTemp('ghostcopy_bus');
        addTearDown(() => dir.delete(recursive: true));
        final client = DBusClient(DBusAddress.unix(path: '${dir.path}/bus'));
        addTearDown(client.close);

        expect(await linuxSessionBusAvailable(client: client), isFalse);
      },
      skip: Platform.isWindows ? 'Unix sockets only' : false,
    );
  });

  group('NotificationService without a session bus', () {
    test(
      'drops system notifications instead of initializing the plugin',
      () async {
        var probes = 0;
        final service = NotificationService(
          systemNotificationsAvailable: () async {
            probes++;
            return false;
          },
        );
        addTearDown(service.dispose);

        // Would hang for the plugin's 10 s readiness timeout, or throw from an
        // uninitialized plugin, if the probe did not short-circuit both.
        await service
            .showSystemNotification(message: 'hello')
            .timeout(const Duration(seconds: 2));
        await service
            .showSystemNotification(message: 'again')
            .timeout(const Duration(seconds: 2));

        expect(
          probes,
          1,
          reason: 'setup is memoised, so the bus is asked once',
        );
      },
    );
  });
}
