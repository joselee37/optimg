import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:optimg_core/optimg_core.dart';
import 'package:test/test.dart';

void main() {
  late Directory shared, folder, photos;

  setUpAll(() async {
    shared = await Directory.systemTemp.createTemp('optimg_identity_');
    await ServerIdentity.load(shared);
  });

  tearDownAll(() => shared.delete(recursive: true));

  setUp(() async {
    folder = await Directory.systemTemp.createTemp('optimg_contract_');
    photos = Directory('${folder.path}/photos');
  });

  tearDown(() => folder.delete(recursive: true));

  Future<_Pc> startDart() async {
    final config = await Directory('${folder.path}/config').create();
    if (!await File('${config.path}/server.json').exists()) {
      await File('${shared.path}/server.json')
          .copy('${config.path}/server.json');
    }
    final identity = await ServerIdentity.load(config);
    final store = await PhotoStore.create(photos);
    final server = PhotoServer(
      store: store,
      identity: identity,
      pcName: 'optimg test PC',
    );
    server.events.listen((event) {
      if (event is StoreFailed) printOnFailure('Dart server: ${event.message}');
    });
    final port = await server.start(port: 0);
    Future<void> stop() async {
      await server.stop();
      store.close();
    }

    addTearDown(stop);
    return _Pc(port, () => server.newPairing('127.0.0.1'), stop);
  }

  Future<_Pc> startPython() async {
    const pc = '../../pc';
    final python = Platform.isWindows
        ? '$pc/.venv/Scripts/python.exe'
        : '$pc/.venv/bin/python';
    if (!File(python).existsSync()) {
      fail(
        'Python server: $python does not exist. Run `mise run bootstrap` first.',
      );
    }
    final qr = File('${folder.path}/qr.txt');
    final process = await Process.start(python, [
      '$pc/tests/serve.py',
      '--parent',
      '$pid',
      folder.path,
    ]);
    addTearDown(() {
      process.kill(ProcessSignal.sigkill);
      return process.exitCode;
    });
    for (final output in [process.stdout, process.stderr]) {
      output
          .transform(const Utf8Decoder(allowMalformed: true))
          .listen((text) => printOnFailure('Python server: $text'));
    }
    int? stopped;
    unawaited(process.exitCode.then((code) => stopped = code));
    await _eventually('the Python server starts', () {
      if (stopped != null) {
        fail(
          'the Python server ended while starting (exit code $stopped). '
          'If a package is missing, run `mise run bootstrap` first.',
        );
      }
      return qr.existsSync();
    });
    Future<void> stop() async {
      process.kill();
      final code = await process.exitCode.timeout(const Duration(seconds: 15));
      if (!Platform.isWindows)
        expect(code, 0, reason: 'exit code of the Python server');
      await qr.delete();
    }

    PairingInfo pairing() => PairingInfo.fromQr(qr.readAsStringSync());
    return _Pc(pairing().port, pairing, stop);
  }

  Future<PairedPc> pair(PairingInfo info, {String phoneId = 'p1'}) =>
      PcClient.pair(info, phoneId: phoneId, phoneName: 'iPhone');

  PcClient connect(_Pc pc, PairedPc paired) {
    final client = PcClient(pc: paired, host: '127.0.0.1', port: pc.port);
    addTearDown(client.close);
    return client;
  }

  Set<String> saved() => {
    for (final file in photos.listSync(recursive: true).whereType<File>())
      file.path.substring(photos.path.length + 1).replaceAll(r'\', '/'),
  }..removeWhere((path) => path.startsWith('.optimg/'));

  File fileAt(String path) => File('${photos.path}/$path');

  final notTrusted = throwsA(isA<PcNotTrusted>());
  final unreachable = throwsA(isA<PcUnreachable>());
  final photo = utf8.encode('photo');
  final info = _infoOf(photo, 'Zoë 写真.HEIC');
  final hash = info.sha256;
  const path = 'iPhone/2026/12/Zoë 写真.HEIC';

  final servers = {'Dart': startDart, 'Python': startPython};

  for (final MapEntry(key: name, value: start) in servers.entries) {
    group('$name server', () {
      late _Pc pc;

      setUp(() async => pc = await start());

      Future<PcClient> paired() async => connect(pc, await pair(pc.pairing()));

      test('pairs only once with a QR code', () async {
        final info = pc.pairing();
        final paired = await pair(info);
        expect(
          (paired.pcId, paired.pcName, paired.certSha256),
          (info.pcId, 'optimg test PC', info.certSha256),
        );
        expect(await connect(pc, paired).check([hash]), {
          hash: FileStatus.missing,
        });
        await expectLater(pair(info), throwsA(isA<PairingRefused>()));
      });

      test('does not pair if the certificate fingerprint differs', () async {
        final info = pc.pairing();
        final wrong = PairingInfo.fromJson({
          ...info.toJson(),
          'certSha256': 'a' * 64,
        });
        await expectLater(pair(wrong), notTrusted);
        await pair(info);
      });

      test(
        'pairing again ends the earlier token and keeps the stored files',
        () async {
          final old = await pair(pc.pairing());
          await connect(pc, old).send(info, () => Stream.value(photo));
          await pc.stop();
          pc = await start();
          final client = await paired();
          await expectLater(connect(pc, old).check([hash]), notTrusted);
          expect(await client.check([hash]), {hash: FileStatus.stored});
          expect(await client.verify([hash]), {hash: true});
        },
      );

      for (final (label, size) in [
        ('0 bytes', 0),
        ('1 byte', 1),
        ('200MB', 200 << 20),
      ]) {
        test(
          'stores a file of $label unchanged, dated when it was taken',
          () async {
            final source = File('${folder.path}/source');
            await _fill(source, size);
            final takenAt = DateTime(2026, 12, 23, 10, 20, 30, 123, 456);
            final info = FileInfo(
              sha256: await _hashOf(source),
              name: 'Zoë 写真.HEIC',
              size: size,
              takenAt: takenAt,
            );
            final client = await paired();
            await client.send(info, source.openRead);
            expect(await client.check([info.sha256]), {
              info.sha256: FileStatus.stored,
            });
            expect(await client.verify([info.sha256]), {info.sha256: true});

            expect(saved(), {path});
            final stat = await fileAt(path).stat();
            expect(stat.size, size);
            expect(await _hashOf(fileAt(path)), info.sha256);
            expect(
              stat.modified.millisecondsSinceEpoch ~/ 1000,
              takenAt.millisecondsSinceEpoch ~/ 1000,
            );
          },
          timeout: const Timeout(Duration(minutes: 2)),
        );
      }

      test('stores any name under the expected path', () async {
        final phone = await PcClient.pair(
          pc.pairing(),
          phoneId: 'p1',
          phoneName: '../거실: iPhone',
        );
        final client = connect(pc, phone);
        const folder = '.._거실_ iPhone/2026/12';
        final long = '가' * 100;
        final paths = <String>{};
        for (final (i, (name, expected)) in [
          ('사진 1.HEIC', '사진 1.HEIC'),
          ('👨‍👩‍👧 여행🏖️.MOV', '👨‍👩‍👧 여행🏖️.MOV'),
          ('../../../밖.HEIC', '.._.._.._밖.HEIC'),
          (r'..\밖.HEIC', '.._밖.HEIC'),
          ('/tmp/밖.HEIC', '_tmp_밖.HEIC'),
          ('..', '_'),
          ('', '_ (2)'),
          ('CON', '_CON'),
          ('con.HEIC', '_con.HEIC'),
          ('._IMG.HEIC', '_._IMG.HEIC'),
          ('IMG?.HEIC. ', 'IMG_.HEIC'),
          ('$long.HEIC', '${'가' * 78}.HEIC'),
          ('IMG_1.HEIC', 'IMG_1.HEIC'),
          ('IMG_1.HEIC', 'IMG_1 (2).HEIC'),
          ('img_1.heic', 'img_1 (3).heic'),
        ].indexed) {
          final content = utf8.encode('$i');
          await client.send(
            _infoOf(content, name),
            () => Stream.value(content),
          );
          paths.add('$folder/$expected');
          expect(saved(), paths, reason: 'name: "$name"');
          expect(await fileAt('$folder/$expected').readAsBytes(), content);
        }
      });

      test('accepts a file again after the stored one is damaged', () async {
        final client = await paired();
        await client.send(info, () => Stream.value(photo));
        final damaged = Uint8List.fromList(photo)..[2] ^= 1;
        await fileAt(path).writeAsBytes(damaged);

        expect(await client.verify([hash]), {hash: false});
        expect(await client.check([hash]), {hash: FileStatus.missing});

        await client.send(info, () => Stream.value(photo));
        expect(await client.check([hash]), {hash: FileStatus.stored});
        expect(await client.verify([hash]), {hash: true});
        const again = 'iPhone/2026/12/Zoë 写真 (2).HEIC';
        expect(saved(), {path, again});
        expect(await fileAt(path).readAsBytes(), damaged);
        expect(await fileAt(again).readAsBytes(), photo);
      });

      test(
        'does not store different content, and the phone sends it once more',
        () async {
          final client = await paired();
          final wrong = Uint8List.fromList(photo)..[2] ^= 1;
          Future<void> send(List<List<int>> contents) async {
            await client.send(info, () => Stream.value(contents.removeAt(0)));
            expect(contents, isEmpty);
          }

          await expectLater(send([wrong, wrong]), throwsA(isA<HashMismatch>()));
          expect(saved(), isEmpty);
          expect(await client.check([hash]), {hash: FileStatus.missing});

          await send([wrong, photo]);
          expect(saved(), {path});
          expect(await fileAt(path).readAsBytes(), photo);
          expect(await client.check([hash]), {hash: FileStatus.stored});
        },
      );

      test(
        'leaves nothing behind after a cut transfer and stores the next one',
        () async {
          final phone = await pair(pc.pairing());
          final content = Uint8List(4 << 20);
          final info = _infoOf(content, 'Zoë 写真.HEIC');
          List<File> receiving() => [
            ...Directory('${photos.path}/.optimg/tmp').listSync().whereType(),
          ];

          final leaving = connect(pc, phone);
          await expectLater(
            leaving.send(info, () async* {
              yield content.sublist(0, 2 << 20);
              await _eventually(
                'the $name server writes the first part',
                () => receiving().any((file) => file.lengthSync() > 0),
              );
              leaving.close();
              yield content.sublist(2 << 20);
            }),
            unreachable,
          );
          await _eventually(
            'the $name server deletes the temporary file',
            () => receiving().isEmpty,
          );
          expect(saved(), isEmpty);

          final client = connect(pc, phone);
          expect(await client.check([info.sha256]), {
            info.sha256: FileStatus.missing,
          });
          await client.send(info, () => Stream.value(content));
          expect(await client.verify([info.sha256]), {info.sha256: true});
          expect(saved(), {path});
        },
      );

      test(
        'reports a missing storage folder and continues when it is back',
        () async {
          final client = await paired();
          await client.send(info, () => Stream.value(photo));
          final away = await photos.rename('${folder.path}/away');

          final missing = throwsA(isA<PcStoreMissing>());
          final next = utf8.encode('next');
          final nextInfo = _infoOf(next, 'Next.HEIC');
          await expectLater(client.check([hash]), missing);
          await expectLater(client.verify([hash]), missing);
          await expectLater(client.registerCopies([hash]), missing);
          await expectLater(
            client.send(nextInfo, () => Stream.value(next)),
            missing,
          );
          expect(await photos.exists(), isFalse);

          await away.rename(photos.path);
          expect(await client.check([hash]), {hash: FileStatus.stored});
          expect(await client.verify([hash]), {hash: true});
          await client.send(nextInfo, () => Stream.value(next));
          expect(await client.verify([nextInfo.sha256]), {
            nextInfo.sha256: true,
          });
        },
        testOn: '!windows',
      );

      test('a registered copy is optimizedCopy', () async {
        final client = await paired();
        await client.send(info, () => Stream.value(photo));
        final other = 'a' * 64;
        await client.registerCopies([hash, other]);
        expect(await client.check([hash, other]), {
          hash: FileStatus.optimizedCopy,
          other: FileStatus.optimizedCopy,
        });
        expect(await client.verify([hash, other]), {hash: true, other: false});
      });

      test('accepts up to 500 hashes at once', () async {
        final client = await paired();
        final hashes = [
          for (var i = 0; i < 500; i++) '${sha256.convert(utf8.encode('$i'))}',
        ];
        await client.registerCopies(hashes);
        expect(await client.check(hashes), {
          for (final hash in hashes) hash: FileStatus.optimizedCopy,
        });
        expect(await client.verify(hashes), {
          for (final hash in hashes) hash: false,
        });
      });

      test('a wrong token is PcNotTrusted', () async {
        final phone = await pair(pc.pairing());
        final stranger = connect(
          pc,
          PairedPc.fromJson({...phone.toJson(), 'token': 'wrong'}),
        );
        await expectLater(stranger.check([hash]), notTrusted);
        await expectLater(stranger.verify([hash]), notTrusted);
        await expectLater(stranger.registerCopies([hash]), notTrusted);
        await expectLater(
          stranger.send(info, () => Stream.value(photo)),
          notTrusted,
        );
        expect(saved(), isEmpty);
      });
    });
  }

  for (final order in [
    ['Dart', 'Python', 'Dart'],
    ['Python', 'Dart', 'Python'],
  ]) {
    test(
      'take over the same folder in the order ${order.join(', ')}',
      () async {
        final copy = 'a' * 64;
        final phones = <PairedPc>[];
        final hashes = <String>[];
        final paths = <String>{};
        for (final (i, name) in order.indexed) {
          Future<T> step<T>(String what, FutureOr<T> Function() action) =>
              _step('start ${i + 1}, $name server, $what', action);
          final pc = await step('starting', servers[name]!);
          phones.add(
            await step(
              'pairing phone ${i + 1}',
              () => pair(pc.pairing(), phoneId: 'p$i'),
            ),
          );
          final content = utf8.encode('photo$i');
          final photo = _infoOf(content, 'IMG_1.HEIC');
          hashes.add(photo.sha256);
          for (final (n, phone) in phones.indexed) {
            final who = 'phone ${n + 1}:';
            final client = connect(pc, phone);
            if (n == i) {
              await step(
                '$who registering a copy',
                () => client.registerCopies([copy]),
              );
            }
            await step(
              '$who check',
              () async => expect(await client.check([...hashes, copy]), {
                for (final (k, hash) in hashes.indexed)
                  hash: n <= k && k < i
                      ? FileStatus.stored
                      : FileStatus.missing,
                copy: FileStatus.optimizedCopy,
              }),
            );
            await step(
              '$who send',
              () => client.send(photo, () => Stream.value(content)),
            );
            await step(
              '$who verify',
              () async => expect(await client.verify(hashes), {
                for (final (k, hash) in hashes.indexed) hash: n <= k,
              }),
            );
            client.close();
            paths.add(
              'iPhone${_number(n)}/2026/12/IMG_1${_number(i - n)}.HEIC',
            );
          }
          await step('stored paths', () => expect(saved(), paths));
          await step('stopping', pc.stop);
        }
      },
    );
  }
}

class _Pc {
  _Pc(this.port, this.pairing, this.stop);

  final int port;

  final PairingInfo Function() pairing;
  final Future<void> Function() stop;
}

Future<T> _step<T>(String what, FutureOr<T> Function() action) async {
  try {
    return await action();
  } catch (error, stack) {
    Error.throwWithStackTrace(TestFailure('$what: $error'), stack);
  }
}

String _number(int taken) => taken == 0 ? '' : ' (${taken + 1})';

FileInfo _infoOf(List<int> content, String name) => FileInfo(
  sha256: '${sha256.convert(content)}',
  name: name,
  size: content.length,
  takenAt: DateTime(2026, 12, 23, 10),
);

Future<void> _fill(File file, int size) async {
  final out = await file.open(mode: FileMode.writeOnly);
  final piece = Uint8List(1 << 20);
  for (var left = size; left > 0; left -= piece.length) {
    piece[0]++;
    await out.writeFrom(piece, 0, left < piece.length ? left : piece.length);
  }
  await out.close();
}

Future<String> _hashOf(File file) async =>
    '${await sha256.bind(file.openRead()).single}';

Future<void> _eventually(String what, bool Function() condition) async {
  final watch = Stopwatch()..start();
  while (!condition()) {
    if (watch.elapsed > const Duration(seconds: 20)) {
      fail('waited, but this did not happen: $what');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}
