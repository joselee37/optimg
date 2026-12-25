import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:bonsoir/bonsoir.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:optimg_core/optimg_core.dart';

const keychain = FlutterSecureStorage(
  iOptions: IOSOptions(
    accessibility: KeychainAccessibility.first_unlock_this_device,
  ),
);

const _pcKey = 'pc', _phoneIdKey = 'phoneId';

const _phoneName = 'optimg';

class NotOurQrCode implements Exception {}

class PcConnection {
  PcConnection({
    this._browse = _browseWithBonjour,
    this._findLimit = const Duration(seconds: 10),
    this._retryLimit = const Duration(seconds: 20),
  });

  final Stream<BonsoirService> Function() _browse;
  final Duration _findLimit, _retryLimit;

  Future<PairedPc?> saved() async => switch (await keychain.read(key: _pcKey)) {
    null => null,
    final text => PairedPc.fromJson(jsonDecode(text) as Map<String, dynamic>),
  };

  Future<void> pair(String qrText) async {
    final PairingInfo info;
    try {
      info = PairingInfo.fromQr(qrText);
    } on FormatException {
      throw NotOurQrCode();
    }
    final phoneId = await _phoneId();
    final watch = Stopwatch()..start();
    while (true) {
      try {
        final pc = await PcClient.pair(
          info,
          phoneId: phoneId,
          phoneName: _phoneName,
        );
        return await keychain.write(key: _pcKey, value: jsonEncode(pc));
      } on PcUnreachable {
        if (watch.elapsed >= _retryLimit) rethrow;
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
  }

  Future<PcClient> connect() async {
    final pc = await saved();
    if (pc == null) throw PcNotTrusted();

    final found = Completer<PcClient>();
    final tried = <(String, int)>{};
    final trying = <PcClient>{};
    Object failure = PcUnreachable();
    var searching = true;

    void fail(Object error) {
      if (!found.isCompleted) found.completeError(error);
    }

    void giveUpIfNothingLeft() {
      if (trying.isEmpty && !searching) fail(failure);
    }

    Future<void> tryAddress(String host, int port) async {
      final client = PcClient(pc: pc, host: host, port: port);
      trying.add(client);
      try {
        await client.check(['0' * 64]);
        if (!found.isCompleted) {
          trying.remove(client);
          return found.complete(client);
        }
      } on PcUnreachable {
      } on PcNotTrusted catch (e) {
        failure = e;
      } catch (e) {
        fail(e);
      }
      trying.remove(client);
      client.close();
      giveUpIfNothingLeft();
    }

    void stopSearching() {
      searching = false;
      giveUpIfNothingLeft();
    }

    final services = _browse().listen(
      (service) {
        if (service.attributes['pcId'] != pc.pcId || found.isCompleted) return;
        final hosts = [
          for (final host in [...service.hostAddresses, ?service.hostname])
            if (!host.contains(':') && tried.add((host, service.port))) host,
        ];
        for (final host in hosts) {
          tryAddress(host, service.port);
        }
      },
      onError: (_) => stopSearching(),
      onDone: stopSearching,
    );
    final timer = Timer(_findLimit, stopSearching);
    try {
      return await found.future;
    } finally {
      timer.cancel();
      services.cancel().ignore();
      for (final client in [...trying]) {
        client.close();
      }
    }
  }

  Future<String> _phoneId() async {
    if (await keychain.read(key: _phoneIdKey) case final id?) return id;
    final id = _newUuid();
    await keychain.write(key: _phoneIdKey, value: id);
    return id;
  }
}

String _newUuid() {
  final random = Random.secure();
  final bytes = [for (var i = 0; i < 16; i++) random.nextInt(256)];
  bytes[6] = bytes[6] & 0x0f | 0x40;
  bytes[8] = bytes[8] & 0x3f | 0x80;
  final hex = [for (final b in bytes) b.toRadixString(16).padLeft(2, '0')];
  return [
    for (final (from, to) in [(0, 4), (4, 6), (6, 8), (8, 10), (10, 16)])
      hex.sublist(from, to).join(),
  ].join('-');
}

Stream<BonsoirService> _browseWithBonjour() {
  final discovery = BonsoirDiscovery(printLogs: false, type: '_optimg._tcp');
  final services = StreamController<BonsoirService>();
  StreamSubscription<BonsoirDiscoveryEvent>? events;

  Future<void> start() async {
    await discovery.initialize();
    if (!services.hasListener) return discovery.stop();
    events = discovery.eventStream!.listen((event) {
      switch (event) {
        case BonsoirDiscoveryServiceFoundEvent(:final service):
          service.resolve(discovery.serviceResolver).ignore();
        case BonsoirDiscoveryServiceResolvedEvent(:final service) ||
            BonsoirDiscoveryServiceUpdatedEvent(:final service):
          services.add(service);
        default:
      }
    }, onError: services.addError);
    await discovery.start();
  }

  services
    ..onListen = () {
      start().catchError(services.addError);
    }
    ..onCancel = () async {
      await events?.cancel();
      if (discovery.isReady) await discovery.stop();
    };
  return services.stream;
}
