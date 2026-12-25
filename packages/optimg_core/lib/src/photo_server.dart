import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' show handleRequest;

import 'photo_store.dart';
import 'protocol.dart';
import 'server_identity.dart';

const _maxHashes = 500;
const _maxJsonBytes = 1 << 20;
const _stopTimeout = Duration(seconds: 5);

sealed class ServerEvent {}

class PhonePaired extends ServerEvent {
  PhonePaired(this.name);

  final String name;
}

class FileSaved extends ServerEvent {
  FileSaved(this.phoneName, this.name);

  final String phoneName, name;
}

class StoreFailed extends ServerEvent {
  StoreFailed(this.message, {required this.whilePairing});

  final String message;

  final bool whilePairing;
}

class PhoneWorking extends ServerEvent {
  PhoneWorking(this.finished);

  final Future<void> finished;
}

class _Refused implements Exception {
  const _Refused(this.status);

  final int status;
}

class PhotoServer {
  PhotoServer({
    required this._store,
    required this._identity,
    required this._pcName,
    this._silenceLimit = const Duration(minutes: 1),
  });

  final PhotoStore _store;
  final ServerIdentity _identity;
  final String _pcName;

  final Duration _silenceLimit;
  final _events = StreamController<ServerEvent>.broadcast();
  final _running = <Future<void>>{};
  HttpServer? _server;
  Digest? _codeHash;

  Stream<ServerEvent> get events => _events.stream;

  Future<int> start({int port = 41800}) async {
    for (final phone in _identity.phones) {
      await _store.addPhone(phone.id, phone.name);
    }
    Future<HttpServer> bind(int port) => HttpServer.bindSecure(
      InternetAddress.anyIPv4,
      port,
      _identity.securityContext,
    );
    HttpServer server;
    try {
      server = await bind(port);
    } on SocketException {
      server = await bind(0);
    }
    server.listen(_serve, onError: (_) {});
    _server = server;
    return server.port;
  }

  PairingInfo newPairing(String host) {
    final code = randomText(16);
    final pairing = PairingInfo(
      pcId: _identity.pcId,
      host: host,
      port: _server!.port,
      certSha256: _identity.certSha256,
      code: code,
    );
    _codeHash = sha256.convert(utf8.encode(code));
    return pairing;
  }

  Future<void> stop() async {
    final server = _server;
    if (server == null) return;
    _server = null;
    _codeHash = null;
    await server.close();
    await _finishRunning();
    await server.close(force: true);
    await _finishRunning();
  }

  Future<void> _finishRunning() =>
      Future.wait(_running).timeout(_stopTimeout, onTimeout: () => const []);

  void _serve(HttpRequest request) {
    final reply = handleRequest(
      request,
      (shelfRequest) => _handle(
        shelfRequest,
        _Body(shelfRequest.read(), request.response, _silenceLimit),
      ),
      poweredByHeader: null,
    ).catchError((_) {});
    _running.add(reply);
    reply.whenComplete(() => _running.remove(reply));
  }

  Future<Response> _handle(Request request, _Body body) async {
    final finished = Completer<void>();
    if (_phoneOf(request) != null) _events.add(PhoneWorking(finished.future));
    final response = await _answer(request, body);
    try {
      while (await body.moveNext()) {}
    } on HttpException {
    } finally {
      finished.complete();
    }
    return response;
  }

  Future<Response> _answer(Request request, _Body body) async {
    try {
      return await _route(request, body);
    } on _Refused catch (e) {
      return Response(e.status);
    } on FormatException {
      return Response(400);
    } on HashMismatch {
      return Response(422);
    } on DiskFull {
      return Response(507);
    } on StoreMissing {
      return Response(503);
    } on HttpException {
      return Response(400);
    } catch (e) {
      _events.add(StoreFailed('$e', whilePairing: request.url.path == 'pair'));
      return Response(500);
    }
  }

  Future<Response> _route(Request request, _Body body) async {
    final path = request.url.pathSegments;
    final method = switch (path) {
      ['pair' || 'check' || 'verify' || 'copies'] => 'POST',
      ['files', _] => 'PUT',
      _ => throw const _Refused(404),
    };
    if (request.method != method) throw const _Refused(405);
    if (path case ['pair']) return _pair(await _readJson(body));

    final phone = _phoneOf(request) ?? (throw const _Refused(401));
    if (path case ['files', final hash]) {
      return _receive(phone, hash, request, body);
    }
    final hashes = _hashesIn(await _readJson(body));
    switch (path.single) {
      case 'check':
        final statuses = await _store.check(phone.id, hashes);
        return _json(statuses.map((hash, s) => MapEntry(hash, s.name)));
      case 'verify':
        return _json({
          for (final hash in hashes)
            hash: _server != null && await _verify(phone, hash),
        });
      default:
        await _store.registerCopies(phone.id, hashes);
        return Response(204);
    }
  }

  Future<Response> _pair(Map<String, dynamic> json) async {
    final (code, phoneId, phoneName) = switch (json) {
      {
        'code': final String code,
        'phoneId': final String phoneId,
        'phoneName': final String phoneName,
      }
          when phoneId.isNotEmpty =>
        (code, phoneId, phoneName),
      _ => throw const FormatException(),
    };
    if (sha256.convert(utf8.encode(code)) != _codeHash) {
      throw const _Refused(403);
    }
    _codeHash = null;
    await _store.addPhone(phoneId, phoneName);
    final token = _identity.addPhone(phoneId, phoneName);
    _events.add(PhonePaired(phoneName));
    return _json(
      PairedPc(
        pcId: _identity.pcId,
        pcName: _pcName,
        certSha256: _identity.certSha256,
        token: token,
      ).toJson(),
    );
  }

  PairedPhone? _phoneOf(Request request) {
    const scheme = 'Bearer ';
    final header = request.headers['authorization'] ?? '';
    if (!header.startsWith(scheme)) return null;
    return _identity.phoneOf(header.substring(scheme.length));
  }

  Future<Response> _receive(
    PairedPhone phone,
    String hash,
    Request request,
    _Body body,
  ) async {
    final header = request.headers['x-optimg-info'] ?? '';
    final info = FileInfo.fromJson(
      _decodeObject(base64Url.decode(base64Url.normalize(header))),
    );
    if (info.sha256 != hash) throw const _Refused(400);
    if (request.contentLength != info.size) throw const _Refused(422);
    await _store.save(phone.id, info, _rest(body));
    _events.add(FileSaved(phone.name, info.name));
    return Response(204);
  }

  Future<bool> _verify(PairedPhone phone, String hash) async {
    try {
      return (await _store.verify(phone.id, [hash]))[hash] ?? false;
    } on FileSystemException {
      return false;
    } on DiskFull {
      return false;
    }
  }
}

class _Body {
  _Body(Stream<List<int>> body, this._response, this._silenceLimit)
    : _chunks = StreamIterator(body);

  final StreamIterator<List<int>> _chunks;
  final HttpResponse _response;
  final Duration _silenceLimit;

  List<int> get current => _chunks.current;

  Future<bool> moveNext() async {
    _response.deadline = _silenceLimit;
    try {
      return await _chunks.moveNext();
    } finally {
      _response.deadline = null;
    }
  }
}

Stream<List<int>> _rest(_Body body) async* {
  while (await body.moveNext()) {
    yield body.current;
  }
}

Future<Map<String, dynamic>> _readJson(_Body body) async {
  final bytes = BytesBuilder(copy: false);
  while (await body.moveNext()) {
    bytes.add(body.current);
    if (bytes.length > _maxJsonBytes) throw const _Refused(413);
  }
  return _decodeObject(bytes.takeBytes());
}

Map<String, dynamic> _decodeObject(List<int> bytes) =>
    switch (jsonDecode(utf8.decode(bytes))) {
      final Map<String, dynamic> json => json,
      _ => throw const FormatException(),
    };

List<String> _hashesIn(Map<String, dynamic> json) {
  if (json['hashes'] case final List<dynamic> hashes
      when hashes.length <= _maxHashes &&
          hashes.every((hash) => hash is String && isSha256(hash))) {
    return hashes.cast();
  }
  throw const FormatException();
}

Response _json(Map<String, dynamic> json) => Response.ok(
  jsonEncode(json),
  headers: {'content-type': 'application/json'},
);
