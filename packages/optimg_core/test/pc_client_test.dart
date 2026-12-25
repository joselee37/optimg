import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:optimg_core/optimg_core.dart';
import 'package:test/test.dart';

void main() {
  const limit = Duration(milliseconds: 400);

  late Directory shared;
  late ServerIdentity identity, otherIdentity;

  late Directory temp, root;
  late _Store store;
  late PhotoServer server;
  late int port;
  late PairedPc pc;
  late PcClient client;

  setUpAll(() async {
    shared = await Directory.systemTemp.createTemp('optimg_identity_');
    [identity, otherIdentity] = await Future.wait([
      ServerIdentity.load(Directory('${shared.path}/a')),
      ServerIdentity.load(Directory('${shared.path}/b')),
    ]);
  });

  tearDownAll(() => shared.delete(recursive: true));

  PcClient connect(
    int port, {
    PairedPc? to,
    Duration silenceLimit = const Duration(seconds: 30),
    Duration verifyLimit = const Duration(minutes: 10),
  }) {
    final client = PcClient(
      pc: to ?? pc,
      host: '127.0.0.1',
      port: port,
      silenceLimit: silenceLimit,
      verifyLimit: verifyLimit,
    );
    addTearDown(client.close);
    return client;
  }

  Future<PairedPc> pair(PairingInfo info) =>
      PcClient.pair(info, phoneId: 'p1', phoneName: 'iPhone');

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('optimg_client_');
    root = Directory('${temp.path}/photos');
    store = _Store(await PhotoStore.create(root));
    server = PhotoServer(store: store, identity: identity, pcName: 'Zoë PC');
    port = await server.start(port: 0);
    await store.addPhone('p1', 'iPhone');
    pc = PairedPc(
      pcId: identity.pcId,
      pcName: 'Zoë PC',
      certSha256: identity.certSha256,
      token: identity.addPhone('p1', 'iPhone'),
    );
    client = connect(port);
  });

  tearDown(() async {
    client.close();
    await server.stop();
    store.close();
    await temp.delete(recursive: true);
  });

  Future<int> fake(
    FutureOr<void> Function(HttpRequest request) answer, {
    ServerIdentity? as,
    int port = 0,
  }) async {
    final server = await HttpServer.bindSecure(
      '127.0.0.1',
      port,
      (as ?? identity).securityContext,
    );
    addTearDown(() => server.close(force: true));
    server.listen(answer, onError: (_) {});
    return server.port;
  }

  Future<int> replying(int status, [List<int> body = const []]) =>
      fake((request) async {
        await request.drain<void>();
        request.response
          ..statusCode = status
          ..add(body);
        await request.response.close();
      });

  Future<int> receivingOnce(void Function(Socket socket) then) async {
    final server = await SecureServerSocket.bind(
      '127.0.0.1',
      0,
      identity.securityContext,
    );
    addTearDown(server.close);
    server.listen((socket) {
      addTearDown(socket.destroy);
      socket.done.ignore();
      late StreamSubscription<void> reading;
      reading = socket.listen((_) {
        reading.pause();
        then(socket);
      }, onError: (_) {});
    });
    return server.port;
  }

  Future<int> silent() async {
    final server = await ServerSocket.bind('127.0.0.1', 0);
    addTearDown(server.close);
    server.listen((socket) {
      addTearDown(socket.destroy);
      socket.done.ignore();
      socket.listen((_) {}, onError: (_) {});
    });
    return server.port;
  }

  String hashOf(List<int> content) => '${sha256.convert(content)}';

  FileInfo infoOf(List<int> content) => FileInfo(
    sha256: hashOf(content),
    name: 'Zoë 1.HEIC',
    size: content.length,
    takenAt: DateTime(2026, 12, 23, 10),
  );

  Stream<List<int>> Function() streamOf(List<int> content) =>
      () => Stream.value(content);

  Future<void> eventually(bool Function() condition) async {
    for (var i = 0; i < 100 && !condition(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(condition(), isTrue);
  }

  List<FileSystemEntity> receiving() =>
      Directory('${root.path}/.optimg/tmp').listSync();

  Matcher status(int code) => throwsA(
    isA<UnexpectedStatus>().having((e) => e.statusCode, 'statusCode', code),
  );
  final unreachable = throwsA(isA<PcUnreachable>());
  final notTrusted = throwsA(isA<PcNotTrusted>());

  final photo = utf8.encode('photo');
  final hash = hashOf(photo);
  final other = 'a' * 64;

  final large = Uint8List(20 << 20);
  final largeInfo = infoOf(large);

  test(
    'pairs, checks, sends, verifies and registers copies in a row',
    () async {
      final pc = await pair(server.newPairing('127.0.0.1'));
      expect((pc.pcId, pc.pcName), (identity.pcId, 'Zoë PC'));
      expect(pc.certSha256, identity.certSha256);

      final client = connect(port, to: pc);
      expect(await client.check([hash]), {hash: FileStatus.missing});
      await client.send(infoOf(photo), streamOf(photo));
      expect(await client.check([hash]), {hash: FileStatus.stored});
      expect(await client.verify([hash, other]), {hash: true, other: false});
      await client.registerCopies([other]);
      expect(await client.check([other]), {other: FileStatus.optimizedCopy});

      final saved = File('${root.path}/iPhone/2026/12/Zoë 1.HEIC');
      expect(await saved.readAsBytes(), photo);
    },
  );

  test('also sends an empty file', () async {
    await client.send(infoOf([]), () => const Stream.empty());
    expect(await client.verify([hashOf([])]), {hashOf([]): true});
  });

  test('sending 200 MB takes less than 100 MB more memory', () async {
    const size = 200 << 20;
    final file = File('${temp.path}/large.mov');
    final out = await file.open(mode: FileMode.writeOnly);
    await out.truncate(size);
    await out.close();
    final info = FileInfo(
      sha256: '${await sha256.bind(file.openRead()).single}',
      name: 'large.mov',
      size: size,
      takenAt: DateTime(2026, 12, 23),
    );
    final before = ProcessInfo.currentRss;
    var most = before;
    await client.send(
      info,
      () => file.openRead().map((chunk) {
        most = max(most, ProcessInfo.currentRss);
        return chunk;
      }),
    );
    expect(most - before, lessThan(100 << 20));
    expect(await client.check([info.sha256]), {info.sha256: FileStatus.stored});
  }, timeout: const Timeout(Duration(minutes: 2)));

  group('identity of the PC', () {
    test(
      'the server gets no request at all if the fingerprint differs',
      () async {
        var requests = 0, opened = 0;
        final port = await fake((request) {
          requests++;
          return request.response.close();
        }, as: otherIdentity);
        final client = connect(port);
        await expectLater(client.check([hash]), notTrusted);
        await expectLater(client.verify([hash]), notTrusted);
        await expectLater(client.registerCopies([hash]), notTrusted);
        await expectLater(
          client.send(infoOf(photo), () {
            opened++;
            return Stream.fromIterable([photo]).map((chunk) {
              fail('the photo must not be read');
            });
          }),
          notTrusted,
        );
        await expectLater(
          pair(
            PairingInfo(
              pcId: identity.pcId,
              host: '127.0.0.1',
              port: port,
              certSha256: identity.certSha256,
              code: 'code',
            ),
          ),
          notTrusted,
        );
        expect((requests, opened), (0, 1));
      },
    );

    test('notices a different PC after the first connection', () async {
      expect(await client.check([hash]), {hash: FileStatus.missing});
      await server.stop();
      var requests = 0;
      await fake(
        (request) {
          requests++;
          return request.response.close();
        },
        as: otherIdentity,
        port: port,
      );
      await expectLater(client.check([hash]), notTrusted);
      expect(requests, 0);
    });

    test('sends nothing to a server without encryption', () async {
      var requests = 0;
      final plain = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => plain.close(force: true));
      plain.listen((request) {
        requests++;
        request.response.close();
      }, onError: (_) {});
      await expectLater(connect(plain.port).check([hash]), unreachable);
      expect(requests, 0);
    });

    test('does not use the system proxy', () async {
      final statuses = await HttpOverrides.runZoned(
        () => connect(port).check([hash]),
        findProxyFromEnvironment: (_, _) => 'PROXY 127.0.0.1:1',
      );
      expect(statuses, {hash: FileStatus.missing});
    });

    test('does not follow redirects', () async {
      final paths = <String>[];
      final port = await fake((request) async {
        paths.add(request.uri.path);
        await request.drain<void>();
        request.response
          ..statusCode = 303
          ..headers.set('location', '/elsewhere');
        await request.response.close();
      });
      await expectLater(connect(port).check([hash]), status(303));
      expect(paths, ['/check']);
    });
  });

  group('status codes', () {
    test('a wrong token is PcNotTrusted', () async {
      final stranger = connect(
        port,
        to: PairedPc.fromJson({...pc.toJson(), 'token': 'wrong'}),
      );
      await expectLater(stranger.check([hash]), notTrusted);
      await expectLater(stranger.verify([hash]), notTrusted);
      await expectLater(stranger.registerCopies([hash]), notTrusted);
      await expectLater(
        stranger.send(infoOf(photo), streamOf(photo)),
        notTrusted,
      );
    });

    test('a missing storage folder is PcStoreMissing', () async {
      final missing = throwsA(isA<PcStoreMissing>());
      store.onVerify = (_) async => throw StoreMissing();
      await expectLater(client.verify([hash]), missing);
      store.onSave = (_) async => throw StoreMissing();
      await expectLater(client.send(infoOf(photo), streamOf(photo)), missing);
    });

    test(
      'gets the cause of a failure while sending and does not resend',
      () async {
        for (final (error, matcher) in [
          (DiskFull(), throwsA(isA<DiskFull>())),
          (StoreMissing(), throwsA(isA<PcStoreMissing>())),
          (const FileSystemException('write error'), status(500)),
        ]) {
          var opened = 0;
          store.onSave = (body) =>
              body.asyncMap((_) async => throw error).drain<void>();
          await expectLater(
            client.send(largeInfo, () {
              opened++;
              return Stream.value(large);
            }),
            matcher,
          );
          expect(opened, 1);
        }
      },
    );

    test(
      'gets the cause even if the answer comes before the photo is read',
      () async {
        final port = await fake((request) {
          request.response.statusCode = 507;
          return request.response.close();
        });
        await expectLater(
          connect(port).send(largeInfo, streamOf(large)),
          throwsA(isA<DiskFull>()),
        );
      },
    );

    test(
      'the cause stays the same if the body of the answer is cut off',
      () async {
        final port = await receivingOnce((socket) async {
          socket.write('HTTP/1.1 507 x\r\ncontent-length: 9\r\n\r\n');
          await socket.flush();
          socket.destroy();
        });
        await expectLater(
          connect(port).send(infoOf(photo), streamOf(photo)),
          throwsA(isA<DiskFull>()),
        );
      },
    );

    test('only the expected success code is a success', () async {
      final body = utf8.encode('{"$hash":"stored"}');
      for (final code in [200, 201, 202]) {
        final client = connect(await replying(code));
        await expectLater(
          client.send(infoOf(photo), streamOf(photo)),
          status(code),
        );
        await expectLater(client.registerCopies([hash]), status(code));
      }
      for (final code in [201, 403, 404]) {
        final client = connect(await replying(code, body));
        await expectLater(client.check([hash]), status(code));
        await expectLater(client.verify([hash]), status(code));
      }
    });

    test('a wrong or used pairing code is PairingRefused', () async {
      final refused = throwsA(isA<PairingRefused>());
      final info = server.newPairing('127.0.0.1');
      final wrong = PairingInfo.fromJson({...info.toJson(), 'code': 'wrong'});
      await expectLater(pair(wrong), refused);
      await pair(info);
      await expectLater(pair(info), refused);
    });

    test('does not blame the code for other errors while pairing', () async {
      PairingInfo at(int port) => PairingInfo.fromJson({
        ...server.newPairing('127.0.0.1').toJson(),
        'port': port,
      });
      await expectLater(pair(at(await replying(500))), status(500));
      await expectLater(
        pair(at(await replying(200, utf8.encode('{}')))),
        throwsFormatException,
      );
    });
  });

  group('resending', () {
    List<List<int>> damaged(List<int> content) => [
      [...content.reversed],
      content.sublist(1),
      [...content, 0],
    ];

    test(
      'works the second time if only the first transfer is damaged',
      () async {
        for (var i = 0; i < 3; i++) {
          final content = utf8.encode('photo$i');
          final contents = [damaged(content)[i], content];
          await client.send(
            infoOf(content),
            () => Stream.value(contents.removeAt(0)),
          );
          expect(contents, isEmpty);
          expect(await client.verify([hashOf(content)]), {
            hashOf(content): true,
          });
        }
      },
    );

    test('is HashMismatch if both transfers are damaged', () async {
      for (final bad in damaged(photo)) {
        var opened = 0;
        await expectLater(
          client.send(infoOf(photo), () {
            opened++;
            return Stream.value(bad);
          }),
          throwsA(isA<HashMismatch>()),
        );
        expect(opened, 2);
        expect(await client.check([hash]), {hash: FileStatus.missing});
      }
    });

    test('does not resend if the connection is lost', () async {
      var opened = 0;
      final port = await receivingOnce((socket) => socket.destroy());
      await expectLater(
        connect(port).send(largeInfo, () {
          opened++;
          return Stream.value(large);
        }),
        unreachable,
      );
      expect(opened, 1);
    });

    test(
      'passes on an error from reading the photo and does not resend',
      () async {
        for (final error in [
          const SocketException('iCloud'),
          TimeoutException('iCloud'),
          StateError('read error'),
        ]) {
          var opened = 0;
          await expectLater(
            client.send(infoOf(photo), () async* {
              opened++;
              yield photo.sublist(0, 2);
              await eventually(() => receiving().isNotEmpty);
              throw error;
            }),
            throwsA(same(error)),
          );
          expect(opened, 1);
          await eventually(() => receiving().isEmpty);
        }
        expect(await client.check([hash]), {hash: FileStatus.missing});
      },
    );
  });

  group('PcUnreachable if the PC disappears', () {
    Map<String, Future<void> Function()> requestsTo(int port) {
      final client = connect(port);
      return {
        'pair': () => pair(
          PairingInfo.fromJson({
            ...server.newPairing('127.0.0.1').toJson(),
            'port': port,
          }),
        ),
        'check': () => client.check([hash]),
        'verify': () => client.verify([hash]),
        'registerCopies': () => client.registerCopies([hash]),
        'send': () => client.send(infoOf(photo), streamOf(photo)),
      };
    }

    test('while starting TLS', () async {
      final server = await ServerSocket.bind('127.0.0.1', 0);
      addTearDown(server.close);
      server.listen((socket) {
        socket.done.ignore();
        socket.listen((_) => _reset(socket), onError: (_) {});
      });
      for (final MapEntry(:key, :value) in requestsTo(server.port).entries) {
        await expectLater(value(), unreachable, reason: key);
      }
    });

    test('right after TLS is set up', () async {
      final ports = ReceivePort();
      final relay = await Isolate.spawn(_relay, (ports.sendPort, port));
      addTearDown(relay.kill);
      final [int relayPort, SendPort resetAll] = await ports.first as List;
      for (final MapEntry(:key, :value) in requestsTo(relayPort).entries) {
        final reply = runZoned(
          value,
          zoneSpecification: ZoneSpecification(
            createTimer: (_, parent, zone, duration, run) => parent.createTimer(
              zone,
              duration,
              duration > Duration.zero
                  ? run
                  : () {
                      resetAll.send(null);
                      sleep(const Duration(milliseconds: 50));
                      run();
                    },
            ),
          ),
        );
        await expectLater(reply, unreachable, reason: key);
      }
    });

    Future<void> sendAcrossReset(List<int> before, List<int> after) async {
      final connected = Completer<Socket>();
      final server = await SecureServerSocket.bind(
        '127.0.0.1',
        0,
        identity.securityContext,
      );
      addTearDown(server.close);
      server.listen((socket) {
        socket.done.ignore();
        socket.listen((_) {}, onError: (_) {});
        connected.complete(socket);
      });
      await connect(server.port).send(infoOf([...before, ...after]), () async* {
        yield before;
        _reset(await connected.future);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        yield after;
      });
    }

    test('between two chunks', () async {
      final piece = Uint8List(1 << 20);
      await expectLater(sendAcrossReset(piece, piece), unreachable);
    });

    test('before the last chunk in the buffer is sent', () async {
      await expectLater(sendAcrossReset(photo, photo), unreachable);
    });

    test('while waiting for the answer', () async {
      final port = await receivingOnce(_reset);
      for (final MapEntry(:key, :value) in requestsTo(port).entries) {
        await expectLater(value(), unreachable, reason: key);
      }
    });

    test('while answering', () async {
      for (final (code, methods) in [
        (200, ['pair', 'check', 'verify']),
        (204, ['registerCopies', 'send']),
      ]) {
        for (final head in ['HTTP/1.1 $code', 'HTTP/1.1 $code x\r\nx: y\r\n']) {
          final port = await receivingOnce((socket) async {
            socket.write(head);
            await socket.flush();
            _reset(socket);
          });
          final requests = requestsTo(port);
          for (final method in methods) {
            await expectLater(requests[method]!(), unreachable, reason: method);
          }
        }
      }
      final port = await receivingOnce((socket) async {
        socket.write('HTTP/1.1 200 x\r\ncontent-length: 9\r\n\r\n{');
        await socket.flush();
        _reset(socket);
      });
      final requests = requestsTo(port);
      for (final method in ['pair', 'check', 'verify']) {
        await expectLater(requests[method]!(), unreachable, reason: method);
      }
    });
  });

  group('silent PC', () {
    test('is PcUnreachable if it does not finish connecting', () async {
      final client = connect(await silent(), silenceLimit: limit);
      await expectLater(client.check([hash]), unreachable);
    });

    test('is PcUnreachable without a server', () async {
      await server.stop();
      await expectLater(client.check([hash]), unreachable);
    });

    test('is PcUnreachable if the server hangs during a transfer', () async {
      final port = await receivingOnce((_) {});
      await expectLater(
        connect(port, silenceLimit: limit).send(largeInfo, streamOf(large)),
        unreachable,
      );
    });

    test('is PcUnreachable if it does not answer', () async {
      final saving = Completer<void>();
      store.onSave = (body) async {
        await body.drain<void>();
        await saving.future;
      };
      await expectLater(
        connect(port, silenceLimit: limit).send(infoOf(photo), streamOf(photo)),
        unreachable,
      );
      saving.complete();
    });

    test('is PcUnreachable if it hangs while answering', () async {
      final port = await receivingOnce(
        (socket) =>
            socket.write('HTTP/1.1 200 OK\r\ncontent-length: 9\r\n\r\n{'),
      );
      await expectLater(
        connect(port, silenceLimit: limit).check([hash]),
        unreachable,
      );
    });

    test('is not cut off if it is slow but keeps receiving', () async {
      store.onSave = (body) async {
        var received = 0, waited = 0;
        await for (final chunk in body) {
          received += chunk.length;
          for (; waited < received >> 20; waited++) {
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
        }
      };
      const limit = Duration(seconds: 1);
      final watch = Stopwatch()..start();
      await connect(port, silenceLimit: limit).send(largeInfo, streamOf(large));
      expect(watch.elapsed, greaterThan(limit * 1.5));
    });

    test('gets more time to write a large file to disk', () async {
      const limit = Duration(seconds: 2);
      Future<void> sendAnsweredAfter(Duration delay) {
        store.onSave = (body) async {
          await body.drain<void>();
          await Future<void>.delayed(delay);
        };
        return connect(
          port,
          silenceLimit: limit,
        ).send(largeInfo, streamOf(large));
      }

      await sendAnsweredAfter(const Duration(milliseconds: 2400));
      await expectLater(
        sendAnsweredAfter(const Duration(seconds: 6)),
        unreachable,
      );
    });

    test('is not blamed if the phone is slow to read the photo', () async {
      const limit = Duration(seconds: 2);
      await connect(port, silenceLimit: limit).send(infoOf(photo), () async* {
        yield photo.sublist(0, 2);
        await Future<void>.delayed(limit * 2);
        yield photo.sublist(2);
      });
      expect(await client.check([hash]), {hash: FileStatus.stored});
    });

    test('gets a longer wait only for verify', () async {
      const limit = Duration(seconds: 2);
      store.onVerify = (hashes) async {
        await Future<void>.delayed(limit * 2);
        return {hashes.single: true};
      };
      final patient = connect(port, silenceLimit: limit);
      expect(await patient.verify([hash]), {hash: true});
      final hasty = connect(port, verifyLimit: limit);
      await expectLater(hasty.verify([hash]), unreachable);
    });
  });

  group('answers to check and verify', () {
    test('asks in parts of 500 and answers for all', () async {
      final hashes = [
        for (var i = 0; i < 1201; i++) hashOf([i ~/ 256, i % 256]),
      ];
      final asked = <int>[];
      store.onCheck = (hashes) => asked.add(hashes.length);
      await client.registerCopies(hashes.sublist(1));
      expect(await client.check(hashes), {
        for (final hash in hashes) hash: FileStatus.optimizedCopy,
        hashes.first: FileStatus.missing,
      });
      expect(asked, [500, 500, 201]);
      expect(await client.verify(hashes), {
        for (final hash in hashes) hash: false,
      });
    });

    test('a hash not in the answer is missing and false', () async {
      final client = connect(await replying(200, utf8.encode('{}')));
      expect(await client.check([hash]), {hash: FileStatus.missing});
      expect(await client.verify([hash]), {hash: false});
    });

    test('an answer of the wrong form is an error', () async {
      for (final body in [
        <int>[],
        [0xff],
        utf8.encode('[]'),
        utf8.encode('{"$hash":"stored"'),
        utf8.encode('{"$hash":"saved"}'),
        utf8.encode('{"$hash":1}'),
        utf8.encode('{"$hash":"true"}'),
      ]) {
        final client = connect(await replying(200, body));
        await expectLater(client.check([hash]), throwsFormatException);
        await expectLater(client.verify([hash]), throwsFormatException);
      }
    });
  });

  group('closing', () {
    test('ends a request that is connecting', () async {
      final client = connect(await silent());
      final reply = expectLater(client.check([hash]), unreachable);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      client.close();
      await reply;
    });

    test('ends a request that is sending', () async {
      final started = Completer<void>();
      final client = connect(await receivingOnce((_) => started.complete()));
      final reply = expectLater(
        client.send(largeInfo, streamOf(large)),
        unreachable,
      );
      await started.future;
      client.close();
      await reply;
    });

    test(
      'ends a request that waits for the photo and stops reading it',
      () async {
        final photos = StreamController<List<int>>();
        final reply = expectLater(
          client.send(infoOf(photo), () => photos.stream),
          unreachable,
        );
        photos.add(photo.sublist(0, 2));
        await eventually(() => receiving().isNotEmpty);
        client.close();
        await reply;
        expect(photos.hasListener, isFalse);
        await eventually(() => receiving().isEmpty);
      },
    );

    test('ends a request that waits for the answer', () async {
      final reading = Completer<void>(), finish = Completer<void>();
      store.onVerify = (hashes) async {
        reading.complete();
        await finish.future;
        return {hashes.single: true};
      };
      final reply = expectLater(client.verify([hash]), unreachable);
      await reading.future;
      client.close();
      await reply;
      finish.complete();
    });

    test('a request after closing is PcUnreachable too', () async {
      client.close();
      await expectLater(client.check([hash]), unreachable);
    });
  });
}

void _reset(Socket socket) {
  final linger = Uint8List(8)..[0] = 1;
  socket
    ..setRawOption(
      RawSocketOption(
        RawSocketOption.levelSocket,
        Platform.isLinux ? 13 : 0x80,
        linger,
      ),
    )
    ..destroy();
}

Future<void> _relay((SendPort, int) message) async {
  final (ports, target) = message;
  final phones = <Socket>[];
  final server = await ServerSocket.bind('127.0.0.1', 0);
  server.listen((phone) async {
    phones.add(phone);
    phone.done.ignore();
    final pc = await Socket.connect('127.0.0.1', target);
    pc.done.ignore();
    phone.listen(pc.add, onError: (_) {}, onDone: pc.destroy);
    pc.listen(phone.add, onError: (_) {});
  });
  final resets = ReceivePort()
    ..listen((_) {
      phones
        ..forEach(_reset)
        ..clear();
    });
  ports.send([server.port, resets.sendPort]);
}

class _Store implements PhotoStore {
  _Store(this._real);

  final PhotoStore _real;
  void Function(List<String> hashes)? onCheck;
  Future<void> Function(Stream<List<int>> body)? onSave;
  Future<Map<String, bool>> Function(List<String> hashes)? onVerify;

  @override
  Future<void> addPhone(String phoneId, String phoneName) =>
      _real.addPhone(phoneId, phoneName);

  @override
  Future<Map<String, FileStatus>> check(String phoneId, List<String> hashes) {
    onCheck?.call(hashes);
    return _real.check(phoneId, hashes);
  }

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
