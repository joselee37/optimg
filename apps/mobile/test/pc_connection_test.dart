import 'dart:async';
import 'dart:io';

import 'package:bonsoir/bonsoir.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:optimg_core/optimg_core.dart';
import 'package:optimg_mobile/pc_connection.dart';

Future<ServerSocket> _silentAddress() async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((_) {});
  addTearDown(server.close);
  return server;
}

void main() {
  late Directory shared, temp;
  late ServerIdentity identity;
  late PhotoStore store;
  late PhotoServer server;
  late int port;
  late Map<String, String> stored;

  late List<BonsoirService> announced;
  late StreamController<BonsoirService> browsing;
  late int browsed, stopped;

  setUpAll(() async {
    shared = await Directory.systemTemp.createTemp('optimg_identity_');
    identity = await ServerIdentity.load(shared);
  });

  tearDownAll(() => shared.delete(recursive: true));

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('optimg_connection_');
    store = await PhotoStore.create(Directory('${temp.path}/pc'));
    server = PhotoServer(
      store: store,
      identity: identity,
      pcName: 'Living room PC',
    );
    port = await server.start(port: 0);
    FlutterSecureStorage.setMockInitialValues(stored = {});
    announced = [];
    browsed = stopped = 0;
  });

  tearDown(() async {
    await server.stop();
    store.close();
    await temp.delete(recursive: true);
  });

  PcConnection connection({
    Duration findLimit = const Duration(seconds: 5),
    Duration retryLimit = Duration.zero,
  }) => PcConnection(
    findLimit: findLimit,
    retryLimit: retryLimit,
    browse: () {
      browsing = StreamController(
        onListen: () {
          browsed++;
          announced.forEach(browsing.add);
        },
        onCancel: () {
          stopped++;
        },
      );
      return browsing.stream;
    },
  );

  BonsoirService service(
    List<String> addresses, {
    String? pcId,
    int? at,
    String? hostname,
  }) => BonsoirService(
    name: 'Living room PC',
    type: '_optimg._tcp',
    port: at ?? port,
    hostAddresses: addresses,
    hostname: hostname,
    attributes: {'pcId': pcId ?? identity.pcId},
  );

  Future<PcConnection> paired({
    Duration findLimit = const Duration(seconds: 5),
  }) async {
    final pc = connection(findLimit: findLimit);
    await pc.pair(server.newPairing('127.0.0.1').toQr());
    return pc;
  }

  group('pairing', () {
    test(
      'there is no saved PC at first, and the paired one survives a restart',
      () async {
        expect(await connection().saved(), isNull);
        await paired();
        final saved = await connection().saved();
        expect((saved?.pcId, saved?.pcName), (identity.pcId, 'Living room PC'));
        expect(saved?.certSha256, identity.certSha256);
      },
    );

    test('the PC sees the same phone after pairing again', () async {
      await paired();
      final before = {for (final phone in identity.phones) phone.id};
      await paired();
      expect({for (final phone in identity.phones) phone.id}, before);
    });

    test('the folder on the PC is named optimg', () async {
      await paired();
      final phone = identity.phones.last;
      expect(phone.name, 'optimg');
    });

    test('keychain values stay on this device and are readable after the first unlock', () async {
      await paired();
      expect(stored.keys, unorderedEquals(['pc', 'phoneId']));
      final options = keychain.iOptions.toMap();
      expect(options['accessibility'], 'first_unlock_this_device');
      expect(options['synchronizable'], 'false');
    });

    for (final text in [
      'https://example.com',
      'just text',
      'optimg://pair?pcId=1',
    ]) {
      test('a QR code that is not ours changes nothing: $text', () async {
        final pc = await paired();
        final before = {...stored};
        await expectLater(pc.pair(text), throwsA(isA<NotOurQrCode>()));
        expect(stored, before);
      });
    }

    test('a used code leaves the current connection alone', () async {
      final qr = server.newPairing('127.0.0.1').toQr();
      final pc = connection();
      await pc.pair(qr);
      final before = {...stored};
      await expectLater(pc.pair(qr), throwsA(isA<PairingRefused>()));
      expect(stored, before);
    });

    test('tries again for a while if the first attempt fails', () async {
      final pairing = server.newPairing('127.0.0.1');
      final closed = await _silentAddress();
      final late = PairingInfo(
        pcId: pairing.pcId,
        host: pairing.host,
        port: closed.port,
        certSha256: pairing.certSha256,
        code: pairing.code,
      );
      await closed.close();
      final pairingDone = connection(retryLimit: const Duration(seconds: 10))
          .pair(late.toQr());
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final gate = await ServerSocket.bind('127.0.0.1', closed.port);
      addTearDown(gate.close);
      gate.listen((phone) async {
        final pc = await Socket.connect('127.0.0.1', port);
        phone.cast<List<int>>().pipe(pc).ignore();
        pc.cast<List<int>>().pipe(phone).ignore();
      });
      await pairingDone;
      expect((await connection().saved())?.pcId, identity.pcId);
    });

    test('is PcUnreachable if no attempt works', () async {
      final qr = server.newPairing('127.0.0.1').toQr();
      await server.stop();
      await expectLater(connection().pair(qr), throwsA(isA<PcUnreachable>()));
      port = await server.start(port: 0);
    });
  });

  group('finding the PC', () {
    test('connects to the address found and stops searching', () async {
      announced = [
        service(['127.0.0.1']),
      ];
      final client = await (await paired()).connect();
      addTearDown(client.close);
      expect(await client.check(['a' * 64]), {'a' * 64: FileStatus.missing});
      expect((browsed, stopped), (1, 1));
    });

    test(
      'passes over other PCs and is PcUnreachable if there is no other',
      () async {
        announced = [
          service(['127.0.0.1'], pcId: 'another PC'),
        ];
        final pc = await paired(findLimit: const Duration(milliseconds: 200));
        await expectLater(pc.connect(), throwsA(isA<PcUnreachable>()));
        expect((browsed, stopped), (1, 1));
      },
    );

    test('finds a PC that appears late', () async {
      final connecting = (await paired()).connect();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      browsing.add(service(['127.0.0.1']));
      (await connecting).close();
      expect(stopped, 1);
    });

    test('connects to another address without waiting for one that does not answer', () async {
      final silent = await _silentAddress();
      announced = [
        service(['127.0.0.1'], at: silent.port),
        service(['127.0.0.1']),
      ];
      final client = await (await paired()).connect().timeout(
        const Duration(seconds: 3),
      );
      addTearDown(client.close);
      expect(await client.check(['a' * 64]), {'a' * 64: FileStatus.missing});
    });

    test('tries every address of a service', () async {
      announced = [
        service(['127.0.0.9', 'fe80::1%en0', '127.0.0.1']),
      ];
      (await (await paired()).connect()).close();
    });

    test('connects by name if it gets only IPv6 addresses', () async {
      announced = [
        service(['fe80::1%en0'], hostname: 'localhost'),
      ];
      (await (await paired()).connect()).close();
    });

    test(
      'does not connect to IPv6 addresses, which the PC does not accept',
      () async {
        final ipv6 = await ServerSocket.bind(InternetAddress.loopbackIPv6, 0);
        addTearDown(ipv6.close);
        var connections = 0;
        ipv6.listen((_) => connections++);
        announced = [
          service(['::1'], at: ipv6.port),
        ];
        final pc = await paired(findLimit: const Duration(milliseconds: 300));
        await expectLater(pc.connect(), throwsA(isA<PcUnreachable>()));
        expect(connections, 0);
      },
    );

    test(
      'waits for an address that is still connecting after the search time',
      () async {
        final slow = await ServerSocket.bind('127.0.0.1', 0);
        addTearDown(slow.close);
        slow.listen((phone) async {
          await Future<void>.delayed(const Duration(milliseconds: 500));
          final pc = await Socket.connect('127.0.0.1', port);
          phone.cast<List<int>>().pipe(pc).ignore();
          pc.cast<List<int>>().pipe(phone).ignore();
        });
        announced = [
          service(['127.0.0.1'], at: slow.port),
        ];
        final pc = await paired(findLimit: const Duration(milliseconds: 100));
        (await pc.connect()).close();
      },
    );

    test(
      'does not give up during the search if another device answers first',
      () async {
        final other = await Directory('${temp.path}/other').create();
        final otherStore = await PhotoStore.create(
          Directory('${other.path}/pc'),
        );
        final otherServer = PhotoServer(
          store: otherStore,
          identity: await ServerIdentity.load(other),
          pcName: 'another PC',
        );
        final otherPort = await otherServer.start(port: 0);
        addTearDown(() async {
          await otherServer.stop();
          otherStore.close();
        });
        announced = [
          service(['127.0.0.1'], at: otherPort),
        ];
        final connecting = (await paired()).connect();
        expectLater(connecting, completes).ignore();
        await Future<void>.delayed(const Duration(milliseconds: 500));
        browsing.add(service(['127.0.0.1']));
        (await connecting).close();
      },
    );

    test('is PcNotTrusted if the PC does not know this phone', () async {
      announced = [
        service(['127.0.0.1']),
      ];
      final pc = await paired(findLimit: const Duration(milliseconds: 500));
      identity.addPhone(identity.phones.last.id, 'iPhone');
      await expectLater(pc.connect(), throwsA(isA<PcNotTrusted>()));
      expect(stopped, 1);
    });

    test('is PcStoreMissing if there is no storage folder', () async {
      announced = [
        service(['127.0.0.1']),
      ];
      final pc = await paired();
      final folder = Directory('${temp.path}/pc');
      final moved = await folder.rename('${temp.path}/moved');
      await expectLater(pc.connect(), throwsA(isA<PcStoreMissing>()));
      expect(stopped, 1);
      await moved.rename(folder.path);
    });

    test('is PcUnreachable and closes if the search fails', () async {
      final connecting = (await paired()).connect();
      expectLater(connecting, throwsA(isA<PcUnreachable>())).ignore();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      browsing.addError(StateError('search failed'));
      await expectLater(connecting, throwsA(isA<PcUnreachable>()));
      expect(stopped, 1);
    });

    test('does not search without a saved PC', () async {
      await expectLater(connection().connect(), throwsA(isA<PcNotTrusted>()));
      expect(browsed, 0);
    });
  });
}
