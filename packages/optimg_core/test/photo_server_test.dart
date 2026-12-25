import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:optimg_core/optimg_core.dart';
import 'package:test/test.dart';

void main() {
  late Directory shared;
  late int ticksWhileCreating;

  late Directory temp, config, root;
  late _Store store;
  late ServerIdentity identity;
  late PhotoServer server;
  late int port;
  late HttpClient client;
  late List<ServerEvent> events;

  File identityFile() => File('${config.path}/server.json');

  setUpAll(() async {
    shared = await Directory.systemTemp.createTemp('optimg_identity_');
    ticksWhileCreating = 0;
    final timer = Timer.periodic(
      const Duration(milliseconds: 5),
      (_) => ticksWhileCreating++,
    );
    await ServerIdentity.load(shared);
    timer.cancel();
  });

  tearDownAll(() => shared.delete(recursive: true));

  Future<void> startServer({
    Duration silenceLimit = const Duration(minutes: 1),
  }) async {
    server = PhotoServer(
      store: store,
      identity: identity,
      pcName: 'Zoë PC',
      silenceLimit: silenceLimit,
    );
    server.events.listen(events.add);
    port = await server.start(port: 0);
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('optimg_server_');
    config = await Directory('${temp.path}/config').create();
    await File('${shared.path}/server.json').copy(identityFile().path);
    root = Directory('${temp.path}/photos');
    store = _Store(await PhotoStore.create(root));
    identity = await ServerIdentity.load(config);
    events = [];
    await startServer();
    client = HttpClient(context: SecurityContext(withTrustedRoots: false))
      ..badCertificateCallback = (certificate, _, _) =>
          '${sha256.convert(certificate.der)}' == identity.certSha256;
  });

  tearDown(() async {
    client.close(force: true);
    await server.stop();
    store.close();
    await temp.delete(recursive: true);
  });

  String hashOf(List<int> content) => '${sha256.convert(content)}';

  Future<HttpClientRequest> open(
    String method,
    String path, {
    String? token,
    String host = '127.0.0.1',
  }) async {
    final request = await client.openUrl(
      method,
      Uri.parse('https://$host:$port$path'),
    );
    if (token != null) request.headers.set('authorization', 'Bearer $token');
    return request;
  }

  Future<(int, String)> read(HttpClientResponse response) async {
    final text = await utf8.decodeStream(response);
    if (response.statusCode >= 400) expect(text, isEmpty);
    return (response.statusCode, text);
  }

  Future<(int, String)> post(
    String path,
    Object? json, {
    String? token,
    String host = '127.0.0.1',
  }) async {
    final request = await open('POST', path, token: token, host: host);
    request.add(json is List<int> ? json : utf8.encode(jsonEncode(json)));
    return read(await request.close());
  }

  FileInfo infoOf(List<int> content, {String name = 'IMG_1.HEIC'}) => FileInfo(
    sha256: hashOf(content),
    name: name,
    size: content.length,
    takenAt: DateTime(2026, 12, 23, 10),
  );

  String header(FileInfo info) =>
      base64Url.encode(utf8.encode(jsonEncode(info.toJson())));

  Future<HttpClientRequest> openPut(
    FileInfo info, {
    String? token,
    String? path,
    String? infoHeader,
    int? length,
  }) async {
    final request = await open(
      'PUT',
      path ?? '/files/${info.sha256}',
      token: token,
    );
    request.headers.set('x-optimg-info', infoHeader ?? header(info));
    request.contentLength = length ?? info.size;
    request.bufferOutput = false;
    return request;
  }

  Future<int> put(
    List<int> content, {
    FileInfo? info,
    String? token,
    String? path,
    String? infoHeader,
  }) async {
    final request = await openPut(
      info ?? infoOf(content),
      token: token,
      path: path,
      infoHeader: infoHeader,
      length: content.length,
    );
    request.add(content);
    return (await read(await request.close())).$1;
  }

  Future<(int, String)> requestPairing(
    String code, {
    String phoneId = 'p1',
    String phoneName = 'iPhone',
  }) =>
      post('/pair', {'code': code, 'phoneId': phoneId, 'phoneName': phoneName});

  String newCode() => server.newPairing('192.168.0.5').code;

  Future<PairedPc> pair({
    String phoneId = 'p1',
    String phoneName = 'iPhone',
  }) async {
    final (status, text) = await requestPairing(
      newCode(),
      phoneId: phoneId,
      phoneName: phoneName,
    );
    expect(status, 200);
    return PairedPc.fromJson(jsonDecode(text) as Map<String, dynamic>);
  }

  Future<String> pairedToken() async => (await pair()).token;

  Future<(int, String)> check(List<Object?> hashes, String? token) =>
      post('/check', {'hashes': hashes}, token: token);

  List<String> saved() => [
    for (final entry in root.listSync(recursive: true))
      if (entry.path.substring(root.path.length + 1).replaceAll(r'\', '/')
          case final path when !path.startsWith('.optimg'))
        path,
  ];

  List<FileSystemEntity> receiving() =>
      Directory('${root.path}/.optimg/tmp').listSync();

  Future<void> eventually(bool Function() condition) async {
    for (var i = 0; i < 100 && !condition(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(condition(), isTrue);
  }

  final photo = utf8.encode('photo');

  final large = Uint8List(20 << 20);

  group('pairing', () {
    test('returns the PC info and a token', () async {
      final pairing = server.newPairing('192.168.0.5');
      expect(pairing.host, '192.168.0.5');
      expect(pairing.port, port);
      expect(pairing.pcId, identity.pcId);
      expect(pairing.certSha256, identity.certSha256);
      expect(
        base64Url.decode(base64Url.normalize(pairing.code)),
        hasLength(16),
      );

      final (status, text) = await requestPairing(pairing.code);
      final pc = PairedPc.fromJson(jsonDecode(text) as Map<String, dynamic>);
      expect(status, 200);
      expect(pc.pcId, identity.pcId);
      expect(pc.pcName, 'Zoë PC');
      expect(pc.certSha256, identity.certSha256);
      expect(base64Url.decode(base64Url.normalize(pc.token)), hasLength(32));
      expect(events.single, isA<PhonePaired>());
      expect((events.single as PhonePaired).name, 'iPhone');
    });

    test('a code works only once', () async {
      final code = newCode();
      expect((await requestPairing(code)).$1, 200);
      expect((await requestPairing(code, phoneId: 'p2')).$1, 403);
    });

    test(
      'only one of two requests with the same code at the same time is paired',
      () async {
        final code = newCode();
        final replies = await Future.wait([
          requestPairing(code),
          requestPairing(code, phoneId: 'p2'),
        ]);
        expect(replies.map((r) => r.$1), unorderedEquals([200, 403]));
      },
    );

    test('the code on the screen still works after many wrong codes', () async {
      final code = newCode();
      for (var i = 0; i < 20; i++) {
        expect((await requestPairing('wrong')).$1, 403);
      }
      expect((await requestPairing(code)).$1, 200);
    });

    test('an unused code ends when the server stops', () async {
      final code = newCode();
      await server.stop();
      port = await server.start(port: 0);
      expect((await requestPairing(code)).$1, 403);
    });

    test('pairing is impossible before a code is made', () async {
      expect((await requestPairing('')).$1, 403);
    });

    test('a new code ends the earlier one', () async {
      final old = newCode();
      final code = newCode();
      expect((await requestPairing(old)).$1, 403);
      expect((await requestPairing(code)).$1, 200);
    });

    test('a pairing request of the wrong form is 400', () async {
      final code = newCode();
      expect((await post('/pair', {'code': code})).$1, 400);
      expect((await requestPairing(code, phoneId: '')).$1, 400);
    });

    test('pairing again ends the earlier token', () async {
      final old = await pairedToken();
      final token = await pairedToken();
      expect((await check([], old)).$1, 401);
      expect((await check([], token)).$1, 200);
    });
  });

  group('token', () {
    test('missing or wrong is always 401 and nothing is stored', () async {
      await pair();
      for (final token in [null, '', 'wrong']) {
        final hashes = {
          'hashes': [hashOf(photo)],
        };
        expect((await post('/check', hashes, token: token)).$1, 401);
        expect(await put(photo, token: token), 401);
        expect((await post('/verify', hashes, token: token)).$1, 401);
        expect((await post('/copies', hashes, token: token)).$1, 401);
      }
      expect(saved(), isEmpty);
      expect(receiving(), isEmpty);
    });

    test('photos of another phone are missing', () async {
      final first = await pairedToken();
      final second = (await pair(phoneId: 'p2', phoneName: 'iPad')).token;
      expect(await put(photo, token: first), 204);
      final hash = hashOf(photo);
      expect(await check([hash], first), (200, '{"$hash":"stored"}'));
      expect(await check([hash], second), (200, '{"$hash":"missing"}'));
    });

    test(
      'a new server has the same fingerprint and accepts the token',
      () async {
        final token = await pairedToken();
        final before = (identity.pcId, identity.certSha256);
        await server.stop();
        identity = await ServerIdentity.load(config);
        await startServer();
        expect((identity.pcId, identity.certSha256), before);
        expect((await check([], token)).$1, 200);
      },
    );

    test(
      'photos of a paired phone are accepted with a new storage folder',
      () async {
        final token = await pairedToken();
        await server.stop();
        store.close();
        root = Directory('${temp.path}/new');
        store = _Store(await PhotoStore.create(root));
        await startServer();
        expect(await put(photo, token: token), 204);
        expect(saved(), contains('iPhone/2026/12/IMG_1.HEIC'));
      },
    );
  });

  group('receiving photos', () {
    test('stores, verifies and registers a smaller copy', () async {
      final token = await pairedToken();
      final hash = hashOf(photo);
      final name = 'Zoë 1.HEIC';
      expect(
        await put(
          photo,
          info: infoOf(photo, name: name),
          token: token,
        ),
        204,
      );
      expect(saved(), contains('iPhone/2026/12/$name'));
      expect(events.last, isA<FileSaved>());
      final event = events.last as FileSaved;
      expect((event.phoneName, event.name), ('iPhone', name));

      final other = 'a' * 64;
      expect(
        await post('/verify', {
          'hashes': [hash, other],
        }, token: token),
        (200, '{"$hash":true,"$other":false}'),
      );
      expect(
        await post('/copies', {
          'hashes': [other],
        }, token: token),
        (204, ''),
      );
      expect(await check([other], token), (200, '{"$other":"optimizedCopy"}'));
    });

    test('also accepts an empty file', () async {
      final token = await pairedToken();
      expect(await put([], token: token), 204);
      expect(saved(), contains('iPhone/2026/12/IMG_1.HEIC'));
    });

    test('204 only after the file is stored', () async {
      final token = await pairedToken();
      final finish = Completer<void>();
      store.onSave = (body) async {
        await body.drain<void>();
        await finish.future;
      };
      var replied = false;
      final reply = put(photo, token: token).whenComplete(() => replied = true);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(replied, isFalse);
      expect(events.whereType<FileSaved>(), isEmpty);
      finish.complete();
      expect(await reply, 204);
    });

    test('a different hash is 422', () async {
      final token = await pairedToken();
      final info = infoOf(utf8.encode('other'));
      expect(await put(photo, info: info, token: token), 422);
      expect(saved().where((path) => path.endsWith('.HEIC')), isEmpty);
      expect(events.whereType<FileSaved>(), isEmpty);
    });

    test('a length that differs from the info is 422', () async {
      final token = await pairedToken();
      final info = FileInfo(
        sha256: hashOf(photo),
        name: 'a.HEIC',
        size: photo.length + 1,
        takenAt: DateTime(2026),
      );
      store.onSave = (_) => fail('must not start storing');
      expect(await put(photo, info: info, token: token), 422);
    });

    test('a missing length is 422', () async {
      final token = await pairedToken();
      final request = await openPut(infoOf(photo), token: token);
      request.contentLength = -1;
      request.add(photo);
      expect((await request.close()).statusCode, 422);
    });

    test('a wrong form is 400', () async {
      final token = await pairedToken();
      expect(await put(photo, token: token, path: '/files/${'a' * 64}'), 400);
      expect(await put(photo, token: token, path: '/files/x'), 400);
      expect(await put(photo, token: token, infoHeader: '%%%'), 400);
      final notInfo = base64Url.encode(utf8.encode('[]'));
      expect(await put(photo, token: token, infoHeader: notInfo), 400);
      final request = await open(
        'PUT',
        '/files/${hashOf(photo)}',
        token: token,
      );
      expect((await request.close()).statusCode, 400);
      expect(saved(), isEmpty);
    });

    test('the phone gets the status code even if it fails before the whole body is read', () async {
      final token = await pairedToken();
      Future<void> failMidway(Stream<List<int>> body, Exception error) =>
          body.asyncMap((_) async => throw error).drain<void>();

      for (final (error, status) in [
        (DiskFull(), 507),
        (StoreMissing(), 503),
        (HashMismatch(), 422),
      ]) {
        store.onSave = (_) async => throw error;
        expect(await put(large, token: token), status);
        store.onSave = (body) => failMidway(body, error);
        expect(await put(large, token: token), status);
      }
      expect(await put(large), 401);
      expect(await put(large, token: token, infoHeader: '%%%'), 400);
    });

    test('deletes the temporary file and reports no error if the phone disconnects', () async {
      final token = await pairedToken();
      final request = await openPut(infoOf(large), token: token);
      unawaited(request.done.then((_) {}, onError: (_) {}));
      request.add(Uint8List(1 << 20));
      await request.flush();
      await eventually(() => receiving().isNotEmpty);
      request.abort();
      await eventually(() => receiving().isEmpty);
      await pumpEventQueue();
      expect(events.whereType<StoreFailed>(), isEmpty);
      expect(events.whereType<FileSaved>(), isEmpty);
    });
  });

  group('phone working', () {
    test('reports a request with a valid token, and its end even if it fails or is cut off', () async {
      final token = await pairedToken();
      events.clear();
      final request = await openPut(infoOf(large), token: token);
      unawaited(request.done.then((_) {}, onError: (_) {}));
      request.add(Uint8List(1 << 20));
      await request.flush();
      await eventually(() => receiving().isNotEmpty);
      var finished = false;
      unawaited(
        (events.single as PhoneWorking).finished.then((_) => finished = true),
      );
      await pumpEventQueue();
      expect(finished, isFalse);
      request.abort();
      await eventually(() => finished);

      events.clear();
      store.onSave = (_) => throw StateError('failure');
      expect(await put(photo, token: token), 500);
      await events.whereType<PhoneWorking>().single.finished;
    });

    test(
      'does not report pairing or requests with a missing or wrong token',
      () async {
        await pair();
        expect((await requestPairing('wrong code')).$1, 403);
        expect((await check([], null)).$1, 401);
        expect((await check([], 'wrong')).$1, 401);
        expect(await put(photo, token: 'wrong'), 401);
        await pumpEventQueue();
        expect(events.whereType<PhoneWorking>(), isEmpty);
      },
    );
  });

  group('silent phone', () {
    const limit = Duration(milliseconds: 500);
    const longer = Duration(milliseconds: 800);

    setUp(() async {
      await server.stop();
      await startServer(silenceLimit: limit);
    });

    Future<String> goSilent(String token) async {
      final info = infoOf(photo);
      final socket = await SecureSocket.connect(
        '127.0.0.1',
        port,
        onBadCertificate: (_) => true,
      );
      addTearDown(socket.destroy);
      socket.write(
        'PUT /files/${info.sha256} HTTP/1.1\r\n'
        'host: pc\r\n'
        'authorization: Bearer $token\r\n'
        'x-optimg-info: ${header(info)}\r\n'
        'content-length: ${info.size}\r\n\r\n'
        'ph',
      );
      return utf8.decodeStream(socket).timeout(const Duration(seconds: 5));
    }

    test(
      'is disconnected, its temporary file deleted, and no error reported',
      () async {
        final cut = goSilent(await pairedToken());
        await eventually(() => receiving().isNotEmpty);
        expect(await cut, isEmpty);
        await eventually(() => receiving().isEmpty);
        expect(events.whereType<StoreFailed>(), isEmpty);
        expect(events.whereType<FileSaved>(), isEmpty);
      },
    );

    test(
      'is also disconnected while the body of a refused request is discarded',
      () async {
        expect(await goSilent('wrong'), isEmpty);
      },
    );

    test('is not disconnected if it is slow but keeps sending', () async {
      final request = await openPut(infoOf(photo), token: await pairedToken());
      final watch = Stopwatch()..start();
      for (final byte in photo) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        request.add([byte]);
        await request.flush();
      }
      expect(watch.elapsed, greaterThan(limit));
      expect((await request.close()).statusCode, 204);
    });

    test('the time for storing does not count', () async {
      final token = await pairedToken();
      final writing = Completer<void>();
      store.onSave = (body) => body.asyncMap((_) async {
        if (!writing.isCompleted) writing.complete();
        await Future<void>.delayed(longer);
      }).drain<void>();
      final request = await openPut(infoOf(photo), token: token);
      request.add(photo.sublist(0, 2));
      await request.flush();
      await writing.future;
      await Future<void>.delayed(longer - const Duration(milliseconds: 100));
      request.add(photo.sublist(2));
      expect((await request.close()).statusCode, 204);
    });

    test('the time for verifying does not count', () async {
      final token = await pairedToken();
      final hash = hashOf(photo);
      store.onVerify = (_) async {
        await Future<void>.delayed(longer);
        return {hash: true};
      };
      final body = {
        'hashes': [hash],
      };
      expect(await post('/verify', body, token: token), (
        200,
        '{"$hash":true}',
      ));
    });
  });

  group('verify', () {
    test(
      'checks one by one, answers false for an unreadable file and goes on',
      () async {
        final token = await pairedToken();
        final hashes = [for (final c in 'abc'.split('')) c * 64];
        var running = 0;
        store.onVerify = (asked) async {
          expect(asked, hasLength(1));
          expect(++running, 1);
          await Future<void>.delayed(const Duration(milliseconds: 5));
          running--;
          if (asked.single == hashes[1]) {
            throw const FileSystemException('read error', '/secret');
          }
          return {asked.single: true};
        };
        final (status, text) = await post('/verify', {
          'hashes': hashes,
        }, token: token);
        expect(status, 200);
        expect(jsonDecode(text), {
          hashes[0]: true,
          hashes[1]: false,
          hashes[2]: true,
        });
      },
    );

    test(
      'answers false for the rest without reading when the server stops',
      () async {
        final token = await pairedToken();
        final hashes = ['a' * 64, 'b' * 64];
        final reading = Completer<void>(), finish = Completer<void>();
        final asked = <String>[];
        store.onVerify = (hashes) async {
          asked.addAll(hashes);
          if (!reading.isCompleted) reading.complete();
          await finish.future;
          return {hashes.single: true};
        };
        final reply = post('/verify', {'hashes': hashes}, token: token);
        await reading.future;
        final stopped = server.stop();
        finish.complete();
        expect(await reply, (
          200,
          '{"${hashes[0]}":true,"${hashes[1]}":false}',
        ));
        await stopped;
        expect(asked, [hashes[0]]);
      },
    );

    test('a missing storage folder is 503', () async {
      final token = await pairedToken();
      store.onVerify = (_) async => throw StoreMissing();
      final body = {
        'hashes': [hashOf(photo)],
      };
      expect((await post('/verify', body, token: token)).$1, 503);
    });
  });

  group('request validation', () {
    test('a list has up to 500 hashes', () async {
      final token = await pairedToken();
      final hashes = [
        for (var i = 0; i < 501; i++) hashOf([i ~/ 256, i % 256]),
      ];
      for (final path in ['/check', '/verify', '/copies']) {
        final ok = await post(path, {
          'hashes': hashes.sublist(1),
        }, token: token);
        expect(ok.$1, lessThan(300));
        expect((await post(path, {'hashes': hashes}, token: token)).$1, 400);
      }
    });

    test('a hash is 64 lowercase hexadecimal digits', () async {
      final token = await pairedToken();
      for (final bad in ['A' * 64, 'a' * 63, 'a' * 65, '${'a' * 64}\n', 1]) {
        expect((await check([bad], token)).$1, 400, reason: '$bad');
      }
    });

    test('anything but JSON of the right form is 400', () async {
      final token = await pairedToken();
      for (final text in ['', '{', '[]', '{}', '{"hashes":1}']) {
        final reply = await post('/check', utf8.encode(text), token: token);
        expect(reply.$1, 400, reason: text);
      }
      final notUtf8 = await post('/check', [0xff], token: token);
      expect(notUtf8.$1, 400);
    });

    test('a JSON body has up to 1 MB', () async {
      final token = await pairedToken();
      final json = '{"hashes":[]}'.padRight(1 << 20);
      expect((await post('/check', utf8.encode(json), token: token)).$1, 200);
      expect(
        (await post('/check', utf8.encode('$json '), token: token)).$1,
        413,
      );
      expect((await post('/pair', large)).$1, 413);
    });

    test('an unknown path is 404, a wrong method 405', () async {
      Future<int> status(String method, String path) async =>
          (await read(await (await open(method, path)).close())).$1;

      for (final path in ['/', '/files', '/files/a/b', '/check/', '/x']) {
        expect(await status('POST', path), 404, reason: path);
      }
      for (final path in ['/pair', '/check', '/verify', '/copies']) {
        expect(await status('GET', path), 405, reason: path);
      }
      expect(await status('GET', '/files/${'a' * 64}'), 405);
    });

    test(
      'an unexpected error is 500 and only the event has the details',
      () async {
        final token = await pairedToken();
        store.onSave = (_) async =>
            throw const FileSystemException('write error', '/secret');
        expect(await put(large, token: token), 500);
        final event = events.last as StoreFailed;
        expect(event.message, contains('/secret'));
        expect(event.whilePairing, isFalse);
      },
    );
  });

  group('start and stop', () {
    test('starts on a free port if the port is in use', () async {
      final other = PhotoServer(store: store, identity: identity, pcName: 'b');
      addTearDown(other.stop);
      final otherPort = await other.start(port: port);
      expect(otherPort, isNot(port));
      port = otherPort;
      expect((await check([], null)).$1, 401);
    });

    test('starts on the port if it is free', () async {
      final previous = port;
      await server.stop();
      server = PhotoServer(store: store, identity: identity, pcName: 'a');
      expect(await server.start(port: previous), previous);
    });

    test('also accepts connections to the address other devices use', () async {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      );
      if (interfaces.isEmpty) return markTestSkipped('no network');
      final host = interfaces.first.addresses.first.address;
      expect((await post('/check', {}, host: host)).$1, 401);
    });

    test(
      'stopping refuses new requests and still stores the photo being received',
      () async {
        final token = await pairedToken();
        final request = await openPut(infoOf(photo), token: token);
        request.add(photo.sublist(0, 2));
        await request.flush();
        await eventually(() => receiving().isNotEmpty);

        final stopped = server.stop();
        await expectLater(
          check([], token),
          throwsA(anyOf(isA<SocketException>(), isA<HttpException>())),
        );
        request.add(photo.sublist(2));
        expect((await request.close()).statusCode, 204);
        await stopped;
        final hash = hashOf(photo);
        expect(await store.check('p1', [hash]), {hash: FileStatus.stored});
      },
    );

    test('does not wait long for a transfer that hangs', () async {
      final token = await pairedToken();
      final request = await openPut(infoOf(photo), token: token);
      unawaited(request.done.then((_) {}, onError: (_) {}));
      request.add(photo.sublist(0, 2));
      await request.flush();
      await eventually(() => receiving().isNotEmpty);

      final watch = Stopwatch()..start();
      await server.stop();
      expect(watch.elapsed, lessThan(const Duration(seconds: 8)));
      expect(receiving(), isEmpty);
      expect(events.whereType<StoreFailed>(), isEmpty);
    });
  });

  group('ServerIdentity', () {
    test('making the key does not block the screen', () {
      expect(ticksWhileCreating, greaterThan(5));
    });

    test('the certificate is 2048-bit RSA, valid for 20 years', () async {
      late X509Certificate certificate;
      client.badCertificateCallback = (value, _, _) {
        certificate = value;
        return true;
      };
      await check([], null);
      expect('${sha256.convert(certificate.der)}', identity.certSha256);
      expect(certificate.issuer, certificate.subject);
      final start = certificate.startValidity;
      final years = certificate.endValidity.difference(start).inDays / 365.25;
      expect(years, 20);
      expect(certificate.der.length, greaterThan(270 + 256));
    });

    test('stores only the hash of a token', () async {
      final token = await pairedToken();
      final text = await identityFile().readAsString();
      expect(text, isNot(contains(token)));
      expect(
        text,
        contains(base64Encode(sha256.convert(utf8.encode(token)).bytes)),
      );
    });

    test('other users cannot read the private key', () async {
      expect((await identityFile().stat()).mode & 0x1ff, 0x180);
      await pair();
      expect((await identityFile().stat()).mode & 0x1ff, 0x180);
      expect(config.listSync(), hasLength(1));
    }, testOn: '!windows');

    test('a damaged file is an error and stays as it is', () async {
      final good = await identityFile().readAsString();
      final json = jsonDecode(good) as Map<String, dynamic>;
      final noPhones = {...json}..remove('phones');
      final badKey = {
        ...json,
        'privateKey': (json['privateKey'] as String).replaceRange(40, 80, ''),
      };
      for (final bad in [
        '',
        '{}',
        good.substring(0, good.length ~/ 2),
        jsonEncode(noPhones),
        jsonEncode({
          ...json,
          'phones': [1],
        }),
        jsonEncode(badKey),
      ]) {
        await identityFile().writeAsString(bad);
        await expectLater(
          ServerIdentity.load(config),
          throwsA(
            isA<FormatException>().having((e) => e.source, 'source', isNull),
          ),
        );
        expect(await identityFile().readAsString(), bad);
      }

      try {
        SecurityContext().useCertificateChainBytes(
          utf8.encode(json['certificate'] as String),
        );
      } on TlsException {}
    });

    test(
      'does not pair if it cannot write, and the earlier content stays',
      () async {
        final token = await pairedToken();
        final before = await identityFile().readAsString();
        await Directory('${identityFile().path}.tmp').create();
        expect((await requestPairing(newCode())).$1, 500);
        expect((events.last as StoreFailed).whilePairing, isTrue);
        expect(await identityFile().readAsString(), before);
        expect((await check([], token)).$1, 200);
      },
    );
  });
}

class _Store implements PhotoStore {
  _Store(this._real);

  final PhotoStore _real;
  Future<void> Function(Stream<List<int>> body)? onSave;
  Future<Map<String, bool>> Function(List<String> hashes)? onVerify;

  @override
  Future<void> addPhone(String phoneId, String phoneName) =>
      _real.addPhone(phoneId, phoneName);

  @override
  Future<Map<String, FileStatus>> check(String phoneId, List<String> hashes) =>
      _real.check(phoneId, hashes);

  @override
  Future<void> save(String phoneId, FileInfo info, Stream<List<int>> body) =>
      onSave?.call(body) ?? _real.save(phoneId, info, body);

  @override
  Future<Map<String, bool>> verify(String phoneId, List<String> hashes) =>
      onVerify?.call(hashes) ?? _real.verify(phoneId, hashes);

  @override
  Future<void> registerCopies(String phoneId, List<String> hashes) =>
      _real.registerCopies(phoneId, hashes);

  @override
  Future<bool> canWrite() => _real.canWrite();

  @override
  void close() => _real.close();
}
